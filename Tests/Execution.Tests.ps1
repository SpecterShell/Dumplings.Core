BeforeAll {
  Import-Module (Join-Path $PSScriptRoot '..' 'Libraries' 'Execution.psm1') -Force
  function New-TestScheduler {
    param ([Collections.IDictionary]$Dependencies)
    New-DumplingsTaskScheduler ([pscustomobject]@{ TaskNames = [string[]]$Dependencies.Keys; Dependencies = $Dependencies })
  }
}

Describe 'Dependency-ready task scheduling' {
  It 'does not allocate a dependency-blocked task to an idle worker' {
    $Scheduler = New-TestScheduler ([ordered]@{ Provider = @(); Consumer = @('Provider'); Independent = @() })
    $Scheduler.Acquire('one') | Should -Be Provider
    $Scheduler.Acquire('two') | Should -Be Independent
    $Scheduler.Complete('two', 'Independent', 'Succeeded') | Should -BeTrue
    $Scheduler.Complete('one', 'Provider', 'Succeeded') | Should -BeTrue
    $Scheduler.Acquire('two') | Should -Be Consumer
    $Scheduler.Complete('two', 'Consumer', 'Succeeded') | Should -BeTrue
    $Scheduler.Acquire('one') | Should -BeNullOrEmpty
    $Scheduler.CompletedCount | Should -Be 3
  }

  It 'releases a diamond only after both dependencies succeed and completes once' {
    $Scheduler = New-TestScheduler ([ordered]@{ A = @(); B = @('A'); C = @('A'); D = @('B', 'C') })
    $Scheduler.Acquire('one') | Should -Be A
    $null = $Scheduler.Complete('one', 'A', 'Succeeded')
    $Scheduler.Acquire('one') | Should -Be B
    $Scheduler.Acquire('two') | Should -Be C
    $null = $Scheduler.Complete('one', 'B', 'Succeeded')
    $Scheduler.States.D | Should -Be Pending
    $Scheduler.Complete('one', 'B', 'Succeeded') | Should -BeFalse
    $null = $Scheduler.Complete('two', 'C', 'Succeeded')
    $Scheduler.Acquire('one') | Should -Be D
  }

  It 'blocks descendants on <Outcome> without blocking unrelated tasks' -ForEach @(@{ Outcome = 'Failed' }, @{ Outcome = 'Skipped' }) {
    $Scheduler = New-TestScheduler ([ordered]@{ A = @(); B = @('A'); C = @('B'); D = @() })
    $Scheduler.Acquire('one') | Should -Be A
    $null = $Scheduler.Complete('one', 'A', $Outcome)
    $Scheduler.States.B | Should -Be Blocked
    $Scheduler.States.C | Should -Be Blocked
    $Scheduler.Acquire('one') | Should -Be D
    $Scheduler.CompletedCount | Should -Be 3
  }

  It 'releases work after a worker failure and rejects stale completion' {
    $Scheduler = New-TestScheduler ([ordered]@{ A = @(); B = @('A'); C = @() })
    $Scheduler.Acquire('one') | Should -Be A
    $Scheduler.FailWorker('one')
    $Scheduler.Acquire('one') | Should -Be C
    $Scheduler.Complete('one', 'A', 'Succeeded') | Should -BeFalse
    $Scheduler.States.C | Should -Be Running
    $Scheduler.Cancel()
    $Scheduler.Cancel()
    $Scheduler.CompletedCount | Should -Be 3
    $Scheduler.Acquire('two') | Should -BeNullOrEmpty
  }

  It 'wakes waiting thread jobs on completion and cancellation' {
    $Scheduler = New-TestScheduler ([ordered]@{ A = @(); B = @('A') })
    $null = $Scheduler.Acquire('one')
    $Job = Start-ThreadJob { param($Scheduler) $Scheduler.Acquire('two') } -ArgumentList $Scheduler
    try {
      $null = $Scheduler.Complete('one', 'A', 'Succeeded')
      $Job | Wait-Job -Timeout 10 | Receive-Job | Should -Be B
    } finally { $Scheduler.Cancel(); $Job | Remove-Job -Force }
  }

  It 'rejects cycles and supports empty plans' {
    { New-TestScheduler ([ordered]@{ A = @('B'); B = @('A') }) } | Should -Throw '*cycle*'
    (New-TestScheduler ([ordered]@{})).Acquire('one') | Should -BeNullOrEmpty
  }
}

Describe 'Execution context and measurement contracts' {
  It 'copies configurations without sharing nested mutable values' {
    $Original = [ordered]@{ Nested = [ordered]@{ Null = $null; Empty = @(); Enabled = $false }; List = @('one'); Date = [datetime]'2026-01-01' }
    $Copy = Copy-DumplingsTaskConfiguration $Original
    $Copy.Nested.Enabled = $true
    $Copy.List[0] = 'two'
    $Original.Nested.Enabled | Should -BeFalse
    $Original.List[0] | Should -Be one
    Should -ActualValue $Copy.Nested.Empty -BeOfType ([object[]])
    $Copy.Nested.Contains('Null') | Should -BeTrue
    $Copy.Date | Should -Be $Original.Date
  }

  It 'exports only allowlisted stage aggregates' {
    $Recorder = New-DumplingsPerformanceRecorder
    $Recorder.Record('Planning', [Diagnostics.Stopwatch]::GetTimestamp())
    $Recorder.Record('Planning', [Diagnostics.Stopwatch]::GetTimestamp())
    { $Recorder.Record('https://example.invalid/token', 0) } | Should -Throw
    $Path = Join-Path $TestDrive 'performance.json'
    Export-DumplingsPerformance $Recorder $Path
    $Result = Get-Content $Path -Raw | ConvertFrom-Json
    $Result.Stages[0].Stage | Should -Be Planning
    $Result.Stages[0].Count | Should -Be 2
    $Result.PeakWorkingSetBytes | Should -BeGreaterThan 0
  }
}
