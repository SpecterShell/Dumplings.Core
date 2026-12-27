#Requires -Version 7.6
# SPDX-License-Identifier: Apache-2.0

BeforeAll {
  Import-Module powershell-yaml -ErrorAction Stop
  foreach ($Name in 'PluginLayout', 'PluginStore') {
    Import-Module (Join-Path $PSScriptRoot "../Libraries/$Name.psm1") -ErrorAction Stop
  }

  function New-DescriptorFixture {
    param([string]$Store, [string]$Id, [hashtable]$Fields = @{}, [hashtable]$Files = @{}, [string[]]$Omit = @())

    $Path = (New-Item -ItemType Directory -Path (Join-Path $Store $Id) -Force).FullName
    $Metadata = [ordered]@{
      Id                = "'$Id'"
      Version           = "'0.1.0'"
      Description       = "'Descriptor fixture'"
      License           = "'MIT'"
      PowerShellVersion = "'7.6'"
      Dependencies      = '@()'
      Modules           = '@()'
    }
    foreach ($Key in $Omit) { $Metadata.Remove($Key) }
    foreach ($Key in $Fields.Keys) { $Metadata[$Key] = $Fields[$Key] }
    $Lines = foreach ($Key in $Metadata.Keys) { "  $Key = $($Metadata[$Key])" }
    Set-Content -LiteralPath (Join-Path $Path 'Plugin.psd1') -Value (@('@{') + $Lines + '}')
    $Contents = @{ 'README.md' = '# Descriptor fixture'; LICENSE = 'MIT' }
    foreach ($File in $Files.Keys) { $Contents[$File] = $Files[$File] }
    foreach ($File in $Contents.Keys) {
      if ($null -eq $Contents[$File]) { continue }
      $FilePath = Join-Path $Path $File
      $null = New-Item -ItemType Directory -Path (Split-Path -Parent $FilePath) -Force
      Set-Content -LiteralPath $FilePath -Value $Contents[$File]
    }
    $Path
  }

  function New-DescriptorRuntimeFixture([string]$Store) {
    New-DescriptorFixture $Store DescriptorProvider -Fields @{
      Runtime = "'Runtime.ps1'"; Defaults = "'Defaults.psd1'"; ConfigSchema = "'Config.schema.json'"
    } -Files @{
      'Defaults.psd1'      = "@{ Nested = @{ Prefix = 'base'; Label = 'default' } }"
      'Config.schema.json' = @'
{
  "type": "object",
  "required": ["Nested", "Count"],
  "properties": {
    "Nested": { "type": "object", "required": ["Prefix", "Label"] },
    "Count": { "type": "integer" }
  }
}
'@
      'Runtime.ps1'        = @'
$ApplyLog = Join-Path $PSScriptRoot 'applied.txt'
@{
  Provides = @('descriptor.input')
  Requires = @{}
  Apply = {
    param($Context, $Config)
    Add-Content -LiteralPath $ApplyLog -Value $Context.Id
    $Stream = [IO.MemoryStream]::new()
    $Context.Scope.Own($Stream)
    $Context.Provide('descriptor.input', @{
      Id = $Context.Id; Label = "$($Config.Nested.Prefix)/$($Config.Nested.Label)"; Count = $Config.Count; Stream = $Stream
    })
  }.GetNewClosure()
}
'@
    }
  }

  $SetUpDescriptorStore = {
    $Root = (New-Item -ItemType Directory -Path (Join-Path $TestDrive ([guid]::NewGuid()))).FullName
    $Store = Join-Path $Root 'Direct'
    $Preset = Join-Path $Root 'Preset.yaml'
    $StoreRow = "- { id: direct, name: 'core:plugin-store', config: { path: Direct } }"
  }
}

Describe 'Canonical plugin descriptor metadata' {
  BeforeEach { . $SetUpDescriptorStore }

  It 'preserves distinct case-sensitive dependency identities' {
    $Owner = New-DescriptorFixture $Store DescriptorFixture -Fields @{ Dependencies = "@('FixtureBase', 'fixturebase')" }
    $Descriptor = Read-DumplingsPluginDescriptor -Path (Join-Path $Owner 'Plugin.psd1')
    $Descriptor.Dependencies | Should -BeExactly @('FixtureBase', 'fixturebase')
  }

  It 'returns raw metadata with ordered owner-relative module paths and declared phases' {
    $Owner = New-DescriptorFixture $Store DescriptorFixture -Fields @{
      Dependencies = "@('FixtureBase')"
      Modules      = "@('Modules/Secondary.psm1', 'Primary.psd1')"
      Initialize   = "'Initialize.ps1'"
      Runtime      = "'Runtime.ps1'"
      Defaults     = "'Defaults.psd1'"
      ConfigSchema = "'Config.schema.json'"
    }

    $Descriptor = Read-DumplingsPluginDescriptor -Path (Join-Path $Owner 'Plugin.psd1')
    ($Descriptor -is [Collections.IDictionary]) | Should -BeTrue
    $Descriptor.Id | Should -BeExactly 'DescriptorFixture'
    $Descriptor.Version | Should -BeExactly '0.1.0'
    $Descriptor.Description | Should -BeExactly 'Descriptor fixture'
    $Descriptor.License | Should -BeExactly 'MIT'
    $Descriptor.PowerShellVersion | Should -BeExactly '7.6'
    $Descriptor.Dependencies | Should -BeExactly @('FixtureBase')
    $Descriptor.Modules | Should -BeExactly @('Modules/Secondary.psm1', 'Primary.psd1')
    $Descriptor.Initialize | Should -BeExactly 'Initialize.ps1'
    $Descriptor.Runtime | Should -BeExactly 'Runtime.ps1'
    $Descriptor.Defaults | Should -BeExactly 'Defaults.psd1'
    $Descriptor.ConfigSchema | Should -BeExactly 'Config.schema.json'
  }

  It 'rejects <Case>' -ForEach @(
    @{ Case = 'a field with incorrect casing'; Omit = @('Id'); Fields = @{ id = "'DescriptorFixture'" } }
    @{ Case = 'an unknown field'; Omit = @(); Fields = @{ Unexpected = '$true' } }
    @{ Case = 'the retired legacy Hooks field'; Omit = @(); Fields = @{ Hooks = "@('RunnerStarting')" } }
    @{ Case = 'a missing required field'; Omit = @('Modules'); Fields = @{} }
    @{ Case = 'an ID with incorrect casing'; Omit = @(); Fields = @{ Id = "'descriptorfixture'" } }
    @{ Case = 'an invalid package version'; Omit = @(); Fields = @{ Version = "'not-a-version'" } }
    @{ Case = 'a minimum PowerShell version below 7.6'; Omit = @(); Fields = @{ PowerShellVersion = "'7.5'" } }
    @{ Case = 'a scalar dependency'; Omit = @(); Fields = @{ Dependencies = "'FixtureBase'" } }
    @{ Case = 'a scalar module path'; Omit = @(); Fields = @{ Modules = "'Fixture.psm1'" } }
    @{ Case = 'a non-module entry'; Omit = @(); Fields = @{ Modules = "@('Fixture.ps1')" } }
    @{ Case = 'a noncanonical runtime filename'; Omit = @(); Fields = @{ Runtime = "'runtime.ps1'" } }
    @{ Case = 'a scalar Exports entry'; Omit = @(); Fields = @{ Modules = "@('Fixture.psm1')"; Exports = "'Get-Fixture'" } }
    @{ Case = 'a wildcard Exports entry'; Omit = @(); Fields = @{ Modules = "@('Fixture.psm1')"; Exports = "@('Get-*')" } }
    @{ Case = 'a case-insensitive duplicate Exports entry'; Omit = @(); Fields = @{ Modules = "@('Fixture.psm1')"; Exports = "@('Get-Fixture', 'get-fixture')" } }
    @{ Case = 'nonempty Exports on a moduleless plugin'; Omit = @(); Fields = @{ Modules = '@()'; Exports = "@('Get-Fixture')" } }
  ) {
    $Owner = New-DescriptorFixture $Store DescriptorFixture -Omit $Omit -Fields $Fields
    { Read-DumplingsPluginDescriptor -Path (Join-Path $Owner 'Plugin.psd1') } | Should -Throw '*Plugin.psd1*'
  }

  It 'accepts valid declarative Exports and empty Exports on moduleless plugins' {
    $WithMod = New-DescriptorFixture $Store DescriptorWithExports -Fields @{
      Activation = "'Lazy'"
      Modules    = "@('Fixture.psm1')"
      Exports    = "@('Get-Fixture', 'gfix')"
    }
    $Desc1 = Read-DumplingsPluginDescriptor -Path (Join-Path $WithMod 'Plugin.psd1')
    $Desc1.Exports | Should -BeExactly @('Get-Fixture', 'gfix')

    $NoMod = New-DescriptorFixture $Store DescriptorEmptyExports -Fields @{
      Activation = "'Lazy'"
      Modules    = '@()'
      Exports    = '@()'
    }
    $Desc2 = Read-DumplingsPluginDescriptor -Path (Join-Path $NoMod 'Plugin.psd1')
    @($Desc2.Exports) | Should -BeNullOrEmpty
  }

  It 'rejects invalid module path <ModulePath>' -ForEach @(
    @{ ModulePath = '../Fixture.psm1' }
    @{ ModulePath = '/Fixture.psm1' }
    @{ ModulePath = 'Fixture.psm1:stream' }
  ) {
    $Owner = New-DescriptorFixture $Store DescriptorFixture -Fields @{ Modules = "@('$ModulePath')" }
    { Read-DumplingsPluginDescriptor -Path (Join-Path $Owner 'Plugin.psd1') } | Should -Throw '*Invalid plugin-relative path*'
  }
}

Describe 'Canonical plugin store planning' {
  BeforeEach { . $SetUpDescriptorStore }

  It 'plans declared dependencies and ordered entrypoints without executing them' {
    $Base = New-DescriptorFixture $Store DescriptorBase -Fields @{ Modules = "@('Base.psm1')" } -Files @{
      'Base.psm1' = 'throw "Planning must not import a dependency module"'
    }
    $Legacy = New-DescriptorFixture $Store DescriptorAdapter -Fields @{ Dependencies = "@('DescriptorBase')"; Initialize = "'Initialize.ps1'" } -Files @{
      'Initialize.ps1' = 'throw "Planning must not run dependency initialization"'
    }
    $Owner = New-DescriptorFixture $Store DescriptorFixture -Fields @{
      Dependencies = "@('DescriptorAdapter')"
      Modules      = "@('Second.psm1', 'First.psm1')"
      Initialize   = "'Initialize.ps1'"
      Runtime      = "'Runtime.ps1'"
    } -Files @{
      'Second.psm1'    = 'throw "Planning must not import a module"'
      'First.psm1'     = 'throw "Planning must not import a module"'
      'Initialize.ps1' = 'throw "Planning must not run initialization"'
      'Runtime.ps1'    = 'throw "Planning must not run a factory"'
    }
    $null = New-DescriptorFixture $Store DescriptorUnselected -Fields @{ Modules = "@('Missing.psm1')" }
    Set-Content -LiteralPath $Preset $StoreRow, '- { name: DescriptorFixture }'

    $Plan = Get-DumplingsPluginLoadPlan -Path $Preset
    $Plan.Entries.Id | Should -BeExactly @('DescriptorBase', 'DescriptorAdapter', 'DescriptorFixture')
    $Plan.Directories | Should -BeExactly @($Base, $Legacy, $Owner)
    $Plan.Entries[1].Initialize | Should -BeExactly (Join-Path $Legacy 'Initialize.ps1')
    $Plan.Entries[2].Initialize | Should -BeExactly (Join-Path $Owner 'Initialize.ps1')
    $Plan.Entries[2].Runtime | Should -BeExactly (Join-Path $Owner 'Runtime.ps1')
    $Plan.Entries[2].Modules | Should -BeExactly @((Join-Path $Owner 'Second.psm1'), (Join-Path $Owner 'First.psm1'))
  }

  It 'rejects a selected plugin missing <Missing>' -ForEach @(
    @{ Missing = 'Owned.psm1' }
    @{ Missing = 'Initialize.ps1' }
    @{ Missing = 'Runtime.ps1' }
    @{ Missing = 'Defaults.psd1' }
    @{ Missing = 'Config.schema.json' }
    @{ Missing = 'README.md' }
    @{ Missing = 'LICENSE' }
  ) {
    $Files = @{
      'Owned.psm1'         = 'throw "Planning must not import a module"'
      'Initialize.ps1'     = 'throw "Planning must not run initialization"'
      'Runtime.ps1'        = 'throw "Planning must not run a factory"'
      'Defaults.psd1'      = '@{}'
      'Config.schema.json' = '{"type":"object"}'
    }
    $Files[$Missing] = $null
    $null = New-DescriptorFixture $Store DescriptorFixture -Fields @{
      Modules = "@('Owned.psm1')"; Initialize = "'Initialize.ps1'"; Runtime = "'Runtime.ps1'"
      Defaults = "'Defaults.psd1'"; ConfigSchema = "'Config.schema.json'"
    } -Files $Files
    Set-Content -LiteralPath $Preset $StoreRow, '- { name: DescriptorFixture }'

    { Get-DumplingsPluginLoadPlan -Path $Preset } | Should -Throw "*$(Split-Path -Leaf $Missing)*"
  }

  It 'rejects <Case> before importing anything' -ForEach @(
    @{ Case = 'an unknown dependency'; Link = 'DescriptorMissing'; Back = ''; ErrorText = '*missing plugin*DescriptorMissing*' }
    @{ Case = 'a mis-cased dependency'; Link = 'descriptorbase'; Back = '@()'; ErrorText = '*missing plugin*descriptorbase*' }
    @{ Case = 'a dependency cycle'; Link = 'DescriptorBase'; Back = "@('DescriptorFixture')"; ErrorText = '*cycle*' }
  ) {
    $null = New-DescriptorFixture $Store DescriptorFixture -Fields @{ Dependencies = "@('$Link')" }
    if ($Back) { $null = New-DescriptorFixture $Store DescriptorBase -Fields @{ Dependencies = $Back } }
    Set-Content -LiteralPath $Preset $StoreRow, '- { name: DescriptorFixture }'

    { Get-DumplingsPluginLoadPlan -Path $Preset } | Should -Throw $ErrorText
  }

  It 'rejects duplicate IDs from separate registered stores' {
    $null = New-DescriptorFixture $Store DescriptorFixture
    $null = New-DescriptorFixture (Join-Path $Root 'Other') DescriptorFixture
    Set-Content -LiteralPath $Preset $StoreRow, "- { id: other, name: 'core:plugin-store', config: { path: Other } }", '- { name: DescriptorFixture }'

    { Get-DumplingsPluginLoadPlan -Path $Preset } | Should -Throw '*Duplicate*DescriptorFixture*'
  }

  It 'rejects repeated module basenames before importing either implementation' {
    foreach ($Id in 'DescriptorFirst', 'DescriptorSecond') {
      $null = New-DescriptorFixture $Store $Id -Fields @{ Modules = "@('Repeated.psm1')" } -Files @{
        'Repeated.psm1' = 'throw "Planning must not import either module"'
      }
    }
    Set-Content -LiteralPath $Preset $StoreRow, '- { name: DescriptorFirst }', '- { name: DescriptorSecond }'
    { Get-DumplingsPluginLoadPlan -Path $Preset } | Should -Throw "*Module name 'Repeated'*not unique*"
  }

  It 'rejects competing public exports from different implementation modules' {
    foreach ($Id in 'DescriptorFirst', 'DescriptorSecond') {
      $null = New-DescriptorFixture $Store $Id -Fields @{ Modules = "@('$Id.psm1')" } -Files @{
        "$Id.psm1" = "function Get-DescriptorCollisionFixture { '$Id' }; Export-ModuleMember -Function Get-DescriptorCollisionFixture"
      }
    }
    Set-Content -LiteralPath $Preset $StoreRow, '- { name: DescriptorFirst }', '- { name: DescriptorSecond }'
    $Plan = Get-DumplingsPluginLoadPlan -Path $Preset
    try {
      { . Import-DumplingsPluginLoadPlan -Plan $Plan -PassThru } | Should -Throw '*Command*Get-DescriptorCollisionFixture*more than one*'
    } finally {
      Get-Module DescriptorFirst, DescriptorSecond | Remove-Module
    }
  }

  It 'loads an unchanged relocated plugin from a direct store and keeps normal PowerShell discovery' {
    $Source = New-DescriptorFixture (Join-Path $Root 'Checkout/Plugins') DescriptorFixture -Fields @{
      Modules = "@('DescriptorDiscoveryFixture.psm1')"
    } -Files @{
      'DescriptorDiscoveryFixture.psm1' = @'
function Get-DumplingsDescriptorDiscoveryFixture {
  <#
  .SYNOPSIS
    Return the descriptor discovery marker.
  #>
  'relocated'
}
Export-ModuleMember -Function Get-DumplingsDescriptorDiscoveryFixture
'@
    }
    $null = New-Item -ItemType Directory -Path $Store
    Copy-Item -LiteralPath $Source -Destination $Store -Recurse
    $Relocated = Join-Path $Store 'DescriptorFixture'
    $Metadata = Get-Item -LiteralPath (Join-Path $Relocated 'Plugin.psd1')
    $SourceHash = (Get-FileHash -LiteralPath (Join-Path $Source 'Plugin.psd1')).Hash
    $ModulePath = Join-Path $Relocated 'DescriptorDiscoveryFixture.psm1'
    $Metadata.IsReadOnly = $true
    Set-Content -LiteralPath $Preset $StoreRow, '- { name: DescriptorFixture }'

    try {
      $Plan = Get-DumplingsPluginLoadPlan -Path $Preset
      $Plan.Directories | Should -BeExactly $Relocated
      $Plan.Entries[0].Modules | Should -BeExactly $ModulePath
      $null = . Import-DumplingsPluginLoadPlan -Plan $Plan -PassThru
      (Get-FileHash -LiteralPath $Metadata.FullName).Hash | Should -BeExactly $SourceHash
      (Get-Item -LiteralPath $Metadata.FullName).IsReadOnly | Should -BeTrue

      $Command = @(Get-Command Get-DumplingsDescriptorDiscoveryFixture -All -ListImported)
      $Command.Count | Should -Be 1
      $Command[0].Module.Path | Should -BeExactly $ModulePath
      Get-DumplingsDescriptorDiscoveryFixture | Should -BeExactly 'relocated'
      (Get-Help Get-DumplingsDescriptorDiscoveryFixture).Synopsis | Should -BeExactly 'Return the descriptor discovery marker.'
      $Prefix = 'Get-DumplingsDescriptorDiscoveryFixt'
      (TabExpansion2 -InputScript $Prefix -CursorColumn $Prefix.Length).CompletionMatches.CompletionText |
        Should -Contain 'Get-DumplingsDescriptorDiscoveryFixture'
    } finally {
      Get-Module DescriptorDiscoveryFixture | Where-Object Path -CEQ $ModulePath | Remove-Module
      $Metadata.IsReadOnly = $false
    }
  }
}

Describe 'Canonical plugin activation' {
  BeforeEach { . $SetUpDescriptorStore }

  It 'merges defaults before schema validation, binds one of two instances, and disposes their resources' {
    $null = New-DescriptorRuntimeFixture $Store
    $null = New-DescriptorFixture $Store DescriptorConsumer -Fields @{ Runtime = "'Runtime.ps1'" } -Files @{
      'Runtime.ps1' = @'
@{
  Provides = @('descriptor.output')
  Requires = @{ 'descriptor.input' = $null }
  Apply = { param($Context) $Context.Provide('descriptor.output', $Context.Services['descriptor.input']) }
}
'@
    }
    Set-Content -LiteralPath $Preset $StoreRow, @'
- { id: first, name: DescriptorProvider, config: { Count: 1 } }
- { id: second, name: DescriptorProvider, config: { Count: 2, Nested: { Label: second } } }
- { id: use, name: DescriptorConsumer, bind: { descriptor.input: second } }
'@

    $Plan = Get-DumplingsPluginLoadPlan -Path $Preset
    $Loaded = . Import-DumplingsPluginLoadPlan -Plan $Plan -PassThru
    try {
      $First = $Loaded.Runtime.Registry.Resolve('descriptor.input', 'first')
      $Bound = $Loaded.Runtime.Registry.Resolve('descriptor.output', 'use')
      $First.Id | Should -BeExactly 'first'
      $First.Label | Should -BeExactly 'base/default'
      $First.Count | Should -Be 1
      $Bound.Id | Should -BeExactly 'second'
      $Bound.Label | Should -BeExactly 'base/second'
      $Bound.Count | Should -Be 2
      [object]::ReferenceEquals($First.Stream, $Bound.Stream) | Should -BeFalse
      $First.Stream.CanRead | Should -BeTrue
      $Bound.Stream.CanRead | Should -BeTrue
    } finally { $Loaded.Runtime.Dispose() }
    $First.Stream.CanRead | Should -BeFalse
    $Bound.Stream.CanRead | Should -BeFalse
  }

  It 'rejects an invalid merged row before any instance applies' {
    $Provider = New-DescriptorRuntimeFixture $Store
    Set-Content -LiteralPath $Preset $StoreRow, @'
- { id: valid, name: DescriptorProvider, config: { Count: 1 } }
- { id: invalid, name: DescriptorProvider, config: { Count: wrong-type } }
'@
    $Plan = Get-DumplingsPluginLoadPlan -Path $Preset

    {
      $Loaded = . Import-DumplingsPluginLoadPlan -Plan $Plan -PassThru
      if ($Loaded.Runtime) { $Loaded.Runtime.Dispose() }
    } | Should -Throw '*invalid*schema*'
    Test-Path -LiteralPath (Join-Path $Provider 'applied.txt') | Should -BeFalse
  }

  It 'rejects the descriptor-owned runtime member <Member>' -ForEach @(
    @{ Member = 'Id'; Value = "'override'" }
    @{ Member = 'Config'; Value = '@{}' }
  ) {
    $null = New-DescriptorFixture $Store DescriptorFixture -Fields @{ Runtime = "'Runtime.ps1'" } -Files @{
      'Runtime.ps1' = "@{ $Member = $Value; Apply = { throw 'Apply must not run' } }"
    }
    Set-Content -LiteralPath $Preset $StoreRow, '- { name: DescriptorFixture }'
    $Plan = Get-DumplingsPluginLoadPlan -Path $Preset

    { . Import-DumplingsPluginLoadPlan -Plan $Plan -PassThru } | Should -Throw "*member '$Member'*"
  }

  It 'imports a dependency module without running its disabled factory or loading unselected code' {
    $Dependency = New-DescriptorFixture $Store DescriptorDependency -Fields @{
      Modules = "@('DescriptorDependencyFixture.psm1')"; Runtime = "'Runtime.ps1'"
    } -Files @{
      'DescriptorDependencyFixture.psm1' = "function Get-DumplingsDescriptorDependencyFixture { 'dependency loaded' }"
      'Runtime.ps1'                      = 'throw "Do not run a dependency factory without an enabled row"'
    }
    $null = New-DescriptorFixture $Store DescriptorUnselected -Fields @{
      Modules = "@('Unused.psm1')"; Runtime = "'Runtime.ps1'"
    } -Files @{
      'Unused.psm1' = 'throw "Do not import an unselected module"'
      'Runtime.ps1' = 'throw "Do not run an unselected factory"'
    }
    $null = New-DescriptorFixture $Store DescriptorFixture -Fields @{
      Dependencies = "@('DescriptorDependency')"; Runtime = "'Runtime.ps1'"
    } -Files @{
      'Runtime.ps1' = @'
@{
  Provides = @('descriptor.selection')
  Requires = @{}
  Apply = { param($Context) $Context.Provide('descriptor.selection', (Get-DumplingsDescriptorDependencyFixture)) }
}
'@
    }
    Set-Content -LiteralPath $Preset $StoreRow, '- { name: DescriptorFixture }', '- { name: DescriptorDependency, disabled: true }'
    $Plan = Get-DumplingsPluginLoadPlan -Path $Preset
    $ModulePath = Join-Path $Dependency 'DescriptorDependencyFixture.psm1'
    $Loaded = $null
    try {
      $Loaded = . Import-DumplingsPluginLoadPlan -Plan $Plan -PassThru
      $Loaded.Runtime.Registry.Resolve('descriptor.selection', 'DescriptorFixture') | Should -BeExactly 'dependency loaded'
    } finally {
      if ($Loaded.Runtime) { $Loaded.Runtime.Dispose() }
      Get-Module DescriptorDependencyFixture | Where-Object Path -CEQ $ModulePath | Remove-Module
    }
  }
}
