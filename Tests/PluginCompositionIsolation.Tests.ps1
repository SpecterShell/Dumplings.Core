#Requires -Version 7.4
# SPDX-License-Identifier: Apache-2.0

Describe 'Plugin service binding isolation' {
  BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../Libraries/PluginRuntime.psm1') -ErrorAction Stop
    Import-Module (Join-Path $PSScriptRoot '../Libraries/PluginLayout.psm1') -ErrorAction Stop

    function New-CompositionFixture([string]$Root, [string]$Label, [string]$AdditionalModule) {
      $Owner = (New-Item -ItemType Directory -Path "$Root/Plugins/FixtureProvider" -Force).FullName
      $Module = Join-Path $Owner 'FixtureProvider.psm1'
      $ModuleEntries = @("'FixtureProvider.psm1'"; if ($AdditionalModule) { "'$AdditionalModule'" }) -join ', '
      Set-Content -LiteralPath (Join-Path $Owner 'README.md') 'Offline plugin service fixture'
      Set-Content -LiteralPath (Join-Path $Owner 'LICENSE') 'Apache-2.0'
      Set-Content -LiteralPath (Join-Path $Owner 'Plugin.psd1') -Value @"
@{
  Id = 'FixtureProvider'
  Version = '1.0.0'
  Description = 'Offline plugin service fixture'
  License = 'Apache-2.0'
  PowerShellVersion = '7.4'
  Dependencies = @()
  Modules = @($ModuleEntries)
}
"@
      Set-Content -LiteralPath $Module -Value "function Get-DumplingsCompositionMarker { '$Label' }"
      @{ Owner = $Owner; Module = $Module; Store = Split-Path $Owner -Parent | Split-Path -Parent }
    }
  }

  It 'binds identical command and module names to their selected stores and disposes each runtime independently' {
    $First = New-CompositionFixture "$TestDrive/first" 'first'
    $Second = New-CompositionFixture "$TestDrive/second" 'second'
    function Get-DumplingsCompositionMarker { throw 'Ambient command must not be bound.' }
    { New-DumplingsPluginServiceDefinition -Path $First.Store -Plugin FixtureProvider } | Should -Throw '*no imported injectable commands*'

    $Modules = [Collections.Generic.List[psmoduleinfo]]::new()
    $Runtimes = [Collections.Generic.List[IDisposable]]::new()
    try {
      $Modules.Add((Import-Module -Name $First.Module -PassThru -Scope Local -ErrorAction Stop))
      { New-DumplingsPluginServiceDefinition -Path $Second.Store -Plugin FixtureProvider } | Should -Throw '*no imported injectable commands*'
      $Modules.Add((Import-Module -Name $Second.Module -PassThru -Scope Local -ErrorAction Stop))
      $Consumer = @{
        Id = 'FixtureConsumer'; Requires = @{ FixtureProvider = 'FixtureProvider' }; Provides = 'fixture.command'
        Apply = { param($Context) $Context.Provide('fixture.command', $Context.Services['FixtureProvider']['Get-DumplingsCompositionMarker']) }
      }
      foreach ($Stage in $First, $Second) {
        $Definition = New-DumplingsPluginServiceDefinition -Path $Stage.Store -Plugin FixtureProvider
        $Runtimes.Add((Start-DumplingsPluginRuntime -Plugin $Definition, $Consumer -Confirm:$false))
      }
      $FirstCommand = $Runtimes[0].Registry.Resolve('fixture.command', 'FixtureConsumer')
      $SecondCommand = $Runtimes[1].Registry.Resolve('fixture.command', 'FixtureConsumer')
      $FirstCommand.Module.Path | Should -BeExactly $First.Module
      $SecondCommand.Module.Path | Should -BeExactly $Second.Module
      & $FirstCommand | Should -BeExactly 'first'
      & $SecondCommand | Should -BeExactly 'second'
      $Runtimes[0].Dispose()
      { $Runtimes[0].Registry.Resolve('fixture.command', 'FixtureConsumer') } | Should -Throw '*ProviderRegistry*'
      & ($Runtimes[1].Registry.Resolve('fixture.command', 'FixtureConsumer')) | Should -BeExactly 'second'
    } finally {
      foreach ($Runtime in $Runtimes) { $Runtime.Dispose() }
      foreach ($Module in $Modules) { Remove-Module -ModuleInfo $Module -ErrorAction Stop }
    }
  }

  It 'uses the defining module when another declared module also re-exports the command' {
    $Stage = New-CompositionFixture "$TestDrive/reexported" 'nested' 'FixtureLeaf.psm1'
    $Leaf = Join-Path $Stage.Owner 'FixtureLeaf.psm1'
    Move-Item -LiteralPath $Stage.Module -Destination $Leaf
    Set-Content -LiteralPath $Stage.Module -Value @'
Import-Module (Join-Path $PSScriptRoot 'FixtureLeaf.psm1') -Scope Local -ErrorAction Stop
Export-ModuleMember -Function Get-DumplingsCompositionMarker
'@
    $Module = Import-Module -Name $Stage.Module -PassThru -Scope Local -ErrorAction Stop
    try {
      $Definition = New-DumplingsPluginServiceDefinition -Path $Stage.Store -Plugin FixtureProvider
      $Runtime = Start-DumplingsPluginRuntime -Plugin $Definition -Confirm:$false
      try {
        $Command = $Runtime.Registry.Resolve('FixtureProvider', 'FixtureProvider')['Get-DumplingsCompositionMarker']
        $Command.Module.Path | Should -BeExactly $Leaf
        & $Command | Should -BeExactly 'nested'
      } finally { $Runtime.Dispose() }
    } finally { Remove-Module -ModuleInfo $Module -ErrorAction Stop }
  }

  It 'rejects two declared modules that export separate definitions of the same command' {
    $Stage = New-CompositionFixture "$TestDrive/ambiguous" 'first' 'FixtureOther.psm1'
    $OtherModule = Join-Path $Stage.Owner 'FixtureOther.psm1'
    Copy-Item -LiteralPath $Stage.Module -Destination $OtherModule
    $Modules = [Collections.Generic.List[psmoduleinfo]]::new()
    try {
      $Modules.Add((Import-Module -Name $Stage.Module -PassThru -Scope Local -ErrorAction Stop))
      $Modules.Add((Import-Module -Name $OtherModule -PassThru -Scope Local -ErrorAction Stop))
      { New-DumplingsPluginServiceDefinition -Path $Stage.Store -Plugin FixtureProvider } | Should -Throw '*found 2*'
    } finally {
      foreach ($Module in $Modules) { Remove-Module -ModuleInfo $Module -ErrorAction Stop }
    }
  }
}
