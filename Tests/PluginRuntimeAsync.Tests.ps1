# SPDX-License-Identifier: Apache-2.0
#Requires -Version 7.4

BeforeAll {
  $RuntimeModule = Join-Path $PSScriptRoot '../Libraries/PluginRuntime.psm1'
  Import-Module $RuntimeModule -ErrorAction Stop

  if (-not ('Dumplings.Core.Tests.ControlledAsyncHook' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Collections.Concurrent;
using System.Reflection;
using System.Threading;
using System.Threading.Tasks;

namespace Dumplings.Core.Tests
{
    // Implements the in-memory Framework interface without a disk assembly reference.
    public class ControlledAsyncHook : DispatchProxy
    {
        private readonly TaskCompletionSource entered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        private readonly TaskCompletionSource canceled = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        private readonly TaskCompletionSource<object> finish = new TaskCompletionSource<object>(TaskCreationOptions.RunContinuationsAsynchronously);

        public string Name { get; set; }
        public string SynchronousFailure { get; set; }
        public bool DrainOnCancellation { get; set; }
        public bool RegisterPayload { get; set; }
        public bool OnThreadPool { get; private set; }
        public Task Entered => entered.Task;
        public Task Canceled => canceled.Task;
        public void Complete(object value) => finish.TrySetResult(value);
        public void Fail(string message) => finish.TrySetException(new InvalidOperationException(message));

        protected override object Invoke(MethodInfo method, object[] args)
        {
            var trace = args[0] as ConcurrentQueue<string>;
            trace?.Enqueue(Name + ":begin");
            OnThreadPool = Thread.CurrentThread.IsThreadPoolThread;
            entered.TrySetResult();
            if (SynchronousFailure != null)
                throw new InvalidOperationException(SynchronousFailure);
            var token = (CancellationToken)args[1];
            if (RegisterPayload)
            {
                var payload = args[0];
                token.Register(() => GC.KeepAlive(payload));
            }
            return RunAsync(trace, token);
        }

        private async ValueTask<object> RunAsync(ConcurrentQueue<string> trace, CancellationToken token)
        {
            try
            {
                return await finish.Task.WaitAsync(TimeSpan.FromSeconds(20), token).ConfigureAwait(false);
            }
            catch (OperationCanceledException) when (token.IsCancellationRequested)
            {
                canceled.TrySetResult();
                if (DrainOnCancellation)
                    await finish.Task.WaitAsync(TimeSpan.FromSeconds(20)).ConfigureAwait(false);
                throw;
            }
            finally
            {
                trace?.Enqueue(Name + ":end");
            }
        }
    }

    public sealed class AsyncHookResource : IAsyncDisposable
    {
        private readonly ConcurrentQueue<string> trace;
        public AsyncHookResource(ConcurrentQueue<string> trace) => this.trace = trace;
        public async ValueTask DisposeAsync()
        {
            await Task.Yield();
            trace.Enqueue("resource:closed");
        }
    }
}
'@ -ErrorAction Stop
  }

  function Initialize-ControlledHook([string]$Name) {
    $Handler = [Reflection.DispatchProxy]::Create([Dumplings.Core.IAsyncPluginHookHandler], [Dumplings.Core.Tests.ControlledAsyncHook])
    $Handler.Name = $Name
    $Handler
  }

  function Initialize-AsyncHookRuntime($Handlers) {
    Start-DumplingsPluginRuntime -Plugin @{
      Id    = 'Hooks'
      Apply = {
        param($Context)
        foreach ($Handler in $Handlers) { $Context.OnAsync('phase', $Handler) }
      }.GetNewClosure()
    }
  }

  function Wait-AsyncHookTask([Threading.Tasks.Task]$Task) {
    $Task.WaitAsync([TimeSpan]::FromSeconds(8)).GetAwaiter().GetResult()
  }

  function Initialize-AsyncHookRetentionProbe {
    $Probe = @{}
    $Probe.Runtime = Start-DumplingsPluginRuntime -Plugin @{
      Id    = 'Retention'
      Apply = {
        param($Context)
        $Probe.Context = $Context
        $Handler = [Reflection.DispatchProxy]::Create([Dumplings.Core.IAsyncPluginHookHandler], [Dumplings.Core.Tests.ControlledAsyncHook])
        $Handler.RegisterPayload = $true
        $Handler.Complete($null)
        $Probe.Handler = [WeakReference]::new($Handler)
        $Context.OnAsync('phase', $Handler)
      }.GetNewClosure()
    }
    $Payload = [object]::new()
    $Probe.Payload = [WeakReference]::new($Payload)
    $Probe.Task = Invoke-DumplingsPluginHookAsync -Runtime $Probe.Runtime -Name phase -Context $Payload
    $null = Wait-AsyncHookTask $Probe.Task
    $Transient = Invoke-DumplingsPluginHookAsync -Runtime $Probe.Runtime -Name phase
    $null = Wait-AsyncHookTask $Transient
    $Probe.Transient = [WeakReference]::new($Transient)
    $Probe
  }
}

Describe 'Managed asynchronous plugin hooks' {
  It 'drains one group without canceling active hooks in a sibling' {
    $First = Initialize-ControlledHook 'first'
    $Second = Initialize-ControlledHook 'second'
    $Runtime = Start-DumplingsPluginRuntime -Plugin @(
      @{ Id = 'one'; Group = 'first'; Apply = { param($Context) $Context.OnAsync('phase', $First) }.GetNewClosure() }
      @{ Id = 'two'; Group = 'second'; Apply = { param($Context) $Context.OnAsync('phase', $Second) }.GetNewClosure() }
    )
    try {
      $FirstGroup = $Runtime.GetGroup('first')
      $SecondGroup = $Runtime.GetGroup('second')
      $One = Invoke-DumplingsPluginHookAsync -Runtime $FirstGroup -Name phase
      $Two = Invoke-DumplingsPluginHookAsync -Runtime $SecondGroup -Name phase -Mode Bail
      Wait-AsyncHookTask $First.Entered
      Wait-AsyncHookTask $Second.Entered
      $FirstGroup.Dispose()
      $One.IsCanceled | Should -BeTrue
      $Two.IsCompleted | Should -BeFalse
      $Second.Complete('available')
      Wait-AsyncHookTask $Two | Should -BeExactly 'available'
    } finally { $Runtime.Dispose() }
  }

  It 'dispatches Notify off the owner and in dependency and registration order without mixing sync subscriptions' {
    $First = Initialize-ControlledHook 'first'
    $Second = Initialize-ControlledHook 'second'
    $Third = Initialize-ControlledHook 'third'
    $Trace = [Collections.Concurrent.ConcurrentQueue[string]]::new()
    $Provider = @{
      Id = 'Z.Provider'; Provides = 'service'
      Apply = {
        param($Context)
        $Context.Provide('service', 'value')
        $Context.OnAsync('phase', $First)
        $Context.On('phase', { param($Payload) $Payload.Enqueue('sync') })
      }.GetNewClosure()
    }
    $Consumer = @{
      Id = 'A.Consumer'; Requires = @{ service = $null }
      Apply = {
        param($Context)
        $Context.OnAsync('phase', $Second)
        $Context.OnAsync('phase', $Third)
      }.GetNewClosure()
    }
    $Runtime = Start-DumplingsPluginRuntime -Plugin $Consumer, $Provider
    try {
      $Dispatch = Invoke-DumplingsPluginHookAsync -Runtime $Runtime -Name phase -Context $Trace
      $Dispatch | Should -BeOfType ([Threading.Tasks.Task[object]])
      Wait-AsyncHookTask $First.Entered
      $First.OnThreadPool | Should -BeTrue
      $Dispatch.IsCompleted | Should -BeFalse
      $Second.Entered.IsCompleted | Should -BeFalse
      $First.Complete('discarded')
      Wait-AsyncHookTask $Second.Entered
      $Third.Entered.IsCompleted | Should -BeFalse
      $Second.Complete(11)
      $Third.Complete($null)
      $null = Wait-AsyncHookTask $Dispatch
      ($null -eq $Dispatch.Result) | Should -BeTrue
      ($Trace.ToArray() -join ',') | Should -Be 'first:begin,first:end,second:begin,second:end,third:begin,third:end'

      $Missing = Invoke-DumplingsPluginHookAsync -Runtime $Runtime -Name PHASE -Context $Trace -Mode Bail
      $Missing.IsCompletedSuccessfully | Should -BeTrue
      ($null -eq $Missing.Result) | Should -BeTrue
      Invoke-DumplingsPluginHook -Runtime $Runtime -Name phase -Context $Trace
      $Trace.ToArray()[-1] | Should -Be 'sync'
    } finally { $Runtime.Dispose() }
  }

  It 'skips null and Boolean false but returns the original <Label> result' -ForEach @(
    @{ Label = 'zero'; Value = 0 }
    @{ Label = 'empty string'; Value = '' }
    @{ Label = 'empty array'; Value = [object[]]@() }
  ) {
    $Empty = Initialize-ControlledHook 'empty'
    $FalseResult = Initialize-ControlledHook 'false'
    $Decision = Initialize-ControlledHook 'decision'
    $Unreached = Initialize-ControlledHook 'unreached'
    $Empty.Complete($null)
    $FalseResult.Complete($false)
    $Decision.Complete($Value)
    $Runtime = Initialize-AsyncHookRuntime @($Empty, $FalseResult, $Decision, $Unreached)
    try {
      $Dispatch = Invoke-DumplingsPluginHookAsync -Runtime $Runtime -Name phase -Mode Bail
      $null = Wait-AsyncHookTask $Dispatch
      [object]::ReferenceEquals($Dispatch.Result, $Value) | Should -BeTrue
      $Unreached.Entered.IsCompleted | Should -BeFalse
    } finally { $Runtime.Dispose() }
  }

  It 'starts ParallelNotify handlers independently and aggregates sync and async failures after all finish' {
    $SyncFault = Initialize-ControlledHook 'sync-fault'
    $AsyncFault = Initialize-ControlledHook 'async-fault'
    $Last = Initialize-ControlledHook 'last'
    $SyncFault.SynchronousFailure = 'synchronous failure'
    $Runtime = Initialize-AsyncHookRuntime @($SyncFault, $AsyncFault, $Last)
    try {
      $Dispatch = Invoke-DumplingsPluginHookAsync -Runtime $Runtime -Name phase -Mode ParallelNotify
      Wait-AsyncHookTask $SyncFault.Entered
      Wait-AsyncHookTask $AsyncFault.Entered
      Wait-AsyncHookTask $Last.Entered
      $AsyncFault.Fail('asynchronous failure')
      $Dispatch.IsCompleted | Should -BeFalse
      $Last.Complete('discarded')
      { Wait-AsyncHookTask $Dispatch } | Should -Throw "*hook 'phase' failed*"
      $Failures = $Dispatch.Exception.InnerException.InnerExceptions
      $Failures.Count | Should -Be 2
      $Failures.Message | Should -Contain "Plugin 'Hooks' hook 'phase' failed: synchronous failure"
      $Failures.Message | Should -Contain "Plugin 'Hooks' hook 'phase' failed: asynchronous failure"
    } finally { $Runtime.Dispose() }
  }

  It 'discards successful ParallelNotify results and stops a failing sequential dispatch' {
    $First = Initialize-ControlledHook 'first'
    $Second = Initialize-ControlledHook 'second'
    $First.Complete('left')
    $Second.Complete('right')
    $Runtime = Initialize-AsyncHookRuntime @($First, $Second)
    try {
      $Dispatch = Invoke-DumplingsPluginHookAsync -Runtime $Runtime -Name phase -Mode ParallelNotify
      $null = Wait-AsyncHookTask $Dispatch
      ($null -eq $Dispatch.Result) | Should -BeTrue
    } finally { $Runtime.Dispose() }

    $Fault = Initialize-ControlledHook 'fault'
    $Skipped = Initialize-ControlledHook 'skipped'
    $Runtime = Initialize-AsyncHookRuntime @($Fault, $Skipped)
    try {
      $Dispatch = Invoke-DumplingsPluginHookAsync -Runtime $Runtime -Name phase
      $Fault.Fail('sequential failure')
      { Wait-AsyncHookTask $Dispatch } | Should -Throw "*'Hooks'*'phase'*sequential failure*"
      $Skipped.Entered.IsCompleted | Should -BeFalse
    } finally { $Runtime.Dispose() }
  }

  It 'cancels one dispatch without canceling the runtime or a concurrent dispatch' {
    $Handler = Initialize-ControlledHook 'shared'
    $Runtime = Initialize-AsyncHookRuntime $Handler
    $Cancellation = [Threading.CancellationTokenSource]::new()
    try {
      $Canceled = Invoke-DumplingsPluginHookAsync -Runtime $Runtime -Name phase -CancellationToken $Cancellation.Token
      $Other = Invoke-DumplingsPluginHookAsync -Runtime $Runtime -Name phase
      Wait-AsyncHookTask $Handler.Entered
      $Cancellation.Cancel()
      { Wait-AsyncHookTask $Canceled } | Should -Throw
      $Canceled.IsCanceled | Should -BeTrue
      $Other.IsCompleted | Should -BeFalse
      $AlreadyCanceled = Invoke-DumplingsPluginHookAsync -Runtime $Runtime -Name phase -CancellationToken $Cancellation.Token
      $AlreadyCanceled.IsCanceled | Should -BeTrue
      $Handler.Complete($null)
      $null = Wait-AsyncHookTask $Other
    } finally {
      $Runtime.Dispose()
      $Cancellation.Dispose()
    }
  }

  It 'cancels and joins active work before undo and async resource disposal in the owner runspace' {
    $Handler = Initialize-ControlledHook 'drain'
    $Handler.DrainOnCancellation = $true
    $Trace = [Collections.Concurrent.ConcurrentQueue[string]]::new()
    $Probe = [hashtable]::Synchronized(@{})
    $Job = Start-ThreadJob -ScriptBlock {
      Import-Module $using:RuntimeModule -ErrorAction Stop
      $Probe = $using:Probe
      $Handler = $using:Handler
      $Trace = $using:Trace
      $Runtime = Start-DumplingsPluginRuntime -Plugin @{
        Id    = 'Draining'
        Apply = {
          param($Context)
          $Context.Items.Trace = $Trace
          $Context.Items.Owner = [runspace]::DefaultRunspace.InstanceId
          $Context.Scope.OwnAsync([Dumplings.Core.Tests.AsyncHookResource]::new($Trace))
          $Context.OnAsync('phase', $Handler)
          $Context.Effect({
              { param($Owner) $Owner.Items.Trace.Enqueue("undo:$([runspace]::DefaultRunspace.InstanceId -eq $Owner.Items.Owner)") }
            })
        }
      }
      try {
        $Probe.Dispatch = Invoke-DumplingsPluginHookAsync -Runtime $Runtime -Name phase -Context $Trace
        $null = $Handler.Entered.WaitAsync([TimeSpan]::FromSeconds(8)).GetAwaiter().GetResult()
      } finally { $Runtime.Dispose() }
    }
    try {
      Wait-AsyncHookTask $Handler.Canceled
      $Probe.Dispatch.IsCompleted | Should -BeFalse
      ($Trace.ToArray() -join ',') | Should -Be 'drain:begin'
      $Handler.Complete($null)
      $Job | Wait-Job -Timeout 10 | Should -HaveCount 1
      $Job | Receive-Job -ErrorAction Stop
      $Probe.Dispatch.IsCanceled | Should -BeTrue
      ($Trace.ToArray() -join ',') | Should -Be 'drain:begin,drain:end,undo:True,resource:closed'
    } finally {
      $Handler.Complete($null)
      $Job | Remove-Job -Force
    }
  }

  It 'rejects scriptblocks, PowerShell handler classes, late registration, foreign dispatch, and disposed dispatch' {
    {
      Start-DumplingsPluginRuntime -Plugin @{ Id = 'Invalid'; Apply = { param($Context) $Context.OnAsync('phase', {}) } }
    } | Should -Throw '*managed IAsyncPluginHookHandler*'

    $ScriptHandler = & ([scriptblock]::Create(@'
class PowerShellAsyncHook : Dumplings.Core.IAsyncPluginHookHandler {
  [Threading.Tasks.ValueTask[object]] InvokeAsync([object]$Payload, [Threading.CancellationToken]$Token) {
    throw 'PowerShell handler ran'
  }
}
[PowerShellAsyncHook]::new()
'@))
    $ScriptHandler | Should -BeOfType ([Dumplings.Core.IAsyncPluginHookHandler])
    {
      Start-DumplingsPluginRuntime -Plugin @{
        Id = 'InvalidClass'; Apply = { param($Context) $Context.OnAsync('phase', $ScriptHandler) }.GetNewClosure()
      }
    } | Should -Throw '*managed IAsyncPluginHookHandler*'

    $Handler = Initialize-ControlledHook 'valid'
    $Probe = @{}
    $Runtime = Start-DumplingsPluginRuntime -Plugin @{
      Id = 'Owner'; Apply = { param($Context) $Probe.Context = $Context }.GetNewClosure()
    }
    $Job = Start-ThreadJob -ScriptBlock {
      Import-Module $using:RuntimeModule -ErrorAction Stop
      try { Invoke-DumplingsPluginHookAsync -Runtime $using:Runtime -Name phase } catch { $_.Exception.Message }
    }
    try {
      { $Probe.Context.OnAsync('phase', $Handler) } | Should -Throw '*inside its Apply callback*'
      $Job | Wait-Job -Timeout 10 | Should -HaveCount 1
      $Job | Receive-Job -ErrorAction Stop | Should -Match 'creating runspace'
      $Dispatch = Invoke-DumplingsPluginHookAsync -Runtime $Runtime -Name phase
      $Dispatch.IsCompletedSuccessfully | Should -BeTrue
    } finally {
      $Job | Remove-Job -Force
      $Runtime.Dispose()
    }
    { Invoke-DumplingsPluginHookAsync -Runtime $Runtime -Name phase } | Should -Throw '*disposed*'
  }

  It 'does not retain completed dispatches, payloads or closed subscriptions' {
    $Probe = Initialize-AsyncHookRetentionProbe
    try {
      [GC]::Collect()
      [GC]::WaitForPendingFinalizers()
      [GC]::Collect()
      $Probe.Transient.IsAlive | Should -BeFalse
      $Probe.Payload.IsAlive | Should -BeFalse
      $Probe.Handler.IsAlive | Should -BeTrue
    } finally { $Probe.Runtime.Dispose() }
    [GC]::Collect()
    [GC]::WaitForPendingFinalizers()
    [GC]::Collect()
    $Probe.Handler.IsAlive | Should -BeFalse
    [GC]::KeepAlive($Probe)
  }
}
