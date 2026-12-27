# SPDX-License-Identifier: Apache-2.0
#Requires -Version 7.6
<#
.SYNOPSIS
  Execute dependency-ready tasks using one explicit, run-owned context.
.PARAMETER Context
  Shared services and immutable planning inputs prepared by Index.ps1.
.PARAMETER WorkerId
  Numeric worker identity used for logging, ownership, and progress.
.PARAMETER PassThru
  Return detached provider task results.
#>
param ([Parameter(Mandatory)]$Context, [int]$WorkerId, [switch]$PassThru)

Set-StrictMode -Version 3
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
if (Test-Path Env:CI) { $ProgressPreference = 'SilentlyContinue' }
$WokName = "DumplingsWok${WorkerId}"
$Global:DumplingsRoot = $Context.RootPath
$Global:DumplingsPreference = $Context.Preference
$Global:DumplingsSecret = $Context.Secret
$Global:DumplingsStorage = $Context.Storage
$PreviousSessionStorageVar = Get-Variable -Name DumplingsSessionStorage -Scope Global -ErrorAction Ignore
$HasPreviousSessionStorage = $null -ne $PreviousSessionStorageVar
$PreviousSessionStorageValue = if ($HasPreviousSessionStorage) { $PreviousSessionStorageVar.Value } else { $null }
$Global:DumplingsSessionStorage = [ordered]@{
  ClaimNamespaces = if ($Context.Contains('ClaimNamespaces')) { $Context.ClaimNamespaces } else { $null }
}
$Global:DumplingsDefaultParameterValues = [Management.Automation.DefaultParameterDictionary]::new()
if ($Context.DefaultParameterValues -is [Collections.IDictionary]) {
  foreach ($Entry in $Context.DefaultParameterValues.GetEnumerator()) {
    $Global:DumplingsDefaultParameterValues[$Entry.Key] = $Entry.Value
  }
}
$Global:DumplingsCache = $Context.CachePath
$Global:DumplingsOutput = $Context.OutputPath
$Global:DumplingsLogIdentifier = @($WokName)
$Script:DumplingsLogIdentifier = @($WokName)
$PSDefaultParameterValues = [Management.Automation.DefaultParameterDictionary]::new()
foreach ($Entry in $Global:DumplingsDefaultParameterValues.GetEnumerator()) {
  $PSDefaultParameterValues[$Entry.Key] = $Entry.Value
}
$WorkerHookContext = [ordered]@{
  RootPath = $Context.RootPath; ModulePath = $Context.ModulePath; Preference = $Context.Preference
  Storage = $Context.Storage; CachePath = $Context.CachePath; OutputPath = $Context.OutputPath
  IsParallel = $Context.IsParallel; WorkerName = $WokName; WorkerId = $WorkerId
  Registry = $Context.Registry; Scope = $null; PluginRuntime = $null; PluginRegistry = $null
  Items = [ordered]@{}
}
$PluginDirectories = @($Context.PluginPlan.Directories | ForEach-Object { [IO.Path]::TrimEndingDirectorySeparator($_) + [IO.Path]::DirectorySeparatorChar })
$PathComparer = if ($IsWindows) { [StringComparer]::OrdinalIgnoreCase } else { [StringComparer]::Ordinal }
$PreloadedPaths = [Collections.Generic.HashSet[string]]::new($PathComparer)
foreach ($LoadedModule in (Get-Module)) {
  if ($LoadedModule.Path) { $null = $PreloadedPaths.Add($LoadedModule.Path) }
}
$TaskProvidersInitialized = $false
$PluginLoad = $null
$HasPluginLoaderBinding = $false
$PreviousPluginLoaderState = $null
$HasLazyCommandHook = $false
$PreviousCommandNotFoundAction = $null
try {
  $WorkerHookContext.Scope = $Context.WorkerScopes.CreateChild($WokName)
  $StartedAt = [Diagnostics.Stopwatch]::GetTimestamp()
  try {
    foreach ($Library in 'AssemblyCache', 'Synchronization', 'Execution', 'Logging', 'Framework', 'PluginStore') {
      $LibraryPath = Join-Path $Context.CorePath 'Libraries' "$Library.psm1"
      if (-not $PreloadedPaths.Contains($LibraryPath)) {
        Import-Module $LibraryPath -Global -ErrorAction Stop
      }
    }
    Import-Module (Join-Path $Context.CorePath 'Libraries' 'TaskProviders.psm1') -Scope Local -ErrorAction Stop
    TaskProviders\Initialize-DumplingsTaskProviders
    $TaskProvidersInitialized = $true
    $AllowLazy = if ($Context.Contains('LazyPluginImport')) { [bool]$Context.LazyPluginImport } else { $true }
    $CoordinatorRuntime = if ($Context.Contains('CoordinatorPluginRuntime')) { $Context.CoordinatorPluginRuntime } else { $null }
    $SkipRuntimeIds = if ($Context.Contains('CoordinatorPluginIds') -and $Context.CoordinatorPluginIds) { [string[]]@($Context.CoordinatorPluginIds) } else { @() }
    $PluginLoad = . (Join-Path $Context.CorePath 'Libraries/Import-DumplingsPluginLoadPlan.ps1') -Plan $Context.PluginPlan -Scope $WorkerHookContext.Scope -ActivationFilter Worker -AllowLazy $AllowLazy -SkipRuntimeIds $SkipRuntimeIds -PassThru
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
  } finally {
    if ($Context.Performance) { $Context.Performance.Record('Imports', $StartedAt) }
  }
  if ($CoordinatorRuntime) {
    PluginRuntime\Invoke-DumplingsPluginHook -Runtime $CoordinatorRuntime -Name 'worker:starting' -Context $WorkerHookContext
  }
  if ($WorkerHookContext.PluginRuntime) {
    PluginRuntime\Invoke-DumplingsPluginHook -Runtime $WorkerHookContext.PluginRuntime -Name 'worker:starting' -Context $WorkerHookContext
  }
  $TaskObservers = if ($Context.Contains('TaskObservers')) { $Context.TaskObservers } else { $null }
  while ($true) {
    $StartedAt = [Diagnostics.Stopwatch]::GetTimestamp()
    $TaskName = $Context.Scheduler.Acquire($WokName)
    if ($Context.Performance) { $Context.Performance.Record('QueueWait', $StartedAt) }
    if ($null -eq $TaskName) { break }
    $Context.Tracker[$WokName] = $TaskName
    $Global:DumplingsLogIdentifier = @($WokName, $TaskName)
    $StartedAt = [Diagnostics.Stopwatch]::GetTimestamp()
    if ($null -ne $TaskObservers) { $TaskObservers.NotifyStart($TaskName, $WokName, $StartedAt) }
    $Task = $null
    $ExecutionTarget = $null
    $Snapshot = $null
    $TaskHookContext = $null
    $TaskRuntime = $null
    $TaskErrors = [Collections.Generic.List[string]]::new()
    $Outcome = 'Failed'
    $RetireWorker = $false
    try {
      $Record = $Context.Plan.Tasks[$TaskName]
      $IsDynamicRecord = [bool]($Record.PSObject.Properties['IsDynamic'] -and $Record.IsDynamic)
      $TaskType = $Record.Config.Type
      $TaskHookContext = [ordered]@{
        RootPath = $Context.RootPath; ModulePath = $Context.ModulePath; Preference = $Context.Preference
        Storage = $Context.Storage; CachePath = $Context.CachePath; OutputPath = $Context.OutputPath
        IsParallel = $Context.IsParallel; WorkerName = $WokName; WorkerId = $WorkerId
        Task = $null; TaskName = $TaskName; InvocationId = [guid]::NewGuid().ToString('N')
        Registry = $Context.Registry; Scope = $WorkerHookContext.Scope.CreateChild($TaskName)
        PluginRuntime = $WorkerHookContext.PluginRuntime; PluginRegistry = $WorkerHookContext.PluginRegistry; TaskRuntime = $null
        InvocationError = $null; Items = [ordered]@{}
      }
      try {
        $Global:DumplingsSessionStorage.TaskScope = $TaskHookContext.Scope
        $TaskExports = [Collections.Specialized.OrderedDictionary]::new([StringComparer]::OrdinalIgnoreCase)
        $Global:DumplingsSessionStorage.TaskExports = $TaskExports
        $DepExportsMap = [Collections.Specialized.OrderedDictionary]::new([StringComparer]::Ordinal)
        $DeclaredDeps = @()
        if ($Record.PSObject.Properties['DependsOn'] -and $null -ne $Record.DependsOn) {
          $DeclaredDeps = @($Record.DependsOn)
        } elseif ($null -ne $Context.Plan.Dependencies) {
          $DepList = $Context.Plan.Dependencies[$TaskName]
          if ($null -ne $DepList) { $DeclaredDeps = @($DepList) }
        }
        $SharedExports = if ($Context.Contains('TaskExports')) { $Context['TaskExports'] } else { $null }
        foreach ($DepName in $DeclaredDeps) {
          $Committed = $null
          if ($null -ne $SharedExports -and $SharedExports.TryGetValue([string]$DepName, [ref]$Committed) -and $null -ne $Committed) {
            $DepExportsMap[[string]$DepName] = $Committed
          } else {
            $DepExportsMap[[string]$DepName] = [ordered]@{}
          }
        }
        $Global:DumplingsSessionStorage.TaskDependencyExports = $DepExportsMap
        $ParentTaskName = $TaskName
        $Global:DumplingsSessionStorage.TaskSpawner = {
          param([Collections.IDictionary]$Descriptor)
          $ChildName = [string]$Descriptor['Name']
          $ChildRecord = [pscustomobject]@{
            Name         = $ChildName
            Path         = $null
            ScriptPath   = $null
            ScriptText   = [string]$Descriptor['ScriptText']
            Config       = $Descriptor['Config']
            Data         = $Descriptor['Data']
            InitialState = $Descriptor['InitialState']
            LastState    = $Descriptor['LastState']
            TaskPreset   = $null
            DependsOn    = [string[]]$Descriptor['DependsOn']
            IsDynamic    = $true
            ParentTask   = $ParentTaskName
          }
          if (-not $Context.Plan.Tasks.TryAdd($ChildName, $ChildRecord)) {
            throw "A task named '$ChildName' already exists in the current execution plan."
          }
          try {
            $Context.Scheduler.Enqueue($ChildName, [string[]]$Descriptor['DependsOn'], $ParentTaskName)
          } catch {
            $Removed = $null
            $null = $Context.Plan.Tasks.TryRemove($ChildName, [ref]$Removed)
            throw
          }
        }.GetNewClosure()
        $EffectiveConfig = $Record.Config
        $EffectiveTaskPreset = if ($Record.PSObject.Properties['TaskPreset']) { $Record.TaskPreset } else { $null }
        if ($IsDynamicRecord -and $null -eq $EffectiveTaskPreset) {
          $ResolvedDynamic = PluginStore\Resolve-DumplingsTaskConfiguration -Document $Record.Config -Plan $Context.PluginPlan -SourceLabel "dynamic task '$TaskName'" -RootOnly
          $EffectiveConfig = $ResolvedDynamic.Config
          $EffectiveTaskPreset = $ResolvedDynamic.TaskPreset
          $TaskType = $EffectiveConfig.Type
        }
        $Properties = @{ Name = $TaskName; Path = $Record.Path; Config = (Copy-DumplingsTaskConfiguration $EffectiveConfig) }
        if ($IsDynamicRecord) {
          $Properties.ScriptText = $Record.ScriptText
          $Properties.IsDynamic = $true
          $Properties.ParentTask = $Record.ParentTask
          if ($null -ne $Record.Data) { $Properties.Data = Copy-DumplingsTaskConfiguration $Record.Data }
          if ($null -ne $Record.InitialState) { $Properties.InitialState = Copy-DumplingsTaskConfiguration $Record.InitialState }
          if ($null -ne $Record.LastState) { $Properties.LastState = Copy-DumplingsTaskConfiguration $Record.LastState }
        }
        if ($null -ne $EffectiveTaskPreset) {
          $EntrySpec = $EffectiveTaskPreset.Instances[$EffectiveTaskPreset.EntryId]
          if ($EntrySpec -and $PluginLoad -and $PluginLoad.LoadPlugin) {
            $null = & $PluginLoad.LoadPlugin $EntrySpec.Owner
          }
          $TaskRuntime = TaskProviders\Start-DumplingsTaskPluginScope -TaskPreset $EffectiveTaskPreset -PluginLoad $PluginLoad -Scope $TaskHookContext.Scope
          $TaskHookContext.TaskRuntime = $TaskRuntime
          $Properties.Services = $TaskRuntime.GetServices($EffectiveTaskPreset.EntryId)
          $Properties.TaskPreset = [ordered]@{
            Path = $EffectiveTaskPreset.Path; RootPath = $EffectiveTaskPreset.RootPath; EntryId = $EffectiveTaskPreset.EntryId
            ConfigOrigins = Copy-DumplingsTaskConfiguration $EffectiveTaskPreset.Origin
          }
        }
        $Task = TaskProviders\New-DumplingsProviderTask -Name $TaskType -Properties $Properties -Scope $TaskHookContext.Scope -ExecutionTarget ([ref]$ExecutionTarget)
        $TaskHookContext.Task = $Task
        try {
          if ($CoordinatorRuntime) {
            PluginRuntime\Invoke-DumplingsPluginHook -Runtime $CoordinatorRuntime -Name 'task:before' -Context $TaskHookContext
          }
          if ($WorkerHookContext.PluginRuntime) {
            PluginRuntime\Invoke-DumplingsPluginHook -Runtime $WorkerHookContext.PluginRuntime -Name 'task:before' -Context $TaskHookContext
          }
          if ($TaskRuntime) {
            PluginRuntime\Invoke-DumplingsPluginHook -Runtime $TaskRuntime -Name 'task:before' -Context $TaskHookContext
          }
          TaskProviders\Invoke-DumplingsProviderTask -Task $Task -Preference $Context.Preference -ExecutionTarget $ExecutionTarget -ErrorAction Stop
        } catch {
          $Task.InvocationSucceeded = $false
          $Task.InvocationSkipped = $false
          $ErrMsg = if (-not [string]::IsNullOrWhiteSpace($_.Exception.Message)) { $_.Exception.Message } else { [string]$_ }
          $IsInvariantFailure = ($_.FullyQualifiedErrorId -like 'DumplingsWorkerInvariantFailure*') -or
            ($null -ne $_.Exception -and $null -ne $_.Exception.Data -and $_.Exception.Data.Contains('DumplingsWorkerInvariantFailure') -and $_.Exception.Data['DumplingsWorkerInvariantFailure'] -eq $true)
          if ($IsInvariantFailure) {
            $RetireWorker = $true
            $SafeRetireTask = TaskProviders\Format-DumplingsDiagnosticToken -Value $TaskName -MaxLength 128
            $SafeErrDetail = TaskProviders\Format-DumplingsDiagnosticToken -Value $ErrMsg -MaxLength 512
            $TaskErrors.Add($SafeErrDetail)
            $TaskHookContext.InvocationError = [InvalidOperationException]::new($SafeErrDetail)
            $PrevLogId = $Global:DumplingsLogIdentifier
            $Global:DumplingsLogIdentifier = @($WokName, $SafeRetireTask)
            try {
              Write-Log "Worker infrastructure invariant failed; retiring $WokName after completing '$SafeRetireTask': $SafeErrDetail" -Level Error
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
          if ($CoordinatorRuntime) {
            try { PluginRuntime\Invoke-DumplingsPluginHook -Runtime $CoordinatorRuntime -Name 'task:after' -Context $TaskHookContext -Reverse }
            catch {
              $Task.InvocationSucceeded = $false
              $Task.InvocationSkipped = $false
              $TaskErrors.Add($_.Exception.Message)
              Write-Log "A coordinator plugin task-after hook failed: $_" -Level Error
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
          finally { $TaskHookContext.Scope.Dispose() }
        } catch {
          if ($null -ne $Task) {
            $Task.InvocationSucceeded = $false
            $Task.InvocationSkipped = $false
          }
          Write-Log "Task resource cleanup failed: $_" -Level Error
          $TaskErrors.Add($_.Exception.Message)
        }
      }
      if ($PassThru) { $Snapshot = TaskProviders\New-DumplingsTaskSnapshot -Task $Task -Type $TaskType }
      $Outcome = if ($Task.InvocationSucceeded) { 'Succeeded' } elseif ($Task.InvocationSkipped) { 'Skipped' } else { 'Failed' }
      if ($Outcome -eq 'Succeeded' -and $null -ne $TaskExports -and $TaskExports.get_Count() -gt 0 -and $Context.Contains('TaskExports') -and $null -ne $Context['TaskExports']) {
        $Context['TaskExports'][$TaskName] = Copy-DumplingsTaskConfiguration $TaskExports
      }
    } catch {
      $ErrMsg = if (-not [string]::IsNullOrWhiteSpace($_.Exception.Message)) { $_.Exception.Message } else { [string]$_ }
      $TaskErrors.Add($ErrMsg)
      Write-Log "Failed to initialize or execute task: $_" -Level Error
    } finally {
      if ($null -ne $TaskHookContext) {
        $TaskHookContext.Outcome = $Outcome
        if ($TaskErrors.Count) { $TaskHookContext.InvocationError = $TaskErrors -join [Environment]::NewLine }
        if ($WorkerHookContext.PluginRuntime) {
          try { PluginRuntime\Invoke-DumplingsPluginHook -Runtime $WorkerHookContext.PluginRuntime -Name 'task:completed' -Context $TaskHookContext -Reverse }
          catch { Write-Log "Failed to run plugin task:completed hook: $_" -Level Warning }
        }
        if ($CoordinatorRuntime) {
          try { PluginRuntime\Invoke-DumplingsPluginHook -Runtime $CoordinatorRuntime -Name 'task:completed' -Context $TaskHookContext -Reverse }
          catch { Write-Log "Failed to run coordinator plugin task:completed hook: $_" -Level Warning }
        }
      }
      $null = $Context.Scheduler.Complete($WokName, $TaskName, $Outcome)
      if ($Context.Performance) { $Context.Performance.Record('TaskExecution', $StartedAt) }
      if ($null -ne $TaskObservers) { $TaskObservers.NotifyComplete($TaskName, $WokName, $Outcome, $StartedAt) }
      if ($Snapshot) { Write-Output -InputObject $Snapshot }
      $Global:DumplingsLogIdentifier = @($WokName)
      Write-Progress -Id 0 -Activity Dumplings -PercentComplete (100 * $Context.Scheduler.CompletedCount / $Context.Scheduler.Count) -Status "$($Context.Scheduler.CompletedCount)/$($Context.Scheduler.Count)" -CurrentOperation $TaskName
    }
    if ($RetireWorker) { break }
  }
} finally {
  # A worker can fail during imports or hooks. Release its active task even when
  # ordinary task completion was bypassed, waking other workers and dependents.
  $Context.Scheduler.FailWorker($WokName)
  try {
    try {
      if ($WorkerHookContext.PluginRuntime) {
        try { PluginRuntime\Invoke-DumplingsPluginHook -Runtime $WorkerHookContext.PluginRuntime -Name 'worker:stopping' -Context $WorkerHookContext -Reverse }
        catch { Write-Log "Failed to run plugin worker:stopping hook: $_" -Level Warning }
      }
      if ($CoordinatorRuntime) {
        try { PluginRuntime\Invoke-DumplingsPluginHook -Runtime $CoordinatorRuntime -Name 'worker:stopping' -Context $WorkerHookContext -Reverse }
        catch { Write-Log "Failed to run coordinator plugin worker:stopping hook: $_" -Level Warning }
      }
    } finally {
      if ($HasLazyCommandHook) {
        $ExecutionContext.InvokeCommand.CommandNotFoundAction = $PreviousCommandNotFoundAction
      }
      if ($HasPluginLoaderBinding) {
        $null = PluginStore\Set-DumplingsActivePluginLoader `
          -Loader ($PreviousPluginLoaderState ? $PreviousPluginLoaderState.Loader : $null) `
          -SelectedIds ($PreviousPluginLoaderState ? $PreviousPluginLoaderState.SelectedIds : $null)
      }
      try {
        if ($PluginLoad -and $PluginLoad.Runtime) {
          $PluginLoad.Runtime.Dispose()
        }
      } finally {
        $Global:DumplingsSessionStorage.Remove('PluginRuntime')
        $Global:DumplingsSessionStorage.Remove('PluginRegistry')
        if ($TaskProvidersInitialized) { TaskProviders\Clear-DumplingsTaskProviders }
        if ($WorkerHookContext.Scope) { $WorkerHookContext.Scope.Dispose() }
      }
    }
  } finally {
    if ($HasPreviousSessionStorage) {
      $Global:DumplingsSessionStorage = $PreviousSessionStorageValue
    } else {
      Remove-Variable -Name DumplingsSessionStorage -Scope Global -ErrorAction Ignore
    }
    if ($PluginDirectories.Count) {
      $comparison = if ($IsWindows) { [StringComparison]::OrdinalIgnoreCase } else { [StringComparison]::Ordinal }
      $remaining = @(foreach ($Module in (Get-Module)) {
          if (!$Module.Path -or $PreloadedPaths.Contains($Module.Path)) { continue }
          foreach ($Directory in $PluginDirectories) {
            if ($Module.Path.StartsWith($Directory, $comparison)) { $Module; break }
          }
        })
      # Unload consumers before their RequiredModules. Paths distinguish loaded
      # copies with the same module name.
      while ($remaining.Count) {
        $required = [Collections.Generic.HashSet[string]]::new($PathComparer)
        foreach ($module in $remaining) {
          foreach ($dependency in $module.RequiredModules) { $null = $required.Add($dependency.Path) }
        }
        $consumers = @($remaining.Where({ !$required.Contains($_.Path) }))
        if (!$consumers.Count) { throw "Cannot resolve the module unload order for: $($remaining.Name -join ', ')." }
        $consumers | Remove-Module -ErrorAction Stop
        $remaining = @($remaining.Where({ $required.Contains($_.Path) }))
      }
    }
  }
}
