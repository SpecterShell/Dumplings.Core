# SPDX-License-Identifier: Apache-2.0
#Requires -Version 7.4

Import-Module (Join-Path $PSScriptRoot 'Synchronization.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'ModuleHooks.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'TaskDependency.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'WorkerState.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'Execution.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'Logging.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'Framework.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'PluginStore.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'PluginRuntime.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'CoordinatorRpc.psm1') -Global -ErrorAction Stop

function Test-HasCoordinatorLifecycleHook {
  param([string]$RuntimePath)
  if ([string]::IsNullOrWhiteSpace($RuntimePath) -or -not [IO.File]::Exists($RuntimePath)) { return $false }
  $Pattern = '[''"](?:providers:register|runner:starting|runner:stopping|task-loop:planned|worker:before-forced-stop|worker:process-exited)[''"]'
  $Text = [IO.File]::ReadAllText($RuntimePath)
  if ($Text -cmatch $Pattern) { return $true }
  $Dir = [IO.Path]::GetDirectoryName($RuntimePath)
  if (-not [string]::IsNullOrWhiteSpace($Dir) -and [IO.Directory]::Exists($Dir)) {
    foreach ($Match in [regex]::Matches($Text, '([A-Za-z0-9_.\-/\\]+\.ps1)')) {
      $Candidate = Join-Path $Dir $Match.Groups[1].Value
      if ([IO.File]::Exists($Candidate) -and ([IO.File]::ReadAllText($Candidate) -cmatch $Pattern)) { return $true }
    }
  }
  return $false
}

function Invoke-WorkerProcessExitedHook {
  param (
    $CoordinatorPluginRuntime,
    $Runtime,
    $Storage,
    [string]$WorkerInstanceId,
    [string]$WorkerName,
    [string]$TaskName,
    [string]$Outcome
  )

  if ([string]::IsNullOrWhiteSpace($WorkerInstanceId)) { return }
  $ExitContext = [ordered]@{
    Storage          = $Storage
    WorkerInstanceId = $WorkerInstanceId
    WorkerName       = $WorkerName
    TaskName         = $TaskName
    Outcome          = $Outcome
  }
  if ($CoordinatorPluginRuntime) {
    try { PluginRuntime\Invoke-DumplingsPluginHook -Runtime $CoordinatorPluginRuntime -Name 'worker:process-exited' -Context $ExitContext -Reverse }
    catch { Write-Log "Worker process-exited coordinator plugin hook failed: $_" -Level Warning }
  }
  if ($Runtime) {
    try { PluginRuntime\Invoke-DumplingsPluginHook -Runtime $Runtime -Name 'worker:process-exited' -Context $ExitContext -Reverse }
    catch { Write-Log "Worker process-exited plugin hook failed: $_" -Level Warning }
  }
}

function Invoke-DumplingsTaskLoop {
  <#
  .SYNOPSIS
    Execute the Dumplings dependency-scheduled task loop against a booted Cordis host context.
  .DESCRIPTION
    Decoupled task-execution engine invoked either by the Runner.TaskLoop plugin (via host.entrypoint)
    or by Core/Index.ps1's backward-compatible fallback shim when no host entrypoint plugin is selected.
  .PARAMETER HostContext
    The core.host service dictionary provided by Start-DumplingsHost.
  .PARAMETER Name
    Optional task directory names or wildcard patterns. Omit to select all tasks containing Config.yaml.
  .PARAMETER Path
    Task root directory. Defaults to Tasks under HostContext.RootPath.
  .PARAMETER PassThru
    Return detached task snapshots (or live objects for legacy custom task classes).
  .PARAMETER ThrottleLimit
    Worker concurrency. 1 runs inline in the coordinator runspace; >1 uses Start-ThreadJob.
  .PARAMETER Timeout
    Coordinator wait timeout in seconds for parallel workers. Defaults to Preference.Timeout or 3000.
  .PARAMETER LazyPluginImport
    Defer module imports for Activation='Lazy' plugins inside workers until first demand.
  .PARAMETER WorkerIsolation
    Execution isolation mode for workers: 'ThreadJob' (default, inline for ThrottleLimit=1 or
    Start-ThreadJob for >1) or 'Process' (supervised child pwsh processes with hard process-tree
    timeout termination and OS-level memory recycling after every task).
  .PARAMETER Runtime
    Optional coordinator Cordis runtime for emitting task-loop:* lifecycle hooks.
  #>
  [CmdletBinding()]
  param (
    [Parameter(Mandatory)][Collections.IDictionary]$HostContext,
    [string[]]$Name,
    [string]$Path,
    [switch]$PassThru,
    [switch]$MeasurePerformance,
    [ValidateRange(1, 65535)][ushort]$ThrottleLimit = 1,
    [int]$Timeout,
    [bool]$LazyPluginImport = $true,
    [ValidateSet('ThreadJob', 'Process')][string]$WorkerIsolation = 'ThreadJob',
    $Runtime
  )

  $ErrorActionPreference = 'Stop'
  $CorePath = $HostContext.CorePath
  $RootPath = $HostContext.RootPath
  $ModulePath = $HostContext.ModulePath
  $PluginPlan = $HostContext.PluginPlan
  $Performance = $HostContext.Performance
  if ($MeasurePerformance -and $null -eq $Performance) {
    $Performance = New-DumplingsPerformanceRecorder
    $HostContext.Performance = $Performance
    $HostContext.Storage['__DumplingsPerformance'] = $Performance
  }
  if ($null -eq $Runtime -and $HostContext.Contains('Runtime')) { $Runtime = $HostContext.Runtime }
  $RunScope = $HostContext.Scope
  $Registry = $HostContext.Registry
  $StartedAt = $HostContext.StartedAt
  $RemoveJobCommand = $HostContext.RemoveJobCommand

  if ([string]::IsNullOrWhiteSpace($Path)) { $Path = Join-Path $RootPath 'Tasks' }
  $EffectiveTimeout = if ($PSBoundParameters.ContainsKey('Timeout') -and $Timeout -gt 0) {
    $Timeout
  } elseif ($HostContext.Preference.Contains('Timeout')) {
    [int]$HostContext.Preference.Timeout
  } else {
    3000
  }

  $EffectiveIsolation = if ($PSBoundParameters.ContainsKey('WorkerIsolation')) {
    $WorkerIsolation
  } elseif ($HostContext.Preference.Contains('WorkerIsolation') -and $HostContext.Preference['WorkerIsolation'] -in 'ThreadJob', 'Process') {
    [string]$HostContext.Preference['WorkerIsolation']
  } else {
    'ThreadJob'
  }

  $Scheduler = $null
  $RunnerHookContext = $null
  $WorkerScopes = $null
  $CoordinatorPluginLoad = $null
  $CoordinatorPluginRuntime = $null
  $CoordinatorPluginIds = @()
  $CoordinatorPluginDirectories = @()
  $CoordinatorPreloadedPaths = $null
  $Jobs = [Collections.Generic.List[object]]::new()
  $ActiveProcesses = [Collections.Generic.List[hashtable]]::new()
  $CoordinatorRpcBroker = $null
  $HadProcessTimeout = $false
  $TaskExports = [Collections.Concurrent.ConcurrentDictionary[string, object]]::new([StringComparer]::Ordinal)
  $Failure = $null

  try {
    $HookPlan = ModuleHooks\Get-DumplingsModuleHookPlan -ModulePath $ModulePath -ModuleDirectory $PluginPlan.Directories
    if (-not (Test-Path -LiteralPath $Path -PathType Container)) { throw "Task directory '$Path' does not exist." }
    $Path = (Resolve-Path -LiteralPath $Path).ProviderPath
    [string[]]$SelectedTaskNames = if ($Name) {
      @($Name | ForEach-Object { Get-ChildItem (Join-Path $Path $_ 'Config.yaml') -File } | Select-Object -ExpandProperty Directory | Select-Object -ExpandProperty Name)
    } else {
      [string[]]@([Dumplings.Core.TaskDependencyPlanner]::ScanTaskConfigPaths($Path).Keys)
    }

    $PlanningStartedAt = [Diagnostics.Stopwatch]::GetTimestamp()
    $Plan = Resolve-DumplingsTaskDependency -TaskDirectory $Path -TaskName $SelectedTaskNames -PluginPlan $PluginPlan
    $PluginPlan = PluginStore\Add-DumplingsTaskPluginSelection -Plan $PluginPlan -TaskPreset @($Plan.Tasks.get_Values() | ForEach-Object { if ($_.TaskPreset) { $_.TaskPreset } })
    if ($Performance) { $Performance.Record('Planning', $PlanningStartedAt) }

    $Scheduler = New-DumplingsTaskScheduler -Plan $Plan
    Write-Log "$($Scheduler.Count) task(s) found"

    # Initialize temp cache and clean Outputs directory only after all planning succeeds.
    & $HostContext.InitializeRunDirectories
    $CachePath = $HostContext.CachePath
    $OutputPath = $HostContext.OutputPath

    if ($HostContext['LoadedActivation'] -cne 'All') {
      $CoordinatorSeeds = [Collections.Generic.List[object]]::new()
      $SynthesizedEntries = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
      $CoordinatorInstances = [Collections.Specialized.OrderedDictionary]::new([StringComparer]::Ordinal)
      foreach ($InstEntry in $PluginPlan.Instances.GetEnumerator()) {
        $CoordinatorInstances[$InstEntry.Key] = $InstEntry.Value
      }
      foreach ($PlanEntry in $PluginPlan.Entries) {
        if (($PlanEntry.Activation ?? 'Eager') -ceq 'Host') { continue }
        if ($PlanEntry.Runtime) {
          if (Test-HasCoordinatorLifecycleHook -RuntimePath $PlanEntry.Runtime) {
            $CoordinatorSeeds.Add($PlanEntry)
          }
          continue
        }
        # In Process worker mode, dependency plugins that provide coordinator RPC handlers
        # (such as Network.Http pulled via Network.GitHub) must still activate on the coordinator
        # even when a custom preset omits an explicit row for them.
        if ($EffectiveIsolation -eq 'Process' -and $PluginPlan.Catalog -and $PluginPlan.Catalog.Contains($PlanEntry.Id)) {
          $CatPlugin = $PluginPlan.Catalog[$PlanEntry.Id]
          if ($CatPlugin -and $CatPlugin.Runtime) {
            $CandidateRuntime = [IO.Path]::GetFullPath((Join-Path $PlanEntry.Directory $CatPlugin.Runtime))
            if ([IO.File]::Exists($CandidateRuntime) -and ([IO.File]::ReadAllText($CandidateRuntime) -cmatch 'Register-DumplingsCoordinatorRpcHandler')) {
              $SynthEntry = [pscustomobject]@{
                Id           = $PlanEntry.Id
                Directory    = $PlanEntry.Directory
                Metadata     = $PlanEntry.Metadata
                Hooks        = $PlanEntry.Hooks
                Activation   = $PlanEntry.Activation
                Requires     = $PlanEntry.Requires
                Initialize   = $PlanEntry.Initialize
                Runtime      = $CandidateRuntime
                TaskType     = $PlanEntry.TaskType
                Modules      = $PlanEntry.Modules
                Defaults     = $PlanEntry.Defaults
                DefaultsData = $PlanEntry.DefaultsData
                ConfigSchema = $PlanEntry.ConfigSchema
              }
              $SynthesizedEntries[$PlanEntry.Id] = $SynthEntry
              $CoordinatorSeeds.Add($SynthEntry)
              if (-not $CoordinatorInstances.Contains($PlanEntry.Id)) {
                $CoordinatorInstances[$PlanEntry.Id] = [pscustomobject]@{
                  Id     = $PlanEntry.Id
                  Owner  = $PlanEntry.Id
                  Config = [ordered]@{}
                  Bind   = [ordered]@{}
                  Group  = $null
                  Origin = 'coordinator-dependency'
                }
              }
            }
          }
        }
      }
      if ($CoordinatorSeeds.Count -gt 0) {
        $EntryById = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
        foreach ($PlanEntry in $PluginPlan.Entries) {
          $EntryById[$PlanEntry.Id] = if ($SynthesizedEntries.ContainsKey($PlanEntry.Id)) { $SynthesizedEntries[$PlanEntry.Id] } else { $PlanEntry }
        }
        $NeededIds = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
        $Queue = [Collections.Generic.Queue[string]]::new()
        foreach ($Seed in $CoordinatorSeeds) {
          if ($NeededIds.Add($Seed.Id)) { $Queue.Enqueue($Seed.Id) }
        }
        while ($Queue.Count -gt 0) {
          $Curr = $EntryById[$Queue.Dequeue()]
          foreach ($Dep in $Curr.Requires) {
            if ($EntryById.ContainsKey($Dep) -and $NeededIds.Add($Dep)) { $Queue.Enqueue($Dep) }
          }
        }
        $CoordinatorEntries = @(foreach ($PlanEntry in $PluginPlan.Entries) {
            if ($NeededIds.Contains($PlanEntry.Id)) { $EntryById[$PlanEntry.Id] }
          })
        $CoordinatorPluginDirectories = @($CoordinatorEntries | ForEach-Object { [IO.Path]::TrimEndingDirectorySeparator($_.Directory) + [IO.Path]::DirectorySeparatorChar })
        $PathComparer = if ($IsWindows) { [StringComparer]::OrdinalIgnoreCase } else { [StringComparer]::Ordinal }
        $CoordinatorPreloadedPaths = [Collections.Generic.HashSet[string]]::new($PathComparer)
        foreach ($LoadedModule in (Get-Module)) {
          if ($LoadedModule.Path) { $null = $CoordinatorPreloadedPaths.Add($LoadedModule.Path) }
        }
        $CoordinatorSubPlan = [pscustomobject]@{
          PresetPath    = $PluginPlan.PresetPath
          IncludedFiles = $PluginPlan.IncludedFiles
          PatchPaths    = $PluginPlan.PatchPaths
          Entries       = $CoordinatorEntries
          Directories   = @($CoordinatorEntries | ForEach-Object Directory)
          Rows          = $PluginPlan.Rows
          Groups        = $PluginPlan.Groups
          Instances     = $CoordinatorInstances
          Catalog       = $PluginPlan.Catalog
          RowIndex      = $PluginPlan.RowIndex
          TaskDefaults  = $PluginPlan.TaskDefaults
        }
        $CoordinatorSeedIds = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
        foreach ($Seed in $CoordinatorSeeds) { $null = $CoordinatorSeedIds.Add($Seed.Id) }
        $CoordinatorNonSeedIds = @(foreach ($PlanEntry in $CoordinatorEntries) {
            if (-not $CoordinatorSeedIds.Contains($PlanEntry.Id)) { $PlanEntry.Id }
          })
        $CoordinatorPluginLoad = . (Join-Path $CorePath 'Libraries/Import-DumplingsPluginLoadPlan.ps1') -Plan $CoordinatorSubPlan -Scope $RunScope -ActivationFilter Worker -AllowLazy $LazyPluginImport -SkipRuntimeIds $CoordinatorNonSeedIds -PassThru
        if ($CoordinatorPluginLoad -and $CoordinatorPluginLoad.Runtime) {
          $CoordinatorPluginRuntime = $CoordinatorPluginLoad.Runtime
          $CoordinatorPluginIds = @($CoordinatorPluginLoad.Owners.Keys)
        }
      }
    }

    if ($EffectiveIsolation -eq 'Process') {
      $CoordinatorRpcBroker = CoordinatorRpc\New-DumplingsCoordinatorRpcBroker
    }

    $IsInlineWorker = $ThrottleLimit -eq 1 -and $EffectiveIsolation -eq 'ThreadJob'
    $Context = [ordered]@{
      RootPath                 = $RootPath
      CorePath                 = $CorePath
      ModulePath               = $ModulePath
      PluginPlan               = $PluginPlan
      Preference               = $HostContext.Preference
      Secret                   = $HostContext.Secret
      DefaultParameterValues   = $HostContext.DefaultParameterValues
      Storage                  = $HostContext.Storage
      TaskExports              = $TaskExports
      CachePath                = $CachePath
      OutputPath               = $OutputPath
      Plan                     = $Plan
      Scheduler                = $Scheduler
      HookPlan                 = $HookPlan
      Performance              = $Performance
      TaskObservers            = if ($HostContext -and $HostContext.Contains('TaskObservers')) { $HostContext.TaskObservers } else { $null }
      Registry                 = $Registry
      WorkerScopes             = $null
      Tracker                  = (Open-DumplingsWokTaskTracker)
      IsParallel               = $ThrottleLimit -gt 1
      LazyPluginImport         = $LazyPluginImport
      CoordinatorPluginRuntime = if ($IsInlineWorker) { $CoordinatorPluginRuntime } else { $null }
      CoordinatorPluginIds     = if ($IsInlineWorker) { $CoordinatorPluginIds } else { @() }
    }
    $RunnerHookContext = [ordered]@{
      RootPath        = $RootPath
      ModulePath      = $ModulePath
      Preference      = $HostContext.Preference
      Storage         = $HostContext.Storage
      CachePath       = $CachePath
      OutputPath      = $OutputPath
      IsParallel      = $Context.IsParallel
      ThrottleLimit   = [int]$ThrottleLimit
      WorkerIsolation = $EffectiveIsolation
      CoordinatorRpc  = $CoordinatorRpcBroker
      TaskStates      = $Scheduler.States
      RunningJobs     = @()
      StopReason      = 'Completed'
      Registry        = $Registry
      Scope           = $RunScope
      Items           = [ordered]@{}
      HookName        = $null
      HookPath        = $null
    }

    if ($Runtime) {
      PluginRuntime\Invoke-DumplingsPluginHook -Runtime $Runtime -Name 'task-loop:starting' -Context $RunnerHookContext
      PluginRuntime\Invoke-DumplingsPluginHook -Runtime $Runtime -Name 'providers:register' -Context $RunnerHookContext
      PluginRuntime\Invoke-DumplingsPluginHook -Runtime $Runtime -Name 'runner:starting' -Context $RunnerHookContext
    }
    if ($CoordinatorPluginRuntime) {
      PluginRuntime\Invoke-DumplingsPluginHook -Runtime $CoordinatorPluginRuntime -Name 'providers:register' -Context $RunnerHookContext
      PluginRuntime\Invoke-DumplingsPluginHook -Runtime $CoordinatorPluginRuntime -Name 'runner:starting' -Context $RunnerHookContext
    }
    ModuleHooks\Invoke-DumplingsModuleHook -Plan $HookPlan -Name RunnerStarting -Context $RunnerHookContext

    # Seal the run-owned provider registry before notifying plugins that task planning is complete.
    $Registry.Seal()

    if ($Runtime) {
      PluginRuntime\Invoke-DumplingsPluginHook -Runtime $Runtime -Name 'task-loop:planned' -Context $Context
    }
    if ($CoordinatorPluginRuntime) {
      PluginRuntime\Invoke-DumplingsPluginHook -Runtime $CoordinatorPluginRuntime -Name 'task-loop:planned' -Context $Context
    }

    $WorkerScopes = $Context.WorkerScopes = $RunScope.CreateChild('workers')
    if ($Performance) { $Performance.Record('Startup', $StartedAt) }
    $WorkerPath = Join-Path $CorePath 'Worker.ps1'

    if ($EffectiveIsolation -eq 'Process') {
      $ProcessWorkerPath = Join-Path $CorePath 'ProcessWorker.ps1'
      $PwshExe = (Get-Process -Id $PID).Path
      $InitPath = Join-Path $CachePath 'process-worker-init.clixml'
      $InitPayload = @{
        RootPath               = $RootPath
        CorePath               = $CorePath
        ModulePath             = $ModulePath
        PresetPath             = $PluginPlan.PresetPath
        PatchPaths             = @(if ($PluginPlan.PSObject.Properties['PatchPaths']) { $PluginPlan.PatchPaths })
        TaskDirectory          = $Path
        Preference             = $HostContext.Preference
        Secret                 = $HostContext.Secret
        DefaultParameterValues = $HostContext.DefaultParameterValues
        CachePath              = $CachePath
        OutputPath             = $OutputPath
        LazyPluginImport       = $LazyPluginImport
        PassThru               = [bool]$PassThru
        IsParallel             = ($ThrottleLimit -gt 1)
        IpcPipeName            = if ($null -ne $CoordinatorRpcBroker) { $CoordinatorRpcBroker.PipeName } else { $null }
        IpcAuthToken           = if ($null -ne $CoordinatorRpcBroker) { $CoordinatorRpcBroker.AuthToken } else { $null }
      }
      Export-Clixml -LiteralPath $InitPath -InputObject $InitPayload -Depth 10 -Force

      $FreeSlots = [Collections.Generic.Queue[int]]::new()
      foreach ($Slot in 0..($ThrottleLimit - 1)) { $FreeSlots.Enqueue($Slot) }
      $Seq = 0
      $TaskObservers = $Context.TaskObservers

      while ($Scheduler.CompletedCount -lt $Scheduler.Count) {
        while ($FreeSlots.Count -gt 0) {
          $SlotId = $FreeSlots.Peek()
          $SlotName = "DumplingsProc$SlotId"
          $NextTask = $Scheduler.TryAcquire($SlotName)
          if ($null -eq $NextTask) { break }
          $null = $FreeSlots.Dequeue()
          $Seq++
          $Context.Tracker[$SlotName] = $NextTask
          $ResultPath = Join-Path $CachePath "proc-result-${SlotId}-${Seq}.clixml"
          $DynamicTaskPath = $null
          $DependencyExportsPath = $null
          $NextRecord = $Plan.Tasks[$NextTask]
          if ($NextRecord -and $NextRecord.PSObject.Properties['IsDynamic'] -and $NextRecord.IsDynamic) {
            $DynamicTaskPath = Join-Path $CachePath "proc-dyn-${SlotId}-${Seq}.clixml"
            $NextRecord | Export-Clixml -LiteralPath $DynamicTaskPath -Depth 12 -Force
          }

          $DeclaredDeps = @()
          if ($NextRecord -and $NextRecord.PSObject.Properties['DependsOn'] -and $null -ne $NextRecord.DependsOn) {
            $DeclaredDeps = @($NextRecord.DependsOn)
          } elseif ($null -ne $Plan.Dependencies) {
            $DepList = $Plan.Dependencies[$NextTask]
            if ($null -ne $DepList) { $DeclaredDeps = @($DepList) }
          }
          if ($DeclaredDeps.Count -gt 0) {
            $DepMap = [Collections.Specialized.OrderedDictionary]::new([StringComparer]::Ordinal)
            foreach ($DepName in $DeclaredDeps) {
              $Committed = $null
              if ($TaskExports.TryGetValue([string]$DepName, [ref]$Committed) -and $null -ne $Committed) {
                $DepMap[[string]$DepName] = $Committed
              } else {
                $DepMap[[string]$DepName] = [ordered]@{}
              }
            }
            $DependencyExportsPath = Join-Path $CachePath "proc-deps-${SlotId}-${Seq}.clixml"
            $DepMap | Export-Clixml -LiteralPath $DependencyExportsPath -Depth 16 -Force
          }

          $WorkerInstanceId = [guid]::NewGuid().ToString('N')
          $StartInfo = [Diagnostics.ProcessStartInfo]::new()
          $StartInfo.FileName = $PwshExe
          $StartInfo.WorkingDirectory = $RootPath
          $StartInfo.UseShellExecute = $false
          $StartInfo.RedirectStandardOutput = $true
          $StartInfo.RedirectStandardError = $true
          $StartInfo.Environment['DUMPLINGS_WORKER_INSTANCE_ID'] = $WorkerInstanceId
          $WorkerArgs = [Collections.Generic.List[string]]@('-NoProfile', '-NonInteractive', '-File', $ProcessWorkerPath, '-InitPath', $InitPath, '-TaskName', $NextTask, '-WorkerId', [string]$SlotId, '-ResultPath', $ResultPath)
          if ($DynamicTaskPath) {
            $WorkerArgs.Add('-DynamicTaskPath')
            $WorkerArgs.Add($DynamicTaskPath)
          }
          if ($DependencyExportsPath) {
            $WorkerArgs.Add('-DependencyExportsPath')
            $WorkerArgs.Add($DependencyExportsPath)
          }
          foreach ($Arg in $WorkerArgs) {
            $null = $StartInfo.ArgumentList.Add($Arg)
          }

          $Proc = [Diagnostics.Process]::Start($StartInfo)
          $TaskStartedAt = [Diagnostics.Stopwatch]::GetTimestamp()
          if ($null -ne $TaskObservers) { $TaskObservers.NotifyStart($NextTask, $SlotName, $TaskStartedAt) }
          $ActiveProcesses.Add(@{
              SlotId                = $SlotId
              WorkerName            = $SlotName
              WorkerInstanceId      = $WorkerInstanceId
              TaskName              = $NextTask
              Process               = $Proc
              StdOutTask            = $Proc.StandardOutput.ReadToEndAsync()
              StdErrTask            = $Proc.StandardError.ReadToEndAsync()
              ResultPath            = $ResultPath
              DynamicTaskPath       = $DynamicTaskPath
              DependencyExportsPath = $DependencyExportsPath
              StartedAt             = $TaskStartedAt
              Deadline              = $TaskStartedAt + [long]($EffectiveTimeout * [Diagnostics.Stopwatch]::Frequency)
            })
        }

        if ($ActiveProcesses.Count -eq 0) { break }

        # Enforce process completion and timeout supervision BEFORE draining coordinator RPCs
        # so expired child processes are terminated rather than served delayed side effects.
        $Progressed = $false
        $Now = [Diagnostics.Stopwatch]::GetTimestamp()
        for ($i = $ActiveProcesses.Count - 1; $i -ge 0; $i--) {
          $Entry = $ActiveProcesses[$i]
          if ($Entry.Process.HasExited) {
            $Progressed = $true
            $ActiveProcesses.RemoveAt($i)
            $Outcome = 'Failed'
            $Snapshot = $null
            $SpawnedFromProcess = @()
            $ExportsFromProcess = $null
            try {
              $null = [Threading.Tasks.Task]::WaitAll(@($Entry.StdOutTask, $Entry.StdErrTask), 5000)
              if ([IO.File]::Exists($Entry.ResultPath)) {
                $Res = $null
                try {
                  $Res = Import-Clixml -LiteralPath $Entry.ResultPath -ErrorAction Stop
                } catch {
                  $RunnerHookContext.StopReason = 'WorkerFailure'
                  Write-Log "Process worker $($Entry.WorkerName) produced malformed result CLIXML for '$($Entry.TaskName)': $($_.Exception.Message)" -Level Error
                  $Res = $null
                }
                if ($null -ne $Res) {
                  $ValidShape = ($Res -is [Collections.IDictionary]) -and
                    $Res.Contains('TaskName') -and ([string]$Res['TaskName'] -ceq $Entry.TaskName) -and
                    $Res.Contains('Outcome') -and ([string]$Res['Outcome'] -cin 'Succeeded', 'Skipped', 'Failed')
                  if (-not $ValidShape) {
                    $RunnerHookContext.StopReason = 'WorkerFailure'
                    Write-Log "Process worker $($Entry.WorkerName) returned an invalid result payload for '$($Entry.TaskName)'." -Level Error
                  } else {
                    $CandidateOutcome = [string]$Res['Outcome']
                    $CandidateSnapshot = if ($Res.Contains('Snapshot')) { $Res['Snapshot'] } else { $null }
                    $CandidateExports = $null
                    $CandidateSpawns = [Collections.Generic.List[object]]::new()
                    $ResultValid = $true

                    if ($CandidateOutcome -eq 'Succeeded') {
                      if ($Res.Contains('TaskExports') -and $null -ne $Res['TaskExports']) {
                        if ($Res['TaskExports'] -is [Collections.IDictionary]) {
                          try {
                            $CandidateExports = Copy-DumplingsDetachedPayload -Value $Res['TaskExports'] -RootPath "Export($($Entry.TaskName))"
                          } catch {
                            $ResultValid = $false
                            Write-Log "Process worker $($Entry.WorkerName) returned invalid task exports for '$($Entry.TaskName)': $($_.Exception.Message)" -Level Error
                          }
                        } else {
                          $ResultValid = $false
                          Write-Log "Process worker $($Entry.WorkerName) returned non-dictionary task exports for '$($Entry.TaskName)'." -Level Error
                        }
                      }
                      if ($ResultValid -and $Res.Contains('SpawnedTasks') -and $null -ne $Res['SpawnedTasks']) {
                        $RawSpawnsObj = $Res['SpawnedTasks']
                        $IsSpawnList = ($RawSpawnsObj -is [Collections.IList]) -or
                          ($RawSpawnsObj -is [psobject] -and $RawSpawnsObj.BaseObject -is [Collections.IList])
                        if (-not $IsSpawnList) {
                          $ResultValid = $false
                          Write-Log "Process worker $($Entry.WorkerName) returned non-list SpawnedTasks for '$($Entry.TaskName)'." -Level Error
                        } else {
                          foreach ($RawSpawn in @($RawSpawnsObj)) {
                            $SpawnOk = ($RawSpawn -is [Collections.IDictionary]) -and
                              $RawSpawn.Contains('Name') -and -not [string]::IsNullOrWhiteSpace([string]$RawSpawn['Name']) -and
                              $RawSpawn.Contains('ScriptText') -and -not [string]::IsNullOrWhiteSpace([string]$RawSpawn['ScriptText']) -and
                              $RawSpawn.Contains('Config') -and ($RawSpawn['Config'] -is [Collections.IDictionary])
                            if (-not $SpawnOk) {
                              $ResultValid = $false
                              Write-Log "Process worker $($Entry.WorkerName) returned a malformed dynamic task descriptor for '$($Entry.TaskName)'." -Level Error
                              break
                            }
                            $CandidateSpawns.Add($RawSpawn)
                          }
                        }
                      }
                    }

                    if ($ResultValid) {
                      $Outcome = $CandidateOutcome
                      $Snapshot = $CandidateSnapshot
                      $ExportsFromProcess = $CandidateExports
                      $SpawnedFromProcess = $CandidateSpawns.ToArray()
                    } else {
                      $RunnerHookContext.StopReason = 'WorkerFailure'
                      $Outcome = 'Failed'
                      $Snapshot = $null
                      $ExportsFromProcess = $null
                      $SpawnedFromProcess = @()
                    }
                    if ($Res.Contains('Error') -and $Res['Error']) { Write-Log "$($Entry.WorkerName) [$($Entry.TaskName)]: $($Res['Error'])" -Level Error }
                  }
                }
              } elseif ($Entry.Process.ExitCode -ne 0) {
                $RunnerHookContext.StopReason = 'WorkerFailure'
                $ErrText = if ($Entry.StdErrTask.IsCompletedSuccessfully) { $Entry.StdErrTask.Result.Trim() } else { '' }
                Write-Log "Process worker $($Entry.WorkerName) exited with code $($Entry.Process.ExitCode) on '$($Entry.TaskName)': $ErrText" -Level Error
              }
            } finally {
              $Entry.Process.Dispose()
              if ([IO.File]::Exists($Entry.ResultPath)) {
                try { [IO.File]::Delete($Entry.ResultPath) } catch { $null = $_ }
              }
              if ($Entry.DynamicTaskPath -and [IO.File]::Exists($Entry.DynamicTaskPath)) {
                try { [IO.File]::Delete($Entry.DynamicTaskPath) } catch { $null = $_ }
              }
              if ($Entry.DependencyExportsPath -and [IO.File]::Exists($Entry.DependencyExportsPath)) {
                try { [IO.File]::Delete($Entry.DependencyExportsPath) } catch { $null = $_ }
              }
              if ($Outcome -eq 'Succeeded' -and $null -ne $ExportsFromProcess -and $ExportsFromProcess.get_Count() -gt 0) {
                $TaskExports[$Entry.TaskName] = $ExportsFromProcess
              }
              foreach ($Spawn in $SpawnedFromProcess) {
                $ChildName = [string]$Spawn['Name']
                $ChildRecord = [pscustomobject]@{
                  Name         = $ChildName
                  Path         = $null
                  ScriptPath   = $null
                  ScriptText   = [string]$Spawn['ScriptText']
                  Config       = $Spawn['Config']
                  Data         = $Spawn['Data']
                  InitialState = $Spawn['InitialState']
                  LastState    = $Spawn['LastState']
                  TaskPreset   = $null
                  DependsOn    = [string[]]$Spawn['DependsOn']
                  IsDynamic    = $true
                  ParentTask   = $Entry.TaskName
                }
                if ($Plan.Tasks.TryAdd($ChildName, $ChildRecord)) {
                  try {
                    $Scheduler.Enqueue($ChildName, [string[]]$Spawn['DependsOn'], $Entry.TaskName)
                  } catch {
                    $Removed = $null
                    $null = $Plan.Tasks.TryRemove($ChildName, [ref]$Removed)
                    Write-Log "Failed to enqueue dynamic task '$ChildName' spawned by '$($Entry.TaskName)': $_" -Level Error
                  }
                } else {
                  Write-Log "Dynamic task '$ChildName' spawned by '$($Entry.TaskName)' already exists in the execution plan." -Level Error
                }
              }
              $null = $Scheduler.Complete($Entry.WorkerName, $Entry.TaskName, $Outcome)
              if ($Performance) { $Performance.Record('TaskExecution', $Entry.StartedAt) }
              if ($null -ne $TaskObservers) { $TaskObservers.NotifyComplete($Entry.TaskName, $Entry.WorkerName, $Outcome, $Entry.StartedAt) }
              Invoke-WorkerProcessExitedHook -CoordinatorPluginRuntime $CoordinatorPluginRuntime -Runtime $Runtime -Storage $RunnerHookContext.Storage -WorkerInstanceId $Entry.WorkerInstanceId -WorkerName $Entry.WorkerName -TaskName $Entry.TaskName -Outcome $Outcome
              $FreeSlots.Enqueue($Entry.SlotId)
            }
            if ($PassThru -and $null -ne $Snapshot) { Write-Output -InputObject $Snapshot }
          } elseif ($Now -ge $Entry.Deadline) {
            $Progressed = $true
            $HadProcessTimeout = $true
            $ActiveProcesses.RemoveAt($i)
            $RunnerHookContext.StopReason = 'Timeout'
            Write-Log "$($Entry.WorkerName) timed out after ${EffectiveTimeout}s on task '$($Entry.TaskName)'; terminating process tree." -Level Warning
            try {
              if (-not $Entry.Process.HasExited) {
                $Entry.Process.Kill($true)
                $null = $Entry.Process.WaitForExit(5000)
              }
            } catch { $null = $_ }
            finally {
              $Entry.Process.Dispose()
              if ([IO.File]::Exists($Entry.ResultPath)) {
                try { [IO.File]::Delete($Entry.ResultPath) } catch { $null = $_ }
              }
              if ($Entry.DynamicTaskPath -and [IO.File]::Exists($Entry.DynamicTaskPath)) {
                try { [IO.File]::Delete($Entry.DynamicTaskPath) } catch { $null = $_ }
              }
              if ($Entry.DependencyExportsPath -and [IO.File]::Exists($Entry.DependencyExportsPath)) {
                try { [IO.File]::Delete($Entry.DependencyExportsPath) } catch { $null = $_ }
              }
              $Scheduler.FailWorker($Entry.WorkerName)
              if ($Performance) { $Performance.Record('TaskExecution', $Entry.StartedAt) }
              if ($null -ne $TaskObservers) { $TaskObservers.NotifyComplete($Entry.TaskName, $Entry.WorkerName, 'TimedOut', $Entry.StartedAt) }
              Invoke-WorkerProcessExitedHook -CoordinatorPluginRuntime $CoordinatorPluginRuntime -Runtime $Runtime -Storage $RunnerHookContext.Storage -WorkerInstanceId $Entry.WorkerInstanceId -WorkerName $Entry.WorkerName -TaskName $Entry.TaskName -Outcome 'TimedOut'
              $FreeSlots.Enqueue($Entry.SlotId)
            }
          }
        }
        if ($null -ne $CoordinatorRpcBroker -and $ActiveProcesses.Count -gt 0) {
          if ($CoordinatorRpcBroker.Server.WaitForRequest($(if ($Progressed) { 0 } else { 25 }))) {
            $null = CoordinatorRpc\Invoke-DumplingsCoordinatorRpcDrain -Broker $CoordinatorRpcBroker
          }
        } elseif (-not $Progressed) {
          [Threading.Thread]::Sleep(25)
        }
      }
    } elseif ($ThrottleLimit -eq 1) {
      & $WorkerPath -Context $Context -WorkerId 0 -PassThru:$PassThru
    } else {
      foreach ($WorkerId in 0..($ThrottleLimit - 1)) {
        $Jobs.Add((Start-ThreadJob -ScriptBlock {
              param ($WorkerPath, $Context, $WorkerId, $PassThru)
              & $WorkerPath -Context $Context -WorkerId $WorkerId -PassThru:$PassThru
            } -Name "DumplingsWok$WorkerId" -StreamingHost $Host -ThrottleLimit ($ThrottleLimit + 5) -ArgumentList $WorkerPath, $Context, $WorkerId, ([bool]$PassThru)))
      }
      $null = $Jobs | Wait-Job -Timeout $EffectiveTimeout
      $Running = @($Jobs | Where-Object State -In Running, NotStarted)
      if ($Running.Count) {
        $RunnerHookContext.StopReason = 'Timeout'
        $RunnerHookContext.RunningJobs = $Running
        foreach ($Job in $Running) {
          $ActiveTask = $Scheduler.GetActiveTask($Job.Name)
          if ($ActiveTask) {
            Write-Log "$($Job.Name) timed out while running task '$ActiveTask'" -Level Warning
          } else {
            Write-Log "$($Job.Name) timed out while idle (last task: $($Context.Tracker[$Job.Name]))" -Level Warning
          }
        }
      }
      foreach ($Job in $Jobs) {
        if ($Job.State -eq 'Failed') {
          $RunnerHookContext.StopReason = 'WorkerFailure'
          Write-Log "Worker $($Job.Name) failed: $($Job.JobStateInfo.Reason)" -Level Error
        }
      }
      if ($PassThru) { $Jobs | Receive-Job -ErrorAction Continue }
    }
  } catch {
    $Failure = $_
    if ($RunnerHookContext) { $RunnerHookContext.StopReason = 'RunnerFailure' }
  } finally {
    $ShutdownStartedAt = [Diagnostics.Stopwatch]::GetTimestamp()
    if ($RunnerHookContext -and $Scheduler -and $RunnerHookContext.StopReason -eq 'Completed' -and $Scheduler.CompletedCount -lt $Scheduler.Count) {
      $RunnerHookContext.StopReason = 'Interrupted'
    }
    if ($Scheduler) { $Scheduler.Cancel() }
    if ($RunnerHookContext) {
      $RunnerHookContext.RunningJobs = @($Jobs | Where-Object State -In Running, NotStarted)
      if ($RunnerHookContext.RunningJobs.Count -or $ActiveProcesses.Count -or $HadProcessTimeout) {
        if ($CoordinatorPluginRuntime) {
          try { PluginRuntime\Invoke-DumplingsPluginHook -Runtime $CoordinatorPluginRuntime -Name 'worker:before-forced-stop' -Context $RunnerHookContext -Reverse }
          catch { Write-Log "Forced-stop coordinator plugin hook failed: $_" -Level Warning }
        }
        if ($Runtime) {
          try { PluginRuntime\Invoke-DumplingsPluginHook -Runtime $Runtime -Name 'worker:before-forced-stop' -Context $RunnerHookContext -Reverse }
          catch { Write-Log "Forced-stop plugin hook failed: $_" -Level Warning }
        }
        try { ModuleHooks\Invoke-DumplingsModuleHook -Plan $HookPlan -Name BeforeForcedWorkerStop -Context $RunnerHookContext }
        catch { Write-Log "Forced-stop cleanup failed: $_" -Level Warning }
      }
    }
    if ($ActiveProcesses.Count) {
      foreach ($Entry in $ActiveProcesses) {
        try {
          if (-not $Entry.Process.HasExited) {
            $Entry.Process.Kill($true)
            $null = $Entry.Process.WaitForExit(5000)
          }
        } catch { $null = $_ }
        finally {
          $Entry.Process.Dispose()
          if ($Entry.ResultPath -and [IO.File]::Exists($Entry.ResultPath)) { try { [IO.File]::Delete($Entry.ResultPath) } catch { $null = $_ } }
          if ($Entry.DynamicTaskPath -and [IO.File]::Exists($Entry.DynamicTaskPath)) { try { [IO.File]::Delete($Entry.DynamicTaskPath) } catch { $null = $_ } }
          if ($Entry.DependencyExportsPath -and [IO.File]::Exists($Entry.DependencyExportsPath)) { try { [IO.File]::Delete($Entry.DependencyExportsPath) } catch { $null = $_ } }
          $ExitStorage = if ($RunnerHookContext) { $RunnerHookContext.Storage } else { $Global:DumplingsStorage }
          Invoke-WorkerProcessExitedHook -CoordinatorPluginRuntime $CoordinatorPluginRuntime -Runtime $Runtime -Storage $ExitStorage -WorkerInstanceId $Entry.WorkerInstanceId -WorkerName $Entry.WorkerName -TaskName $Entry.TaskName -Outcome 'Interrupted'
        }
      }
      $ActiveProcesses.Clear()
    }
    if ($null -ne $CoordinatorRpcBroker) {
      # Dispose immediately without draining queued RPCs from killed/timed-out workers.
      try { $CoordinatorRpcBroker.Server.Dispose() } catch { $null = $_ }
    }
    if ($Jobs.Count) {
      if ($null -ne $RemoveJobCommand) {
        $Jobs | & $RemoveJobCommand -Force -ErrorAction Continue
      } else {
        $Jobs | Remove-Job -Force -ErrorAction Continue
      }
    }
    # A stopped runspace may not have completed its finally blocks. Only managed resources cross this boundary.
    if ($WorkerScopes) {
      try { $WorkerScopes.Dispose() } catch { Write-Log "Worker resource cleanup failed: $_" -Level Warning }
    }
    if ($RunnerHookContext) {
      try { ModuleHooks\Invoke-DumplingsModuleHook -Plan $HookPlan -Name RunnerStopping -Context $RunnerHookContext }
      catch { Write-Log "Runner cleanup failed: $_" -Level Warning }
      if ($CoordinatorPluginRuntime) {
        try { PluginRuntime\Invoke-DumplingsPluginHook -Runtime $CoordinatorPluginRuntime -Name 'runner:stopping' -Context $RunnerHookContext -Reverse }
        catch { Write-Log "Runner coordinator plugin cleanup failed: $_" -Level Warning }
      }
      if ($Runtime) {
        try { PluginRuntime\Invoke-DumplingsPluginHook -Runtime $Runtime -Name 'runner:stopping' -Context $RunnerHookContext -Reverse }
        catch { Write-Log "Runner plugin cleanup failed: $_" -Level Warning }
        try { PluginRuntime\Invoke-DumplingsPluginHook -Runtime $Runtime -Name 'task-loop:stopping' -Context $RunnerHookContext -Reverse }
        catch { Write-Log "Task-loop plugin cleanup failed: $_" -Level Warning }
      }
    }
    if ($CoordinatorPluginRuntime) {
      try { $CoordinatorPluginRuntime.Dispose() } catch { Write-Log "Coordinator plugin runtime cleanup failed: $_" -Level Warning }
    }
    if ($CoordinatorPluginDirectories.Count -and $null -ne $CoordinatorPreloadedPaths) {
      $PathComparer = if ($IsWindows) { [StringComparer]::OrdinalIgnoreCase } else { [StringComparer]::Ordinal }
      $Comparison = if ($IsWindows) { [StringComparison]::OrdinalIgnoreCase } else { [StringComparison]::Ordinal }
      $Remaining = @(foreach ($LoadedModule in (Get-Module)) {
          if (!$LoadedModule.Path -or $CoordinatorPreloadedPaths.Contains($LoadedModule.Path)) { continue }
          foreach ($Directory in $CoordinatorPluginDirectories) {
            if ($LoadedModule.Path.StartsWith($Directory, $Comparison)) { $LoadedModule; break }
          }
        })
      while ($Remaining.Count) {
        $Required = [Collections.Generic.HashSet[string]]::new($PathComparer)
        foreach ($LoadedModule in $Remaining) {
          foreach ($Dependency in $LoadedModule.RequiredModules) { $null = $Required.Add($Dependency.Path) }
        }
        $Consumers = @($Remaining.Where({ !$Required.Contains($_.Path) }))
        if (!$Consumers.Count) { break }
        $Consumers | Remove-Module -ErrorAction SilentlyContinue
        $Remaining = @($Remaining.Where({ $Required.Contains($_.Path) }))
      }
    }
    Write-Progress -Id 0 -Activity Dumplings -Completed
    if ($Performance -and $RunnerHookContext) {
      $Performance.Record('Shutdown', $ShutdownStartedAt)
      $HasHostTelemetry = $null -ne $Runtime -and $Runtime.Registry.GetProviderIds('host.telemetry').Length -gt 0
      if (-not $HasHostTelemetry) {
        Export-DumplingsPerformance -Recorder $Performance -Path (Join-Path $RunnerHookContext.OutputPath 'performance.json')
      }
    }
  }
  if ($Failure) { throw $Failure }
}

Export-ModuleMember -Function Invoke-DumplingsTaskLoop
