BeforeAll {
  $CoreRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path

  function Set-RunnerFixtureDescriptor {
    param ([string]$Directory, [string]$Dependencies = '@()', [string]$Modules = '@()', [switch]$Runtime, [string]$Activation = '', [switch]$NoInitialize)
    Set-Content -LiteralPath (Join-Path $Directory 'README.md') 'Offline runner fixture'
    Set-Content -LiteralPath (Join-Path $Directory 'LICENSE') 'Apache-2.0'
    $InitEntry = if (-not $NoInitialize) { "Initialize = 'Initialize.ps1'" }
    $RuntimeEntry = if ($Runtime) { "Runtime = 'Runtime.ps1'" }
    $ActivationEntry = if ($Activation) { "Activation = '$Activation'" }
    Set-Content -LiteralPath (Join-Path $Directory 'Plugin.psd1') @"
@{
  Id = '$(Split-Path $Directory -Leaf)'
  Version = '1.0.0'
  Description = 'Offline runner fixture'
  License = 'Apache-2.0'
  PowerShellVersion = '7.6'
  Dependencies = $Dependencies
  Modules = $Modules
  $InitEntry
  $RuntimeEntry
  $ActivationEntry
}
"@
  }

  function Invoke-IsolatedRunnerProcess {
    param ([string]$Root, [string]$Command)
    $Location = $Root.Replace("'", "''")
    $Command = "Set-Location -LiteralPath '$Location' -ErrorAction Stop; " +
    'function global:Install-Module { throw "The offline runner fixture cannot install modules." }; ' + $Command
    $LogPath = Join-Path $Root 'runner.log'
    & pwsh -NoProfile -NonInteractive -InputFormat Text -OutputFormat Text -EncodedCommand ([Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($Command))) *> $LogPath
    if ($LASTEXITCODE) { throw (Get-Content -LiteralPath $LogPath -Raw) }
  }

  function Invoke-TestRunner {
    param ([string]$Root, [int]$Workers = 1, [string]$BeforeTask = '', [int]$Timeout = 20, [string]$WorkerStarting = '', [switch]$Interrupt)
    $null = New-Item (Join-Path $Root 'Modules' 'Probe') -ItemType Directory -Force
    $null = New-Item (Join-Path $Root 'Modules' 'ProbeHost') -ItemType Directory -Force
    Set-Content (Join-Path $Root 'Preference.yaml') "Timeout: $Timeout`nPluginPreset: must-not-be-used.yaml"
    Set-Content (Join-Path $Root 'Preset.yaml') @'
- { id: fixtures, name: 'core:plugin-store', config: { path: Modules } }
- { id: probeHost, name: ProbeHost }
- { id: probe, name: Probe, config: { Value: configured } }
'@
    Set-RunnerFixtureDescriptor -Directory (Join-Path $Root 'Modules' 'ProbeHost') -Runtime -Activation 'Host' -NoInitialize
    Set-Content (Join-Path $Root 'Modules' 'ProbeHost' 'Runtime.ps1') @'
@{
  Apply = {
    param($Context)
    $Context.On('runner:stopping', {
      param($EventContext)
      $EventContext.TaskStates | ConvertTo-Json | Set-Content (Join-Path $EventContext.OutputPath 'states.json')
      $EventContext.StopReason | Set-Content (Join-Path $EventContext.OutputPath 'reason.txt')
    })
  }
}
'@
    Set-RunnerFixtureDescriptor -Directory (Join-Path $Root 'Modules' 'Probe') -Runtime
    $BeforeHandler = if ($BeforeTask) { "`$Context.On('task:before', { $BeforeTask })" } else { '' }
    $WorkerStartHandler = if ($WorkerStarting) { "`$Context.On('worker:starting', { param(`$Context); $WorkerStarting })" } else { '' }
    Set-Content (Join-Path $Root 'Modules' 'Probe' 'Runtime.ps1') @"
@{
  Provides = @('fixture.worker')
  Apply = {
    param(`$Context, `$Config)
    `$Context.Provide('fixture.worker', `$Config.Value)
    $WorkerStartHandler
    $BeforeHandler
  }
}
"@
    Set-Content (Join-Path $Root 'Modules' 'Probe' 'Initialize.ps1') @'
if (Get-Command Register-DumplingsTaskProvider -ErrorAction Ignore) {
  Register-DumplingsTaskProvider -Name ProbeTask -Create {
    param([Collections.IDictionary]$Properties)
    @{
      Name                = $Properties.Name
      Path                = $Properties.Path
      Config              = $Properties.Config
      ScriptPath          = Join-Path $Properties.Path 'Script.ps1'
      InvocationSucceeded = $false
      InvocationSkipped   = $false
      Started             = 0L
      Finished            = 0L
    }
  } -Snapshot {
    param($Task)
    @{ Started = $Task.Started; Finished = $Task.Finished }
  }
}
'@
    foreach ($Name in '#Provider', 'AConsumer', 'ZIndependent') {
      $TaskPath = New-Item (Join-Path $Root 'Tasks' $Name) -ItemType Directory -Force
      $Content = "Type: ProbeTask`nDelay: $(if ($Name -eq '#Provider') { 1000 } else { 1 })"
      if ($Name -eq 'AConsumer') { $Content += "`nDependsOn: ['#Provider']" }
      Set-Content (Join-Path $TaskPath 'Config.yaml') $Content
      Set-Content (Join-Path $TaskPath 'Script.ps1') @'
param($Context)
if ($Global:DumplingsSessionStorage.PluginRegistry.Resolve('fixture.worker', 'probe') -cne 'configured') {
  throw 'Task cannot see the configured worker runtime.'
}
$Context.Started = [Diagnostics.Stopwatch]::GetTimestamp()
Start-Sleep -Milliseconds ([int]$Context.Config.Delay)
$Context.Finished = [Diagnostics.Stopwatch]::GetTimestamp()
'@
    }
    $Runner = Join-Path $CoreRoot 'Index.ps1'
    $Command = "Set-Location '$($Root.Replace("'", "''"))'; & '$($Runner.Replace("'", "''"))' -ThrottleLimit $Workers -PassThru -MeasurePerformance | Select-Object Name, Started, Finished, InvocationSucceeded | ConvertTo-Json | Set-Content result.json"
    if ($Interrupt) {
      $ReadyPath = (Join-Path $Root 'Outputs' 'ready.txt').Replace("'", "''")
      $Command = '$Job = Start-ThreadJob -ScriptBlock { ' + $Command + ' }; try { $Deadline = [datetime]::UtcNow.AddSeconds(15); while (-not (Test-Path ''' + $ReadyPath + ''')) { if ([datetime]::UtcNow -ge $Deadline) { throw "Worker did not start" }; Start-Sleep -Milliseconds 50 }; Stop-Job $Job } finally { Remove-Job $Job -Force }'
    }
    Invoke-IsolatedRunnerProcess $Root $Command
    if (Test-Path (Join-Path $Root 'result.json')) { @(Get-Content (Join-Path $Root 'result.json') -Raw | ConvertFrom-Json) }
  }

  function Initialize-FrameworkRunnerFixture {
    param ([string]$Root, [string]$Scenario)
    $HostModule = Join-Path $Root 'Modules' 'FrameworkProbeHost'
    $Module = Join-Path $Root 'Modules' 'FrameworkProbe'
    $null = New-Item $HostModule, $Module -ItemType Directory -Force
    $Timeout = if ($Scenario -eq 'Timeout') { 5 } else { 25 }
    Set-Content (Join-Path $Root 'Preference.yaml') "Timeout: $Timeout`nProbeScenario: $Scenario"
    Set-Content (Join-Path $Root 'Preset.yaml') "- { id: fixtures, name: 'core:plugin-store', config: { path: Modules } }`n- { name: FrameworkProbeHost }`n- { name: FrameworkProbe }"
    Set-RunnerFixtureDescriptor -Directory $HostModule -Runtime -Activation 'Host' -NoInitialize
    Set-RunnerFixtureDescriptor -Directory $Module -Runtime
    Set-Content (Join-Path $Module 'Initialize.ps1') @'
if (Get-Command Register-DumplingsTaskProvider -ErrorAction Ignore) {
  $Global:DumplingsStorage['FrameworkProbe'].Events["import/$([runspace]::DefaultRunspace.InstanceId)"] = 'started'
  Register-DumplingsTaskProvider -Name FrameworkProbeTask -Create {
    param([Collections.IDictionary]$Properties)
    $Resource = [IO.MemoryStream]::new()
    $Global:DumplingsStorage['FrameworkProbe'].Resources["model/$($Properties.Name)"] = $Resource
    @{
      Name                = $Properties.Name
      Path                = $Properties.Path
      Config              = $Properties.Config
      ScriptPath          = Join-Path $Properties.Path 'Script.ps1'
      InvocationSucceeded = $false
      InvocationSkipped   = $false
      Result              = $null
      ArtifactOwner       = $Resource
    }
  } -Snapshot {
    param($Task)
    @{ Result = $Task.Result }
  }
}
'@
    Set-Content (Join-Path $Module 'InvokeService.ps1') @'
param($Channel, $HttpClient, $Scope)
$Probe = $Global:DumplingsStorage['FrameworkProbe']
$Probe.Events["service/$Channel"] = $HttpClient
$Resource = [IO.MemoryStream]::new()
$Scope.Own($Resource)
$Probe.Resources["service/$Channel"] = $Resource
# Both workers must be runnable before either invocation completes.
if ($Probe.Rendezvous) {
  $null = $Probe.Rendezvous.Signal()
  if (-not $Probe.Rendezvous.Wait([timespan]::FromSeconds(10))) { throw 'Workers did not rendezvous.' }
}
if ($Channel -eq 'alpha') { throw 'Expected alpha service failure.' }
"${HttpClient}:${Channel}"
'@
    $ServiceScriptPath = (Join-Path $Module 'InvokeService.ps1').Replace("'", "''")
    Set-Content (Join-Path $HostModule 'Runtime.ps1') @"
@{
  Apply = {
    param(`$Context)
    `$Context.On('runner:starting', {
      param(`$EventContext)
      `$Probe = `$EventContext.Storage['FrameworkProbe'] = @{
        Events      = [Collections.Concurrent.ConcurrentDictionary[string,string]]::new()
        Resources   = [Collections.Concurrent.ConcurrentDictionary[string,IO.MemoryStream]]::new()
        Coordinator = [runspace]::DefaultRunspace.InstanceId
        Rendezvous  = `$null
      }
      `$Resource = [IO.MemoryStream]::new()
      `$EventContext.Scope.Own(`$Resource)
      `$Probe.Resources['run'] = `$Resource
      `$Probe.Registry = `$EventContext.Registry
      if (`$EventContext.ThrottleLimit -gt 1 -and `$EventContext.Preference.ProbeScenario -eq 'Valid') {
        `$Probe.Rendezvous = [Threading.CountdownEvent]::new(2)
        `$EventContext.Scope.Own(`$Probe.Rendezvous)
      }
      `$EventContext.Registry.Register('http', 'offline', 'fixture-http')
      `$EventContext.Registry.Register('http', 'other', 'other-http')
      `$EventContext.Registry.Register('probe-script', 'default', '$ServiceScriptPath')
      if (`$EventContext.Preference.ProbeScenario -eq 'StartupFailure') {
        throw 'Expected coordinator startup failure.'
      }
    })
    `$Context.On('worker:before-forced-stop', {
      param(`$EventContext)
      `$Probe = `$EventContext.Storage['FrameworkProbe']
      if (`$Probe.Events.ContainsKey('before/Alpha')) {
        `$Probe.Events['alpha-open-at-forced-stop'] = [string]`$Probe.Resources['task/Alpha'].CanRead
      }
    })
    `$Context.On('runner:stopping', {
      param(`$EventContext)
      `$Probe = `$EventContext.Storage['FrameworkProbe']
      `$Probe.Events['stop'] = `$EventContext.StopReason
      `$Probe.Events['run-open-at-stop'] = [string]`$Probe.Resources['run'].CanRead
      `$Probe.Events['open-workers-at-stop'] = [string]@(`$Probe.Resources.GetEnumerator() | Where-Object { `$_.Key -like 'worker/*' -and `$_.Value.CanRead }).Count
      if (`$Probe.Resources.ContainsKey('task/Alpha')) {
        `$Probe.Events['alpha-open-at-stop'] = [string]`$Probe.Resources['task/Alpha'].CanRead
      }
      `$Probe.States = `$EventContext.TaskStates
    })
  }
}
"@
    Set-Content (Join-Path $Module 'Runtime.ps1') @'
@{
  Apply = {
    param($Context)
    $Context.On('worker:starting', {
      param($EventContext)
      $Probe = $EventContext.Storage['FrameworkProbe']
      if (-not [object]::ReferenceEquals($EventContext.Registry, $Probe.Registry)) { throw 'Worker received another registry.' }
      $Resource = [IO.MemoryStream]::new()
      $EventContext.Scope.Own($Resource)
      $Probe.Resources["worker/$($EventContext.WorkerId)"] = $Resource
    })
    $Context.On('task:before', {
      param($EventContext)
      $Probe = $EventContext.Storage['FrameworkProbe']
      if (-not [object]::ReferenceEquals($EventContext.Registry, $Probe.Registry)) { throw 'Task received another registry.' }
      $EventContext.Items.Scope = $EventContext.Scope
      $Resource = [IO.MemoryStream]::new()
      $EventContext.Scope.Own($Resource)
      $Probe.Resources["task/$($EventContext.TaskName)"] = $Resource
      $Probe.Events["before/$($EventContext.TaskName)"] = [string]$EventContext.WorkerId
      if ($EventContext.Preference.ProbeScenario -eq 'Timeout' -and $EventContext.TaskName -eq 'Alpha') {
        Start-Sleep -Seconds 30
      }
    })
    $Context.On('task:after', {
      param($EventContext)
      $Probe = $EventContext.Storage['FrameworkProbe']
      if (-not [object]::ReferenceEquals($EventContext.Scope, $EventContext.Items.Scope) -or
          -not $Probe.Resources["task/$($EventContext.TaskName)"].CanRead) { throw 'Task context changed before AfterTask.' }
      $Probe.Events["after/$($EventContext.TaskName)"] = if ($EventContext.InvocationError) { $EventContext.InvocationError.Exception.Message } else { 'ok' }
    })
    $Context.On('worker:stopping', {
      param($EventContext)
      $Probe = $EventContext.Storage['FrameworkProbe']
      if ($null -ne $Global:DumplingsSessionStorage['TaskScope']) {
        throw 'Task session state survived into worker cleanup.'
      }
      foreach ($Entry in $Probe.Events.GetEnumerator()) {
        if ($Entry.Key -like 'before/*' -and $Entry.Value -eq [string]$EventContext.WorkerId) {
          $Name = $Entry.Key.Substring('before/'.Length)
          if ($Probe.Resources["task/$Name"].CanRead -or $Probe.Resources["service/$($Name.ToLowerInvariant())"]?.CanRead) {
            throw "Task resources for $Name survived into worker cleanup."
          }
        }
      }
      $Probe.Events["worker-stop/$($EventContext.WorkerId)"] = [string]($Probe.Resources["worker/$($EventContext.WorkerId)"].CanRead -and $Probe.Resources['run'].CanRead)
    })
  }
}
'@

    $TaskNames = if ($Scenario -eq 'Timeout') { 'Alpha', 'Beta' } else { 'Alpha', 'Beta', 'ZCustom' }
    foreach ($Name in $TaskNames) {
      $TaskPath = New-Item (Join-Path $Root 'Tasks' $Name) -ItemType Directory -Force
      $Config = 'Type: FrameworkProbeTask'
      if ($Scenario -eq 'Timeout' -and $Name -eq 'Beta') { $Config += "`nDependsOn: Alpha" }
      if ($Name -eq 'ZCustom') {
        $Script = @'
param($Context)
$Global:DumplingsStorage['FrameworkProbe'].Events['custom'] = 'ran'
$Context.Result = 'custom-script'
'@
      } else {
        $Channel = $Name.ToLowerInvariant()
        $Config += "`nChannel: $Channel"
        $Script = @"
param(`$Context)
`$Probe = `$Global:DumplingsStorage['FrameworkProbe']
`$SvcScript = `$Probe.Registry.Resolve('probe-script', 'default')
`$Http = `$Probe.Registry.Resolve('http', 'offline')
`$Context.Result = & `$SvcScript -Channel '$Channel' -HttpClient `$Http -Scope `$Global:DumplingsSessionStorage.TaskScope
"@
      }
      Set-Content (Join-Path $TaskPath 'Config.yaml') $Config
      Set-Content (Join-Path $TaskPath 'Script.ps1') $Script
    }
    Set-Content (Join-Path $Root 'RunProbe.ps1') @'
param($Runner, [int]$Workers, [bool]$PassThru, [switch]$DeferJobRemoval)
$ErrorActionPreference = 'Stop'
$Tasks = @()
$Failure = $null
$DeferredJobs = [Collections.Generic.List[object]]::new()
if ($DeferJobRemoval) {
  # Keep the timed-out worker blocked through RunnerStopping to isolate the coordinator fallback.
  function Remove-Job {
    [CmdletBinding()]
    param([Parameter(ValueFromPipeline)]$Job, [switch]$Force)
    process { $DeferredJobs.Add($Job) }
  }
}
try { $Tasks = @(& $Runner -ThrottleLimit $Workers -PassThru:$PassThru) }
catch { $Failure = $_.Exception.Message }
finally { $DeferredJobs | Microsoft.PowerShell.Core\Remove-Job -Force }
$Probe = $Global:DumplingsStorage['FrameworkProbe']
$BeforeCallerDisposal = @{}
foreach ($Entry in $Probe.Resources.GetEnumerator()) { $BeforeCallerDisposal[$Entry.Key] = $Entry.Value.CanRead }
$Results = @($Tasks | Select-Object Name, Result, InvocationSucceeded)
$StillOpen = @($Probe.Resources.GetEnumerator() | Where-Object { $_.Value.CanRead } | ForEach-Object Key)
@{
  Failure = $Failure; Events = $Probe.Events; States = $Probe.States; Tasks = $Results
  BeforeCallerDisposal = $BeforeCallerDisposal; StillOpen = $StillOpen
} | ConvertTo-Json -Depth 5 | Set-Content result.json
'@
  }

  function Invoke-FrameworkRunnerFixture {
    param ([string]$Scenario, [int]$Workers, [bool]$PassThru)
    $Root = (New-Item (Join-Path $TestDrive ([guid]::NewGuid())) -ItemType Directory).FullName
    Initialize-FrameworkRunnerFixture $Root $Scenario
    $Runner = (Join-Path $CoreRoot 'Index.ps1').Replace("'", "''")
    $Command = "& .\RunProbe.ps1 '$Runner' $Workers `$$PassThru"
    if ($Scenario -eq 'Timeout') { $Command += ' -DeferJobRemoval' }
    Invoke-IsolatedRunnerProcess $Root $Command
    $Result = Get-Content (Join-Path $Root 'result.json') -Raw | ConvertFrom-Json -AsHashtable
    $Result.Log = Get-Content (Join-Path $Root 'runner.log') -Raw
    $Result
  }
}

Describe 'Isolated runner integration' {
  It 'runs dependency-ready tasks in <Workers> workers with detached output and timings' -ForEach @(@{ Workers = 1 }, @{ Workers = 4 }) {
    $Root = New-Item (Join-Path $TestDrive ([guid]::NewGuid())) -ItemType Directory
    $Tasks = Invoke-TestRunner $Root $Workers
    $Tasks.Count | Should -Be 3
    $Provider = $Tasks | Where-Object Name -EQ '#Provider'
    $Consumer = $Tasks | Where-Object Name -EQ AConsumer
    $Consumer.Started | Should -BeGreaterOrEqual $Provider.Finished
    if ($Workers -gt 1) {
      ($Tasks | Where-Object Name -EQ ZIndependent).Started | Should -BeLessThan $Provider.Finished
    }
    $Performance = Get-Content (Join-Path $Root 'Outputs' 'performance.json') -Raw | ConvertFrom-Json
    ($Performance.Stages | Where-Object Stage -EQ TaskExecution).Count | Should -Be 3
  }

  It 'blocks a dependent after a hook fails while independent tasks still finish' {
    $Root = New-Item (Join-Path $TestDrive ([guid]::NewGuid())) -ItemType Directory
    $Tasks = Invoke-TestRunner $Root 4 'param($Context) if ($Context.TaskName -eq "#Provider") { throw "Expected failure" }'
    $Tasks.Count | Should -Be 2
    ($Tasks | Where-Object Name -EQ ZIndependent).InvocationSucceeded | Should -BeTrue
    ($Tasks | Where-Object Name -EQ '#Provider').InvocationSucceeded | Should -BeFalse
  }

  It 'settles all tasks and runs cleanup after worker startup fails' {
    $Root = New-Item (Join-Path $TestDrive ([guid]::NewGuid())) -ItemType Directory
    $null = Invoke-TestRunner -Root $Root -Workers 4 -WorkerStarting 'throw "Expected startup failure"'
    $States = Get-Content (Join-Path $Root 'Outputs' 'states.json') -Raw | ConvertFrom-Json -AsHashtable
    @($States.Values | Where-Object { $_ -in 'Pending', 'Running' }).Count | Should -Be 0
    Test-Path (Join-Path $Root 'Outputs' 'performance.json') | Should -BeTrue
  }

  It 'cancels timed-out workers without leaving blocked descendants waiting' {
    $Root = New-Item (Join-Path $TestDrive ([guid]::NewGuid())) -ItemType Directory
    $null = Invoke-TestRunner -Root $Root -Workers 4 -Timeout 1 -BeforeTask 'param($Context) if ($Context.TaskName -eq "#Provider") { Start-Sleep -Seconds 10 }'
    $States = Get-Content (Join-Path $Root 'Outputs' 'states.json') -Raw | ConvertFrom-Json -AsHashtable
    @($States.Values | Where-Object { $_ -in 'Pending', 'Running' }).Count | Should -Be 0
    $States.AConsumer | Should -Be 'Blocked'
  }

  It 'settles dependencies and runs final cleanup when the coordinator pipeline is interrupted' {
    $Root = New-Item (Join-Path $TestDrive ([guid]::NewGuid())) -ItemType Directory
    $null = Invoke-TestRunner -Root $Root -Workers 4 -Interrupt -BeforeTask 'param($Context) Set-Content (Join-Path $Context.OutputPath "ready.txt") "ready"; Start-Sleep -Seconds 10'
    $States = Get-Content (Join-Path $Root 'Outputs' 'states.json') -Raw | ConvertFrom-Json -AsHashtable
    @($States.Values | Where-Object { $_ -in 'Pending', 'Running' }).Count | Should -Be 0
    (Get-Content (Join-Path $Root 'Outputs' 'reason.txt')).Trim() | Should -Be 'Interrupted'
  }
}

Describe 'Framework runner integration' {
  It 'isolates shared source invocations and cleans up with <Workers> workers and PassThru=<PassThru>' -ForEach @(
    @{ Workers = 1; PassThru = $false }
    @{ Workers = 1; PassThru = $true }
    @{ Workers = 2; PassThru = $false }
    @{ Workers = 2; PassThru = $true }
  ) {
    $Result = Invoke-FrameworkRunnerFixture -Scenario Valid -Workers $Workers -PassThru $PassThru
    $Result.Failure | Should -BeNullOrEmpty -Because $Result.Log

    $Events = $Result.Events
    @($Events.Keys -like 'import/*').Count | Should -Be $Workers
    @($Events.Keys -like 'service/*' | Sort-Object) | Should -Be @('service/alpha', 'service/beta')
    $Events['service/alpha'] | Should -Be 'fixture-http'
    $Events['service/beta'] | Should -Be 'fixture-http'
    @($Events['before/Alpha'], $Events['before/Beta'] | Sort-Object -Unique).Count | Should -Be $Workers
    $Events['custom'] | Should -Be 'ran'
    $Events['after/Alpha'] | Should -Match 'Expected alpha service failure'
    $Events['after/Beta'] | Should -Be 'ok'
    $Events['after/ZCustom'] | Should -Be 'ok'
    $Result.States.Alpha | Should -Be 'Failed'
    $Result.States.Beta | Should -Be 'Succeeded'
    $Result.States.ZCustom | Should -Be 'Succeeded'

    foreach ($Id in 0..($Workers - 1)) {
      $Events["worker-stop/$Id"] | Should -Be 'True'
    }
    $Events['stop'] | Should -Be 'Completed'
    $Events['run-open-at-stop'] | Should -Be 'True'
    $Events['open-workers-at-stop'] | Should -Be '0'
    foreach ($Name in 'Alpha', 'Beta', 'ZCustom') {
      # Provider tasks always return detached snapshots after Core disposes ArtifactOwner.
      $Result.BeforeCallerDisposal["model/$Name"] | Should -BeFalse
    }
    @($Result.BeforeCallerDisposal.GetEnumerator() | Where-Object { $_.Key -notlike 'model/*' -and $_.Value }).Count | Should -Be 0
    $Result.StillOpen | Should -BeNullOrEmpty

    if ($PassThru) {
      @($Result.Tasks).Count | Should -Be 3
      ($Result.Tasks | Where-Object Name -EQ Alpha).InvocationSucceeded | Should -BeFalse
      ($Result.Tasks | Where-Object Name -EQ Beta).Result | Should -Be 'fixture-http:beta'
      ($Result.Tasks | Where-Object Name -EQ ZCustom).Result | Should -Be 'custom-script'
    } else {
      $Result.Tasks | Should -BeNullOrEmpty
    }
  }

  It 'rejects startup failure without importing workers or leaking the run resource' {
    $Result = Invoke-FrameworkRunnerFixture -Scenario StartupFailure -Workers 2 -PassThru $false
    $Result.Failure | Should -Match 'Expected coordinator startup failure'
    $Result.Events['stop'] | Should -Be 'RunnerFailure'
    $Result.Events['run-open-at-stop'] | Should -Be 'True'
    @($Result.Events.Keys | Where-Object { $_ -like 'import/*' -or $_ -like 'service/*' -or $_ -eq 'custom' }).Count | Should -Be 0
    @($Result.BeforeCallerDisposal.Keys) | Should -Be @('run')
    $Result.BeforeCallerDisposal['run'] | Should -BeFalse
    $Result.StillOpen | Should -BeNullOrEmpty
  }

  It 'closes the timed-out task scope in the coordinator before RunnerStopping' {
    $Result = Invoke-FrameworkRunnerFixture -Scenario Timeout -Workers 2 -PassThru $false
    $Result.Failure | Should -BeNullOrEmpty -Because $Result.Log

    $Result.Events['stop'] | Should -Be 'Timeout'
    $Result.Events['alpha-open-at-forced-stop'] | Should -Be 'True'
    $Result.Events['alpha-open-at-stop'] | Should -Be 'False'
    $Result.Events['run-open-at-stop'] | Should -Be 'True'
    $Result.Events['before/Beta'] | Should -BeNullOrEmpty
    $Result.States.Beta | Should -Be 'Blocked'
    $Result.StillOpen | Should -BeNullOrEmpty
  }
}

Describe 'Installed plugin runner integration' {
  BeforeAll {
    function Initialize-PluginRunnerFixture {
      param([string]$Root)

      $Stage = Join-Path $Root 'Stage [offline]'
      $Modules = Join-Path $Stage 'Plugins'
      $null = [IO.Directory]::CreateDirectory((Join-Path $Modules 'Z.Host'))
      $null = [IO.Directory]::CreateDirectory((Join-Path $Modules 'A.Host'))
      $null = [IO.Directory]::CreateDirectory((Join-Path $Modules 'Z.Dependency'))
      $null = [IO.Directory]::CreateDirectory((Join-Path $Modules 'A.Task'))
      Set-RunnerFixtureDescriptor -Directory (Join-Path $Modules 'Z.Host') -Runtime -Activation 'Host' -NoInitialize
      Set-RunnerFixtureDescriptor -Directory (Join-Path $Modules 'A.Host') -Dependencies "@('Z.Host')" -Runtime -Activation 'Host' -NoInitialize
      Set-RunnerFixtureDescriptor -Directory (Join-Path $Modules 'Z.Dependency') -Modules "@('Probe.psm1')" -Runtime
      Set-RunnerFixtureDescriptor -Directory (Join-Path $Modules 'A.Task') -Dependencies "@('Z.Dependency')" -Runtime
      Set-Content -LiteralPath (Join-Path $Root 'Runner.yaml') "- { id: installed, name: 'core:plugin-store', config: { path: 'Stage [offline]' } }`n- { name: Z.Host }`n- { name: A.Host }`n- { name: Z.Dependency }`n- { name: A.Task }"
      Set-Content -LiteralPath (Join-Path $Stage 'Import-Plugins.ps1') 'throw "Unexpected store importer"'
      Set-Content -LiteralPath (Join-Path $Modules 'Z.Host' 'Runtime.ps1') @'
@{
  Provides = @('fixture.host-base')
  Apply = {
    param($Context)
    $Context.Provide('fixture.host-base', 'ready')
    $Context.On('runner:starting', { param($EventContext) Add-Content -LiteralPath (Join-Path $EventContext.OutputPath 'coordinator.txt') 'RunnerStarting/Z.Dependency' })
    $Context.On('runner:stopping', { param($EventContext) Add-Content -LiteralPath (Join-Path $EventContext.OutputPath 'coordinator.txt') 'RunnerStopping/Z.Dependency' })
  }
}
'@
      Set-Content -LiteralPath (Join-Path $Modules 'A.Host' 'Runtime.ps1') @'
@{
  Requires = @{ 'fixture.host-base' = $null }
  Apply = {
    param($Context)
    $Context.On('runner:starting', { param($EventContext) Add-Content -LiteralPath (Join-Path $EventContext.OutputPath 'coordinator.txt') 'RunnerStarting/A.Task' })
    $Context.On('runner:stopping', { param($EventContext) Add-Content -LiteralPath (Join-Path $EventContext.OutputPath 'coordinator.txt') 'RunnerStopping/A.Task' })
  }
}
'@
      Set-Content -LiteralPath (Join-Path $Modules 'Z.Dependency' 'Initialize.ps1') @'
if (!(Get-Command 'Synchronization\Use-Mutex' -ListImported -ErrorAction SilentlyContinue)) {
  throw 'Core synchronization was not available before plugin initialization.'
}
if ((Get-StageProbeValue) -cne 'staged dependency') { throw 'Declared module was not imported before Initialize.' }
Add-Content -LiteralPath (Join-Path $Global:DumplingsOutput ($Global:DumplingsLogIdentifier[0] + '.txt')) 'Import/Z.Dependency'
'@
      Set-Content -LiteralPath (Join-Path $Modules 'Z.Dependency' 'Probe.psm1') @'
function Get-StageProbeValue { 'staged dependency' }
Export-ModuleMember -Function Get-StageProbeValue
'@
      Set-Content -LiteralPath (Join-Path $Modules 'Z.Dependency' 'Runtime.ps1') @'
@{
  Provides = @('fixture.dep')
  Apply = {
    param($Context)
    $Context.Provide('fixture.dep', 'ready')
    $Context.On('worker:starting', {
      param($EventContext)
      if ($EventContext.PluginRegistry.Resolve('fixture.stage', 'A.Task') -cne 'test-stage') { throw 'Hook is missing the fixture capability.' }
      Add-Content -LiteralPath (Join-Path $EventContext.OutputPath "$($EventContext.WorkerName).txt") 'WorkerStarting/Z.Dependency'
    })
    $Context.On('task:before', {
      param($EventContext)
      if ($EventContext.PluginRegistry.Resolve('fixture.stage', 'A.Task') -cne 'test-stage') { throw 'Hook is missing the fixture capability.' }
      Add-Content -LiteralPath (Join-Path $EventContext.OutputPath "$($EventContext.WorkerName).txt") 'BeforeTask/Z.Dependency'
    })
    $Context.On('task:after', {
      param($EventContext)
      Add-Content -LiteralPath (Join-Path $EventContext.OutputPath "$($EventContext.WorkerName).txt") 'AfterTask/Z.Dependency'
    })
    $Context.On('worker:stopping', {
      param($EventContext)
      Add-Content -LiteralPath (Join-Path $EventContext.OutputPath "$($EventContext.WorkerName).txt") 'WorkerStopping/Z.Dependency'
    })
  }
}
'@
      Set-Content -LiteralPath (Join-Path $Modules 'A.Task' 'Runtime.ps1') @'
@{
  Requires = @{ 'fixture.dep' = $null }
  Provides = @('fixture.stage')
  Apply = {
    param($Context)
    Add-Content -LiteralPath (Join-Path $Global:DumplingsOutput ($Global:DumplingsLogIdentifier[0] + '.txt')) 'Apply/A.Task'
    $Context.Provide('fixture.stage', 'test-stage')
    $Context.On('worker:starting', {
      param($EventContext)
      if ($EventContext.PluginRegistry.Resolve('fixture.stage', 'A.Task') -cne 'test-stage') { throw 'Hook is missing the fixture capability.' }
      Add-Content -LiteralPath (Join-Path $EventContext.OutputPath "$($EventContext.WorkerName).txt") 'WorkerStarting/A.Task'
    })
    $Context.On('task:before', {
      param($EventContext)
      if ($EventContext.PluginRegistry.Resolve('fixture.stage', 'A.Task') -cne 'test-stage') { throw 'Hook is missing the fixture capability.' }
      Add-Content -LiteralPath (Join-Path $EventContext.OutputPath "$($EventContext.WorkerName).txt") 'BeforeTask/A.Task'
    })
    $Context.On('task:after', {
      param($EventContext)
      Add-Content -LiteralPath (Join-Path $EventContext.OutputPath "$($EventContext.WorkerName).txt") 'AfterTask/A.Task'
    })
    $Context.On('worker:stopping', {
      param($EventContext)
      Add-Content -LiteralPath (Join-Path $EventContext.OutputPath "$($EventContext.WorkerName).txt") 'WorkerStopping/A.Task'
    })
  }
}
'@
      Set-Content -LiteralPath (Join-Path $Modules 'A.Task' 'Initialize.ps1') @'
if ((Get-StageProbeValue) -cne 'staged dependency') { throw 'Dependency was not imported first.' }
Add-Content -LiteralPath (Join-Path $Global:DumplingsOutput ($Global:DumplingsLogIdentifier[0] + '.txt')) 'Import/A.Task'
if (Get-Command Register-DumplingsTaskProvider -ErrorAction Ignore) {
  Register-DumplingsTaskProvider -Name StageProbeTask -Create {
    param([Collections.IDictionary]$Properties)
    @{
      Name                = $Properties.Name
      Path                = $Properties.Path
      Config              = $Properties.Config
      ScriptPath          = Join-Path $Properties.Path 'Script.ps1'
      InvocationSucceeded = $false
      InvocationSkipped   = $false
      Result              = $null
    }
  } -Snapshot {
    param($Task)
    @{ Result = $Task.Result }
  }
}
'@

      # A legacy copy and unlisted or nested staged hooks must never run.
      foreach ($PoisonedModule in (Join-Path $Root 'Modules' 'Legacy'), (Join-Path $Modules 'Unlisted'), (Join-Path $Modules 'A.Task' 'Nested')) {
        $null = [IO.Directory]::CreateDirectory((Join-Path $PoisonedModule 'Hooks'))
        Set-Content -LiteralPath (Join-Path $PoisonedModule 'Index.ps1') 'throw "Unexpected module index"'
        Set-Content -LiteralPath (Join-Path $PoisonedModule 'Hooks' 'RunnerStarting.ps1') 'throw "Unexpected lifecycle hook"'
      }

      $TaskPath = Join-Path $Root 'Tasks' 'Offline'
      $null = [IO.Directory]::CreateDirectory($TaskPath)
      Set-Content -LiteralPath (Join-Path $TaskPath 'Config.yaml') 'Type: StageProbeTask'
      Set-Content -LiteralPath (Join-Path $TaskPath 'Script.ps1') @'
param($Context)
Add-Content -LiteralPath (Join-Path $Global:DumplingsOutput ($Global:DumplingsLogIdentifier[0] + '.txt')) 'Invoke'
if ($Global:DumplingsSessionStorage.PluginRegistry.Resolve('fixture.stage', 'A.Task') -cne 'test-stage') {
  throw 'Task is missing the fixture capability.'
}
if ($Global:DumplingsPreference['FailProbe']) { throw 'Expected staged task failure.' }
$Context.Result = Get-StageProbeValue
'@
      $Stage
    }
  }

  BeforeEach {
    $Root = (New-Item (Join-Path $TestDrive ([guid]::NewGuid())) -ItemType Directory).FullName
    $Stage = Initialize-PluginRunnerFixture $Root
    $Script:PluginRunner = (Join-Path $CoreRoot 'Index.ps1').Replace("'", "''")
  }

  It 'runs the installed task and ordered lifecycle with workers=<Workers>, task failure=<FailTask>' -ForEach @(
    @{ Workers = 1; FailTask = $false }
    @{ Workers = 2; FailTask = $false }
    @{ Workers = 2; FailTask = $true }
  ) {
    $Command = "`$Tasks = @(& '$Script:PluginRunner' -PresetPath Runner.yaml -ThrottleLimit $Workers -PassThru"
    if ($FailTask) { $Command += ' -FailProbe' }
    $Command += @'
)
if (Get-Command Get-StageProbeValue -ErrorAction SilentlyContinue) { throw 'Staged worker module leaked after shutdown.' }
ConvertTo-Json -InputObject $Tasks | Set-Content result.json
'@
    Invoke-IsolatedRunnerProcess $Root $Command

    $Tasks = @(Get-Content -LiteralPath (Join-Path $Root 'result.json') -Raw | ConvertFrom-Json)
    $Tasks.Count | Should -Be 1
    $Tasks[0].InvocationSucceeded | Should -Be (-not $FailTask)
    if (-not $FailTask) { $Tasks[0].Result | Should -BeExactly 'staged dependency' }
    $OutputPath = Join-Path $Root 'Outputs'
    Get-Content -LiteralPath (Join-Path $OutputPath 'coordinator.txt') | Should -Be @(
      'RunnerStarting/Z.Dependency', 'RunnerStarting/A.Task', 'RunnerStopping/A.Task', 'RunnerStopping/Z.Dependency'
    )

    $TaskTraces = 0
    foreach ($Id in 0..($Workers - 1)) {
      $Trace = Get-Content -LiteralPath (Join-Path $OutputPath "DumplingsWok$Id.txt")
      $Expected = @('Import/Z.Dependency', 'Import/A.Task', 'Apply/A.Task', 'WorkerStarting/Z.Dependency', 'WorkerStarting/A.Task')
      if ($Trace -contains 'Invoke') {
        $TaskTraces++
        $Expected += 'BeforeTask/Z.Dependency', 'BeforeTask/A.Task', 'Invoke', 'AfterTask/A.Task', 'AfterTask/Z.Dependency'
      }
      $Expected += 'WorkerStopping/A.Task', 'WorkerStopping/Z.Dependency'
      $Trace | Should -Be $Expected
    }
    $TaskTraces | Should -Be 1
  }

  It 'unloads a staged module before its dependency when both have the same name' {
    # PowerShell treats brackets in a RequiredModules path as wildcards.
    Rename-Item -LiteralPath $Stage -NewName 'Stage modules'
    $Stage = Join-Path $Root 'Stage modules'
    Set-Content -LiteralPath (Join-Path $Root 'Runner.yaml') "- { id: installed, name: 'core:plugin-store', config: { path: 'Stage modules' } }`n- { name: Z.Dependency }`n- { name: A.Task }"
    $Dependency = [IO.Directory]::CreateDirectory((Join-Path $Stage 'Plugins/Z.Dependency/Shared')).FullName
    $Consumer = [IO.Directory]::CreateDirectory((Join-Path $Stage 'Plugins/A.Task/Shared')).FullName
    $DependencyManifest = Join-Path $Dependency 'Shared.psd1'
    $ConsumerManifest = Join-Path $Consumer 'Shared.psd1'
    $OnRemove = @'
$ExecutionContext.SessionState.Module.OnRemove = {
  param($Module)
  Add-Content -LiteralPath (Join-Path $Global:DumplingsOutput 'unload.txt') -Value $Module.Version.ToString()
}
'@
    Set-Content -LiteralPath (Join-Path $Dependency 'Shared.psm1') $OnRemove
    Set-Content -LiteralPath (Join-Path $Consumer 'Shared.psm1') $OnRemove
    Set-Content -LiteralPath $DependencyManifest "@{ RootModule = 'Shared.psm1'; ModuleVersion = '1.0.0' }"
    Set-Content -LiteralPath $ConsumerManifest "@{ RootModule = 'Shared.psm1'; ModuleVersion = '2.0.0'; RequiredModules = @('$($DependencyManifest.Replace("'", "''"))') }"
    Add-Content -LiteralPath (Join-Path $Stage 'Plugins/A.Task/Initialize.ps1') @'
Import-Module (Join-Path $PSScriptRoot 'Shared/Shared.psd1') -Global -ErrorAction Stop
if (@(Get-Module -Name Shared).Count -ne 2) { throw 'Expected both versions of Shared to load.' }
'@

    $Command = @"
`$Tasks = @(& '$Script:PluginRunner' -PresetPath Runner.yaml -ThrottleLimit 1 -PassThru)
if (`$Tasks.Count -ne 1 -or !`$Tasks[0].InvocationSucceeded) { throw 'The staged task did not succeed.' }
if (Get-Module -Name Shared) { throw 'A version of Shared leaked after shutdown.' }
"@
    Invoke-IsolatedRunnerProcess $Root $Command
    Get-Content -LiteralPath (Join-Path $Root 'Outputs/unload.txt') | Should -Be @('2.0.0', '1.0.0')
  }

  It 'rejects <Scenario> before starting workers or touching the output directory' -ForEach @(
    @{ Scenario = 'missing preset'; Diagnostic = 'Runner\.yaml' }
    @{ Scenario = 'missing plugin descriptor'; Diagnostic = 'A\.Task' }
    @{ Scenario = 'renamed plugin directory'; Diagnostic = 'Plugin ID does not match its directory' }
    @{ Scenario = 'missing initializer'; Diagnostic = 'A\.Task.*Initialize' }
    @{ Scenario = 'escaping module path'; Diagnostic = 'Invalid plugin-relative path' }
    @{ Scenario = 'dependency cycle'; Diagnostic = 'cycle' }
  ) {
    $TaskOwner = Join-Path $Stage 'Plugins/A.Task'
    $DependencyOwner = Join-Path $Stage 'Plugins/Z.Dependency'
    switch ($Scenario) {
      'missing preset' { Remove-Item -LiteralPath (Join-Path $Root 'Runner.yaml') }
      'missing plugin descriptor' { Remove-Item -LiteralPath (Join-Path $TaskOwner 'Plugin.psd1') }
      'renamed plugin directory' { Rename-Item -LiteralPath $TaskOwner -NewName 'Renamed' }
      'missing initializer' { Remove-Item -LiteralPath (Join-Path $TaskOwner 'Initialize.ps1') }
      'escaping module path' {
        Set-RunnerFixtureDescriptor -Directory $TaskOwner -Modules "@('../Outside.psm1')"
      }
      'dependency cycle' {
        Set-RunnerFixtureDescriptor -Directory $DependencyOwner -Dependencies "@('A.Task')"
      }
    }
    $Command = @"
function global:Start-ThreadJob { Set-Content worker-started.txt 'yes'; throw 'Unexpected worker startup' }
try { & '$Script:PluginRunner' -PresetPath Runner.yaml -ThrottleLimit 2 }
catch { `$_.Exception.Message | Set-Content stage-error.txt }
"@
    Invoke-IsolatedRunnerProcess $Root $Command
    Get-Content -LiteralPath (Join-Path $Root 'stage-error.txt') -Raw | Should -Match $Diagnostic
    Test-Path -LiteralPath (Join-Path $Root 'worker-started.txt') | Should -BeFalse
    Test-Path -LiteralPath (Join-Path $Root 'Outputs') | Should -BeFalse
  }
}
