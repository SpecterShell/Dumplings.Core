BeforeAll {
  $CoreRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
  function Invoke-TestRunner {
    param ([string]$Root, [int]$Workers = 1, [string]$BeforeTask = '', [int]$Timeout = 20, [string]$WorkerStarting = '', [switch]$Interrupt)
    $null = New-Item (Join-Path $Root 'Modules' 'Probe' 'Hooks') -ItemType Directory -Force
    Set-Content (Join-Path $Root 'Preference.yaml') "Timeout: $Timeout"
    Set-Content (Join-Path $Root 'Modules' 'Probe' 'Index.ps1') @'
class ProbeTask {
  [string]$Name
  [Collections.IDictionary]$Config
  [bool]$InvocationSucceeded = $false
  [bool]$InvocationSkipped = $false
  [long]$Started
  [long]$Finished
  ProbeTask([Collections.IDictionary]$Properties) { $this.Name = $Properties.Name; $this.Config = $Properties.Config }
  [void] Invoke() {
    $this.Started = [Diagnostics.Stopwatch]::GetTimestamp()
    Start-Sleep -Milliseconds ([int]$this.Config.Delay)
    $this.Finished = [Diagnostics.Stopwatch]::GetTimestamp()
    $this.InvocationSucceeded = $true
  }
  [void] Dispose() {}
}
'@
    if ($BeforeTask) { Set-Content (Join-Path $Root 'Modules' 'Probe' 'Hooks' 'BeforeTask.ps1') $BeforeTask }
    if ($WorkerStarting) { Set-Content (Join-Path $Root 'Modules' 'Probe' 'Hooks' 'WorkerStarting.ps1') $WorkerStarting }
    Set-Content (Join-Path $Root 'Modules' 'Probe' 'Hooks' 'RunnerStopping.ps1') 'param($Context) $Context.TaskStates | ConvertTo-Json | Set-Content (Join-Path $Context.OutputPath "states.json"); $Context.StopReason | Set-Content (Join-Path $Context.OutputPath "reason.txt")'
    foreach ($Name in '#Provider', 'AConsumer', 'ZIndependent') {
      $TaskPath = New-Item (Join-Path $Root 'Tasks' $Name) -ItemType Directory -Force
      $Content = "Type: ProbeTask`nDelay: $(if ($Name -eq '#Provider') { 1000 } else { 1 })"
      if ($Name -eq 'AConsumer') { $Content += "`nDependsOn: ['#Provider']" }
      Set-Content (Join-Path $TaskPath 'Config.yaml') $Content
      Set-Content (Join-Path $TaskPath 'Script.ps1') '# No external actions.'
    }
    $Runner = Join-Path $CoreRoot 'Index.ps1'
    $Command = "Set-Location '$($Root.Replace("'", "''"))'; & '$($Runner.Replace("'", "''"))' -ThrottleLimit $Workers -PassThru -MeasurePerformance | Select-Object Name, Started, Finished, InvocationSucceeded | ConvertTo-Json | Set-Content result.json"
    if ($Interrupt) {
      $ReadyPath = (Join-Path $Root 'Outputs' 'ready.txt').Replace("'", "''")
      $Command = '$Job = Start-ThreadJob -ScriptBlock { ' + $Command + ' }; try { $Deadline = [datetime]::UtcNow.AddSeconds(15); while (-not (Test-Path ''' + $ReadyPath + ''')) { if ([datetime]::UtcNow -ge $Deadline) { throw "Worker did not start" }; Start-Sleep -Milliseconds 50 }; Stop-Job $Job } finally { Remove-Job $Job -Force }'
    }
    & pwsh -NoProfile -NonInteractive -InputFormat Text -OutputFormat Text -EncodedCommand ([Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($Command))) *> (Join-Path $Root 'runner.log')
    if ($LASTEXITCODE) { throw (Get-Content (Join-Path $Root 'runner.log') -Raw) }
    if (Test-Path (Join-Path $Root 'result.json')) { @(Get-Content (Join-Path $Root 'result.json') -Raw | ConvertFrom-Json) }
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
