# SPDX-License-Identifier: Apache-2.0
#Requires -Version 7.6

BeforeAll {
  $CoreRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
  Import-Module powershell-yaml -ErrorAction Stop
  foreach ($Name in 'Framework', 'PluginLayout', 'PluginPreset', 'PluginStore', 'PluginRuntime', 'Host') {
    Import-Module (Join-Path $CoreRoot "Libraries/$Name.psm1") -ErrorAction Stop
  }

  function New-CordisFixturePlugin {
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
      Description       = "'Cordis host fixture'"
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

Describe 'Cordis primary host, DumpConfig, and Runner.TaskLoop delegation' {
  BeforeEach {
    $Root = (New-Item -ItemType Directory -Path (Join-Path $TestDrive ([guid]::NewGuid()))).FullName
    $Store = Join-Path $Root 'Store'
  }

  It 'dumps secret-redacted layered composition without importing plugin code or creating Outputs' {
    $null = New-CordisFixturePlugin -Store $Store -Id 'Secret.Plugin' -Fields @{
      Modules = "@('Forbidden.psm1')"
      Runtime = "'Runtime.ps1'"
    } -Files @{
      'Forbidden.psm1' = 'throw "DumpConfig must not import modules."'
      'Runtime.ps1'    = 'throw "DumpConfig must not invoke Runtime.ps1."'
    }
    $Base = Join-Path $Root 'Preset.yaml'
    $Patch = Join-Path $Root 'Patch.yaml'
    Set-Content -LiteralPath $Base @'
- id: store
  name: core:plugin-store
  config:
    path: Store
- id: svc
  name: Secret.Plugin
  config:
    Endpoint: https://example.test
    ApiToken: super-secret-token
    Nested:
      Password: top-secret-password
      Retries: 3
'@
    Set-Content -LiteralPath $Patch @'
- id: svc
  config:
    Nested:
      Retries: 5
      ClientSecret: hidden-client-secret
'@
    Push-Location -LiteralPath $Root
    try {
      $Yaml = & (Join-Path $CoreRoot 'Host.ps1') -PresetPath $Base -PatchPath $Patch -DumpConfig
      $Audit = $Yaml | ConvertFrom-Yaml -Ordered
      $SvcRow = @($Audit.rows | Where-Object { $_.id -ceq 'svc' })[0]
      $SvcRow.config.Endpoint | Should -BeExactly 'https://example.test'
      $SvcRow.config.ApiToken | Should -BeExactly '[REDACTED]'
      $SvcRow.config.Nested.Password | Should -BeExactly '[REDACTED]'
      $SvcRow.config.Nested.ClientSecret | Should -BeExactly '[REDACTED]'
      $SvcRow.config.Nested.Retries | Should -Be 5
      Test-Path -LiteralPath (Join-Path $Root 'Outputs') | Should -BeFalse
    } finally {
      Pop-Location
    }
  }

  It 'boots a direct Cordis host with core.host, lifecycle hooks, and host.entrypoint' {
    $Trace = [Collections.Generic.List[string]]::new()
    $null = New-CordisFixturePlugin -Store $Store -Id 'Direct.App' -Fields @{
      Runtime = "'Runtime.ps1'"
    } -Files @{
      'Runtime.ps1' = @'
@{
  Provides = @('host.entrypoint')
  Requires = @{ 'core.host' = $null }
  Apply = {
    param($Context, $Config)
    $HostSvc = $Context.Services['core.host']
    $Context.On('host:starting', { param($Payload) $Payload.Arguments.Trace.Add('starting') })
    $Context.On('host:stopping', { param($Payload) $Payload.Arguments.Trace.Add('stopping') })
    $Context.Effect({
      param($Ctx)
      $TraceList = $HostSvc.Arguments.Trace
      $TraceList.Add('effect:setup')
      { $TraceList.Add('effect:undo') }.GetNewClosure()
    }.GetNewClosure())
    $Context.Provide('host.entrypoint', @{
      Run = {
        param($Invocation)
        $Invocation.Arguments.Trace.Add("run:$($Config.Greeting)")
        "hello:$($Config.Greeting)"
      }.GetNewClosure()
    })
  }
}
'@
    }
    $Preset = Join-Path $Root 'Preset.yaml'
    Set-Content -LiteralPath $Preset @'
- { id: store, name: 'core:plugin-store', config: { path: Store } }
- { id: app, name: Direct.App, config: { Greeting: cordis } }
'@
    Push-Location -LiteralPath $Root
    try {
      $Output = & (Join-Path $CoreRoot 'Host.ps1') -PresetPath $Preset -Arguments @{ Trace = $Trace } -PassThru
      $Output | Should -BeExactly 'hello:cordis'
      $Trace.ToArray() | Should -BeExactly @('effect:setup', 'starting', 'run:cordis', 'stopping', 'effect:undo')
    } finally {
      Pop-Location
    }
  }

  It 'delegates Index.ps1 to a Host-activation task-loop plugin without importing worker modules into coordinator' {
    $null = New-CordisFixturePlugin -Store $Store -Id 'Runner.FixtureLoop' -Fields @{
      Activation = "'Host'"
      Runtime    = "'Runtime.ps1'"
    } -Files @{
      'Runtime.ps1' = @'
@{
  Provides = @('host.entrypoint', 'runner.task-loop')
  Requires = @{ 'core.host' = $null }
  Apply = {
    param($Context, $Config)
    $Context.Provide('runner.task-loop', @{ Name = 'Runner.FixtureLoop' })
    $Context.Provide('host.entrypoint', @{
      Run = {
        param($Invocation)
        if (Get-Command Get-WorkerOnlyMarker -ErrorAction SilentlyContinue) {
          throw 'Worker-only module leaked into coordinator runspace.'
        }
        $Invocation.HostContext.Storage['LoopPluginUsed'] = $Config.Marker
        TaskLoop\Invoke-DumplingsTaskLoop -HostContext $Invocation.HostContext `
          -Name $Invocation.Arguments.Name `
          -Path $Invocation.Arguments.Path `
          -PassThru:([bool]$Invocation.Arguments.PassThru) `
          -ThrottleLimit $Invocation.Arguments.ThrottleLimit
      }.GetNewClosure()
    })
  }
}
'@
    }
    $null = New-CordisFixturePlugin -Store $Store -Id 'Worker.Only' -Fields @{
      Modules    = "@('WorkerOnly.psm1')"
      Initialize = "'Initialize.ps1'"
    } -Files @{
      'WorkerOnly.psm1' = 'function Get-WorkerOnlyMarker { "worker-only" }; Export-ModuleMember -Function Get-WorkerOnlyMarker'
      'Initialize.ps1'  = @'
Register-DumplingsTaskProvider -Name LoopProbeTask -Create {
  param($Properties)
  [pscustomobject]@{
    Name = $Properties.Name; Path = $Properties.Path; Config = $Properties.Config
    ScriptPath = Join-Path $Properties.Path 'Script.ps1'
    InvocationSucceeded = $false; InvocationSkipped = $false
    CurrentState = [ordered]@{}
  }
}
'@
    }
    $TaskDir = New-Item -ItemType Directory -Path (Join-Path $Root 'Tasks/Demo') -Force
    Set-Content -LiteralPath (Join-Path $TaskDir.FullName 'Config.yaml') 'Type: LoopProbeTask'
    Set-Content -LiteralPath (Join-Path $TaskDir.FullName 'Script.ps1') @'
param($Context)
$Context.CurrentState.Marker = Get-WorkerOnlyMarker
$Context.CurrentState.Loop = $Global:DumplingsStorage['LoopPluginUsed']
'@
    Set-Content -LiteralPath (Join-Path $Root 'Preset.yaml') @'
- { id: store, name: 'core:plugin-store', config: { path: Store } }
- { id: task-loop, name: Runner.FixtureLoop, config: { Marker: cordis-loop } }
- { id: worker-only, name: Worker.Only }
'@
    $Cmd = "Set-Location -LiteralPath '$($Root.Replace("'", "''"))'; " +
    "& '$(Join-Path $CoreRoot 'Index.ps1')' -PassThru | ConvertTo-Json -Depth 8 | Set-Content result.json"
    & pwsh -NoProfile -NonInteractive -EncodedCommand ([Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($Cmd))) *> (Join-Path $Root 'run.log')
    if ($LASTEXITCODE) { throw (Get-Content -LiteralPath (Join-Path $Root 'run.log') -Raw) }
    $Result = Get-Content -LiteralPath (Join-Path $Root 'result.json') -Raw | ConvertFrom-Json
    $Result.InvocationSucceeded | Should -BeTrue
    $Result.CurrentState.Marker | Should -BeExactly 'worker-only'
    $Result.CurrentState.Loop | Should -BeExactly 'cordis-loop'
  }
}

Describe 'Hierarchical Realms, ResourceScope ownership, and Lazy plugin loading' {
  BeforeEach {
    $Root = (New-Item -ItemType Directory -Path (Join-Path $TestDrive ([guid]::NewGuid()))).FullName
    $Store = Join-Path $Root 'Store'
  }

  It 'gives every named group its own child ResourceScope and cleans up when parent scope disposes' {
    $ParentScope = [Dumplings.Core.ResourceScope]::new('worker-scope')
    $RootStream = [IO.MemoryStream]::new()
    $WestStream = [IO.MemoryStream]::new()
    $EastStream = [IO.MemoryStream]::new()
    $Runtime = Start-DumplingsPluginRuntime -Scope $ParentScope -Plugin @(
      @{ Id = 'root'; Provides = 's'; Apply = { param($C) $C.Scope.Own($RootStream); $C.Provide('s', $RootStream) }.GetNewClosure() }
      @{ Id = 'w1'; Group = 'west'; Provides = 's'; Apply = { param($C) $C.Scope.Own($WestStream); $C.Provide('s', $WestStream) }.GetNewClosure() }
      @{ Id = 'e1'; Group = 'east'; Provides = 's'; Apply = { param($C) $C.Scope.Own($EastStream); $C.Provide('s', $EastStream) }.GetNewClosure() }
    )
    try {
      $West = $Runtime.GetGroup('west')
      $East = $Runtime.GetGroup('east')
      # Distinct child ResourceScopes (bug fix: groups must not share the parent scope).
      [object]::ReferenceEquals($Runtime.Scope, $ParentScope) | Should -BeFalse
      [object]::ReferenceEquals($West.Scope, $Runtime.Scope) | Should -BeFalse
      [object]::ReferenceEquals($East.Scope, $West.Scope) | Should -BeFalse

      # Disposing west closes only west's scope.
      $West.Dispose()
      $West.Scope.IsDisposed | Should -BeTrue
      $WestStream.CanRead | Should -BeFalse
      $East.Scope.IsDisposed | Should -BeFalse
      $EastStream.CanRead | Should -BeTrue
      $Runtime.Scope.IsDisposed | Should -BeFalse
      $RootStream.CanRead | Should -BeTrue

      # Simulating forced worker termination: disposing ParentScope closes remaining runtime + group managed resources.
      $ParentScope.Dispose()
      $EastStream.CanRead | Should -BeFalse
      $RootStream.CanRead | Should -BeFalse
      $Runtime.Scope.IsDisposed | Should -BeTrue
    } finally {
      $Runtime.Dispose()
      $ParentScope.Dispose()
    }
  }

  It 'defers module imports for Activation=Lazy plugins until LoadModules is invoked on demand' {
    $LoadMarker = Join-Path $Root 'lazy-loaded.txt'
    $null = New-CordisFixturePlugin -Store $Store -Id 'Pipe.Core' -Fields @{
      Runtime = "'Runtime.ps1'"
    } -Files @{
      'Runtime.ps1' = @'
@{
  Provides = @('demo.pipeline')
  Apply = {
    param($Context)
    $Handlers = [ordered]@{}
    $Service = [pscustomobject]@{
      Handlers = $Handlers
      Register = {
        param([string]$Key, [scriptblock]$Action)
        $Map = $Handlers
        $Map[$Key] = $Action
        { $Map.Remove($Key) }.GetNewClosure()
      }.GetNewClosure()
    }
    $Context.Provide('demo.pipeline', $Service)
  }
}
'@
    }
    $null = New-CordisFixturePlugin -Store $Store -Id 'Lazy.Parser' -Fields @{
      Activation = "'Lazy'"
      Modules    = "@('HeavyParser.psm1')"
      Exports    = "@('Invoke-LazyHeavyParser')"
      Runtime    = "'Runtime.ps1'"
    } -Files @{
      'HeavyParser.psm1' = @"
Add-Content -LiteralPath '$($LoadMarker.Replace("'", "''"))' -Value 'imported'
function Invoke-LazyHeavyParser { 'parsed-value' }
Export-ModuleMember -Function Invoke-LazyHeavyParser
"@
      'Runtime.ps1'      = @'
@{
  Requires = @{ 'demo.pipeline' = $null }
  Apply = {
    param($Context)
    $Context.Effect({
      param($Ctx)
      & $Ctx.Services['demo.pipeline'].Register 'lazy-format' {
        $Ctx.LoadModules()
        Invoke-LazyHeavyParser
      }.GetNewClosure()
    })
  }
}
'@
    }
    $Preset = Join-Path $Root 'Preset.yaml'
    Set-Content -LiteralPath $Preset @'
- { id: store, name: 'core:plugin-store', config: { path: Store } }
- { id: pipe, name: Pipe.Core }
- { id: lazy, name: Lazy.Parser }
'@
    $Plan = Get-DumplingsPluginLoadPlan -Path $Preset
    $Loaded = $null
    try {
      $Loaded = . Import-DumplingsPluginLoadPlan -Plan $Plan -PassThru
      # Lazy module must NOT have been imported at startup.
      Test-Path -LiteralPath $LoadMarker | Should -BeFalse
      (Get-Command Invoke-LazyHeavyParser -ErrorAction SilentlyContinue) | Should -BeNullOrEmpty

      $Pipe = $Loaded.Runtime.Registry.Resolve('demo.pipeline', 'pipe')
      $Pipe.Handlers.Contains('lazy-format') | Should -BeTrue

      # First demand loads HeavyParser.psm1 once; second call is idempotent.
      (& $Pipe.Handlers['lazy-format']) | Should -BeExactly 'parsed-value'
      (& $Pipe.Handlers['lazy-format']) | Should -BeExactly 'parsed-value'
      @(Get-Content -LiteralPath $LoadMarker).Count | Should -Be 1
    } finally {
      if ($Loaded -and $Loaded.Runtime) { $Loaded.Runtime.Dispose() }
      Get-Module HeavyParser | Remove-Module -ErrorAction SilentlyContinue
    }
    # Effect undo unregistered the handler on disposal.
    $Pipe.Handlers.Contains('lazy-format') | Should -BeFalse
  }

  It 'attaches worker PluginRuntime to WorkerHookContext.Scope so forced cleanup disposes worker runtime resources' {
    $null = New-CordisFixturePlugin -Store $Store -Id 'Host.Observer' -Fields @{
      Activation = "'Host'"
      Runtime    = "'Runtime.ps1'"
    } -Files @{
      'Runtime.ps1' = @'
@{
  Apply = {
    param($Context)
    $Context.On('runner:stopping', {
      param($EventContext)
      $EventContext.Storage['StreamOpenAtRunnerStopping'] = $EventContext.Storage['WorkerStream'].CanRead
    })
  }
}
'@
    }
    $null = New-CordisFixturePlugin -Store $Store -Id 'Worker.Resource' -Fields @{
      Runtime    = "'Runtime.ps1'"
      Initialize = "'Initialize.ps1'"
    } -Files @{
      'Runtime.ps1'    = @'
@{
  Provides = @('worker.stream')
  Apply = {
    param($Context)
    $Stream = [IO.MemoryStream]::new()
    $Context.Scope.Own($Stream)
    $Global:DumplingsStorage['WorkerStream'] = $Stream
    $Context.Provide('worker.stream', $Stream)
    $Context.On('worker:starting', {
      param($EventContext)
      if ($null -eq $EventContext.PluginRuntime) { throw 'WorkerHookContext.PluginRuntime was not populated.' }
      if ([object]::ReferenceEquals($EventContext.PluginRuntime.Scope, $EventContext.Scope)) { throw 'PluginRuntime must own a child scope of WorkerHookContext.Scope.' }
      $EventContext.Storage['StreamOpenInWorker'] = $EventContext.PluginRegistry.Resolve('worker.stream', 'res').CanRead
    })
  }
}
'@
      'Initialize.ps1' = @'
Register-DumplingsTaskProvider -Name ScopeCheckTask -IfActive -Create {
  param($Properties)
  [pscustomobject]@{
    Name = $Properties.Name; Path = $Properties.Path; Config = $Properties.Config
    ScriptPath = Join-Path $Properties.Path 'Script.ps1'
    InvocationSucceeded = $false; InvocationSkipped = $false
    CurrentState = [ordered]@{}
  }
}
'@
    }
    $TaskDir = New-Item -ItemType Directory -Path (Join-Path $Root 'Tasks/Check') -Force
    Set-Content -LiteralPath (Join-Path $TaskDir.FullName 'Config.yaml') 'Type: ScopeCheckTask'
    Set-Content -LiteralPath (Join-Path $TaskDir.FullName 'Script.ps1') 'param($Context); $Context.CurrentState.Ok = $true'
    Set-Content -LiteralPath (Join-Path $Root 'Preset.yaml') @'
- { id: store, name: 'core:plugin-store', config: { path: Store } }
- { id: obs, name: Host.Observer }
- { id: res, name: Worker.Resource }
'@
    $Cmd = @"
Set-Location -LiteralPath '$($Root.Replace("'", "''"))'
& '$(Join-Path $CoreRoot 'Index.ps1')' -ThrottleLimit 1 -PassThru | Out-Null
@{
  OpenInWorker = `$Global:DumplingsStorage['StreamOpenInWorker']
  OpenAtStop   = `$Global:DumplingsStorage['StreamOpenAtRunnerStopping']
} | ConvertTo-Json | Set-Content probe.json
"@
    & pwsh -NoProfile -NonInteractive -EncodedCommand ([Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($Cmd))) *> (Join-Path $Root 'scope.log')
    if ($LASTEXITCODE) { throw (Get-Content -LiteralPath (Join-Path $Root 'scope.log') -Raw) }
    $Probe = Get-Content -LiteralPath (Join-Path $Root 'probe.json') -Raw | ConvertFrom-Json
    $Probe.OpenInWorker | Should -BeTrue
    $Probe.OpenAtStop | Should -BeFalse
  }

  It 'keeps Core free of WinGet and Installer domain leaks' {
    $CoreFiles = @(
      (Join-Path $CoreRoot 'Host.ps1')
      (Join-Path $CoreRoot 'Index.ps1')
      (Join-Path $CoreRoot 'Worker.ps1')
    ) + @(Get-ChildItem -LiteralPath (Join-Path $CoreRoot 'Libraries') -File | ForEach-Object FullName) +
    @(Get-ChildItem -LiteralPath (Join-Path $CoreRoot 'Assets') -File | ForEach-Object FullName)
    $Leaks = Select-String -LiteralPath $CoreFiles -Pattern 'Installer\.Toolkit|installer\.family|Enable-InstallerParserPreset|Disable-InstallerParserPreset|InstallerFamilyRegistry|InstallerPresetEnabled|__DumplingsWinGetSubmissionClaims'
    $Leaks | Should -BeNullOrEmpty
  }
}
