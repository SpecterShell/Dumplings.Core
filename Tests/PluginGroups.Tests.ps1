# SPDX-License-Identifier: Apache-2.0
#Requires -Version 7.4

BeforeAll {
  Import-Module (Join-Path $PSScriptRoot '../Libraries/PluginRuntime.psm1') -ErrorAction Stop
}

Describe 'Plugin runtime groups' {
  It 'keeps implicit and explicit service bindings and hooks within their own group' {
    $Provide = {
      param($Context)
      $Context.Provide('input', $Context.Id)
      $Context.On('observe', { param($Trace, $Instance) $Trace.Add($Instance.Id) })
    }
    $Consume = {
      param($Context)
      $Context.Provide('result', $Context.Services['input'])
    }
    $Runtime = Start-DumplingsPluginRuntime -Plugin @(
      @{ Id = 'root'; Provides = 'input'; Apply = $Provide }
      @{ Id = 'explicit'; Group = 'West'; Requires = @{ input = 'second' }; Provides = 'result'; Apply = $Consume }
      @{ Id = 'first'; Group = 'West'; Provides = 'input'; Apply = $Provide }
      @{ Id = 'second'; Group = 'West'; Provides = 'input'; Apply = $Provide }
      @{ Id = 'implicit'; Group = 'west'; Requires = @{ input = $null }; Provides = 'result'; Apply = $Consume }
      @{ Id = 'third'; Group = 'west'; Provides = 'input'; Apply = $Provide }
    )
    try {
      $West = $Runtime.GetGroup('West')
      $Other = $Runtime.GetGroup('west')
      $Runtime.Registry.Resolve('input', '') | Should -BeExactly 'root'
      { $Runtime.Registry.Resolve('input', 'first') } | Should -Throw '*first*not registered*'
      { $West.Registry.Resolve('input', 'root') } | Should -Throw '*root*not registered*'
      { $West.Registry.Resolve('input', '') } | Should -Throw '*ambiguous*'
      { $Runtime.GetGroup('WEST') } | Should -Throw '*Unknown plugin group*'
      $West.Registry.Resolve('result', 'explicit') | Should -BeExactly 'second'
      $Other.Registry.Resolve('result', 'implicit') | Should -BeExactly 'third'

      $Trace = [Collections.Generic.List[string]]::new()
      Invoke-DumplingsPluginHook -Runtime $Runtime -Name observe -Context $Trace
      $Trace.ToArray() | Should -BeExactly @('root')
      $Trace.Clear()
      Invoke-DumplingsPluginHook -Runtime $West -Name observe -Context $Trace
      $Trace.ToArray() | Should -BeExactly @('first', 'second')
    } finally { $Runtime.Dispose() }
  }

  It 'rejects <Case> without applying even a valid root instance' -ForEach @(
    @{ Case = 'implicit lookup from a sibling'; ProviderGroup = 'east'; ConsumerGroup = 'west'; Target = $null; Error = '*west*no instance provides*' }
    @{ Case = 'implicit lookup from the root'; ProviderGroup = $null; ConsumerGroup = 'west'; Target = $null; Error = '*west*no instance provides*' }
    @{ Case = 'explicit lookup from a sibling'; ProviderGroup = 'east'; ConsumerGroup = 'west'; Target = 'provider'; Error = '*west*provider*does not provide*'; Decoy = $true }
    @{ Case = 'explicit lookup from the root'; ProviderGroup = $null; ConsumerGroup = 'west'; Target = 'provider'; Error = '*west*provider*does not provide*'; Decoy = $true }
    @{ Case = 'explicit lookup into a child'; ProviderGroup = 'east'; ConsumerGroup = $null; Target = 'provider'; Error = '*provider*does not provide*'; Decoy = $true }
  ) {
    $Apply = { throw 'Apply must not run.' }
    $Definitions = @(
      @{ Id = 'root'; Apply = $Apply }
      @{ Id = 'provider'; Group = $ProviderGroup; Provides = 'read'; Apply = $Apply }
      @{ Id = 'consumer'; Group = $ConsumerGroup; Requires = @{ read = $Target }; Apply = $Apply }
    )
    if ($Decoy) { $Definitions += @{ Id = 'decoy'; Group = $ConsumerGroup; Provides = 'read'; Apply = $Apply } }
    { Start-DumplingsPluginRuntime -Plugin $Definitions } | Should -Throw $Error
  }

  It 'closes one child independently and the remaining children before the root' {
    $Trace = [Collections.Generic.List[string]]::new()
    $Apply = {
      param($Context)
      $Stream = [IO.MemoryStream]::new()
      $Context.Scope.Own($Stream)
      $Context.Items.Trace = $Trace
      $Context.Provide('stream', $Stream)
      $Context.Effect({ { param($Instance) $Instance.Items.Trace.Add($Instance.Id) } })
    }.GetNewClosure()
    $Runtime = Start-DumplingsPluginRuntime -Plugin @(
      @{ Id = 'root'; Provides = 'stream'; Apply = $Apply }
      @{ Id = 'one'; Group = 'east'; Provides = 'stream'; Apply = $Apply }
      @{ Id = 'two'; Group = 'west'; Provides = 'stream'; Apply = $Apply }
      @{ Id = 'three'; Group = 'later'; Provides = 'stream'; Apply = $Apply }
    )
    try {
      $East = $Runtime.GetGroup('east')
      $West = $Runtime.GetGroup('west')
      $Later = $Runtime.GetGroup('later')
      $EastStream = $East.Registry.Resolve('stream', 'one')
      $WestStream = $West.Registry.Resolve('stream', 'two')
      $RootStream = $Runtime.Registry.Resolve('stream', 'root')
      $East.Dispose()
      $EastStream.CanRead | Should -BeFalse
      $WestStream.CanRead | Should -BeTrue
      $RootStream.CanRead | Should -BeTrue
      { $East.Registry.Resolve('stream', 'one') } | Should -Throw '*ProviderRegistry*'
      { Invoke-DumplingsPluginHook -Runtime $East -Name phase } | Should -Throw '*disposed*'
      $Trace.ToArray() | Should -BeExactly @('one')
    } finally { $Runtime.Dispose() }
    $RootStream.CanRead | Should -BeFalse
    $WestStream.CanRead | Should -BeFalse
    { $Later.Registry.Resolve('stream', 'three') } | Should -Throw '*ProviderRegistry*'
    { $Runtime.GetGroup('west') } | Should -Throw '*disposed*'
    $Trace.ToArray() | Should -BeExactly @('one', 'three', 'two', 'root')
  }

  It 'rolls back the failed child, its siblings and the root even when one undo throws' {
    $Trace = [Collections.Generic.List[string]]::new()
    $Apply = {
      param($Context, $Config)
      $Context.Items.Trace = $Trace
      $Context.Effect({
          {
            param($Instance)
            $Instance.Items.Trace.Add($Instance.Id)
            if ($Instance.Id -ceq 'previous') { throw 'undo failed' }
          }
        })
      if ($Config.Fail) { throw 'apply failed' }
    }.GetNewClosure()
    $Definitions = @(
      @{ Id = 'root'; Apply = $Apply }
      @{ Id = 'previous'; Group = 'previous'; Apply = $Apply }
      @{ Id = 'failed'; Group = 'failed'; Config = @{ Fail = $true }; Apply = $Apply }
    )
    $Failure = { Start-DumplingsPluginRuntime -Plugin $Definitions } | Should -Throw '*apply failed*Rollback also failed*' -PassThru
    $Failure.Exception.ToString() | Should -Match 'undo failed'
    $Trace.ToArray() | Should -BeExactly @('failed', 'previous', 'root')
  }

  It 'requires globally unique instance IDs and rejects non-identifiers for a group' {
    $Apply = { throw 'Apply must not run.' }
    { Start-DumplingsPluginRuntime -Plugin @{ Id = 'item'; Group = ''; Apply = $Apply } } | Should -Throw '*Invalid group*'
    {
      Start-DumplingsPluginRuntime -Plugin @(
        @{ Id = 'item'; Group = 'one'; Apply = $Apply }
        @{ Id = 'item'; Group = 'two'; Apply = $Apply }
      )
    } | Should -Throw '*Duplicate plugin instance*'
  }
}
