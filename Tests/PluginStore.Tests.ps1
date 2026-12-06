BeforeAll {
  Import-Module powershell-yaml -ErrorAction Stop
  Import-Module (Join-Path $PSScriptRoot '../Libraries/PluginStore.psm1') -ErrorAction Stop

  function New-StoreFixturePlugin([string]$Store, [string]$Id, [string]$Entries) {
    $path = (New-Item -ItemType Directory -Path (Join-Path $Store $Id) -Force).FullName
    Set-Content -LiteralPath (Join-Path $path 'README.md') 'Offline plugin store fixture'
    Set-Content -LiteralPath (Join-Path $path 'LICENSE') 'Apache-2.0'
    Set-Content -LiteralPath (Join-Path $path 'Plugin.psd1') @"
@{
  Id = '$Id'
  Version = '1.0.0'
  Description = 'Offline plugin store fixture'
  License = 'Apache-2.0'
  PowerShellVersion = '7.4'
  $Entries
}
"@
    $path
  }
}

Describe 'Runner plugin stores' {
  BeforeEach {
    $Root = (New-Item -ItemType Directory (Join-Path $TestDrive ([guid]::NewGuid()))).FullName
    $Preset = Join-Path $Root 'Runner.yaml'
  }

  It 'resolves the selected closure across stores without executing owned entrypoints' {
    $Source = Join-Path $Root 'Source checkout/Plugins'
    $External = Join-Path $Root 'External'
    $Application = New-StoreFixturePlugin $Source Application @'
  Dependencies = @('Dependency')
  Modules = @('Application.psm1')
  Initialize = 'Initialize.ps1'
'@
    $Dependency = New-StoreFixturePlugin $External Dependency "Dependencies = @(); Modules = @('Dependency.psm1'); Runtime = 'Runtime.ps1'"
    $Unused = New-StoreFixturePlugin $Source Unused "Dependencies = @('Absent'); Modules = @(); Initialize = 'Initialize.ps1'"
    $null = New-StoreFixturePlugin (Join-Path $Root 'Unregistered') Absent 'Dependencies = @(); Modules = @()'
    Set-Content -LiteralPath (Join-Path $Application 'Application.psm1') 'throw "Planning must not import modules"'
    Set-Content -LiteralPath (Join-Path $Application 'Initialize.ps1') 'throw "Planning must not initialize plugins"'
    Set-Content -LiteralPath (Join-Path $Dependency 'Dependency.psm1') 'throw "Planning must not import modules"'
    Set-Content -LiteralPath (Join-Path $Dependency 'Runtime.ps1') 'throw "Planning must not run a runtime factory"'
    Set-Content -LiteralPath (Join-Path $Unused 'Index.ps1') 'throw "Planning must not discover module-wide indexes"'
    Set-Content -LiteralPath $Preset @'
- { id: builtin, name: 'core:plugin-store', config: { path: 'Source checkout' } }
- { id: external, name: 'core:plugin-store', config: { path: External } }
- { name: Application }
'@

    $Plan = Get-DumplingsPluginLoadPlan -Path $Preset
    $Plan.Entries.Id | Should -BeExactly @('Dependency', 'Application')
    $Plan.Directories | Should -BeExactly @($Dependency, $Application)
    $Plan.Entries[0].Modules | Should -BeExactly @(Join-Path $Dependency 'Dependency.psm1')
    $Plan.Entries[0].Runtime | Should -BeNullOrEmpty
    $Plan.Entries[1].Initialize | Should -BeExactly (Join-Path $Application 'Initialize.ps1')
    $Plan.Entries[1].Modules | Should -BeExactly @(Join-Path $Application 'Application.psm1')
    $Plan.Instances.get_Count() | Should -Be 0
    $Plan.Rows.Id | Should -BeExactly @('builtin', 'external', 'Application')
  }

  It 'rejects colliding module basenames across the selected closure' {
    $Store = Join-Path $Root 'Installed/Plugins'
    $Application = New-StoreFixturePlugin $Store Application "Dependencies = @('Dependency'); Modules = @('Shared.psm1')"
    $Dependency = New-StoreFixturePlugin $Store Dependency "Dependencies = @(); Modules = @('shared.psd1')"
    Set-Content -LiteralPath (Join-Path $Application 'Shared.psm1') 'throw "Unexpected module import"'
    Set-Content -LiteralPath (Join-Path $Dependency 'shared.psd1') "@{ ModuleVersion = '1.0.0' }"
    Set-Content -LiteralPath $Preset "- { id: installed, name: 'core:plugin-store', config: { path: Installed } }`n- { name: Application }"
    { Get-DumplingsPluginLoadPlan -Path $Preset } | Should -Throw '*Module name*not unique*'
  }

  It 'dot-sources shared initialization in the caller and returns a command-only result on request' {
    $Plugin = New-StoreFixturePlugin (Join-Path $Root 'Builtin') Application "Dependencies = @(); Modules = @(); Initialize = 'Initialize.ps1'"
    Set-Content -LiteralPath (Join-Path $Plugin 'Initialize.ps1') @'
class PluginStoreFixtureClass { [int]$Value = 42 }
function Get-PluginStoreFixtureMarker { 'plugin-store-fixture' }
'@
    Set-Content -LiteralPath $Preset "- { id: builtin, name: 'core:plugin-store', config: { path: Builtin } }`n- { name: Application }"

    $PassThru = $false
    $Plan = Get-DumplingsPluginLoadPlan -Path $Preset
    $Loaded = . Import-DumplingsPluginLoadPlan -Plan $Plan -PassThru
    (New-Object -TypeName PluginStoreFixtureClass).Value | Should -Be 42
    (Get-PluginStoreFixtureMarker) | Should -BeExactly 'plugin-store-fixture'
    $Loaded.Runtime | Should -BeNullOrEmpty
    $PassThru | Should -BeFalse
  }

  It 'configures and binds selected generic definitions across stores, then closes the runtime' {
    $RuntimeEntries = "Dependencies = @(); Modules = @(); Runtime = 'Runtime.ps1'"
    $Provider = New-StoreFixturePlugin (Join-Path $Root 'Providers') Provider "$RuntimeEntries; Defaults = 'Defaults.psd1'"
    $Consumer = New-StoreFixturePlugin (Join-Path $Root 'Consumers') Consumer $RuntimeEntries
    $Unselected = New-StoreFixturePlugin (Join-Path $Root 'Consumers') Unselected $RuntimeEntries
    Set-Content -LiteralPath (Join-Path $Unselected 'Runtime.ps1') 'throw "Unselected factories must not run."'
    Set-Content -LiteralPath (Join-Path $Provider 'Defaults.psd1') "@{ Nested = @{ Default = 'base'; Label = 'default' } }"
    Set-Content -LiteralPath (Join-Path $Provider 'Runtime.ps1') @'
@{
  Provides = @('fixture.input')
  Apply = {
    param($Context, $Config)
    if ($Config.Nested.Label -eq 'bomb') { throw 'Disabled instances must not run Apply.' }
    $Stream = [IO.MemoryStream]::new()
    $Context.Scope.Own($Stream)
    $Context.Provide('fixture.input', @{ Label = "$($Config.Nested.Default)/$($Config.Nested.Label)"; Stream = $Stream })
  }
}
'@
    Set-Content -LiteralPath (Join-Path $Consumer 'Runtime.ps1') @'
@{
  Provides = @('fixture.output'); Requires = @{ 'fixture.input' = $null; 'fixture.retained' = @{ Capability = 'fixture.input' } }
  Apply = { param($Context, $Config) $Context.Provide('fixture.output', $Context.Services['fixture.input']) }
}
'@
    Set-Content -LiteralPath $Preset @'
- { id: sources, name: 'core:plugin-store', config: { path: Providers } }
- { id: consumers, name: 'core:plugin-store', config: { path: Consumers } }
- { id: skipped-store, name: 'core:plugin-store', config: { path: Absent } }
- { id: skipped-store, disabled: true }
- { id: first, name: Provider }
- { id: second, name: Provider, disabled: true, config: { Nested: { Default: replaced, Label: replaced }, Old: true } }
- { id: second, disabled: false, config: { Nested: { Label: second } } }
- { id: disabled, name: Provider, config: { Nested: { Label: bomb } } }
- { id: disabled, disabled: true }
- { id: use, name: Consumer, bind: { fixture.input: first, fixture.retained: first } }
- { id: use, bind: { fixture.input: second } }
'@
    $Plan = Get-DumplingsPluginLoadPlan -Path $Preset
    $Plan.Rows.Id | Should -BeExactly @('sources', 'consumers', 'skipped-store', 'first', 'second', 'disabled', 'use')
    $Plan.Instances['second'].Config['Old'] | Should -BeTrue
    $Plan.Instances['second'].Config.Nested['Default'] | Should -BeExactly 'replaced'
    $Plan.Instances['use'].Bind['fixture.retained'] | Should -BeExactly 'first'
    $Loaded = . Import-DumplingsPluginLoadPlan -Plan $Plan -PassThru
    try {
      $Registry = $Loaded.Runtime.Registry
      $First = $Registry.Resolve('fixture.input', 'first')
      $Result = $Registry.Resolve('fixture.output', 'use')
      $First.Label | Should -BeExactly 'base/default'
      $Result.Label | Should -BeExactly 'replaced/second'
      $Result.Stream.CanRead | Should -BeTrue
      { $Registry.Resolve('fixture.input', 'disabled') } | Should -Throw '*disabled*'
    } finally { $Loaded.Runtime.Dispose() }
    $First.Stream.CanRead | Should -BeFalse
    $Result.Stream.CanRead | Should -BeFalse
  }

  It 'activates one owner in multiple groups, with local bindings and independent teardown' {
    $Store = Join-Path $Root 'Builtin'
    $Provider = New-StoreFixturePlugin $Store Provider "Dependencies = @(); Modules = @(); Runtime = 'Runtime.ps1'"
    $Consumer = New-StoreFixturePlugin $Store Consumer "Dependencies = @('Provider'); Modules = @(); Runtime = 'Runtime.ps1'"
    Set-Content -LiteralPath (Join-Path $Provider 'Runtime.ps1') @'
@{
  Provides = 'input'
  Apply = {
    param($Context, $Config)
    $Stream = [IO.MemoryStream]::new()
    $Context.Scope.Own($Stream)
    $Context.Provide('input', @{ Label = $Config.Label; Stream = $Stream })
  }
}
'@
    Set-Content -LiteralPath (Join-Path $Consumer 'Runtime.ps1') @'
@{
  Requires = @{ input = $null }; Provides = 'result'
  Apply = { param($Context) $Context.Provide('result', $Context.Services['input']) }
}
'@
    Set-Content -LiteralPath $Preset @'
- { id: builtin, name: 'core:plugin-store', config: { path: Builtin } }
- { id: primary, name: Provider, group: west, config: { Label: primary } }
- { id: alternate, name: Provider, group: west, config: { Label: alternate } }
- { id: east, name: Provider, group: east, config: { Label: east } }
- { id: root, name: Provider, group: east, config: { Label: root } }
- { id: root, group: null }
- { id: west-use, name: Consumer, group: west, bind: { input: alternate } }
- { id: east-use, name: Consumer, group: east }
'@
    $Plan = Get-DumplingsPluginLoadPlan -Path $Preset
    $Plan.Entries.Id | Should -BeExactly @('Provider', 'Consumer')
    $Plan.Instances['west-use'].Group | Should -BeExactly 'west'
    $Plan.Instances['root'].Group | Should -BeNullOrEmpty
    $Loaded = . Import-DumplingsPluginLoadPlan -Plan $Plan -PassThru
    $Runtime = $Loaded.Runtime
    try {
      $West = $Runtime.GetGroup('west')
      $East = $Runtime.GetGroup('east')
      $WestResult = $West.Registry.Resolve('result', 'west-use')
      $EastResult = $East.Registry.Resolve('result', 'east-use')
      $WestResult.Label | Should -BeExactly 'alternate'
      $EastResult.Label | Should -BeExactly 'east'
      $Runtime.Registry.Resolve('input', '').Label | Should -BeExactly 'root'
      $West.Dispose()
      $WestResult.Stream.CanRead | Should -BeFalse
      $EastResult.Stream.CanRead | Should -BeTrue
    } finally { $Runtime.Dispose() }
    $EastResult.Stream.CanRead | Should -BeFalse

    # The owner dependency is still in the code load plan. It grants no service access.
    Add-Content -LiteralPath $Preset "- { id: west-use, bind: { input: east } }"
    $InvalidPlan = Get-DumplingsPluginLoadPlan -Path $Preset
    $InvalidPlan.Entries.Id | Should -BeExactly @('Provider', 'Consumer')
    { . Import-DumplingsPluginLoadPlan -Plan $InvalidPlan } | Should -Throw '*west*east*does not provide*'
  }

  It 'contributes capabilities across stores via Cordis Effect and auto-unregisters on disposal' {
    $Builtin = Join-Path $Root 'Builtin'
    $RuntimeEntries = "Dependencies = @(); Modules = @(); Runtime = 'Runtime.ps1'"
    $Pipeline = New-StoreFixturePlugin $Builtin Pipeline.Host $RuntimeEntries
    $Contributor = New-StoreFixturePlugin (Join-Path $Root 'Independent/Plugins') Pipeline.Contributor $RuntimeEntries
    $Unselected = New-StoreFixturePlugin $Builtin Pipeline.Unused $RuntimeEntries
    Set-Content -LiteralPath (Join-Path $Unselected 'Runtime.ps1') 'throw "Core must not load unselected runtime factories."'
    Set-Content -LiteralPath (Join-Path $Pipeline 'Runtime.ps1') @'
@{
  Provides = @('fixture.pipeline')
  Apply = {
    param($Context)
    $Items = [Collections.Generic.List[string]]::new()
    $Service = [pscustomobject]@{
      Items = $Items
      Register = {
        param([string]$Entry)
        $List = $Items
        $List.Add($Entry)
        { $null = $List.Remove($Entry) }.GetNewClosure()
      }.GetNewClosure()
    }
    $Context.Provide('fixture.pipeline', $Service)
  }
}
'@
    Set-Content -LiteralPath (Join-Path $Contributor 'Runtime.ps1') @'
@{
  Requires = @{ 'fixture.pipeline' = $null }
  Apply = {
    param($Context, $Config)
    $Context.Effect({
      param($Ctx)
      & $Ctx.Services['fixture.pipeline'].Register $Config.Entry
    })
  }
}
'@
    Set-Content -LiteralPath $Preset @'
- { id: builtin, name: 'core:plugin-store', config: { path: Builtin } }
- { id: external, name: 'core:plugin-store', config: { path: Independent } }
- { id: host-pipe, name: Pipeline.Host }
- { id: contrib-a, name: Pipeline.Contributor, config: { Entry: alpha } }
'@
    $Patch = Join-Path $Root 'Patch.yaml'
    Set-Content -LiteralPath $Patch @'
- { id: contrib-b, name: Pipeline.Contributor, config: { Entry: beta } }
'@

    $Plan = Get-DumplingsPluginLoadPlan -Path $Preset -PatchPath $Patch
    ($Plan.Entries | Where-Object Id -CEQ 'Pipeline.Contributor').Runtime | Should -BeExactly (Join-Path $Contributor 'Runtime.ps1')
    $Loaded = . Import-DumplingsPluginLoadPlan -Plan $Plan -PassThru
    $PipeService = $Loaded.Runtime.Registry.Resolve('fixture.pipeline', 'host-pipe')
    try {
      @($PipeService.Items) | Should -BeExactly @('alpha', 'beta')
    } finally { $Loaded.Runtime.Dispose() }
    @($PipeService.Items) | Should -HaveCount 0
  }

  It 'rejects <Diagnostic>' -ForEach @(
    @{ Selection = 'Absent'; Entry = 'Owned.psm1'; Diagnostic = 'Unknown plugin' }
    @{ Selection = 'Application'; Entry = '../Outside.psm1'; Diagnostic = 'Invalid plugin-relative path' }
    @{ Selection = 'Application'; Entry = 'Init.ps1'; Diagnostic = 'Invalid module entry' }
    @{ Selection = 'Application'; Entry = 'Absent.psm1'; Diagnostic = 'missing its entry point' }
  ) {
    $null = New-StoreFixturePlugin (Join-Path $Root 'Registered') Application "Dependencies = @(); Modules = @('$Entry')"
    $null = New-StoreFixturePlugin (Join-Path $Root 'Unregistered') Absent 'Dependencies = @(); Modules = @()'
    Set-Content -LiteralPath $Preset "- { id: builtin, name: 'core:plugin-store', config: { path: Registered } }`n- { name: $Selection }"
    { Get-DumplingsPluginLoadPlan -Path $Preset } | Should -Throw "*$Diagnostic*"
  }

  It 'loads a dependency without activating its unrequested runtime, including when its own row is disabled' {
    $Store = Join-Path $Root 'Builtin'
    $Consumer = New-StoreFixturePlugin $Store Consumer "Dependencies = @('Dependency'); Modules = @(); Runtime = 'Runtime.ps1'"
    $Dependency = New-StoreFixturePlugin $Store Dependency "Dependencies = @(); Modules = @(); Initialize = 'Initialize.ps1'; Runtime = 'Runtime.ps1'"
    Set-Content -LiteralPath (Join-Path $Dependency 'Initialize.ps1') 'function Get-RunnerDependencyValue { "dependency loaded" }'
    Set-Content -LiteralPath (Join-Path $Dependency 'Runtime.ps1') 'throw "Dependency factory must not run"'
    Set-Content -LiteralPath (Join-Path $Consumer 'Runtime.ps1') @'
if ((Get-RunnerDependencyValue) -cne 'dependency loaded') { throw 'Dependency was not loaded.' }
@{ Provides = @('fixture.consumer'); Apply = { param($Context) $Context.Provide('fixture.consumer', $Context.Id) } }
'@
    Set-Content -LiteralPath $Preset @'
- { id: builtin, name: 'core:plugin-store', config: { path: Builtin } }
- { name: Consumer }
- { name: Dependency, disabled: true }
'@
    $Plan = Get-DumplingsPluginLoadPlan -Path $Preset
    $Plan.Entries.Id | Should -BeExactly @('Dependency', 'Consumer')
    $Plan.Entries[0].Runtime | Should -BeNullOrEmpty
    $Loaded = . Import-DumplingsPluginLoadPlan -Plan $Plan -PassThru
    try { $Loaded.Runtime.Registry.Resolve('fixture.consumer', 'Consumer') | Should -BeExactly 'Consumer' }
    finally { $Loaded.Runtime.Dispose() }
  }

  It 'rejects config, bind or group on command-only plugin rows' -ForEach @(
    @{ Setting = 'config: { ignored: true }' }
    @{ Setting = 'bind: { fixture.input: other }' }
    @{ Setting = 'group: private' }
  ) {
    $null = New-StoreFixturePlugin (Join-Path $Root 'Builtin') Application 'Dependencies = @(); Modules = @()'
    Set-Content -LiteralPath $Preset "- { id: builtin, name: 'core:plugin-store', config: { path: Builtin } }`n- { name: Application, $Setting }"
    { Get-DumplingsPluginLoadPlan -Path $Preset } | Should -Throw "*Command-only plugin 'Application'*"
  }

  It 'rejects malformed row input: <Diagnostic>' -ForEach @(
    @{ Document = "Version: 1`nStores: {}`nPlugins: []"; Diagnostic = 'row sequence' }
    @{ Document = "- { name: Application }`n---`n- { name: Other }"; Diagnostic = 'row sequence' }
    @{ Document = '- { id: application, disabled: true }'; Diagnostic = 'must declare a name' }
    @{ Document = "- { id: same, name: Application }`n- { id: same, name: Other }"; Diagnostic = 'Cannot change the name' }
    @{ Document = '- { name: Application, disabled: "true" }'; Diagnostic = 'Boolean' }
    @{ Document = '- { name: Application, config: [] }'; Diagnostic = 'config must be a map' }
    @{ Document = '- { name: Application, bind: [] }'; Diagnostic = 'bind must be a map' }
    @{ Document = '- { name: Application, group: [] }'; Diagnostic = 'Invalid group' }
    @{ Document = "- { id: builtin, name: 'core:plugin-store', group: private, config: { path: Builtin } }"; Diagnostic = 'must declare only config.path' }
    @{ Document = '- { name: Application, inject: {} }'; Diagnostic = "field 'inject'" }
  ) {
    Set-Content -LiteralPath $Preset $Document
    { Get-DumplingsPluginLoadPlan -Path $Preset } | Should -Throw "*$Diagnostic*"
  }

  It 'rejects an ambiguous runtime factory without applying either definition' {
    $Plugin = New-StoreFixturePlugin (Join-Path $Root 'Builtin') Application "Dependencies = @(); Modules = @(); Runtime = 'Runtime.ps1'"
    Set-Content -LiteralPath (Join-Path $Plugin 'Runtime.ps1') @'
@{ Apply = { throw 'Unexpected activation' } }
@{ Apply = { throw 'Unexpected activation' } }
'@
    Set-Content -LiteralPath $Preset "- { id: builtin, name: 'core:plugin-store', config: { path: Builtin } }`n- { name: Application }"
    $Plan = Get-DumplingsPluginLoadPlan -Path $Preset
    { . Import-DumplingsPluginLoadPlan -Plan $Plan } | Should -Throw "*Plugin 'Application' must return exactly one runtime definition*"
  }
}
