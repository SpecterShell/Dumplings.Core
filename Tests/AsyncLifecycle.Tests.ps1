# SPDX-License-Identifier: Apache-2.0
#Requires -Version 7.4

BeforeAll {
  if (-not ('Dumplings.Core.ResourceScope' -as [type])) {
    Add-Type -Path (Join-Path $PSScriptRoot '../Assets/Framework.cs') -ErrorAction Stop
  }
  if (-not ('Dumplings.Core.Tests.ControlledAsyncDisposable' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Collections.Concurrent;
using System.Threading.Tasks;

namespace Dumplings.Core.Tests
{
    public sealed class ControlledAsyncDisposable : IDisposable, IAsyncDisposable
    {
        private readonly ConcurrentQueue<string> calls;
        private readonly string name;
        private readonly bool failSynchronously;
        private readonly TaskCompletionSource started = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        private readonly TaskCompletionSource finish = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);

        public ControlledAsyncDisposable(ConcurrentQueue<string> calls, string name, bool failSynchronously = false)
        {
            this.calls = calls;
            this.name = name;
            this.failSynchronously = failSynchronously;
        }

        public Task Started => started.Task;
        public static Task CloseOnPool(IDisposable scope) => Task.Run(scope.Dispose);
        public void Complete() => finish.SetResult();
        public void Fail() => finish.SetException(new InvalidOperationException(name));

        public void Dispose()
        {
            calls.Enqueue(name + ":sync");
            if (failSynchronously)
                throw new InvalidOperationException(name);
        }

        public async ValueTask DisposeAsync()
        {
            calls.Enqueue(name + ":begin");
            started.TrySetResult();
            await finish.Task.WaitAsync(TimeSpan.FromSeconds(15)).ConfigureAwait(false);
            calls.Enqueue(name + ":end");
        }
    }
}
'@ -ErrorAction Stop
  }

  function Wait-LifecycleTask([Threading.Tasks.Task]$Task) {
    $Task.WaitAsync([TimeSpan]::FromSeconds(5)).GetAwaiter().GetResult()
  }

  function Invoke-LifecycleCollection {
    [GC]::Collect()
    [GC]::WaitForPendingFinalizers()
    [GC]::Collect()
  }

  function Add-LifecycleRetentionProbe($Scope, $Calls) {
    $Resource = [Dumplings.Core.Tests.ControlledAsyncDisposable]::new($Calls, 'retained')
    $Resource.Complete()
    $Scope.OwnAsync($Resource)
    [WeakReference]::new($Resource)
  }
}

Describe 'ResourceScope managed async lifecycle' {
  BeforeEach {
    $Script:Scope = [Dumplings.Core.ResourceScope]::new('async-scope')
    $Script:Calls = [Collections.Concurrent.ConcurrentQueue[string]]::new()
  }

  It 'awaits each mixed registration and child in reverse acquisition order' {
    $ChildResource = [Dumplings.Core.Tests.ControlledAsyncDisposable]::new($Calls, 'child')
    $Last = [Dumplings.Core.Tests.ControlledAsyncDisposable]::new($Calls, 'last')
    $Scope.Own([Dumplings.Core.Tests.ControlledAsyncDisposable]::new($Calls, 'first'))
    $Child = $Scope.CreateChild('child-scope')
    $Child.OwnAsync($ChildResource)
    $Scope.OwnAsync($Last)

    $Disposal = $Scope.DisposeAsync().AsTask()
    $Disposal.IsCompleted | Should -BeFalse
    ($Calls.ToArray() -join ',') | Should -Be 'last:begin'

    $Last.Complete()
    Wait-LifecycleTask $ChildResource.Started
    $Disposal.IsCompleted | Should -BeFalse
    ($Calls.ToArray() -join ',') | Should -Be 'last:begin,last:end,child:begin'

    $ChildResource.Complete()
    Wait-LifecycleTask $Disposal
    ($Calls.ToArray() -join ',') | Should -Be 'last:begin,last:end,child:begin,child:end,first:sync'
  }

  It 'joins concurrent callers and aggregates async and sync failures without retrying' {
    $Pending = [Dumplings.Core.Tests.ControlledAsyncDisposable]::new($Calls, 'async-failure')
    $Scope.Own([Dumplings.Core.Tests.ControlledAsyncDisposable]::new($Calls, 'first'))
    $Scope.Own([Dumplings.Core.Tests.ControlledAsyncDisposable]::new($Calls, 'sync-failure', $true))
    $Scope.OwnAsync($Pending)

    $First = $Scope.DisposeAsync().AsTask()
    $Second = $Scope.DisposeAsync().AsTask()
    [object]::ReferenceEquals($First, $Second) | Should -BeTrue
    $Second.IsCompleted | Should -BeFalse
    { $Scope.OwnAsync($Pending) } | Should -Throw '*async-scope*'
    { $Scope.Own($Pending) } | Should -Throw '*async-scope*'
    { $Scope.CreateChild('too-late') } | Should -Throw '*async-scope*'

    $Pending.Fail()
    foreach ($Disposal in $First, $Second) {
      $Failure = try { Wait-LifecycleTask $Disposal } catch { $_.Exception.InnerException }
      $Failure | Should -BeOfType ([AggregateException])
      ($Failure.InnerExceptions.Message -join ',') | Should -Be 'async-failure,sync-failure'
    }
    Wait-LifecycleTask ($Scope.DisposeAsync().AsTask())
    $Scope.Dispose()
    { $Scope.OwnAsync($Pending) } | Should -Throw '*async-scope*'
    ($Calls.ToArray() -join ',') | Should -Be 'async-failure:begin,sync-failure:sync,first:sync'
  }

  It 'blocks synchronous disposal until async-owned cleanup finishes' {
    $Pending = [Dumplings.Core.Tests.ControlledAsyncDisposable]::new($Calls, 'pending')
    $Scope.OwnAsync($Pending)

    $SyncDisposal = [Dumplings.Core.Tests.ControlledAsyncDisposable]::CloseOnPool($Scope)
    Wait-LifecycleTask $Pending.Started
    $AsyncDisposal = $Scope.DisposeAsync().AsTask()
    $SyncDisposal.IsCompleted | Should -BeFalse
    $AsyncDisposal.IsCompleted | Should -BeFalse
    $Pending.Complete()
    Wait-LifecycleTask $SyncDisposal
    Wait-LifecycleTask $AsyncDisposal
    ($Calls.ToArray() -join ',') | Should -Be 'pending:begin,pending:end'
  }

  It 'detaches an independently closing child before its async cleanup completes' {
    $Child = $Scope.CreateChild('independent')
    $Pending = [Dumplings.Core.Tests.ControlledAsyncDisposable]::new($Calls, 'child')
    $Child.OwnAsync($Pending)

    $Disposal = $Child.DisposeAsync().AsTask()
    $Entries = $Scope.GetType().GetField('resources', 'Instance, NonPublic').GetValue($Scope)
    $Entries.Count | Should -Be 0
    Wait-LifecycleTask ($Scope.DisposeAsync().AsTask())
    $Disposal.IsCompleted | Should -BeFalse
    $Pending.Fail()
    { Wait-LifecycleTask $Disposal } | Should -Throw '*independent*'
    ($Calls.ToArray() -join ',') | Should -Be 'child:begin'
  }

  It 'does not retain drained resources while another async resource is pending' {
    $LastPending = [Dumplings.Core.Tests.ControlledAsyncDisposable]::new($Calls, 'last-to-close')
    $Scope.OwnAsync($LastPending)
    $WeakResource = Add-LifecycleRetentionProbe $Scope $Calls
    Invoke-LifecycleCollection
    $WeakResource.IsAlive | Should -BeTrue

    $Disposal = $Scope.DisposeAsync().AsTask()
    Wait-LifecycleTask $LastPending.Started
    Invoke-LifecycleCollection
    $WeakResource.IsAlive | Should -BeFalse
    $LastPending.Complete()
    Wait-LifecycleTask $Disposal
    [GC]::KeepAlive($Scope)
    ($Calls.ToArray() -join ',') | Should -Be 'retained:begin,retained:end,last-to-close:begin,last-to-close:end'
  }
}
