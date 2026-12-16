BeforeAll {
  Import-Module (Join-Path $PSScriptRoot '..' 'Libraries' 'Execution.psm1') -Force
  function New-TestScheduler {
    param ([Collections.IDictionary]$Dependencies)
    New-DumplingsTaskScheduler ([pscustomobject]@{ TaskNames = [string[]]$Dependencies.Keys; Dependencies = $Dependencies })
  }
}

Describe 'Detached task configuration' {
  It 'copies provider options even when a YAML key shadows the dictionary Keys property' {
    $Options = [ordered]@{ Keys = @('version'); Repository = 'example/package' }
    $Copy = Copy-DumplingsTaskConfiguration $Options
    $Copy.Repository | Should -BeExactly 'example/package'
    $Copy['Keys'][0] = 'changed'
    $Options['Keys'][0] | Should -BeExactly 'version'
  }

  It 'deep-copies PSCustomObject note graphs and decorated wrappers (including boxed scalars) without aliasing' {
    $Nested = [pscustomobject]@{ PSTypeName = 'Demo.Nested'; Version = 'original'; Items = @('a') }
    $Decorated = 'tag-val' | Add-Member -NotePropertyName Meta -NotePropertyValue ([ordered]@{ K = 1 }) -PassThru
    $DecoratedInt = (424242) | Add-Member -NotePropertyName Meta -NotePropertyValue ([ordered]@{ N = 10 }) -PassThru
    $RootObj = [pscustomobject]@{
      PSTypeName   = 'Demo.Root'
      Nested       = $Nested
      Decorated    = $Decorated
      DecoratedInt = $DecoratedInt
    }

    $Copy = Copy-DumplingsTaskConfiguration $RootObj
    [object]::ReferenceEquals($RootObj, $Copy) | Should -BeFalse
    [object]::ReferenceEquals($RootObj.Nested, $Copy.Nested) | Should -BeFalse
    $Copy.PSObject.TypeNames[0] | Should -BeExactly 'Demo.Root'
    $Copy.Nested.PSObject.TypeNames[0] | Should -BeExactly 'Demo.Nested'

    $Nested.Version = 'mutated'
    $Nested.Items[0] = 'z'
    $Decorated.Meta.K = 99
    $DecoratedInt.Meta.N = 999

    $Copy.Nested.Version | Should -BeExactly 'original'
    $Copy.Nested.Items[0] | Should -BeExactly 'a'
    $Copy.Decorated.Meta.K | Should -Be 1
    $Copy.DecoratedInt.Meta.N | Should -Be 10
  }

  It 'validates detached payloads strictly without invoking script getters and permits acyclic shared references' {
    $Shared = [pscustomobject]@{ Label = 'shared' }
    $Acyclic = [ordered]@{
      Left      = $Shared
      Right     = $Shared
      Empty     = @()
      Singleton = @('only')
    }
    $Copy = Copy-DumplingsDetachedPayload -Value $Acyclic -RootPath 'Data'
    $Copy.Left.Label = 'changed-left'
    $Copy.Right.Label | Should -BeExactly 'shared'
    Should -ActualValue $Copy.Empty -BeOfType ([object[]])
    $Copy.Empty.Count | Should -Be 0
    Should -ActualValue $Copy.Singleton -BeOfType ([object[]])
    $Copy.Singleton.Count | Should -Be 1

    # Cycles rejected
    $Cyclic = [ordered]@{}
    $Cyclic['Self'] = $Cyclic
    { Copy-DumplingsDetachedPayload -Value $Cyclic -RootPath 'Data' } | Should -Throw '*Circular reference*Data.Self*'

    # Depth limit enforced
    $Deep = [ordered]@{ L1 = [ordered]@{ L2 = [ordered]@{ L3 = 'x' } } }
    { Copy-DumplingsDetachedPayload -Value $Deep -RootPath 'Data' -MaxDepth 2 } | Should -Throw '*Data.L1.L2.L3*maximum nesting depth*'

    # Case-sensitive key collision rejected
    $CaseMap = [Collections.Specialized.OrderedDictionary]::new([StringComparer]::Ordinal)
    $CaseMap['key'] = 1
    $CaseMap['KEY'] = 2
    { Copy-DumplingsDetachedPayload -Value $CaseMap -RootPath 'Data' } | Should -Throw '*collide case-insensitively*'

    # Decorated wrapper rejected
    $Decorated = 'scalar' | Add-Member -NotePropertyName Tag -NotePropertyValue 1 -PassThru
    { Copy-DumplingsDetachedPayload -Value $Decorated -RootPath 'Data' } | Should -Throw '*unsupported decorated member*Tag*'

    # ScriptProperty & AliasProperty rejected WITHOUT invoking getter
    $Script:GetterRan = $false
    $WithScript = [pscustomobject]@{ Ok = 1 }
    $WithScript | Add-Member -MemberType ScriptProperty -Name Secret -Value { $Script:GetterRan = $true; 'boom' }
    { Copy-DumplingsDetachedPayload -Value $WithScript -RootPath 'Data' } | Should -Throw '*unsupported member*Secret*ScriptProperty*'
    $Script:GetterRan | Should -BeFalse

    $WithAlias = [pscustomobject]@{ Ok = 1 }
    $WithAlias | Add-Member -MemberType AliasProperty -Name OkAlias -Value 'Ok'
    { Copy-DumplingsDetachedPayload -Value $WithAlias -RootPath 'Data' } | Should -Throw '*unsupported member*OkAlias*AliasProperty*'

    # Custom PSTypeName is stripped on strict wire-safe clones so ETS type-data script getters cannot run on CLIXML
    $TypedObj = [pscustomobject]@{ PSTypeName = 'Demo.CustomEtsType'; Field = 'ok' }
    $StrictObj = Copy-DumplingsDetachedPayload -Value $TypedObj -RootPath 'Data'
    $StrictObj.Field | Should -BeExactly 'ok'
    $StrictObj.PSObject.TypeNames | Should -Not -Contain 'Demo.CustomEtsType'

    # Unsupported collections & wire-unsafe scalars rejected with field path & type
    $HashSet = [Collections.Generic.HashSet[string]]@('a')
    { Copy-DumplingsDetachedPayload -Value @{ Bag = $HashSet } -RootPath 'Data' } | Should -Throw '*Data.Bag*HashSet*'
    $Queue = [Collections.Generic.Queue[string]]::new()
    { Copy-DumplingsDetachedPayload -Value @{ Q = $Queue } -RootPath 'Data' } | Should -Throw '*Data.Q*Queue*'
    { Copy-DumplingsDetachedPayload -Value @{ Ts = [DateTimeOffset]::UtcNow } -RootPath 'Data' } | Should -Throw '*Data.Ts*DateTimeOffset*'
    { Copy-DumplingsDetachedPayload -Value @{ Fn = { 1 } } -RootPath 'Data' } | Should -Throw '*Data.Fn*ScriptBlock*'
  }

  It 'rejects invalid dynamic payloads in Add-DumplingsTask before invoking TaskSpawner' {
    $SpawnerCalls = [Collections.Generic.List[object]]::new()
    $PrevSession = Get-Variable -Name DumplingsSessionStorage -Scope Global -ValueOnly -ErrorAction Ignore
    $Global:DumplingsSessionStorage = [ordered]@{
      TaskSpawner = { param($d) $SpawnerCalls.Add($d) }.GetNewClosure()
    }
    try {
      $Bad = [pscustomobject]@{ Name = 'bad' }
      $Script:AddTaskGetterRan = $false
      $Bad | Add-Member -MemberType ScriptProperty -Name Evil -Value { $Script:AddTaskGetterRan = $true; 1 }
      { Add-DumplingsTask -Name 'BadChild' -Type 'Demo' -Data $Bad -ScriptBlock { param($Context) } } | Should -Throw '*unsupported member*Evil*'
      $SpawnerCalls.Count | Should -Be 0
      $Script:AddTaskGetterRan | Should -BeFalse
    } finally {
      if ($null -ne $PrevSession) { $Global:DumplingsSessionStorage = $PrevSession }
      else { Remove-Variable -Name DumplingsSessionStorage -Scope Global -ErrorAction Ignore }
    }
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

  It 'reports the active task only for workers currently executing work' {
    $Scheduler = New-TestScheduler ([ordered]@{ A = @(); B = @() })
    $Scheduler.GetActiveTask('one') | Should -BeNullOrEmpty
    $Scheduler.GetActiveTask('') | Should -BeNullOrEmpty

    $Scheduler.Acquire('one') | Should -Be A
    $Scheduler.GetActiveTask('one') | Should -BeExactly 'A'
    $Scheduler.GetActiveTask('two') | Should -BeNullOrEmpty

    $null = $Scheduler.Complete('one', 'A', 'Succeeded')
    $Scheduler.GetActiveTask('one') | Should -BeNullOrEmpty

    $Scheduler.Acquire('two') | Should -Be B
    $Scheduler.GetActiveTask('two') | Should -BeExactly 'B'
    $Scheduler.FailWorker('two')
    $Scheduler.GetActiveTask('two') | Should -BeNullOrEmpty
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
    $Result.SchemaVersion | Should -Be 1
    $Result.PSObject.Properties.Name | Should -BeExactly @('SchemaVersion', 'Stages', 'PeakWorkingSetBytes')
    $Result.Stages[0].Stage | Should -Be Planning
    $Result.Stages[0].Count | Should -Be 2
    $Result.PeakWorkingSetBytes | Should -BeGreaterThan 0
  }

  It 'exports fixed owner labels and plugin-registered stages with sanitized validation' {
    $Recorder = New-DumplingsPerformanceRecorder
    $Started = [Diagnostics.Stopwatch]::GetTimestamp() - [Diagnostics.Stopwatch]::Frequency
    $Labels = [string[]]@('Header', 'Payload', 'Unused')
    { $Recorder.RegisterStage('https://example.invalid/token') } | Should -Throw
    { $Recorder.Record('PluginStage', $Started) } | Should -Throw
    $Recorder.RegisterStage('PluginStage')
    $Recorder.RegisterStage('PluginStage') # idempotent
    $Readers = $Recorder.RegisterBreakdown('Imports', 'Readers', 'Reader', $Labels)
    $Same = $Recorder.RegisterBreakdown('Imports', 'Readers', 'Reader', $Labels)
    [object]::ReferenceEquals($Readers, $Same) | Should -BeTrue
    $null = $Recorder.RegisterBreakdown('Planning', 'EmptyBreakdown', 'Label', @('Unused'))
    { $Recorder.RegisterBreakdown('Imports', 'Readers', 'Reader', @('Other')) } | Should -Throw '*Conflicting performance breakdown*'
    { $Readers.Record(3, $Started) } | Should -Throw
    $Labels[0] = 'https://example.invalid/release?id=Secret.Package'
    $Readers.Record(0, $Started)
    $Same.Record(0, $Started)
    $Readers.Record(1, $Started)
    $Recorder.Record('PluginStage', $Started)
    $Path = Join-Path $TestDrive 'with-breakdown.json'
    Export-DumplingsPerformance $Recorder $Path
    $Json = Get-Content $Path -Raw
    $Json | Should -Not -Match 'example\.invalid|Secret\.Package|Unused|EmptyBreakdown'
    $Result = $Json | ConvertFrom-Json
    $Result.SchemaVersion | Should -Be 1
    $Result.Readers.Reader | Should -BeExactly @('Header', 'Payload')
    $Result.Readers | ForEach-Object { $_.PSObject.Properties.Name | Should -BeExactly @('Reader', 'Count', 'Milliseconds') }
    $Result.Readers[0].Count | Should -Be 2
    $Result.Readers[1].Count | Should -Be 1
    $Imports = $Result.Stages | Where-Object Stage -EQ 'Imports'
    $Imports.Count | Should -Be 3
    ($Result.Stages | Where-Object Stage -EQ 'PluginStage').Count | Should -Be 1
    $ReaderTotal = ($Result.Readers | Measure-Object Milliseconds -Sum).Sum
    $ReaderTotal | Should -BeGreaterThan 0
    [Math]::Abs($ReaderTotal - $Imports.Milliseconds) | Should -BeLessThan 0.001
  }

  It 'does not export performance without a recorder' {
    $Path = Join-Path $TestDrive 'no-opt-in.json'
    Export-DumplingsPerformance $null $Path
    Test-Path -LiteralPath $Path | Should -BeFalse
  }

  It 'dispatches task execution observer callbacks with fault isolation and disposable unsubscription' {
    $Registry = New-DumplingsTaskObserverRegistry
    $Events = [Collections.Generic.List[string]]::new()

    $BadSub = $Registry.Register(
      [Action[string, string, long]] { param($t, $w, $s) throw 'observer boom' },
      [Action[string, string, string, long]] { param($t, $w, $o, $s) throw 'complete boom' }
    )
    $GoodSub = $Registry.Register(
      [Action[string, string, long]] { param($t, $w, $s) $Events.Add("start:${w}:${t}") },
      [Action[string, string, string, long]] { param($t, $w, $o, $s) $Events.Add("complete:${w}:${t}:${o}") }
    )

    try {
      $Registry.Count | Should -Be 2
      $Registry.NotifyStart('Contoso.App', 'DumplingsWok0', 123L)
      $Registry.NotifyComplete('Contoso.App', 'DumplingsWok0', 'Succeeded', 123L)
      $Events | Should -BeExactly @('start:DumplingsWok0:Contoso.App', 'complete:DumplingsWok0:Contoso.App:Succeeded')
    } finally {
      $BadSub.Dispose()
      $GoodSub.Dispose()
      $GoodSub.Dispose()
    }

    $Registry.Count | Should -Be 0
    $Registry.NotifyStart('Contoso.After', 'DumplingsWok0', 456L)
    $Events.Count | Should -Be 2
  }

  It 'supports dynamic task enqueueing with dependency resolution, depth limits, and failure blocking' {
    $Scheduler = New-DumplingsTaskScheduler -Plan ([pscustomobject]@{
        TaskNames    = @('Parent', 'Failing')
        Dependencies = @{ Parent = @(); Failing = @() }
      })
    $Scheduler.MaxDynamicDepth = 2
    $Scheduler.MaxDynamicTasks = 4

    $Scheduler.Acquire('w0') | Should -Be 'Parent'
    # Enqueue child depending on running Parent and immediate sibling
    $Scheduler.Enqueue('ChildImmediate', @(), 'Parent')
    $Scheduler.Enqueue('ChildAfterParent', @('Parent'), 'Parent')
    $Scheduler.Count | Should -Be 4
    $Scheduler.DynamicTaskCount | Should -Be 2
    $Scheduler.GetDepth('Parent') | Should -Be 0
    $Scheduler.GetDepth('ChildImmediate') | Should -Be 1

    # Duplicate name & missing dependency rejected
    { $Scheduler.Enqueue('ChildImmediate', @(), 'Parent') } | Should -Throw '*already scheduled*'
    { $Scheduler.Enqueue('BadDep', @('NoSuchTask'), 'Parent') } | Should -Throw '*Missing dependency*'

    # Depth 2 allowed, depth 3 rejected
    $Scheduler.Enqueue('GrandChild', @('ChildImmediate'), 'ChildImmediate')
    $Scheduler.GetDepth('GrandChild') | Should -Be 2
    { $Scheduler.Enqueue('TooDeep', @(), 'GrandChild') } | Should -Throw '*depth limit*'

    # Immediate child is ready before Parent completes; ChildAfterParent is still Pending
    $Scheduler.TryAcquire('w1') | Should -Be 'Failing'
    $Scheduler.Complete('w1', 'Failing', 'Failed') | Should -BeTrue
    # Task depending on already-failed task is immediately Blocked
    $Scheduler.Enqueue('BlockedChild', @('Failing'), 'Parent')
    $Scheduler.States['BlockedChild'] | Should -Be 'Blocked'
    # MaxDynamicTasks = 4 reached
    { $Scheduler.Enqueue('OverLimit', @(), 'Parent') } | Should -Throw '*limit*'

    $Scheduler.TryAcquire('w1') | Should -Be 'ChildImmediate'
    $Scheduler.Complete('w1', 'ChildImmediate', 'Succeeded') | Should -BeTrue
    $Scheduler.TryAcquire('w1') | Should -Be 'GrandChild'
    $Scheduler.Complete('w1', 'GrandChild', 'Succeeded') | Should -BeTrue
    # ChildAfterParent waits until Parent succeeds
    $Scheduler.TryAcquire('w1') | Should -BeNullOrEmpty
    $Scheduler.Complete('w0', 'Parent', 'Succeeded') | Should -BeTrue
    $Scheduler.TryAcquire('w1') | Should -Be 'ChildAfterParent'
    $Scheduler.Complete('w1', 'ChildAfterParent', 'Succeeded') | Should -BeTrue
    $Scheduler.CompletedCount | Should -Be $Scheduler.Count
  }
}

Describe 'Run-scoped exclusive claims via Request-DumplingsClaim' {
  It 'enforces ordinal namespaces, case-insensitive keys, case-sensitive owners, and AllowOwner inheritance' {
    $PrevSession = Get-Variable -Name DumplingsSessionStorage -Scope Global -ValueOnly -ErrorAction Ignore
    $ClaimNamespaces = [Collections.Concurrent.ConcurrentDictionary[string, Collections.Concurrent.ConcurrentDictionary[string, string]]]::new([StringComparer]::Ordinal)
    $Global:DumplingsSessionStorage = [ordered]@{ ClaimNamespaces = $ClaimNamespaces }
    try {
      $First = Request-DumplingsClaim -Namespace 'task.mozilla' -Key 'Write-Slot' -Owner 'Mozilla.Firefox'
      $First.Acquired | Should -BeTrue
      $First.Owner | Should -BeExactly 'Mozilla.Firefox'

      # Same owner re-acquires idempotently regardless of key case
      $Reacquire = Request-DumplingsClaim -Namespace 'task.mozilla' -Key 'write-slot' -Owner 'Mozilla.Firefox'
      $Reacquire.Acquired | Should -BeTrue
      $Reacquire.Owner | Should -BeExactly 'Mozilla.Firefox'

      # Competing owner is denied and observes existing owner
      $Denied = Request-DumplingsClaim -Namespace 'task.mozilla' -Key 'WRITE-SLOT' -Owner 'Mozilla.Thunderbird'
      $Denied.Acquired | Should -BeFalse
      $Denied.Owner | Should -BeExactly 'Mozilla.Firefox'

      # Owner comparison is case-sensitive
      $CaseOwner = Request-DumplingsClaim -Namespace 'task.mozilla' -Key 'write-slot' -Owner 'mozilla.firefox'
      $CaseOwner.Acquired | Should -BeFalse
      $CaseOwner.Owner | Should -BeExactly 'Mozilla.Firefox'

      # Dynamic child reusing parent claim via AllowOwner succeeds and returns existing owner
      $Child = Request-DumplingsClaim -Namespace 'task.mozilla' -Key 'write-slot' -Owner 'Mozilla.Firefox#archive-1' -AllowOwner @('Mozilla.Firefox')
      $Child.Acquired | Should -BeTrue
      $Child.Owner | Should -BeExactly 'Mozilla.Firefox'

      # Namespace comparison is ordinal (distinct case = distinct namespace)
      $OtherNs = Request-DumplingsClaim -Namespace 'Task.Mozilla' -Key 'write-slot' -Owner 'Mozilla.Thunderbird'
      $OtherNs.Acquired | Should -BeTrue
      $OtherNs.Owner | Should -BeExactly 'Mozilla.Thunderbird'
    } finally {
      if ($null -ne $PrevSession) { $Global:DumplingsSessionStorage = $PrevSession }
      else { Remove-Variable -Name DumplingsSessionStorage -Scope Global -ErrorAction Ignore }
    }
  }
}
