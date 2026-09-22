<#
.SYNOPSIS
  A bootstrapping script to build and run tasks, in either single-thread mode or multi-threads mode
.PARAMETER Name
  The names of the tasks to run. Tasks declared through DependsOn in Config.yaml are included automatically. Leave blank to run all tasks
.PARAMETER Path
  The path to the folder containing the task files
.PARAMETER PassThru
  Pass the task objects to output
.PARAMETER ThrottleLimit
  The number of sub-threads used to run the tasks concurrently in multi-threads mode. Set it to 1 to run in single-thread mode
.PARAMETER MeasurePerformance
  Write sanitized aggregate timings and peak memory to Outputs/performance.json
.PARAMETER Params
  Additional parameters to be used by model constructors and instances. See the source code of the models for more parameters
.EXAMPLE
  .\Index.ps1

  Run all the tasks in the default directory (The 'Tasks' folder in the same directory as the script)
.EXAMPLE
  .\Index.ps1 -Name 'A', 'B'

  Run tasks "A" and "B" in the default directory
.EXAMPLE
  .\Index.ps1 -Name 'A', 'B' -Path '/path/to/another/folder'

  Run tasks "A" and "B" in another directory
.EXAMPLE
  .\Index.ps1 -Name 'A', 'B' -ThrottleLimit 1

  Run tasks "A" and "B" in the default directory under single-thread mode
#>

#Requires -Version 7.4

[CmdletBinding()]
param (
  [Parameter(Position = 0, ValueFromPipeline, HelpMessage = 'The names of the tasks to run. Leave blank to run all tasks')]
  [ArgumentCompleter({ Join-Path ($args[4].Contains('Path') ? $args[4].Path : (Join-Path $PWD 'Tasks')) "$($args[2])*" 'Config.yaml' | Get-ChildItem -File | Select-Object -ExpandProperty Directory | Select-Object -ExpandProperty Name })]
  [string[]]$Name,

  [Parameter(Position = 1, HelpMessage = 'The path to the folder containing the task files')]
  [ValidateNotNullOrWhiteSpace()]
  [string]$Path = (Join-Path $PWD 'Tasks'),

  [Parameter(Position = 2, HelpMessage = 'Pass the task objects to output')]
  [switch]$PassThru = $false,

  [Parameter(Position = 3, HelpMessage = 'The number of sub-threads used to run the tasks concurrently in multi-threads mode. Set it to 1 to run in single-thread mode')]
  [ValidateScript({ $_ -gt 0 }, ErrorMessage = 'The number should be positive.')]
  [ushort]$ThrottleLimit = 1,

  [Parameter(HelpMessage = 'Write sanitized aggregate performance measurements')]
  [switch]$MeasurePerformance,

  [Parameter(Position = 4, ValueFromRemainingArguments, HelpMessage = 'Additional parameters to be passed to the model instances')]
  [System.Collections.IEnumerable]$Params = @()
)


# Startup and cleanup are coordinator-owned. Worker.ps1 receives explicit state
# instead of re-entering this script with hidden parameters and $using variables.
$StartedAt = [Diagnostics.Stopwatch]::GetTimestamp()
$CorePath = $PSScriptRoot
foreach ($Library in 'Synchronization', 'ModuleHooks', 'TaskDependency', 'WorkerState', 'Execution', 'Logging') {
  Import-Module (Join-Path $CorePath 'Libraries' "$Library.psm1") -Global -ErrorAction Stop
}
Set-StrictMode -Version 3
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
if (Test-Path Env:CI) { $ProgressPreference = 'SilentlyContinue' }
$Global:DumplingsLogIdentifier = @('Dumplings')
$Performance = if ($MeasurePerformance) { New-DumplingsPerformanceRecorder } else { $null }
$OldOutputEncoding = [Console]::OutputEncoding
$OldInputEncoding = [Console]::InputEncoding
$Scheduler = $null
$RunnerHookContext = $null
$CachePath = $null
$Jobs = [Collections.Generic.List[object]]::new()
$Failure = $null
try {
  # Load environmental variables from the .env file without overriding existing ones
  $Private:DotEnvPath = Join-Path $PWD '.env'
  if (Test-Path -LiteralPath $Private:DotEnvPath -PathType Leaf) {
    foreach ($DotEnvLine in (Get-Content -LiteralPath $Private:DotEnvPath)) {
      if ($DotEnvLine -cnotmatch '^\s*(?:export\s+)?(?<Name>[A-Za-z_][A-Za-z0-9_]*)\s*=\s*(?<Value>.*)$') { continue }

      $DotEnvName = $Matches.Name
      if (Test-Path -LiteralPath "Env:${DotEnvName}") { continue }

      $DotEnvValue = $Matches.Value.Trim()
      if ($DotEnvValue.Length -ge 2 -and (($DotEnvValue.StartsWith("'") -and $DotEnvValue.EndsWith("'")) -or ($DotEnvValue.StartsWith('"') -and $DotEnvValue.EndsWith('"')))) {
        $DotEnvValue = $DotEnvValue.Substring(1, $DotEnvValue.Length - 2)
      } else {
        $DotEnvValue = ($DotEnvValue -split '\s+#', 2)[0].TrimEnd()
      }
      Set-Item -LiteralPath "Env:${DotEnvName}" -Value $DotEnvValue
    }
  }

  # Set console input and output encoding to UTF-8. This will also affect sub-threads
  $Private:OldOutputEncoding = [System.Console]::OutputEncoding
  $Private:OldInputEncoding = [System.Console]::InputEncoding
  [System.Console]::OutputEncoding = [System.Text.Encoding]::GetEncoding(65001)
  [System.Console]::InputEncoding = [System.Text.Encoding]::GetEncoding(65001)

  # Install necessary module
  @('powershell-yaml') | ForEach-Object -Process {
    if (-not (Get-Module -Name $_ -ListAvailable)) {
      Write-Log -Object "Installing PowerShell module: ${_}"
      $null = Install-Module -Name $_ -Force -ErrorAction Stop
      Write-Log -Object "The PowerShell module ${_} has been installed"
    }
  }

  # Load preferences from the preference file
  $Global:DumplingsPreference = $null
  $Private:DumplingsPreferencePath = Join-Path $PWD 'Preference.yaml'
  if (Test-Path -Path $Private:DumplingsPreferencePath) {
    try {
      $Global:DumplingsPreference = Get-Content -Path $Private:DumplingsPreferencePath -Raw | ConvertFrom-Yaml -Ordered
    } catch {
      Write-Log -Object "Failed to load preferences. Assigning an empty hashtable: ${_}" -Level Warning
    }
  }
  # ConvertFrom-Yaml will return $null if the file exists but its content is empty. Assign an empty hashtable if that occurred
  if (-not $Global:DumplingsPreference) {
    $Global:DumplingsPreference = [ordered]@{}
  }
  # Then load preferences from parameters. They have higher priority so the existing ones of the same names will be overrided
  if ($Params -and $Params -is [System.Collections.IEnumerable]) {
    $LastKey = $null
    foreach ($Item in $Params) {
      if ($Item -cmatch '^-') {
        $LastKey = $Item -creplace '^-'
        $Global:DumplingsPreference[$LastKey] = $true
      } else {
        $Global:DumplingsPreference[$LastKey] = $Item
      }
    }
  }

  # Load secrets from the environmental variable
  $Global:DumplingsSecret = $null
  if (Test-Path -Path Env:\DUMPLINGS_SECRET) {
    try {
      $Global:DumplingsSecret = $Env:DUMPLINGS_SECRET | ConvertFrom-Yaml -Ordered
    } catch {
      Write-Log -Object "Failed to load secrets. Assigning an empty hashtable: ${_}" -Level Warning
    }
  }
  # ConvertFrom-Yaml will return $null if the environmental variable exists but its value is empty. Assign an empty hashtable if that occurred
  if (-not $Global:DumplingsSecret) {
    $Global:DumplingsSecret = [ordered]@{}
  }
  # Then load secrets from the secret file. They have higher priority so the existing ones of the same names will be overrided
  $Private:DumplingsSecretPath = Join-Path $PWD 'Secret.yaml'
  if (Test-Path -Path $Private:DumplingsSecretPath) {
    try {
      $Secret = Get-Content -Path $Private:DumplingsSecretPath -Raw | ConvertFrom-Yaml -Ordered
      if ($Secret -and $Secret -is [System.Collections.IDictionary]) {
        $Secret.GetEnumerator() | ForEach-Object -Process { $Global:DumplingsSecret[$_.Key] = $_.Value }
      }
    } catch {
      Write-Log -Object "Failed to load secrets. Assigning an empty hashtable: ${_}" -Level Warning
    }
  }

  # Load default parameter values from the preferences
  $Global:DumplingsDefaultParameterValues = $null
  if ($Global:DumplingsPreference.Contains('DefaultParameterValues')) {
    try {
      $Global:DumplingsDefaultParameterValues = [System.Management.Automation.DefaultParameterDictionary]$Global:DumplingsPreference.DefaultParameterValues
      if ($Global:DumplingsDefaultParameterValues) { $PSDefaultParameterValues = $Global:DumplingsDefaultParameterValues }
    } catch {
      Write-Log -Object "Failed to load default parameter values: ${_}" -Level Warning
    }
  }

  # Install specified PowerShell modules
  if ($Global:DumplingsPreference.Contains('PowerShellModules') -and $Global:DumplingsPreference.PowerShellModules -is [System.Collections.IEnumerable]) {
    $Global:DumplingsPreference.PowerShellModules | ForEach-Object -Process {
      if (-not (Get-Module -Name $_ -ListAvailable)) {
        Write-Log -Object "Installing PowerShell module: ${_}"
        $null = Install-Module -Name $_ -Force -ErrorAction Stop
        Write-Log -Object "The PowerShell module ${_} has been installed"
      }
    }
  }

  $Global:DumplingsRoot = $PWD.Path
  $ModulePath = Join-Path $Global:DumplingsRoot 'Modules'
  $HookPlan = ModuleHooks\Get-DumplingsModuleHookPlan -ModulePath $ModulePath
  if (-not (Test-Path -LiteralPath $Path -PathType Container)) { throw "Task directory '$Path' does not exist." }
  $Path = (Resolve-Path -LiteralPath $Path).ProviderPath
  [string[]]$SelectedTaskNames = if ($Name) {
    @($Name | ForEach-Object { Get-ChildItem (Join-Path $Path $_ 'Config.yaml') -File } | Select-Object -ExpandProperty Directory | Select-Object -ExpandProperty Name)
  } else { @(Get-ChildItem (Join-Path $Path '*' 'Config.yaml') -File | Select-Object -ExpandProperty Directory | Select-Object -ExpandProperty Name) }
  $PlanningStartedAt = [Diagnostics.Stopwatch]::GetTimestamp()
  $Plan = Resolve-DumplingsTaskDependency -TaskDirectory $Path -TaskName $SelectedTaskNames
  if ($Performance) { $Performance.Record('Planning', $PlanningStartedAt) }
  $Scheduler = New-DumplingsTaskScheduler -Plan $Plan
  Write-Log "$($Scheduler.Count) task(s) found"
  $Global:DumplingsStorage = [hashtable]::Synchronized(@{})
  $Global:DumplingsStorage['__DumplingsWinGetSubmissionClaims'] = [Collections.Concurrent.ConcurrentDictionary[string, string]]::new([StringComparer]::OrdinalIgnoreCase)
  if ($Performance) { $Global:DumplingsStorage['__DumplingsPerformance'] = $Performance }
  $Global:DumplingsCache = $CachePath = [IO.Directory]::CreateTempSubdirectory('Dumplings-').FullName
  $Global:DumplingsOutput = (New-Item -Path $PWD -Name Outputs -ItemType Directory -Force).FullName
  # Only clear the explicitly resolved output directory belonging to this run.
  Get-ChildItem -LiteralPath $Global:DumplingsOutput | Remove-Item -Recurse -Force -ProgressAction SilentlyContinue
  $Context = [ordered]@{
    RootPath = $Global:DumplingsRoot; CorePath = $CorePath; ModulePath = $ModulePath
    ModuleIndexes = @(Get-ChildItem (Join-Path $ModulePath '*' 'Index.ps1') -File | Sort-Object FullName | Select-Object -ExpandProperty FullName)
    Preference = $Global:DumplingsPreference; Secret = $Global:DumplingsSecret
    DefaultParameterValues = $Global:DumplingsDefaultParameterValues
    Storage = $Global:DumplingsStorage; CachePath = $CachePath; OutputPath = $Global:DumplingsOutput
    Plan = $Plan; Scheduler = $Scheduler; HookPlan = $HookPlan; Performance = $Performance
    Tracker = (Open-DumplingsWokTaskTracker); IsParallel = $ThrottleLimit -gt 1
  }
  $RunnerHookContext = [ordered]@{
    RootPath = $Context.RootPath; ModulePath = $ModulePath; Preference = $Context.Preference
    Storage = $Context.Storage; CachePath = $CachePath; OutputPath = $Context.OutputPath
    IsParallel = $Context.IsParallel; ThrottleLimit = [int]$ThrottleLimit
    TaskStates = $Scheduler.States; RunningJobs = @(); StopReason = 'Completed'
    Items = [ordered]@{}; HookName = $null; HookPath = $null
  }
  ModuleHooks\Invoke-DumplingsModuleHook -Plan $HookPlan -Name RunnerStarting -Context $RunnerHookContext
  if ($Performance) { $Performance.Record('Startup', $StartedAt) }
  $WorkerPath = Join-Path $CorePath 'Worker.ps1'
  if ($ThrottleLimit -eq 1) {
    & $WorkerPath -Context $Context -WorkerId 0 -PassThru:$PassThru
  } else {
    foreach ($WorkerId in 0..($ThrottleLimit - 1)) {
      $Jobs.Add((Start-ThreadJob -ScriptBlock {
        param ($WorkerPath, $Context, $WorkerId, $PassThru)
        & $WorkerPath -Context $Context -WorkerId $WorkerId -PassThru:$PassThru
      } -Name "DumplingsWok$WorkerId" -StreamingHost $Host -ThrottleLimit ($ThrottleLimit + 5) -ArgumentList $WorkerPath, $Context, $WorkerId, ([bool]$PassThru)))
    }
    $Timeout = if ($Context.Preference.Contains('Timeout')) { [int]$Context.Preference.Timeout } else { 3000 }
    $null = $Jobs | Wait-Job -Timeout $Timeout
    $Running = @($Jobs | Where-Object State -In Running, NotStarted)
    if ($Running.Count) {
      $RunnerHookContext.StopReason = 'Timeout'
      $RunnerHookContext.RunningJobs = $Running
      foreach ($Job in $Running) { Write-Log "$($Job.Name) timed out; last task: $($Context.Tracker[$Job.Name])" -Level Warning }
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
    if ($RunnerHookContext.RunningJobs.Count) {
      try { ModuleHooks\Invoke-DumplingsModuleHook -Plan $HookPlan -Name BeforeForcedWorkerStop -Context $RunnerHookContext }
      catch { Write-Log "Forced-stop cleanup failed: $_" -Level Warning }
    }
  }
  $Jobs | Remove-Job -Force -ErrorAction Continue
  if ($RunnerHookContext) {
    try { ModuleHooks\Invoke-DumplingsModuleHook -Plan $HookPlan -Name RunnerStopping -Context $RunnerHookContext }
    catch { Write-Log "Runner cleanup failed: $_" -Level Warning }
  }
  if ($CachePath -and (Test-Path -LiteralPath $CachePath)) { Remove-Item -LiteralPath $CachePath -Recurse -Force -ErrorAction Continue -ProgressAction SilentlyContinue }
  [Console]::OutputEncoding = $OldOutputEncoding
  [Console]::InputEncoding = $OldInputEncoding
  Write-Progress -Id 0 -Activity Dumplings -Completed
  if ($Performance -and $RunnerHookContext) {
    $Performance.Record('Shutdown', $ShutdownStartedAt)
    Export-DumplingsPerformance -Recorder $Performance -Path (Join-Path $RunnerHookContext.OutputPath 'performance.json')
  }
}
if ($Failure) { throw $Failure }
