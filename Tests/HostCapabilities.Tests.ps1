# SPDX-License-Identifier: Apache-2.0
#Requires -Version 7.6

BeforeAll {
  $CoreRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
  Import-Module powershell-yaml -ErrorAction Stop
  foreach ($Name in 'Execution', 'Logging', 'Framework', 'PluginLayout', 'PluginPreset', 'PluginStore', 'PluginRuntime', 'TaskDependency', 'TaskProviders', 'Host') {
    Import-Module (Join-Path $CoreRoot "Libraries/$Name.psm1") -ErrorAction Stop
  }

  function New-HostCapFixturePlugin {
    param (
      [string]$Store,
      [string]$Id,
      [hashtable]$Fields = @{},
      [hashtable]$Files = @{}
    )
    $Dir = (New-Item -ItemType Directory -Path (Join-Path $Store $Id) -Force).FullName
    $Meta = [ordered]@{
      Id                = "'$Id'"
      Version           = "'1.0.0'"
      Description       = "'Host capability fixture'"
      License           = "'Apache-2.0'"
      PowerShellVersion = "'7.6'"
      Dependencies      = '@()'
      Modules           = '@()'
    }
    foreach ($K in $Fields.Keys) { $Meta[$K] = $Fields[$K] }
    $Lines = foreach ($K in $Meta.Keys) { "  $K = $($Meta[$K])" }
    Set-Content -LiteralPath (Join-Path $Dir 'Plugin.psd1') -Value (@('@{') + $Lines + '}')
    $AllFiles = @{ 'README.md' = '# Fixture'; LICENSE = 'Apache-2.0' }
    foreach ($F in $Files.Keys) { $AllFiles[$F] = $Files[$F] }
    foreach ($F in $AllFiles.Keys) {
      $Target = Join-Path $Dir $F
      $null = New-Item -ItemType Directory -Path (Split-Path -Parent $Target) -Force
      Set-Content -LiteralPath $Target -Value $AllFiles[$F]
    }
    $Dir
  }
}

Describe 'Cordis Host.* capability overrides and lifecycle' {
  BeforeEach {
    $Root = (New-Item -ItemType Directory -Path (Join-Path $TestDrive ([guid]::NewGuid()))).FullName
    $Store = Join-Path $Root 'Store'
  }

  It 'allows Host.* plugins to override Core fallbacks and unwind cleanly via Effect' {
    $Trace = [Collections.Generic.List[string]]::new()
    $Logged = [Collections.Generic.List[object]]::new()

    # Put decoy .env, Preference.yaml, and Secret.yaml on disk; Core fallbacks must NOT read them when plugins provide the capabilities.
    Set-Content -LiteralPath (Join-Path $Root '.env') 'DUMPLINGS_FALLBACK_ENV_DECOY=from-dotenv'
    Set-Content -LiteralPath (Join-Path $Root 'Preference.yaml') 'Marker: from-file-fallback'
    Set-Content -LiteralPath (Join-Path $Root 'Secret.yaml') 'ApiKey: from-secret-fallback'

    $null = New-HostCapFixturePlugin -Store $Store -Id 'Fixture.HostEnv' -Fields @{
      Activation = "'Host'"
      Runtime    = "'Runtime.ps1'"
    } -Files @{
      'Runtime.ps1' = @'
@{
  Provides = @('host.environment')
  Requires = @{ 'core.host' = $null }
  Apply = {
    param($Context)
    $HostSvc = $Context.Services['core.host']
    $Context.On('host:bootstrap', { param($Payload) $Payload.Arguments.Trace.Add('bootstrap:env') })
    $Context.On('host:stopping', { param($Payload) $Payload.Arguments.Trace.Add('stopping:env') })
    $Context.Effect({
      param($Ctx)
      $TraceList = $HostSvc.Arguments.Trace
      $Env:DUMPLINGS_HOST_PLUGIN_ENV = 'from-plugin'
      $TraceList.Add('effect:env:setup')
      {
        Remove-Item -LiteralPath Env:DUMPLINGS_HOST_PLUGIN_ENV -ErrorAction SilentlyContinue
        $TraceList.Add('effect:env:undo')
      }.GetNewClosure()
    }.GetNewClosure())
    $Context.Provide('host.environment', @{ Source = 'Fixture.HostEnv' })
  }
}
'@
    }

    $null = New-HostCapFixturePlugin -Store $Store -Id 'Fixture.HostPrefs' -Fields @{
      Activation = "'Host'"
      Runtime    = "'Runtime.ps1'"
    } -Files @{
      'Runtime.ps1' = @'
@{
  Provides = @('host.preferences')
  Requires = @{ 'core.host' = $null }
  Apply = {
    param($Context)
    $HostSvc = $Context.Services['core.host']
    $HostSvc.Preference = [ordered]@{ Marker = 'from-plugin-prefs'; ParamsSeen = @($HostSvc.Params) }
    $Context.Provide('host.preferences', @{ Source = 'Fixture.HostPrefs' })
  }
}
'@
    }

    $null = New-HostCapFixturePlugin -Store $Store -Id 'Fixture.HostSecrets' -Fields @{
      Activation = "'Host'"
      Runtime    = "'Runtime.ps1'"
    } -Files @{
      'Runtime.ps1' = @'
@{
  Provides = @('host.secrets')
  Requires = @{ 'core.host' = $null }
  Apply = {
    param($Context)
    $HostSvc = $Context.Services['core.host']
    $HostSvc.Secret = [ordered]@{ ApiKey = 'from-plugin-secret' }
    $Context.Provide('host.secrets', @{ Source = 'Fixture.HostSecrets' })
  }
}
'@
    }

    $null = New-HostCapFixturePlugin -Store $Store -Id 'Fixture.HostLogger' -Fields @{
      Activation = "'Host'"
      Runtime    = "'Runtime.ps1'"
    } -Files @{
      'Runtime.ps1' = @'
@{
  Provides = @('host.logger')
  Requires = @{ 'core.host' = $null }
  Apply = {
    param($Context)
    $HostSvc = $Context.Services['core.host']
    $Sink = {
      param($Obj, $Lvl, $Id)
      $HostSvc.Arguments.Logged.Add([pscustomobject]@{ Message = [string]$Obj; Level = $Lvl; Identifier = @($Id) })
    }.GetNewClosure()
    $Context.Effect({
      param($Ctx)
      $Previous = Logging\Set-DumplingsLogSink -Sink $Sink
      { $null = Logging\Set-DumplingsLogSink -Sink $Previous }.GetNewClosure()
    }.GetNewClosure())
    $Context.Provide('host.logger', @{ Sink = $Sink })
  }
}
'@
    }

    $null = New-HostCapFixturePlugin -Store $Store -Id 'Fixture.HostTelemetry' -Fields @{
      Activation = "'Host'"
      Runtime    = "'Runtime.ps1'"
    } -Files @{
      'Runtime.ps1' = @'
@{
  Provides = @('host.telemetry')
  Requires = @{ 'core.host' = $null }
  Apply = {
    param($Context)
    $HostSvc = $Context.Services['core.host']
    $Recorder = Execution\New-DumplingsPerformanceRecorder
    $HostSvc.Performance = $Recorder
    $Context.On('host:stopping', {
      param($Payload)
      $Payload.Arguments.Trace.Add('stopping:telemetry')
      $Payload.Storage['TelemetryStopped'] = $true
    })
    $Context.Provide('host.telemetry', @{ Recorder = $Recorder })
  }
}
'@
    }

    $null = New-HostCapFixturePlugin -Store $Store -Id 'Fixture.Entry' -Fields @{
      Activation = "'Host'"
      Runtime    = "'Runtime.ps1'"
    } -Files @{
      'Runtime.ps1' = @'
@{
  Provides = @('host.entrypoint')
  Requires = @{ 'core.host' = $null }
  Apply = {
    param($Context)
    $Context.On('host:starting', { param($Payload) $Payload.Arguments.Trace.Add('starting:entry') })
    $Context.Provide('host.entrypoint', @{
      Run = {
        param($Invocation)
        $HC = $Invocation.HostContext
        $HC.Arguments.Trace.Add('run:entry')
        Logging\Write-Log -Object 'routed-through-sink' -Level Info -Identifier @('Probe')
        [ordered]@{
          PluginEnv   = $Env:DUMPLINGS_HOST_PLUGIN_ENV
          DecoyEnv    = $Env:DUMPLINGS_FALLBACK_ENV_DECOY
          PrefMarker  = $HC.Preference.Marker
          GlobalPref  = $Global:DumplingsPreference.Marker
          SecretKey   = $HC.Secret.ApiKey
          GlobalSec   = $Global:DumplingsSecret.ApiKey
          HasPerf     = ($null -ne $HC.Performance)
          PerfStorage = [object]::ReferenceEquals($HC.Performance, $HC.Storage['__DumplingsPerformance'])
          ParamsSeen  = @($HC.Preference.ParamsSeen)
        }
      }
    })
  }
}
'@
    }

    $Preset = Join-Path $Root 'Preset.yaml'
    Set-Content -LiteralPath $Preset @'
- { id: store, name: 'core:plugin-store', config: { path: Store } }
- { id: env, name: Fixture.HostEnv }
- { id: prefs, name: Fixture.HostPrefs }
- { id: secrets, name: Fixture.HostSecrets }
- { id: logger, name: Fixture.HostLogger }
- { id: telemetry, name: Fixture.HostTelemetry }
- { id: entry, name: Fixture.Entry }
'@

    Remove-Item -LiteralPath Env:DUMPLINGS_FALLBACK_ENV_DECOY -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath Env:DUMPLINGS_HOST_PLUGIN_ENV -ErrorAction SilentlyContinue
    Push-Location -LiteralPath $Root
    try {
      $Result = Start-DumplingsHost -PresetPath $Preset -Arguments @{ Trace = $Trace; Logged = $Logged } -Params @('-Dry') -MeasurePerformance -PassThru
      $Result.PluginEnv | Should -BeExactly 'from-plugin'
      $Result.DecoyEnv | Should -BeNullOrEmpty
      $Result.PrefMarker | Should -BeExactly 'from-plugin-prefs'
      $Result.GlobalPref | Should -BeExactly 'from-plugin-prefs'
      $Result.SecretKey | Should -BeExactly 'from-plugin-secret'
      $Result.GlobalSec | Should -BeExactly 'from-plugin-secret'
      $Result.HasPerf | Should -BeTrue
      $Result.PerfStorage | Should -BeTrue
      $Result.ParamsSeen | Should -Be @('-Dry')

      # Logger sink received the Write-Log message and was restored after shutdown.
      $Logged.Count | Should -Be 1
      $Logged[0].Message | Should -BeExactly 'routed-through-sink'
      $Logged[0].Level | Should -BeExactly 'Info'
      $Logged[0].Identifier | Should -Be @('Probe')
      (Logging\Get-DumplingsLogSink) | Should -BeNullOrEmpty

      # Env var added in Effect was cleaned up on disposal.
      $Env:DUMPLINGS_HOST_PLUGIN_ENV | Should -BeNullOrEmpty

      # Exact lifecycle ordering: Effect setup -> host:bootstrap -> host:starting -> Run -> host:stopping (reverse) -> Effect undo.
      $Trace.IndexOf('effect:env:setup') | Should -BeLessThan ($Trace.IndexOf('bootstrap:env'))
      $Trace.IndexOf('bootstrap:env') | Should -BeLessThan ($Trace.IndexOf('starting:entry'))
      $Trace.IndexOf('starting:entry') | Should -BeLessThan ($Trace.IndexOf('run:entry'))
      $Trace.IndexOf('run:entry') | Should -BeLessThan ($Trace.IndexOf('stopping:telemetry'))
      $Trace.IndexOf('stopping:telemetry') | Should -BeLessThan ($Trace.IndexOf('stopping:env'))
      $Trace.IndexOf('stopping:env') | Should -BeLessThan ($Trace.IndexOf('effect:env:undo'))
    } finally {
      Pop-Location
      Remove-Item -LiteralPath Env:DUMPLINGS_FALLBACK_ENV_DECOY -ErrorAction SilentlyContinue
      Remove-Item -LiteralPath Env:DUMPLINGS_HOST_PLUGIN_ENV -ErrorAction SilentlyContinue
    }
  }

  It 'runs built-in fallbacks when a legacy preset omits Host.* plugins' {
    $EnvVarName = 'DUMPLINGS_FALLBACK_TEST_' + ([guid]::NewGuid().ToString('N').Substring(0, 8))
    Set-Content -LiteralPath (Join-Path $Root '.env') "$EnvVarName=loaded-from-fallback-dotenv"
    Set-Content -LiteralPath (Join-Path $Root 'Preference.yaml') "FromYaml: yes`nCount: 7"
    Set-Content -LiteralPath (Join-Path $Root 'Secret.yaml') 'Token: fallback-secret-val'
    $Preset = Join-Path $Root 'Preset.yaml'
    Set-Content -LiteralPath $Preset '[]'

    Push-Location -LiteralPath $Root
    try {
      $Captured = Start-DumplingsHost -PresetPath $Preset -Params @('-CliFlag', '-Mode', 'fast') -MeasurePerformance -FallbackEntrypoint {
        param($HostContext)
        [ordered]@{
          EnvVal      = [Environment]::GetEnvironmentVariable($EnvVarName)
          FromYaml    = $HostContext.Preference['FromYaml']
          CliFlag     = $HostContext.Preference['CliFlag']
          Mode        = $HostContext.Preference['Mode']
          SecretToken = $HostContext.Secret['Token']
          HasPerf     = ($null -ne $HostContext.Performance)
        }
      }.GetNewClosure()
      $Captured.EnvVal | Should -BeExactly 'loaded-from-fallback-dotenv'
      $Captured.FromYaml | Should -BeExactly 'yes'
      $Captured.CliFlag | Should -BeTrue
      $Captured.Mode | Should -BeExactly 'fast'
      $Captured.SecretToken | Should -BeExactly 'fallback-secret-val'
      $Captured.HasPerf | Should -BeTrue
    } finally {
      Pop-Location
      [Environment]::SetEnvironmentVariable($EnvVarName, $null)
    }
  }

  It 'supports Set-DumplingsLogSink chaining and pipeline input' {
    $Captured = [Collections.Generic.List[string]]::new()
    $Previous = Logging\Set-DumplingsLogSink -Sink {
      param($Obj, $Lvl, $Id)
      $Captured.Add("$Lvl|$(($Id -join ':'))|$Obj")
    }.GetNewClosure()
    try {
      $Previous | Should -BeNullOrEmpty
      'alpha', 'beta' | Logging\Write-Log -Level Warning -Identifier @('W1', 'T1')
      $Captured.ToArray() | Should -BeExactly @('Warning|W1:T1|alpha', 'Warning|W1:T1|beta')
    } finally {
      $null = Logging\Set-DumplingsLogSink -Sink $Previous
    }
    (Logging\Get-DumplingsLogSink) | Should -BeNullOrEmpty
  }

  It 'returns a live disposable HostHandle with -KeepOpen and cleans up host modules on Dispose' {
    $null = New-HostCapFixturePlugin -Store $Store -Id 'Fixture.KeepOpen' -Fields @{
      Activation = "'Host'"
      Modules    = "@('KeepOpenProbe.psm1')"
      Runtime    = "'Runtime.ps1'"
    } -Files @{
      'KeepOpenProbe.psm1' = 'function Get-KeepOpenProbe { "alive" }; Export-ModuleMember -Function Get-KeepOpenProbe'
      'Runtime.ps1'        = @'
@{
  Provides = @('fixture.keepopen')
  Requires = @{ 'core.host' = $null }
  Apply = {
    param($Context)
    $Context.Provide('fixture.keepopen', @{ Status = (Get-KeepOpenProbe) })
  }
}
'@
    }
    $null = New-HostCapFixturePlugin -Store $Store -Id 'Fixture.WorkerOnly' -Fields @{
      Activation = "'Lazy'"
      Modules    = "@('KeepOpenWorkerOnly.psm1')"
      Exports    = "@('Get-KeepOpenWorkerOnly')"
    } -Files @{
      'KeepOpenWorkerOnly.psm1' = 'function Get-KeepOpenWorkerOnly { "worker" }; Export-ModuleMember -Function Get-KeepOpenWorkerOnly'
    }
    $Preset = Join-Path $Root 'Preset.yaml'
    Set-Content -LiteralPath $Preset @'
- { id: store, name: 'core:plugin-store', config: { path: Store } }
- { id: keep, name: Fixture.KeepOpen }
- { id: worker-only, name: Fixture.WorkerOnly }
'@
    Push-Location -LiteralPath $Root
    try {
      $Handle = Start-DumplingsHost -PresetPath $Preset -KeepOpen
      try {
        $Handle.Runtime.Registry.Resolve('fixture.keepopen', 'keep').Status | Should -BeExactly 'alive'
        (Get-Module -Name KeepOpenProbe) | Should -Not -BeNullOrEmpty
        # Host handle binds Import-DumplingsPlugin for its lifetime and enforces Host activation boundaries.
        (Import-DumplingsPlugin -Id 'Fixture.KeepOpen' -PassThru) | Should -BeExactly 'Fixture.KeepOpen'
        { Import-DumplingsPlugin -Id 'Fixture.WorkerOnly' } | Should -Throw '*outside the active selection*'
      } finally {
        $Handle.Dispose()
      }
      (Get-Module -Name KeepOpenProbe) | Should -BeNullOrEmpty
      { Import-DumplingsPlugin -Id 'Fixture.KeepOpen' } | Should -Throw '*active Dumplings plugin load plan*'

      # A second Dispose() on Handle A must NOT clobber a newer HostHandle B's active plugin loader binding.
      $HandleB = Start-DumplingsHost -PresetPath $Preset -KeepOpen
      try {
        $Handle.Dispose()
        (Import-DumplingsPlugin -Id 'Fixture.KeepOpen' -PassThru) | Should -BeExactly 'Fixture.KeepOpen'
      } finally {
        $HandleB.Dispose()
      }
      { Import-DumplingsPlugin -Id 'Fixture.KeepOpen' } | Should -Throw '*active Dumplings plugin load plan*'
    } finally {
      Pop-Location
    }
  }
}

Describe 'Compiled C# CoreDataHelper and TaskDependencyPlanner parity' {
  It 'deep-merges preset maps with RFC 6901 pointer escaping and origin prefix eviction' {
    $Target = [ordered]@{ 'a/b' = [ordered]@{ 'c~d' = 1; Keep = 'v1' }; ReplaceMe = [ordered]@{ Sub = 'old' } }
    $Origins = [ordered]@{ '/a~1b/c~0d' = 'dir1'; '/a~1b/Keep' = 'dir1'; '/ReplaceMe/Sub' = 'dir1' }
    $Overlay = [ordered]@{ 'a/b' = [ordered]@{ 'c~d' = 2 }; ReplaceMe = 'scalar-now' }

    PluginPreset\Merge-PluginPresetMap $Target $Overlay $Origins 'dir2' ''

    $Target['a/b']['c~d'] | Should -Be 2
    $Target['a/b']['Keep'] | Should -BeExactly 'v1'
    $Target['ReplaceMe'] | Should -BeExactly 'scalar-now'
    $Origins['/a~1b/c~0d'] | Should -BeExactly 'dir2'
    $Origins['/a~1b/Keep'] | Should -BeExactly 'dir1'
    $Origins.Contains('/ReplaceMe/Sub') | Should -BeFalse
    $Origins['/ReplaceMe'] | Should -BeExactly 'dir2'
  }

  It 'redacts secret keys deeply across nested dictionaries and arrays' {
    $InputMap = [ordered]@{
      Host        = 'https://example.test'
      AccessToken = 'tok-123'
      Items       = @(
        [ordered]@{ Name = 'a'; Password = 'pw1' }
        [ordered]@{ Name = 'b'; Nested = [ordered]@{ ApiKey = 'k1'; Safe = 42 } }
      )
    }
    $Redacted = [Dumplings.Core.CoreDataHelper]::RedactAuditValue($InputMap, [regex]::new('(?i)(?:token|password|apikey)'))
    $Redacted['Host'] | Should -BeExactly 'https://example.test'
    $Redacted['AccessToken'] | Should -BeExactly '[REDACTED]'
    $Redacted['Items'][0]['Password'] | Should -BeExactly '[REDACTED]'
    $Redacted['Items'][1]['Nested']['ApiKey'] | Should -BeExactly '[REDACTED]'
    $Redacted['Items'][1]['Nested']['Safe'] | Should -Be 42
    # Original input remains untouched.
    $InputMap['AccessToken'] | Should -BeExactly 'tok-123'
  }

  It 'scans Config.yaml folders and sorts waves deterministically while rejecting cycles' {
    $TaskRoot = (New-Item -ItemType Directory -Path (Join-Path $TestDrive ([guid]::NewGuid()))).FullName
    foreach ($Name in 'B.Leaf', 'A.Root', 'C.Mid') {
      $Dir = (New-Item -ItemType Directory -Path (Join-Path $TaskRoot $Name)).FullName
      Set-Content -LiteralPath (Join-Path $Dir 'Config.yaml') 'Type: SimpleTask'
      Set-Content -LiteralPath (Join-Path $Dir 'Ignored.txt') 'noise'
    }
    $null = New-Item -ItemType Directory -Path (Join-Path $TaskRoot 'EmptyDir')

    $Scanned = [Dumplings.Core.TaskDependencyPlanner]::ScanTaskConfigPaths($TaskRoot)
    $Scanned.Count | Should -Be 3
    $Scanned.ContainsKey('EmptyDir') | Should -BeFalse

    $Deps = [Collections.Generic.Dictionary[string, string[]]]::new([StringComparer]::Ordinal)
    $Deps['A.Root'] = @()
    $Deps['C.Mid'] = @('A.Root')
    $Deps['B.Leaf'] = @('C.Mid')
    $Sorted = [Dumplings.Core.TaskDependencyPlanner]::SortPlan([string[]]@('B.Leaf', 'C.Mid', 'A.Root'), $Deps)
    $Sorted.TaskNames | Should -BeExactly @('A.Root', 'C.Mid', 'B.Leaf')

    $CycleDeps = [Collections.Generic.Dictionary[string, string[]]]::new([StringComparer]::Ordinal)
    $CycleDeps['X'] = @('Y')
    $CycleDeps['Y'] = @('X')
    { [Dumplings.Core.TaskDependencyPlanner]::SortPlan([string[]]@('X', 'Y'), $CycleDeps) } | Should -Throw '*A task dependency cycle was detected among: X, Y*'
  }
}

Describe 'Zero-cost Activation=Lazy worker loading and DefaultsData caching' {
  BeforeEach {
    $Root = (New-Item -ItemType Directory -Path (Join-Path $TestDrive ([guid]::NewGuid()))).FullName
    $Store = Join-Path $Root 'Store'
  }

  It 'defers Lazy plugin module imports in worker startup until demand-loaded and tracks LoadedModules cleanly' {
    $null = New-HostCapFixturePlugin -Store $Store -Id 'Lazy.Heavy' -Fields @{
      Activation = "'Lazy'"
      Modules    = "@('LazyHeavyProbe.psm1')"
      Exports    = "@('Invoke-LazyHeavyProbe')"
      Runtime    = "'Runtime.ps1'"
      Defaults   = "'Defaults.psd1'"
    } -Files @{
      'LazyHeavyProbe.psm1' = 'function Invoke-LazyHeavyProbe { "heavy-loaded" }; Export-ModuleMember -Function Invoke-LazyHeavyProbe'
      'Defaults.psd1'       = "@{ Mode = 'cached-default'; Nested = @{ Count = 3 } }"
      'Runtime.ps1'         = @'
@{
  Provides = @('lazy.probe')
  Apply = {
    param($Context, $Config)
    $Context.Provide('lazy.probe', @{
      DefaultMode = $Config.Mode
      Run         = {
        $Context.LoadModules()
        Invoke-LazyHeavyProbe
      }.GetNewClosure()
    })
  }
}
'@
    }

    $Preset = Join-Path $Root 'Preset.yaml'
    Set-Content -LiteralPath $Preset @'
- { id: store, name: 'core:plugin-store', config: { path: Store } }
- { id: heavy, name: Lazy.Heavy }
'@

    $Plan = Get-DumplingsPluginLoadPlan -Path $Preset
    $Plan.Entries[0].DefaultsData.Mode | Should -BeExactly 'cached-default'
    $Plan.DefaultsCache.Count | Should -Be 1

    $Loaded = $null
    try {
      $Loaded = . (Join-Path $CoreRoot 'Libraries/Import-DumplingsPluginLoadPlan.ps1') -Plan $Plan -ActivationFilter Worker -AllowLazy $true -PassThru
      # Zero modules imported at startup for Activation='Lazy'.
      $Loaded.LoadedModules.Count | Should -Be 0
      (Get-Module -Name LazyHeavyProbe) | Should -BeNullOrEmpty

      # Resolved config still got DefaultsData without re-parsing or loading HeavyProbe.psm1.
      $Svc = $Loaded.Runtime.Registry.Resolve('lazy.probe', 'heavy')
      $Svc.DefaultMode | Should -BeExactly 'cached-default'
      (Get-Module -Name LazyHeavyProbe) | Should -BeNullOrEmpty

      # First demand loads the lazy module and records it in LoadedModules.
      (& $Svc.Run) | Should -BeExactly 'heavy-loaded'
      $Loaded.LoadedModules.Count | Should -Be 1
      $Loaded.LoadedModules[0].Name | Should -BeExactly 'LazyHeavyProbe'
      (Get-Module -Name LazyHeavyProbe) | Should -Not -BeNullOrEmpty
    } finally {
      if ($Loaded -and $Loaded.Runtime) { $Loaded.Runtime.Dispose() }
      Get-Module -Name LazyHeavyProbe | Remove-Module -ErrorAction SilentlyContinue
    }
  }

  It 'defers New-DumplingsModuleConfigurationDefinition for Lazy plugins until demand-loaded and restores on Dispose' {
    $null = New-HostCapFixturePlugin -Store $Store -Id 'Host.Only' -Fields @{
      Activation = "'Host'"
      Runtime    = "'Runtime.ps1'"
    } -Files @{
      'Runtime.ps1' = @'
@{
  Provides = @('host.dummy')
  Requires = @{ 'core.host' = $null }
  Apply = { param($Context) $Context.Provide('host.dummy', @{ Ok = $true }) }
}
'@
    }
    $null = New-HostCapFixturePlugin -Store $Store -Id 'Lazy.Configurable' -Fields @{
      Activation = "'Lazy'"
      Modules    = "@('LazyConfigurable.psm1')"
      Exports    = "@('Get-LazyConfigurableValue')"
      Runtime    = "'Runtime.ps1'"
      Defaults   = "'Defaults.psd1'"
    } -Files @{
      'LazyConfigurable.psm1' = @'
$Script:DumplingsPluginConfiguration = @{ Value = 'module-default' }
function Get-LazyConfigurableValue { $Script:DumplingsPluginConfiguration.Value }
Export-ModuleMember -Function Get-LazyConfigurableValue
'@
      'Defaults.psd1'         = "@{ Value = 'preset-default' }"
      'Runtime.ps1'           = 'New-DumplingsModuleConfigurationDefinition -ModulePath (Join-Path $PSScriptRoot "LazyConfigurable.psm1")'
    }

    $Preset = Join-Path $Root 'Preset.yaml'
    Set-Content -LiteralPath $Preset @'
- { id: store, name: 'core:plugin-store', config: { path: Store } }
- { id: host-only, name: Host.Only }
- { id: cfg, name: Lazy.Configurable, config: { Value: 'preset-override' } }
'@

    $Plan = Get-DumplingsPluginLoadPlan -Path $Preset
    $Loaded = $null
    try {
      # Default ActivationFilter='All' without HostServices skips Host.Only and defers Lazy.Configurable.
      $Loaded = . (Join-Path $CoreRoot 'Libraries/Import-DumplingsPluginLoadPlan.ps1') -Plan $Plan -PassThru
      $Loaded.LoadedModules.Count | Should -Be 0
      (Get-Module -Name LazyConfigurable) | Should -BeNullOrEmpty

      # Demand-loading imports LazyConfigurable.psm1 AND applies its deferred preset configuration.
      $Loaded.Runtime.LoadPlugin('Lazy.Configurable')
      (Get-Module -Name LazyConfigurable) | Should -Not -BeNullOrEmpty
      (Get-LazyConfigurableValue) | Should -BeExactly 'preset-override'

      # Disposing the runtime restores the module's original configuration.
      $Loaded.Runtime.Dispose()
      $Loaded = $null
      (Get-LazyConfigurableValue) | Should -BeExactly 'module-default'
    } finally {
      if ($Loaded -and $Loaded.Runtime) { $Loaded.Runtime.Dispose() }
      Get-Module -Name LazyConfigurable | Remove-Module -ErrorAction SilentlyContinue
    }
  }

  It 'requires explicit Import-DumplingsPlugin in workers without a CommandNotFoundAction hook and enforces activation boundaries' {
    $null = New-HostCapFixturePlugin -Store $Store -Id 'Fixture.SimpleProvider' -Fields @{
      Modules    = "@('SimpleProvider.psm1')"
      Initialize = "'Initialize.ps1'"
    } -Files @{
      'SimpleProvider.psm1' = @'
function Invoke-SimpleLazyBridge {
  param ([string]$InputValue)
  $Splat = @{ Value = $InputValue; Upper = $false }
  Get-LazyWorkerInfo @Splat
}
Export-ModuleMember -Function Invoke-SimpleLazyBridge
'@
      'Initialize.ps1'      = @'
if (Get-Command Register-DumplingsTaskProvider -ErrorAction Ignore) {
  Register-DumplingsTaskProvider -Name LazyProbeTask -Create {
    param([Collections.IDictionary]$Properties)
    @{
      Name                = $Properties.Name
      Path                = $Properties.Path
      Config              = $Properties.Config
      ScriptPath          = Join-Path $Properties.Path 'Script.ps1'
      InvocationSucceeded = $false
      InvocationSkipped   = $false
    }
  }
}
'@
    }
    $null = New-HostCapFixturePlugin -Store $Store -Id 'Lazy.UsedDep' -Fields @{
      Activation = "'Lazy'"
      Modules    = "@('LazyUsedDep.psm1')"
      Exports    = "@('Get-LazyUsedDepTag')"
    } -Files @{
      'LazyUsedDep.psm1' = "function Get-LazyUsedDepTag { 'dep' }; Export-ModuleMember -Function Get-LazyUsedDepTag"
    }
    $null = New-HostCapFixturePlugin -Store $Store -Id 'Lazy.Used' -Fields @{
      Activation   = "'Lazy'"
      Dependencies = "@('Lazy.UsedDep')"
      Modules      = "@('LazyUsed.psm1')"
      Exports      = "@('Get-LazyWorkerInfo', 'glwi')"
      Runtime      = "'Runtime.ps1'"
      Defaults     = "'Defaults.psd1'"
    } -Files @{
      'LazyUsed.psm1' = @'
$Script:DumplingsPluginConfiguration = @{ Prefix = 'module-default' }
function Get-LazyWorkerInfo {
  param (
    [string]$Value,
    [switch]$Upper
  )
  $Out = "$($Script:DumplingsPluginConfiguration.Prefix):$(Get-LazyUsedDepTag):$Value"
  if ($Upper) { $Out.ToUpperInvariant() } else { $Out }
}
Set-Alias -Name 'glwi' -Value 'Get-LazyWorkerInfo'
Export-ModuleMember -Function @(
  'Get-LazyWorkerInfo'
) -Alias 'glwi'
'@
      'Defaults.psd1' = "@{ Prefix = 'preset-default' }"
      'Runtime.ps1'   = 'New-DumplingsModuleConfigurationDefinition -ModulePath (Join-Path $PSScriptRoot "LazyUsed.psm1")'
    }
    $null = New-HostCapFixturePlugin -Store $Store -Id 'Lazy.Unused' -Fields @{
      Activation = "'Lazy'"
      Modules    = "@('LazyUnused.psm1')"
      Exports    = "@('Get-LazyUnusedSentinel')"
    } -Files @{
      'LazyUnused.psm1' = @'
function Get-LazyUnusedSentinel { 'should-never-load' }
Export-ModuleMember -Function Get-LazyUnusedSentinel
'@
    }
    $null = New-HostCapFixturePlugin -Store $Store -Id 'Lazy.Explicit' -Fields @{
      Activation = "'Lazy'"
      Modules    = "@('LazyExplicit.psm1')"
      Exports    = "@('Get-LazyExplicitMarker')"
    } -Files @{
      'LazyExplicit.psm1' = @'
function Get-LazyExplicitMarker { 'explicit-ok' }
Export-ModuleMember -Function Get-LazyExplicitMarker
'@
    }
    $null = New-HostCapFixturePlugin -Store $Store -Id 'Host.Excluded' -Fields @{
      Activation = "'Host'"
      Modules    = "@('HostExcluded.psm1')"
    } -Files @{
      'HostExcluded.psm1' = "function Get-HostExcludedMarker { 'host-only' }; Export-ModuleMember -Function Get-HostExcludedMarker"
    }
    $null = New-HostCapFixturePlugin -Store $Store -Id 'Unselected.Gpl' -Fields @{
      Activation = "'Lazy'"
      Modules    = "@('UnselectedGpl.psm1')"
      Exports    = "@('Get-UnselectedGplMarker')"
    } -Files @{
      'UnselectedGpl.psm1' = "function Get-UnselectedGplMarker { 'gpl-nope' }; Export-ModuleMember -Function Get-UnselectedGplMarker"
    }

    $Preset = Join-Path $Root 'Preset.yaml'
    Set-Content -LiteralPath $Preset @'
- { id: store, name: 'core:plugin-store', config: { path: Store } }
- { id: provider, name: Fixture.SimpleProvider }
- { id: used, name: Lazy.Used, config: { Prefix: 'cfg-prefix' } }
- { id: unused, name: Lazy.Unused }
- { id: explicit, name: Lazy.Explicit }
- { id: host-excluded, name: Host.Excluded }
'@
    Set-Content -LiteralPath (Join-Path $Root 'Preference.yaml') "LazyPluginImport: true`nTimeout: 30"

    $TasksRoot = Join-Path $Root 'Tasks'
    $TaskDir = (New-Item -ItemType Directory -Path (Join-Path $TasksRoot 'Alpha') -Force).FullName
    Set-Content -LiteralPath (Join-Path $TaskDir 'Config.yaml') 'Type: LazyProbeTask'
    $OutputFile = Join-Path $Root 'result.txt'
    Set-Content -LiteralPath (Join-Path $TaskDir 'Script.ps1') @"
param(`$Context)
`$LoaderActive = Test-DumplingsPluginLoaderActive
`$BeforeUsed = `$null -ne (Get-Module -Name LazyUsed)
`$BeforeUnused = `$null -ne (Get-Module -Name LazyUnused)
`$BareFailedCnf = `$false
try { `$null = Get-LazyWorkerInfo -Value 'TooEarly' } catch [System.Management.Automation.CommandNotFoundException] { `$BareFailedCnf = `$true }
Import-DumplingsPlugin -Id 'Lazy.Used'
`$ViaModule = Invoke-SimpleLazyBridge -InputValue 'FromMod'
`$ViaAlias = glwi -Value 'FromAlias' -Upper
`$HostBlocked = `$false
try { Import-DumplingsPlugin -Id 'Host.Excluded' } catch { `$HostBlocked = `$true }
`$GplBlocked = `$false
try { Import-DumplingsPlugin -Id @('Lazy.Explicit', 'Unselected.Gpl') } catch { `$GplBlocked = `$true }
`$AtomicUntouched = `$null -eq (Get-Module -Name LazyExplicit)
`$Imported = Import-DumplingsPlugin -Id 'Lazy.Explicit' -PassThru
`$ExplicitVal = Get-LazyExplicitMarker
`$AfterUsed = `$null -ne (Get-Module -Name LazyUsed)
`$AfterUnused = `$null -ne (Get-Module -Name LazyUnused)
Set-Content -LiteralPath '$OutputFile' -Value "`$LoaderActive|`$BeforeUsed|`$BeforeUnused|`$BareFailedCnf|`$ViaModule|`$ViaAlias|`$HostBlocked|`$GplBlocked|`$AtomicUntouched|`$Imported|`$ExplicitVal|`$AfterUsed|`$AfterUnused"
"@

    $OriginalCnf = $ExecutionContext.InvokeCommand.CommandNotFoundAction
    Push-Location -LiteralPath $Root
    try {
      foreach ($RunSpec in @(
          @{ Limit = 1; Isolation = 'ThreadJob' }
          @{ Limit = 2; Isolation = 'ThreadJob' }
          @{ Limit = 1; Isolation = 'Process' }
        )) {
        Remove-Item -LiteralPath $OutputFile -Force -ErrorAction SilentlyContinue
        & (Join-Path $CoreRoot 'Index.ps1') -Name @('Alpha') -Path $TasksRoot -PresetPath $Preset -ThrottleLimit $RunSpec.Limit -WorkerIsolation $RunSpec.Isolation -EnableWrite $false -EnableMessage $false -EnableSubmit $false -Dry
        (Get-Content -LiteralPath $OutputFile -Raw).Trim() | Should -BeExactly 'True|False|False|True|cfg-prefix:dep:FromMod|CFG-PREFIX:DEP:FROMALIAS|True|True|True|Lazy.Explicit|explicit-ok|True|False'
        (Get-Module -Name LazyUsed) | Should -BeNullOrEmpty
        (Get-Module -Name LazyUsedDep) | Should -BeNullOrEmpty
        (Get-Module -Name LazyUnused) | Should -BeNullOrEmpty
        (Get-Module -Name LazyExplicit) | Should -BeNullOrEmpty
        (Test-DumplingsPluginLoaderActive) | Should -BeFalse
        $ExecutionContext.InvokeCommand.CommandNotFoundAction | Should -Be $OriginalCnf
      }
    } finally {
      Pop-Location
    }
  }

  It 'uses declarative Exports without AST scanning, falls back eagerly when omitted, enforces ownership reservations, and rolls back failed Initialize.ps1 cleanly' {
    $null = New-HostCapFixturePlugin -Store $Store -Id 'Lazy.Dep' -Fields @{
      Activation = "'Lazy'"
      Modules    = "@('LazyDep.psm1')"
      Exports    = "@('Get-LazyDepHelper')"
    } -Files @{
      'LazyDep.psm1' = @'
function Get-LazyDepHelper { 'dep-ok' }
Export-ModuleMember -Function Get-LazyDepHelper
'@
    }
    $null = New-HostCapFixturePlugin -Store $Store -Id 'Lazy.Declared' -Fields @{
      Activation   = "'Lazy'"
      Dependencies = "@('Lazy.Dep')"
      Modules      = "@('LazyDeclared.psm1')"
      Exports      = "@('Get-LazyFirst', 'Get-LazySecond')"
    } -Files @{
      'LazyDeclared.psm1' = @'
function Get-LazyFirst { 'first' }
function Get-LazySecond { "second:$(Get-LazyDepHelper)" }
Export-ModuleMember -Function Get-LazyFirst, Get-LazySecond
'@
    }
    $null = New-HostCapFixturePlugin -Store $Store -Id 'Lazy.OmittedExports' -Fields @{
      Activation   = "'Lazy'"
      Dependencies = "@('Lazy.Dep')"
      Modules      = "@('LazyOmitted.psm1')"
    } -Files @{
      'LazyOmitted.psm1' = @'
function Get-LazyOmittedCmd { "omitted:$(Get-LazyDepHelper)" }
Export-ModuleMember -Function Get-LazyOmittedCmd
'@
    }
    $FailFlag = Join-Path $Root 'init-fail.flag'
    Set-Content -LiteralPath $FailFlag -Value 'fail'
    $null = New-HostCapFixturePlugin -Store $Store -Id 'Lazy.FlakyInit' -Fields @{
      Activation = "'Lazy'"
      Modules    = "@('LazyFlaky.psm1')"
      Exports    = "@('Get-LazyFlakyValue')"
      Initialize = "'Initialize.ps1'"
      Runtime    = "'Runtime.ps1'"
      Defaults   = "'Defaults.psd1'"
    } -Files @{
      'LazyFlaky.psm1' = @'
$Script:DumplingsPluginConfiguration = @{ Mode = 'module-default' }
function Get-LazyFlakyValue { $Script:DumplingsPluginConfiguration.Mode }
Export-ModuleMember -Function Get-LazyFlakyValue
'@
      'Initialize.ps1' = @"
if (Test-Path -LiteralPath '$FailFlag') { throw 'Simulated Initialize.ps1 failure' }
"@
      'Defaults.psd1'  = "@{ Mode = 'preset-default' }"
      'Runtime.ps1'    = 'New-DumplingsModuleConfigurationDefinition -ModulePath (Join-Path $PSScriptRoot "LazyFlaky.psm1")'
    }

    $Preset = Join-Path $Root 'Preset.yaml'
    Set-Content -LiteralPath $Preset @'
- { id: store, name: 'core:plugin-store', config: { path: Store } }
- { id: declared, name: Lazy.Declared }
- { id: omitted, name: Lazy.OmittedExports }
- { id: flaky, name: Lazy.FlakyInit, config: { Mode: 'recovered-override' } }
'@

    $Plan = Get-DumplingsPluginLoadPlan -Path $Preset
    $Loaded = $null
    try {
      $Loaded = . (Join-Path $CoreRoot 'Libraries/Import-DumplingsPluginLoadPlan.ps1') -Plan $Plan -ActivationFilter Worker -AllowLazy $true -PassThru

      # 1. Declared Lazy plugin stays unloaded while Lazy.OmittedExports falls back to eager and pulls in Lazy.Dep
      #    without tripping Lazy.Dep's own reservation.
      ($Loaded.PSObject.Properties['LazyCommands']) | Should -BeNullOrEmpty
      (Get-Module -Name LazyDeclared) | Should -BeNullOrEmpty
      (Get-Module -Name LazyOmitted) | Should -Not -BeNullOrEmpty
      (Get-Module -Name LazyDep) | Should -Not -BeNullOrEmpty
      (Get-LazyOmittedCmd) | Should -BeExactly 'omitted:dep-ok'

      # 2. Mutating the returned SelectedIds set must NOT bypass LoadPlugin's private activation boundary.
      $null = $Loaded.SelectedIds.Add('NonExistent.OrHostOnly')
      { & $Loaded.LoadPlugin 'NonExistent.OrHostOnly' } | Should -Throw '*outside the active selection*'

      # 3. Demand loading Lazy.Declared imports it cleanly
      $Loaded.Runtime.LoadPlugin('Lazy.Declared')
      (Get-LazySecond) | Should -BeExactly 'second:dep-ok'

      # 3. Failed Initialize.ps1 rolls back module import, command owners, LoadedSet, and deferred config cleanly
      { $Loaded.Runtime.LoadPlugin('Lazy.FlakyInit') } | Should -Throw '*Simulated Initialize.ps1 failure*'
      (Get-Module -Name LazyFlaky) | Should -BeNullOrEmpty
      @($Loaded.LoadedModules | Where-Object Name -CEQ 'LazyFlaky').Count | Should -Be 0

      # 4. Retrying after fixing failure succeeds without duplicate-owner error and still applies deferred config
      Remove-Item -LiteralPath $FailFlag -Force
      { $Loaded.Runtime.LoadPlugin('Lazy.FlakyInit') } | Should -Not -Throw
      (Get-LazyFlakyValue) | Should -BeExactly 'recovered-override'

      # 5. Upfront reservation rejects conflicting command names between a Lazy plugin and an Eager plugin regardless of order
      $null = New-HostCapFixturePlugin -Store $Store -Id 'Eager.Collider' -Fields @{
        Modules = "@('EagerCollider.psm1')"
      } -Files @{
        'EagerCollider.psm1' = "function Get-CollisionCmd { 'eager' }; Export-ModuleMember -Function Get-CollisionCmd"
      }
      $null = New-HostCapFixturePlugin -Store $Store -Id 'Lazy.Collider' -Fields @{
        Activation = "'Lazy'"
        Modules    = "@('LazyCollider.psm1')"
        Exports    = "@('Get-CollisionCmd')"
      } -Files @{
        'LazyCollider.psm1' = "function Get-CollisionCmd { 'lazy' }; Export-ModuleMember -Function Get-CollisionCmd"
      }
      $CollidePreset = Join-Path $Root 'PresetCollide.yaml'
      Set-Content -LiteralPath $CollidePreset @'
- { id: store, name: 'core:plugin-store', config: { path: Store } }
- { id: eager-c, name: Eager.Collider }
- { id: lazy-c, name: Lazy.Collider }
'@
      $CollidePlan = Get-DumplingsPluginLoadPlan -Path $CollidePreset
      try {
        { . (Join-Path $CoreRoot 'Libraries/Import-DumplingsPluginLoadPlan.ps1') -Plan $CollidePlan -ActivationFilter Worker -AllowLazy $true -PassThru } |
          Should -Throw '*Command*Get-CollisionCmd*more than one*'
      } finally {
        Get-Module -Name EagerCollider, LazyCollider | Remove-Module -Force -ErrorAction SilentlyContinue
      }
    } finally {
      if ($Loaded -and $Loaded.Runtime) { $Loaded.Runtime.Dispose() }
      foreach ($M in 'LazyDeclared', 'LazyDep', 'LazyOmitted', 'LazyFlaky') {
        Get-Module -Name $M | Remove-Module -Force -ErrorAction SilentlyContinue
      }
    }
  }

  It 'preserves empty, singleton, and case-sensitive SelectedIds in Set-DumplingsActivePluginLoader and Test-DumplingsPluginSelected' {
    $Calls = [Collections.Generic.List[string]]::new()
    $Loader = { param([string]$Id) $Calls.Add($Id) }.GetNewClosure()

    # No active loader -> Test-DumplingsPluginSelected returns $false.
    $Saved = Set-DumplingsActivePluginLoader -Loader $null -SelectedIds $null
    try {
      (Test-DumplingsPluginLoaderActive) | Should -BeFalse
      (Test-DumplingsPluginSelected -Id 'Alpha.Plugin') | Should -BeFalse

      # Empty selection must stay an empty HashSet, NOT collapse to $null (unrestricted).
      $null = Set-DumplingsActivePluginLoader -Loader $Loader -SelectedIds ([string[]]@())
      (Test-DumplingsPluginLoaderActive) | Should -BeTrue
      (Test-DumplingsPluginSelected -Id 'Alpha.Plugin') | Should -BeFalse
      { Import-DumplingsPlugin -Id 'Alpha.Plugin' } | Should -Throw '*outside the active selection*'
      $Calls.Count | Should -Be 0

      # Singleton selection must stay a HashSet (exact case-sensitive match, no substring matching).
      $null = Set-DumplingsActivePluginLoader -Loader $Loader -SelectedIds ([string[]]@('Alpha.Plugin'))
      (Test-DumplingsPluginSelected -Id 'Alpha.Plugin') | Should -BeTrue
      (Test-DumplingsPluginSelected -Id 'Alpha') | Should -BeFalse
      (Test-DumplingsPluginSelected -Id 'alpha.plugin') | Should -BeFalse
      { Import-DumplingsPlugin -Id 'Alpha' } | Should -Throw '*outside the active selection*'
      { Import-DumplingsPlugin -Id 'alpha.plugin' } | Should -Throw '*outside the active selection*'
      (Import-DumplingsPlugin -Id 'Alpha.Plugin' -PassThru) | Should -BeExactly 'Alpha.Plugin'
      $Calls.Count | Should -Be 1

      # Null SelectedIds means unrestricted selection for active loader.
      $null = Set-DumplingsActivePluginLoader -Loader $Loader -SelectedIds $null
      (Test-DumplingsPluginSelected -Id 'Any.Plugin') | Should -BeTrue
    } finally {
      $null = Set-DumplingsActivePluginLoader -Loader ($Saved ? $Saved.Loader : $null) -SelectedIds ($Saved ? $Saved.SelectedIds : $null)
    }
  }
}
