# SPDX-License-Identifier: Apache-2.0
BeforeAll {
  Import-Module (Join-Path $PSScriptRoot '../Libraries/PluginRuntime.psm1') -ErrorAction Stop

  function New-RoleTestProvider ($Id, $Group = $null) {
    @{
      Id = $Id; Group = $Group; Provides = 'fixture.read'
      Apply = { param($Context) $Context.Provide('fixture.read', $Context.Id) }
    }
  }
}

Describe 'Typed plugin roles' {
  It 'binds multiple roles for the same capability and preserves explicit order' {
    $Reader = @{
      Id       = 'consumer'
      Requires = @{
        sources  = @{ Capability = 'fixture.read'; Multiple = $true }
        read     = @{ Capability = 'fixture.read' }
        disabled = @{ Capability = 'fixture.read'; Multiple = $true; Optional = $true }
        unbound  = @{ Capability = 'fixture.read'; Multiple = $true; Optional = $true }
        extra    = @{ Capability = 'fixture.read'; Optional = $true }
      }
      Bind     = @{ sources = @('second', 'first'); read = 'first'; disabled = @(); extra = $null }
      Apply    = {}
    }
    $Runtime = Start-DumplingsPluginRuntime -Plugin $Reader, (New-RoleTestProvider first), (New-RoleTestProvider second)
    try {
      $Services = $Runtime.GetServices('consumer')
      $Services.sources | Should -Be @('second', 'first')
      $Services.read | Should -Be 'first'
      $Services.disabled.Count | Should -Be 0
      $Services.ContainsKey('unbound') | Should -BeFalse
      $Services.ContainsKey('extra') | Should -BeFalse
    } finally { $Runtime.Dispose() }
  }

  It 'rejects <Reason> without executing the plugin' -ForEach @(
    @{ Reason = 'a scalar for an array role'; Multiple = $true; Value = 'first'; Error = '*array binding*' }
    @{ Reason = 'an empty required list'; Multiple = $true; Value = @(); Error = '*at least one provider*' }
    @{ Reason = 'duplicate IDs'; Multiple = $true; Value = @('first', 'first'); Error = '*duplicate provider ID*' }
    @{ Reason = 'an array for a singleton role'; Multiple = $false; Value = @('first'); Error = '*invalid provider ID*' }
    @{ Reason = 'a missing provider'; Multiple = $false; Value = 'fake'; Error = '*does not provide it in scope*' }
    @{ Reason = 'a provider with an incompatible capability'; Multiple = $true; Value = @('other'); Error = '*does not provide it*' }
  ) {
    $Provider = New-RoleTestProvider first
    $Other = @{ Id = 'other'; Provides = 'fixture.write'; Apply = { throw 'unexpected apply' } }
    $Consumer = @{ Id = 'consumer'; Requires = @{ read = @{ Capability = 'fixture.read'; Multiple = $Multiple } }; Bind = @{ read = $Value }; Apply = { throw 'unexpected apply' } }
    { Start-DumplingsPluginRuntime -Plugin $Other, $Provider, $Consumer } | Should -Throw $Error
  }

  It 'rejects cycles introduced by array edges' {
    $First = New-RoleTestProvider first
    $Second = New-RoleTestProvider second
    $First.Requires = @{ sources = @{ Capability = 'fixture.read'; Multiple = $true } }
    $First.Bind = @{ sources = @('second') }
    $Second.Requires = @{ 'fixture.read' = 'first' }
    { Start-DumplingsPluginRuntime -Plugin $First, $Second } | Should -Throw '*dependency cycle*'
  }

  It 'does not implicitly inherit services or cross a parent named group' {
    $Parent = Start-DumplingsPluginRuntime -Plugin (New-RoleTestProvider root), (New-RoleTestProvider private -Group hidden)
    try {
      $Consumer = @{ Id = 'consumer'; Requires = @{ read = @{ Capability = 'fixture.read' } }; Apply = {} }
      { Start-DumplingsPluginRuntime -Plugin $Consumer -Parent $Parent } | Should -Throw '*no instance provides it*'
      $Consumer.Bind = @{ read = 'private' }
      { Start-DumplingsPluginRuntime -Plugin $Consumer -Parent $Parent } | Should -Throw '*does not provide it in scope*'
      $Consumer.Bind = @{ read = 'root' }
      { Start-DumplingsPluginRuntime -Plugin $Consumer -Parent $Parent -HideParentId root } | Should -Throw '*does not provide it in scope*'
      { Start-DumplingsPluginRuntime -Plugin $Consumer, (New-RoleTestProvider root -Group private) -Parent $Parent } | Should -Throw '*does not provide it in scope*'
      $Consumer.Group = 'child'
      { Start-DumplingsPluginRuntime -Plugin $Consumer -Parent $Parent } | Should -Throw '*does not provide it in scope*'
    } finally { $Parent.Dispose() }
  }

  It 'rolls back scoped allocations on an Apply failure without touching the parent scope' {
    $ParentResource = [IO.MemoryStream]::new()
    $ChildResource = [IO.MemoryStream]::new()
    $First = @{
      Id = 'parent'; Provides = 'fixture.read'
      Apply = {
        param($Context)
        $Context.Scope.Own($ParentResource)
        $Context.Provide('fixture.read', $ParentResource)
      }.GetNewClosure()
    }
    $Parent = Start-DumplingsPluginRuntime -Plugin $First
    $Scope = [Dumplings.Core.ResourceScope]::new('task')
    try {
      $Child = @{
        Id = 'child'; Requires = @{ read = @{ Capability = 'fixture.read' } }; Bind = @{ read = 'parent' }
        Apply = {
          param($Context)
          $Context.Scope.Own($ChildResource)
          throw 'child failed'
        }.GetNewClosure()
      }
      { Start-DumplingsPluginRuntime -Plugin $Child -Parent $Parent -Scope $Scope } | Should -Throw '*child failed*'
      $ChildResource.CanRead | Should -BeFalse
      $ParentResource.CanRead | Should -BeTrue
    } finally { $Scope.Dispose(); $Parent.Dispose() }
  }
}
