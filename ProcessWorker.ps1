# SPDX-License-Identifier: Apache-2.0
#Requires -Version 7.6
<#
.SYNOPSIS
  Execute one scheduled Dumplings task inside an isolated, supervised child pwsh process.
.DESCRIPTION
  Invoked by TaskLoop.psm1 when WorkerIsolation is set to 'Process'. Because each task runs
  in a dedicated OS process, timeouts can terminate the entire process tree cleanly and all
  managed/native memory is reclaimed immediately on exit.
.PARAMETER InitPath
  CLIXML file containing immutable coordinator run settings.
.PARAMETER TaskName
  Single dependency-ready task name to execute.
.PARAMETER WorkerId
  Numeric worker slot ID for logging and scope identity.
.PARAMETER ResultPath
  Destination CLIXML path where Outcome, detached Snapshot, and Error details are written.
#>
param (
  [Parameter(Mandatory)][string]$InitPath,
  [Parameter(Mandatory)][string]$TaskName,
  [int]$WorkerId = 0,
  [Parameter(Mandatory)][string]$ResultPath,
  [string]$DynamicTaskPath,
  [string]$DependencyExportsPath
)

Set-StrictMode -Version 3
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
if (Test-Path Env:CI) { $ProgressPreference = 'SilentlyContinue' }

$Init = Import-Clixml -LiteralPath $InitPath -ErrorAction Stop
$WokName = "DumplingsProc${WorkerId}"
$Global:DumplingsRoot = $Init.RootPath
$Global:DumplingsPreference = $Init.Preference
$Global:DumplingsSecret = $Init.Secret
$Global:DumplingsStorage = [hashtable]::Synchronized(@{})
$Global:DumplingsSessionStorage = [ordered]@{}
$Global:DumplingsDefaultParameterValues = [Management.Automation.DefaultParameterDictionary]::new()
if ($Init.DefaultParameterValues -is [Collections.IDictionary]) {
  foreach ($Entry in $Init.DefaultParameterValues.GetEnumerator()) {
    $Global:DumplingsDefaultParameterValues[$Entry.Key] = $Entry.Value
  }
}
$Global:DumplingsCache = $Init.CachePath
$Global:DumplingsOutput = $Init.OutputPath
$Global:DumplingsLogIdentifier = @($WokName, $TaskName)
$Script:DumplingsLogIdentifier = @($WokName, $TaskName)
$PSDefaultParameterValues = [Management.Automation.DefaultParameterDictionary]::new()
foreach ($Entry in $Global:DumplingsDefaultParameterValues.GetEnumerator()) {
  $PSDefaultParameterValues[$Entry.Key] = $Entry.Value
}

$Outcome = 'Failed'
$Snapshot = $null
$ErrorMessage = $null
$ProcessScope = $null
$WorkerScope = $null
$Registry = $null
$PluginLoad = $null
$TaskRuntime = $null
$TaskProvidersInitialized = $false
$WorkerHookContext = $null
$HasPluginLoaderBinding = $false
$PreviousPluginLoaderState = $null
$HasLazyCommandHook = $false
$PreviousCommandNotFoundAction = $null
$SpawnedTasks = [Collections.Generic.List[object]]::new()
$TaskExports = [Collections.Specialized.OrderedDictionary]::new([StringComparer]::OrdinalIgnoreCase)
$CoordinatorRpcBound = $false

try {
  foreach ($Library in 'AssemblyCache', 'Synchronization', 'Execution', 'Logging', 'Framework', 'PluginStore', 'TaskDependency', 'CoordinatorRpc') {
    Import-Module (Join-Path $Init.CorePath 'Libraries' "$Library.psm1") -Global -ErrorAction Stop
  }
  Import-Module (Join-Path $Init.CorePath 'Libraries' 'TaskProviders.psm1') -Scope Local -ErrorAction Stop

  if ($Init.Contains('IpcPipeName') -and -not [string]::IsNullOrWhiteSpace([string]$Init.IpcPipeName) -and
    $Init.Contains('IpcAuthToken') -and -not [string]::IsNullOrWhiteSpace([string]$Init.IpcAuthToken)) {
    CoordinatorRpc\Set-DumplingsCoordinatorRpcClient -PipeName ([string]$Init.IpcPipeName) -AuthToken ([string]$Init.IpcAuthToken)
    $CoordinatorRpcBound = $true
  }

  $PluginPlan = PluginStore\Get-DumplingsPluginLoadPlan -Path $Init.PresetPath -PatchPath @($Init.PatchPaths)
  $IsDynamicRecord = $false
  if (-not [string]::IsNullOrWhiteSpace($DynamicTaskPath)) {
    $Record = Import-Clixml -LiteralPath $DynamicTaskPath -ErrorAction Stop
    $IsDynamicRecord = [bool]($Record.PSObject.Properties['IsDynamic'] -and $Record.IsDynamic)
    if ($IsDynamicRecord) {
      $ResolvedDynamic = PluginStore\Resolve-DumplingsTaskConfiguration -Document $Record.Config -Plan $PluginPlan -SourceLabel "dynamic task '$TaskName'" -RootOnly
      $Record.Config = $ResolvedDynamic.Config
      $Record.TaskPreset = $ResolvedDynamic.TaskPreset
    }
  } else {
    $SinglePlan = Resolve-DumplingsTaskDependency -TaskDirectory $Init.TaskDirectory -TaskName @($TaskName) -PluginPlan $PluginPlan
    $Record = $SinglePlan.Tasks[$TaskName]
  }
  if ($Record.PSObject.Properties['TaskPreset'] -and $Record.TaskPreset) {
    $PluginPlan = PluginStore\Add-DumplingsTaskPluginSelection -Plan $PluginPlan -TaskPreset @($Record.TaskPreset)
  }

  $ProcessScope = [Dumplings.Core.ResourceScope]::new("proc-$WokName")
  $Registry = [Dumplings.Core.ProviderRegistry]::new()
  $ProcessScope.Own($Registry)
  $WorkerScope = $ProcessScope.CreateChild($WokName)

  $WorkerHookContext = [ordered]@{
    RootPath       = $Init.RootPath
    ModulePath     = $Init.ModulePath
    Preference     = $Init.Preference
    Storage        = $Global:DumplingsStorage
    CachePath      = $Init.CachePath
    OutputPath     = $Init.OutputPath
    IsParallel     = [bool]$Init.IsParallel
    WorkerName     = $WokName
    WorkerId       = $WorkerId
    Registry       = $Registry
    Scope          = $WorkerScope
    PluginRuntime  = $null
    PluginRegistry = $null
    Items          = [ordered]@{}
  }

  TaskProviders\Initialize-DumplingsTaskProviders
  $TaskProvidersInitialized = $true
  $PluginLoad = . (Join-Path $Init.CorePath 'Libraries/Import-DumplingsPluginLoadPlan.ps1') `
    -Plan $PluginPlan -Scope $WorkerScope -ActivationFilter Worker -AllowLazy ([bool]$Init.LazyPluginImport) -PassThru
  if ($PluginLoad -and $PluginLoad.LoadPlugin) {
    $PreviousPluginLoaderState = PluginStore\Set-DumplingsActivePluginLoader -Loader $PluginLoad.LoadPlugin -SelectedIds $PluginLoad.SelectedIds
    $HasPluginLoaderBinding = $true
  }
  if ($PluginLoad.Runtime) {
    $WorkerHookContext.PluginRuntime = $PluginLoad.Runtime
    $WorkerHookContext.PluginRegistry = $PluginLoad.Runtime.Registry
    $Global:DumplingsSessionStorage.PluginRuntime = $WorkerHookContext.PluginRuntime
    $Global:DumplingsSessionStorage.PluginRegistry = $WorkerHookContext.PluginRegistry
  }
  if ($PluginLoad.LazyCommands -and $PluginLoad.LazyCommands.Count -gt 0 -and $PluginLoad.LoadPlugin) {
    $PreviousCommandNotFoundAction = $ExecutionContext.InvokeCommand.CommandNotFoundAction
    $LazyCommandMap = $PluginLoad.LazyCommands
    $LazyPluginLoader = $PluginLoad.LoadPlugin
    $LazyResolving = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $PriorCnf = $PreviousCommandNotFoundAction
    $ExecutionContext.InvokeCommand.CommandNotFoundAction = {
      param($CommandName, $EventArgs)
      $TargetPluginId = $null
      if (-not [string]::IsNullOrEmpty($CommandName) -and $LazyCommandMap.TryGetValue($CommandName, [ref]$TargetPluginId) -and $LazyResolving.Add($CommandName)) {
        try {
          & $LazyPluginLoader $TargetPluginId
          $Resolved = Get-Command -Name $CommandName -CommandType Function, Alias -ErrorAction Ignore | Select-Object -First 1
          if ($Resolved) {
            $EventArgs.Command = $Resolved
            $EventArgs.StopSearch = $true
            return
          }
        } finally {
          $null = $LazyResolving.Remove($CommandName)
        }
      }
      if ($null -ne $PriorCnf) { & $PriorCnf $CommandName $EventArgs }
    }.GetNewClosure()
    $HasLazyCommandHook = $true
  }

  $ProviderHookContext = [ordered]@{
    RootPath   = $Init.RootPath
    ModulePath = $Init.ModulePath
    Preference = $Init.Preference
    Storage    = $Global:DumplingsStorage
    CachePath  = $Init.CachePath
    OutputPath = $Init.OutputPath
    IsParallel = [bool]$Init.IsParallel
    Registry   = $Registry
    Scope      = $ProcessScope
    Items      = [ordered]@{}
  }
  if ($WorkerHookContext.PluginRuntime) {
    PluginRuntime\Invoke-DumplingsPluginHook -Runtime $WorkerHookContext.PluginRuntime -Name 'providers:register' -Context $ProviderHookContext
  }

  $Registry.Seal()

  if ($WorkerHookContext.PluginRuntime) {
    PluginRuntime\Invoke-DumplingsPluginHook -Runtime $WorkerHookContext.PluginRuntime -Name 'worker:starting' -Context $WorkerHookContext
  }

  $TaskType = $Record.Config.Type
  $TaskErrors = [Collections.Generic.List[string]]::new()
  $TaskScope = $WorkerScope.CreateChild($TaskName)
  $TaskHookContext = [ordered]@{
    RootPath        = $Init.RootPath
    ModulePath      = $Init.ModulePath
    Preference      = $Init.Preference
    Storage         = $Global:DumplingsStorage
    CachePath       = $Init.CachePath
    OutputPath      = $Init.OutputPath
    IsParallel      = [bool]$Init.IsParallel
    WorkerName      = $WokName
    WorkerId        = $WorkerId
    Task            = $null
    TaskName        = $TaskName
    InvocationId    = [guid]::NewGuid().ToString('N')
    Registry        = $Registry
    Scope           = $TaskScope
    PluginRuntime   = $WorkerHookContext.PluginRuntime
    PluginRegistry  = $WorkerHookContext.PluginRegistry
    TaskRuntime     = $null
    InvocationError = $null
    Items           = [ordered]@{}
  }

  $Task = $null
  try {
    $Global:DumplingsSessionStorage.TaskScope = $TaskScope
    $Global:DumplingsSessionStorage.TaskExports = $TaskExports
    $DepExportsMap = [Collections.Specialized.OrderedDictionary]::new([StringComparer]::Ordinal)
    if (-not [string]::IsNullOrWhiteSpace($DependencyExportsPath)) {
      if (-not [IO.File]::Exists($DependencyExportsPath)) {
        throw "Dependency exports file '$DependencyExportsPath' for task '$TaskName' does not exist."
      }
      $LoadedDeps = Import-Clixml -LiteralPath $DependencyExportsPath -ErrorAction Stop
      if ($LoadedDeps -isnot [Collections.IDictionary]) {
        throw "Dependency exports file '$DependencyExportsPath' for task '$TaskName' did not deserialize to a dictionary."
      }
      foreach ($DepEntry in $LoadedDeps.GetEnumerator()) {
        $DepExportsMap[[string]$DepEntry.Key] = $DepEntry.Value
      }
    }
    $Global:DumplingsSessionStorage.TaskDependencyExports = $DepExportsMap
    $Global:DumplingsSessionStorage.TaskSpawner = {
      param([Collections.IDictionary]$Descriptor)
      $SpawnedTasks.Add($Descriptor)
    }.GetNewClosure()
    $Properties = @{ Name = $TaskName; Path = $Record.Path; Config = (Copy-DumplingsTaskConfiguration $Record.Config) }
    if ($IsDynamicRecord) {
      $Properties.ScriptText = $Record.ScriptText
      $Properties.IsDynamic = $true
      $Properties.ParentTask = $Record.ParentTask
      if ($null -ne $Record.Data) { $Properties.Data = Copy-DumplingsTaskConfiguration $Record.Data }
      if ($null -ne $Record.InitialState) { $Properties.InitialState = Copy-DumplingsTaskConfiguration $Record.InitialState }
      if ($null -ne $Record.LastState) { $Properties.LastState = Copy-DumplingsTaskConfiguration $Record.LastState }
    }
    if ($Record.PSObject.Properties['TaskPreset'] -and $Record.TaskPreset) {
      $EntrySpec = $Record.TaskPreset.Instances[$Record.TaskPreset.EntryId]
      if ($EntrySpec -and $PluginLoad -and $PluginLoad.LoadPlugin) {
        $null = & $PluginLoad.LoadPlugin $EntrySpec.Owner
      }
      $TaskRuntime = TaskProviders\Start-DumplingsTaskPluginScope -TaskPreset $Record.TaskPreset -PluginLoad $PluginLoad -Scope $TaskScope
      $TaskHookContext.TaskRuntime = $TaskRuntime
      $Properties.Services = $TaskRuntime.GetServices($Record.TaskPreset.EntryId)
      $Properties.TaskPreset = [ordered]@{
        Path          = $Record.TaskPreset.Path
        RootPath      = $Record.TaskPreset.RootPath
        EntryId       = $Record.TaskPreset.EntryId
        ConfigOrigins = Copy-DumplingsTaskConfiguration $Record.TaskPreset.Origin
      }
    }
    $ExecutionTarget = $null
    $Task = TaskProviders\New-DumplingsProviderTask -Name $TaskType -Properties $Properties -Scope $TaskScope -ExecutionTarget ([ref]$ExecutionTarget)
    $TaskHookContext.Task = $Task
    try {
      if ($WorkerHookContext.PluginRuntime) {
        PluginRuntime\Invoke-DumplingsPluginHook -Runtime $WorkerHookContext.PluginRuntime -Name 'task:before' -Context $TaskHookContext
      }
      if ($TaskRuntime) {
        PluginRuntime\Invoke-DumplingsPluginHook -Runtime $TaskRuntime -Name 'task:before' -Context $TaskHookContext
      }
      TaskProviders\Invoke-DumplingsProviderTask -Task $Task -Preference $Init.Preference -ExecutionTarget $ExecutionTarget -ErrorAction Stop
    } catch {
      $Task.InvocationSucceeded = $false
      $Task.InvocationSkipped = $false
      $ErrMsg = if (-not [string]::IsNullOrWhiteSpace($_.Exception.Message)) { $_.Exception.Message } else { [string]$_ }
      $IsInvariantFailure = ($_.FullyQualifiedErrorId -like 'DumplingsWorkerInvariantFailure*') -or
        ($null -ne $_.Exception -and $null -ne $_.Exception.Data -and $_.Exception.Data.Contains('DumplingsWorkerInvariantFailure') -and $_.Exception.Data['DumplingsWorkerInvariantFailure'] -eq $true)
      if ($IsInvariantFailure) {
        $SafeProcTask = TaskProviders\Format-DumplingsDiagnosticToken -Value $TaskName -MaxLength 128
        $SafeErrDetail = TaskProviders\Format-DumplingsDiagnosticToken -Value $ErrMsg -MaxLength 512
        $TaskErrors.Add($SafeErrDetail)
        $TaskHookContext.InvocationError = [InvalidOperationException]::new($SafeErrDetail)
        $PrevLogId = $Global:DumplingsLogIdentifier
        $Global:DumplingsLogIdentifier = @($WokName, $SafeProcTask)
        try {
          Write-Log "Worker infrastructure invariant failed for '$SafeProcTask': $SafeErrDetail" -Level Error
        } finally {
          $Global:DumplingsLogIdentifier = $PrevLogId
        }
      } else {
        $TaskHookContext.InvocationError = $_
        $TaskErrors.Add($ErrMsg)
        Write-Log "A task lifecycle operation failed: $_" -Level Error
      }
    } finally {
      if ($TaskRuntime) {
        try { PluginRuntime\Invoke-DumplingsPluginHook -Runtime $TaskRuntime -Name 'task:after' -Context $TaskHookContext -Reverse }
        catch {
          $Task.InvocationSucceeded = $false
          $Task.InvocationSkipped = $false
          $TaskErrors.Add($_.Exception.Message)
          Write-Log "A task plugin cleanup hook failed: $_" -Level Error
        }
      }
      if ($WorkerHookContext.PluginRuntime) {
        try { PluginRuntime\Invoke-DumplingsPluginHook -Runtime $WorkerHookContext.PluginRuntime -Name 'task:after' -Context $TaskHookContext -Reverse }
        catch {
          $Task.InvocationSucceeded = $false
          $Task.InvocationSkipped = $false
          $TaskErrors.Add($_.Exception.Message)
          Write-Log "A worker plugin task-after hook failed: $_" -Level Error
        }
      }
    }
  } finally {
    $Global:DumplingsSessionStorage.Remove('TaskSpawner')
    $Global:DumplingsSessionStorage.Remove('TaskScope')
    $Global:DumplingsSessionStorage.Remove('TaskExports')
    $Global:DumplingsSessionStorage.Remove('TaskDependencyExports')
    try {
      try { if ($TaskRuntime) { $TaskRuntime.Dispose() } }
      finally { $TaskScope.Dispose() }
    } catch {
      if ($null -ne $Task) {
        $Task.InvocationSucceeded = $false
        $Task.InvocationSkipped = $false
      }
      $TaskErrors.Add($_.Exception.Message)
    }
  }

  if ($Init.PassThru -and $null -ne $Task) {
    $Snapshot = TaskProviders\New-DumplingsTaskSnapshot -Task $Task -Type $TaskType
  }
  $Outcome = if ($null -ne $Task -and $Task.InvocationSucceeded) {
    'Succeeded'
  } elseif ($null -ne $Task -and $Task.InvocationSkipped) {
    'Skipped'
  } else {
    'Failed'
  }
  if ($TaskErrors.Count) {
    $ErrorMessage = $TaskErrors -join [Environment]::NewLine
    $TaskHookContext.InvocationError = $ErrorMessage
  }
  $TaskHookContext.Outcome = $Outcome
  if ($WorkerHookContext.PluginRuntime) {
    try { PluginRuntime\Invoke-DumplingsPluginHook -Runtime $WorkerHookContext.PluginRuntime -Name 'task:completed' -Context $TaskHookContext -Reverse }
    catch { Write-Log "Failed to run plugin task:completed hook: $_" -Level Warning }
  }
} catch {
  $Outcome = 'Failed'
  $ErrorMessage = $_.Exception.Message
  Write-Log "Process worker failed for task '$TaskName': $_" -Level Error
} finally {
  try {
    if ($null -ne $WorkerHookContext -and $WorkerHookContext.PluginRuntime) {
      PluginRuntime\Invoke-DumplingsPluginHook -Runtime $WorkerHookContext.PluginRuntime -Name 'worker:stopping' -Context $WorkerHookContext -Reverse
    }
  } catch { $null = $_ }
  if ($HasLazyCommandHook) { $ExecutionContext.InvokeCommand.CommandNotFoundAction = $PreviousCommandNotFoundAction }
  if ($HasPluginLoaderBinding) {
    $null = PluginStore\Set-DumplingsActivePluginLoader `
      -Loader ($PreviousPluginLoaderState ? $PreviousPluginLoaderState.Loader : $null) `
      -SelectedIds ($PreviousPluginLoaderState ? $PreviousPluginLoaderState.SelectedIds : $null)
  }
  if ($CoordinatorRpcBound) { try { CoordinatorRpc\Clear-DumplingsCoordinatorRpcClient } catch { $null = $_ } }
  try { if ($PluginLoad -and $PluginLoad.Runtime) { $PluginLoad.Runtime.Dispose() } } catch { $null = $_ }
  if ($TaskProvidersInitialized) { TaskProviders\Clear-DumplingsTaskProviders }
  try { if ($WorkerScope) { $WorkerScope.Dispose() } } catch { $null = $_ }
  try { if ($ProcessScope) { $ProcessScope.Dispose() } } catch { $null = $_ }

  $ResultPayload = @{
    TaskName     = $TaskName
    Outcome      = $Outcome
    Snapshot     = $Snapshot
    Error        = $ErrorMessage
    SpawnedTasks = $SpawnedTasks.ToArray()
    TaskExports  = if ($Outcome -eq 'Succeeded' -and $null -ne $TaskExports -and $TaskExports.get_Count() -gt 0) { $TaskExports } else { $null }
  }
  Export-Clixml -LiteralPath $ResultPath -InputObject $ResultPayload -Depth 16 -Force
}
