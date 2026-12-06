# SPDX-License-Identifier: Apache-2.0
#Requires -Version 7.4

BeforeAll {
  Import-Module powershell-yaml -ErrorAction Stop
  Import-Module (Join-Path $PSScriptRoot '../Libraries/PluginPreset.psm1') -ErrorAction Stop
  Import-Module (Join-Path $PSScriptRoot '../Libraries/PluginRuntime.psm1') -ErrorAction Stop
}

Describe 'Unified Cordis layered plugin presets' {
  BeforeEach {
    $provider = @{
      Id = 'Repository'; Provides = 'read'
      Config = @{ Options = @{ Verify = $true; Sources = @('default') } }
      Apply  = { param($context, $config) $context.Provide('read', $config) }
    }
    $consumer = @{
      Id = 'Update'; Requires = @{ read = $null }; Provides = 'result'
      Apply = { param($context) $context.Provide('result', $context.Services['read']) }
    }
    $catalog = @($provider, $consumer)
    $preset = Join-Path $TestDrive 'preset.yaml'
    $patch = Join-Path $TestDrive 'profile.yaml'
    @'
- id: updater
  name: Update
  bind:
    read: local
- id: local
  name: Repository
  config:
    Options:
      Sources: [disk]
      Root: local
- id: mirror
  name: Repository
  config:
    Options:
      Root: remote
'@ | Set-Content -LiteralPath $preset
  }

  It 'binds by instance and deep-merges config without mutating defaults or other instances' {
    @'
- id: updater
  bind:
    read: mirror
- id: mirror
  config:
    Options:
      Sources: [index, cache]
      Root: null
'@ | Set-Content -LiteralPath $patch
    $definitions = @(Read-DumplingsPluginPreset -Path $preset -Catalog $catalog -PatchPath $patch)
    $runtime = Start-DumplingsPluginRuntime -Plugin $definitions
    try {
      $selected = $runtime.Registry.Resolve('result', 'updater')
      $selected.Options.Verify | Should -BeTrue
      $selected.Options.Root | Should -BeNullOrEmpty
      $selected.Options.Sources | Should -Be @('index', 'cache')
      $runtime.Registry.Resolve('read', 'local').Options.Sources | Should -Be @('disk')
      $provider.Config.Options.Sources | Should -Be @('default')
      $consumer.Requires['read'] | Should -BeNullOrEmpty
    } finally { $runtime.Dispose() }
  }

  It 'applies patches in order and distinguishes false, null and empty arrays from absent fields' {
    $second = Join-Path $TestDrive 'second.yaml'
    @'
- id: mirror
  disabled: true
- id: local
  config:
    Options:
      Sources: [temporary]
'@ | Set-Content -LiteralPath $patch
    @'
- id: local
  config:
    Options:
      Sources: []
      Verify: false
'@ | Set-Content -LiteralPath $second
    $defs = @(Read-DumplingsPluginPreset $preset $catalog -PatchPath $patch, $second)
    $defs.Id | Should -Be @('updater', 'local')
    $defs[1].Config.Options.Sources | Should -HaveCount 0
    $defs[1].Config.Options.Verify | Should -BeFalse
    $defs[1].Config.Options.Root | Should -BeExactly 'local'
  }

  It 'leaves graph validation to the runtime before any plugin applies' {
    $calls = [Collections.Generic.List[string]]::new()
    $provider.Apply = { $calls.Add('applied') }.GetNewClosure()
    '- { id: local, disabled: true }' | Set-Content -LiteralPath $patch
    $defs = @(Read-DumplingsPluginPreset $preset $catalog -PatchPath $patch)
    { Start-DumplingsPluginRuntime $defs } | Should -Throw '*does not provide*'
    $calls.Count | Should -Be 0
  }

  It 'treats group as instance data that can be moved or cleared by a patch' {
    @'
- { id: local, group: West }
- { id: mirror, group: east }
- { id: updater, group: east }
'@ | Set-Content -LiteralPath $patch
    $second = Join-Path $TestDrive 'group-reset.yaml'
    @'
- { id: local, group: null }
- { id: mirror, group: West }
'@ | Set-Content -LiteralPath $second
    $defs = @(Read-DumplingsPluginPreset $preset $catalog -PatchPath $patch, $second)
    $defs.Where({ $_.Id -ceq 'local' })[0].Group | Should -BeNullOrEmpty
    $defs.Where({ $_.Id -ceq 'mirror' })[0].Group | Should -BeExactly 'West'
    $defs.Where({ $_.Id -ceq 'updater' })[0].Group | Should -BeExactly 'east'
  }

  It 'supports Cordis insert rows at root and inside core:group with selective isolate and patch disables' {
    $nestedPreset = Join-Path $TestDrive 'nested.yaml'
    @'
- id: shared-read
  name: Repository
  config:
    Options:
      Root: root-shared
- insert:
    - id: root-consumer
      name: Update
      bind:
        read: shared-read
- id: selective
  name: core:group
  isolate: [other.cap]
  insert:
    - id: child-consumer
      name: Update
- id: isolated
  name: core:group
  isolate: [read]
  insert:
    - id: iso-read
      name: Repository
      config:
        Options:
          Root: isolated-only
    - id: iso-consumer
      name: Update
'@ | Set-Content -LiteralPath $nestedPreset
    $defs = @(Read-DumplingsPluginPreset -Path $nestedPreset -Catalog $catalog)
    $runtime = Start-DumplingsPluginRuntime -Plugin $defs
    try {
      $runtime.Registry.Resolve('result', 'root-consumer').Options.Root | Should -BeExactly 'root-shared'
      $selective = $runtime.GetGroup('selective')
      $selective.Registry.Resolve('result', 'child-consumer').Options.Root | Should -BeExactly 'root-shared'
      $selective.Resolve('read').Options.Root | Should -BeExactly 'root-shared'
      $isolated = $runtime.GetGroup('isolated')
      $isolated.Registry.Resolve('result', 'iso-consumer').Options.Root | Should -BeExactly 'isolated-only'
      { $isolated.Resolve('read', 'shared-read') } | Should -Throw '*shared-read*not registered*'
    } finally { $runtime.Dispose() }

    # Patch can append rows via insert into an existing group or disable a whole group.
    @'
- id: selective
  insert:
    - id: appended-consumer
      name: Update
- id: isolated
  disabled: true
'@ | Set-Content -LiteralPath $patch
    $patched = @(Read-DumplingsPluginPreset -Path $nestedPreset -Catalog $catalog -PatchPath $patch)
    $patched.Id | Should -Contain 'appended-consumer'
    $patched.Id | Should -Not -Contain 'iso-read'
    $patched.Id | Should -Not -Contain 'iso-consumer'
  }

  It 'tracks JSON-Pointer path origins across base and patch directories' {
    $patchDir = New-Item -ItemType Directory -Path (Join-Path $TestDrive 'overlay-dir') -Force
    $overlayFile = Join-Path $patchDir.FullName 'override.yaml'
    @'
- id: local
  config:
    Options:
      Root: from-overlay
'@ | Set-Content -LiteralPath $overlayFile
    $defs = @(Read-DumplingsPluginPreset -Path $preset -Catalog $catalog -PatchPath $overlayFile)
    $localDef = $defs.Where({ $_.Id -ceq 'local' })[0]
    $localDef.ConfigOrigins['/Options/Sources'] | Should -BeExactly (Split-Path -Parent $preset)
    $localDef.ConfigOrigins['/Options/Root'] | Should -BeExactly $patchDir.FullName
  }

  It 'rejects <Reason> before activation' -ForEach @(
    @{ Reason = 'legacy version 1 map format'; Text = "Version: 1`nInstances: {}"; Error = '*row sequence*' }
    @{ Reason = 'multiple documents'; Text = "- { id: local }`n---`n- { id: mirror }"; Error = '*row sequence*' }
    @{ Reason = 'duplicate YAML keys'; Text = "- id: local`n  config:`n    a: 1`n    a: 2"; Error = '*Duplicate key*' }
    @{ Reason = 'unknown row field'; Text = '- { id: local, inject: {} }'; Error = '*Unknown preset row field*' }
    @{ Reason = 'code in a preset'; Text = '- { id: local, apply: bad }'; Error = '*Unknown preset row field*' }
    @{ Reason = 'unknown plugin'; Text = '- { id: other, name: Missing }'; Error = '*Unknown catalog plugin*' }
    @{ Reason = 'replacement under existing ID'; Text = '- { id: local, name: Update }'; Error = '*Cannot change the name*' }
    @{ Reason = 'instance ID with a path'; Text = '- { id: ../local, name: Repository }'; Error = '*Invalid preset row ID*' }
    @{ Reason = 'undeclared injected capability'; Text = '- { id: updater, bind: { write: local } }'; Error = '*Undeclared requirement*' }
    @{ Reason = 'mis-cased injected capability'; Text = '- { id: updater, bind: { Read: local } }'; Error = '*Undeclared requirement*' }
    @{ Reason = 'non-Boolean disabled flag'; Text = "- { id: local, disabled: 'false' }"; Error = '*Boolean*' }
    @{ Reason = 'non-map config'; Text = '- { id: local, config: [a, b] }'; Error = '*config must be a map*' }
    @{ Reason = 'non-string group'; Text = '- { id: local, group: [one, two] }'; Error = '*Invalid group*' }
    @{ Reason = 'isolate on non-group row'; Text = '- { id: local, isolate: [read] }'; Error = '*only valid on core:group*' }
  ) {
    $Text | Set-Content -LiteralPath $patch
    { Read-DumplingsPluginPreset $preset $catalog -PatchPath $patch } | Should -Throw $Error
  }
}
