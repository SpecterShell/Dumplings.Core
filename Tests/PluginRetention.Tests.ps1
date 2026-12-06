# SPDX-License-Identifier: Apache-2.0
#Requires -Version 7.4

BeforeAll {
  Import-Module (Join-Path $PSScriptRoot '../Libraries/PluginRuntime.psm1') -ErrorAction Stop

  function Invoke-RetentionCollection {
    [GC]::Collect()
    [GC]::WaitForPendingFinalizers()
    [GC]::Collect()
  }

  function New-PluginRetentionProbe {
    param (
      [ValidateSet('Context', 'View', 'Registry')][string]$Escape,
      [switch]$Rollback
    )

    $Probe = @{
      Root           = $null
      WeakService    = $null
      AliveWhileOpen = $false
      Trace          = [Collections.Generic.List[string]]::new()
      Failure        = $null
    }
    $Provider = @{
      Id = 'Provider'; Provides = 'service'
      Apply = {
        param($Context)
        $Service = [IO.MemoryStream]::new()
        $Probe.WeakService = [WeakReference]::new($Service)
        $Context.Provide('service', $Service)
        $Context.Scope.Own($Service)
        $Context.Items.Trace = $Probe.Trace
        $Context.Effect({ { param($Owner) $Owner.Items.Trace.Add('provider') } })
      }.GetNewClosure()
    }
    $Consumer = @{
      Id = 'Consumer'; Requires = @{ service = 'Provider' }
      Apply = {
        param($Context)
        if ($Escape -eq 'Context') { $Probe.Root = $Context }
        if ($Escape -eq 'View') { $Probe.Root = $Context.Services }
        $Context.Items.Trace = $Probe.Trace
        $Context.Items.ThrowOnUndo = $Rollback.IsPresent
        $Context.Effect({
            { param($Owner) $Owner.Items.Trace.Add("first:$($Owner.Services['service'].CanRead)") }
          })
        $Context.Effect({
            {
              param($Owner)
              $Owner.Items.Trace.Add("second:$($Owner.Services['service'].CanRead)")
              if ($Owner.Items.ThrowOnUndo) { throw 'fixture undo failure' }
            }
          })
        if ($Rollback) { throw 'fixture activation failure' }
      }.GetNewClosure()
    }

    if ($Rollback) {
      $Runtime = $null
      try { $Runtime = Start-DumplingsPluginRuntime -Plugin $Consumer, $Provider }
      catch { $Probe.Failure = $_.Exception.ToString() }
      finally { if ($Runtime) { $Runtime.Dispose() } }
    } else {
      $Runtime = Start-DumplingsPluginRuntime -Plugin $Consumer, $Provider
      try {
        if ($Escape -eq 'Registry') { $Probe.Root = $Runtime.Registry }
        Invoke-RetentionCollection
        $Probe.AliveWhileOpen = $Probe.WeakService.IsAlive
      } finally { $Runtime.Dispose() }
    }

    # Only the chosen escape and a weak reference survive the activation/disposal frames.
    [pscustomobject]$Probe
  }
}

Describe 'Plugin context service retention' {
  It 'releases an injected service even when the disposed <Escape> stays reachable' -ForEach @(
    @{ Escape = 'Context' }
    @{ Escape = 'View' }
    @{ Escape = 'Registry' }
  ) {
    $Probe = New-PluginRetentionProbe -Escape $Escape
    $Probe.AliveWhileOpen | Should -BeTrue
    $Probe.Trace.ToArray() | Should -Be @('second:True', 'first:True', 'provider')

    Invoke-RetentionCollection
    $AliveAfterDispose = $Probe.WeakService.IsAlive
    $ViewCount = switch ($Escape) {
      'Context' { $Probe.Root.Services.Count }
      'View' { $Probe.Root.Count }
    }
    [GC]::KeepAlive($Probe.Root)

    $AliveAfterDispose | Should -BeFalse -Because "the retained $Escape must not keep the injected service alive (view count: $ViewCount)"
    if ($Escape -ne 'Registry') { $ViewCount | Should -Be 0 }
  }

  It 'empties an escaped service view after rollback even when an undo fails' {
    $Probe = New-PluginRetentionProbe -Escape View -Rollback

    $Probe.Failure | Should -Match 'fixture activation failure'
    $Probe.Failure | Should -Match 'fixture undo failure'
    $Probe.Trace.ToArray() | Should -Be @('second:True', 'first:True', 'provider')
    $Probe.Root.Count | Should -Be 0
  }
}
