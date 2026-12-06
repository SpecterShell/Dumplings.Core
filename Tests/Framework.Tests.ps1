BeforeAll {
  # Compile the managed API directly so these tests do not depend on the runner loader.
  if (-not ('Dumplings.Core.ProviderRegistry' -as [type])) {
    Add-Type -Path (Join-Path -Path $PSScriptRoot -ChildPath '..' -AdditionalChildPath 'Assets', 'Framework.cs') -ErrorAction Stop
  }
  if (-not ('Dumplings.Core.Tests.RecordingDisposable' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;

namespace Dumplings.Core.Tests
{
    public sealed class RecordingDisposable : IDisposable
    {
        private readonly List<string> calls;
        private readonly string name;
        private readonly bool fails;

        public int DisposalThreadId { get; private set; }

        public RecordingDisposable(List<string> calls, string name, bool fails = false)
        {
            this.calls = calls;
            this.name = name;
            this.fails = fails;
        }

        public void Dispose()
        {
            DisposalThreadId = Environment.CurrentManagedThreadId;
            calls.Add(name);
            if (fails)
                throw new InvalidOperationException(name);
        }
    }
}
'@ -ErrorAction Stop
  }
}

Describe 'ProviderRegistry' {
  BeforeEach {
    $Script:Registry = [Dumplings.Core.ProviderRegistry]::new()
  }

  AfterEach {
    $Registry.Dispose()
  }

  It 'resolves explicit and unique providers only after sealing' {
    $Service = [object]::new()
    $Registry.Register('fetch', 'local', $Service)
    $Registry.Register('parse', 'local', 'parser')
    { $Registry.Resolve('fetch', 'local') } | Should -Throw '*must be sealed*'
    $Registry.Seal()
    $Registry.Seal()

    foreach ($Id in @('local', [NullString]::Value, '')) {
      [object]::ReferenceEquals($Registry.Resolve('fetch', $Id), $Service) | Should -BeTrue
    }
    $Registry.Resolve('parse', 'local') | Should -Be 'parser'
    { $Registry.Register('fetch', 'other', [object]::new()) } | Should -Throw '*registry is sealed*'
  }

  It 'reports duplicate, missing and ambiguous selections deterministically' {
    $Registry.Register('fetch', 'zeta', 'last')
    $Registry.Register('fetch', 'alpha', 'first')
    { $Registry.Register('fetch', 'alpha', 'duplicate') } | Should -Throw "*Provider 'alpha' is already registered for capability 'fetch'.*"
    $Registry.Seal()

    $Registry.Resolve('fetch', 'alpha') | Should -Be 'first'
    { $Registry.Resolve('fetch', '') } | Should -Throw "*Capability 'fetch' is ambiguous. Registered provider IDs: alpha, zeta.*"
    { $Registry.Resolve('fetch', 'ALPHA') } | Should -Throw "*Provider 'ALPHA' is not registered for capability 'fetch'.*"
    { $Registry.Resolve('missing', $null) } | Should -Throw "*No providers are registered for capability 'missing'.*"
  }

  It 'shares the sealed registry and original implementation with worker runspaces' {
    $Service = [object]::new()
    $Registry.Register('fetch', 'local', $Service)
    $Registry.Seal()

    $Jobs = foreach ($Worker in 1..2) {
      Start-ThreadJob -Name "FrameworkRegistry$Worker" -ScriptBlock {
        $SharedRegistry = $using:Registry
        [object]::ReferenceEquals($SharedRegistry.Resolve('fetch', 'local'), $using:Service)
      }
    }
    try {
      $null = $Jobs | Wait-Job -Timeout 10
      foreach ($Job in $Jobs) {
        $Job.State | Should -Be 'Completed'
        $Job | Receive-Job -ErrorAction Stop | Should -BeTrue
      }
    } finally {
      $Jobs | Remove-Job -Force
    }
  }

  It 'releases a run registration without disposing its borrowed implementation' {
    $Calls = [Collections.Generic.List[string]]::new()
    $Service = [Dumplings.Core.Tests.RecordingDisposable]::new($Calls, 'provider')
    $Run = [Dumplings.Core.ResourceScope]::new('run')
    $Run.Own($Registry)
    $Registry.Register('fetch', 'local', $Service)
    $Registry.Seal()

    $Run.Dispose()
    { $Registry.Resolve('fetch', 'local') } | Should -Throw '*ProviderRegistry*'
    { $Registry.Register('fetch', 'local', $Service) } | Should -Throw '*ProviderRegistry*'
    { $Registry.Seal() } | Should -Throw '*ProviderRegistry*'
    $Registry.Dispose()
    $Calls.Count | Should -Be 0

    $NextRegistry = [Dumplings.Core.ProviderRegistry]::new()
    try {
      $NextRegistry.Register('fetch', 'local', $Service)
      $NextRegistry.Seal()
      [object]::ReferenceEquals($NextRegistry.Resolve('fetch', 'local'), $Service) | Should -BeTrue
    } finally {
      $NextRegistry.Dispose()
    }
    $Calls.Count | Should -Be 0
  }
}

Describe 'ResourceScope' {
  BeforeEach {
    $Script:Scope = [Dumplings.Core.ResourceScope]::new('run-scope')
    $Script:Calls = [Collections.Generic.List[string]]::new()
  }

  AfterEach {
    $Scope.Dispose()
  }

  It 'keeps synchronous-only cleanup on the calling thread' {
    $Resource = [Dumplings.Core.Tests.RecordingDisposable]::new($Calls, 'child')
    $Scope.CreateChild('worker').Own($Resource)
    $CallerThreadId = [Environment]::CurrentManagedThreadId

    $Scope.Dispose()
    $Resource.DisposalThreadId | Should -Be $CallerThreadId
  }

  It 'drains resources and nested children in LIFO order from another runspace' {
    $Scope.Own([Dumplings.Core.Tests.RecordingDisposable]::new($Calls, 'root-first'))
    $Child = $Scope.CreateChild('worker')
    $Child.Own([Dumplings.Core.Tests.RecordingDisposable]::new($Calls, 'worker-first'))
    $Child.CreateChild('task').Own([Dumplings.Core.Tests.RecordingDisposable]::new($Calls, 'task'))
    $Scope.Own([Dumplings.Core.Tests.RecordingDisposable]::new($Calls, 'root-last'))

    $Job = Start-ThreadJob -ScriptBlock {
      $SharedScope = $using:Scope
      $SharedScope.Dispose()
    }
    try {
      $null = $Job | Wait-Job -Timeout 10
      $Job.State | Should -Be 'Completed'
      $Job | Receive-Job -ErrorAction Stop
      $Scope.Dispose()
      $Child.Dispose()
      ($Calls -join ',') | Should -Be 'root-last,task,worker-first,root-first'
      { $Scope.CreateChild('late') } | Should -Throw '*run-scope*'
      { $Scope.Own([IO.MemoryStream]::new()) } | Should -Throw '*run-scope*'
    } finally {
      $Job | Remove-Job -Force
    }
  }

  It 'attempts every resource and aggregates failures without retrying cleanup' {
    $Scope.Own([Dumplings.Core.Tests.RecordingDisposable]::new($Calls, 'oldest', $true))
    $Scope.Own([Dumplings.Core.Tests.RecordingDisposable]::new($Calls, 'middle'))
    $Scope.Own([Dumplings.Core.Tests.RecordingDisposable]::new($Calls, 'newest', $true))

    $Failure = try { $Scope.Dispose() } catch { $_.Exception.InnerException }
    $Failure | Should -BeOfType ([AggregateException])
    ($Failure.InnerExceptions.Message -join ',') | Should -Be 'newest,oldest'
    $Scope.Dispose()
    ($Calls -join ',') | Should -Be 'newest,middle,oldest'
  }

  It 'detaches an independently closed child even when its cleanup fails' {
    $Child = $Scope.CreateChild('worker')
    $Child.Own([Dumplings.Core.Tests.RecordingDisposable]::new($Calls, 'child', $true))

    { $Child.Dispose() } | Should -Throw '*worker*'
    # Idempotency alone cannot tell whether an open parent still retains a closed child.
    $Entries = $Scope.GetType().GetField('resources', 'Instance, NonPublic').GetValue($Scope)
    $Entries.Count | Should -Be 0
    $Scope.Dispose()
    ($Calls -join ',') | Should -Be 'child'
  }
}
