# SPDX-License-Identifier: Apache-2.0
BeforeAll {
  $CoreRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
  Import-Module powershell-yaml -ErrorAction Stop
  foreach ($Name in 'PluginStore', 'PluginRuntime', 'TaskProviders', 'TaskDependency') {
    Import-Module (Join-Path $CoreRoot "Libraries/$Name.psm1") -ErrorAction Stop
  }

  function New-TestTaskPresetOwner ($Name, $Descriptor, $Runtime, $Initialize = '') {
    $Owner = New-Item -ItemType Directory -Path (Join-Path $Root "Modules/$Name") -Force
    Set-Content (Join-Path $Owner 'README.md') 'Task preset fixture'
    Set-Content (Join-Path $Owner 'LICENSE') 'Apache-2.0'
    Set-Content (Join-Path $Owner 'Plugin.psd1') "@{ Id = '$Name'; Version = '1.0.0'; Description = 'Fixture'; License = 'Apache-2.0'; PowerShellVersion = '7.6'; Modules = @(); Dependencies = @(); Runtime = 'Runtime.ps1'; $Descriptor }"
    Set-Content (Join-Path $Owner 'Runtime.ps1') $Runtime
    if ($Initialize) { Set-Content (Join-Path $Owner 'Initialize.ps1') $Initialize }
  }

  function New-TestScopedTask ($Name, $Config) {
    $Path = New-Item -ItemType Directory -Path (Join-Path $Root "Tasks/$Name") -Force
    Set-Content (Join-Path $Path 'Config.yaml') $Config
    Set-Content (Join-Path $Path 'Script.ps1') @'
param($Context)
$Context.CurrentState = @{
  Read = @(if ($Context.Services.ContainsKey('publish')) { $Context.Services.publish | ForEach-Object Label })
  PublicationConfigured = $Context.Services.ContainsKey('publish')
  Entry = $Context.TaskPreset.EntryId
}
'@
    Join-Path $Path 'Config.yaml'
  }
}

Describe 'Task-scoped plugin presets' {
  BeforeEach {
    $Root = Join-Path $TestDrive ([guid]::NewGuid())
    $Reader = @'
@{
  Provides = 'fixture.publication'
  Apply = {
    param($Context, $Config)
    $Stream = [IO.MemoryStream]::new()
    $Context.Scope.Own($Stream)
    $Context.Provide('fixture.publication', @{
      Label = $Config.Label
      OriginalDirectory = $Context.GetConfigDirectory('/Nested/Path')
      OverrideDirectory = $Context.GetConfigDirectory('/Nested/Override')
      Stream = $Stream
    })
    if ($Config['Fail']) { throw 'fixture activation failure' }
  }
}
'@
    New-TestTaskPresetOwner 'Reader' '' $Reader
    $LocalReader = @'
@{
  Provides = 'fixture.publication'
  Apply = {
    param($Context, $Config)
    $Stream = [IO.MemoryStream]::new()
    $Context.Scope.Own($Stream)
    $Context.Provide('fixture.publication', @{
      Label = $Config.Label
      OriginalDirectory = $Context.GetConfigDirectory('/Nested/Path')
      OverrideDirectory = $Context.GetConfigDirectory('/Nested/Override')
      Stream = $Stream
    })
    $Context.On('task:before', { param($EventContext) $EventContext.Task.Config.LocalHook = $true })
    if ($Config['Fail']) { throw 'fixture activation failure' }
  }
}
'@
    New-TestTaskPresetOwner 'Local.Reader' '' $LocalReader
    New-TestTaskPresetOwner 'Task.Example' "TaskType = 'ExampleTask'; Initialize = 'Initialize.ps1'" @'
@{ Requires = @{ publish = @{ Capability = 'fixture.publication'; Multiple = $true; Optional = $true } } }
'@ @'
if (Get-Command Register-DumplingsTaskProvider -ListImported -ErrorAction Ignore) {
  Register-DumplingsTaskProvider -Name ExampleTask -Create {
    param($Properties)
    @{
      Name = $Properties.Name; Path = $Properties.Path
      Config = $Properties.Config; ScriptPath = Join-Path $Properties.Path 'Script.ps1'
      InvocationSucceeded = $false; InvocationSkipped = $false
      Services = $Properties.Services; TaskPreset = $Properties.TaskPreset
    }
  }
}
'@
    $PresetPath = Join-Path $Root 'Preset.yaml'
    Set-Content $PresetPath @'
- { name: 'core:plugin-store', id: trusted, config: { path: Modules } }
- { name: Reader, id: shared, config: { Label: shared } }
- { name: Reader, id: shadow, config: { Label: root, Nested: { Path: inherited, Override: root } } }
- name: Task.Example
  config: { Nested: { First: root, Second: root }, Items: [a, b], Nullable: saved }
  bind: { publish: [shared, shadow] }
'@
    Set-Content (Join-Path $Root 'Preference.yaml') 'Timeout: 30'
  }

  It 'folds both formats into detached defaults, preserving dependency fields, nulls and empty arrays' {
    $null = New-TestScopedTask 'Legacy' "Type: ExampleTask`nNested: { Second: legacy }"
    $Scoped = New-TestScopedTask 'Scoped' @'
- id: Task.Example
  config: { DependsOn: Legacy, Nested: { Second: task }, Items: [], Nullable: null }
  bind: { publish: [] }
'@
    $Plan = Get-DumplingsPluginLoadPlan $PresetPath
    $Tasks = Resolve-DumplingsTaskDependency -TaskDirectory (Join-Path $Root 'Tasks') -TaskName Scoped -PluginPlan $Plan
    $Tasks.TaskNames | Should -Be @('Legacy', 'Scoped')
    $Legacy = $Tasks.Tasks['Legacy']
    $Legacy.Config.Nested.Second | Should -Be 'legacy'
    $Legacy.TaskPreset.Instances['Task.Example'].Bind['publish'] | Should -Be @('shared', 'shadow')
    $Task = $Tasks.Tasks['Scoped']
    $Task.Config.Nested.First | Should -Be 'root'
    $Task.Config.Nested.Second | Should -Be 'task'
    $Task.Config['Items'].Count | Should -Be 0
    $Task.Config.Contains('Nullable') | Should -BeTrue
    $Task.Config.Nullable | Should -BeNullOrEmpty
    $Task.TaskPreset.Instances['Task.Example'].Bind['publish'].Count | Should -Be 0
    $Task.Config.Nested.First = 'changed'
    (Read-DumplingsTaskConfiguration $Scoped -Plan $Plan).Config.Nested.First | Should -Be 'root'
    $Plan.TaskDefaults['Task.Example'].Config.Nested.Second | Should -Be 'root'
  }

  It 'borrows root services in order, uses local shadows and releases only owned streams' {
    $Config = New-TestScopedTask 'Scoped' @'
- { id: Task.Example, bind: { publish: [shadow, shared, extra] } }
- { id: shadow, config: { Label: shadowed, Nested: { Override: task } } }
- { id: extra, name: Local.Reader, config: { Label: extra } }
'@
    $Plan = Get-DumplingsPluginLoadPlan $PresetPath
    $Task = Read-DumplingsTaskConfiguration $Config -Plan $Plan
    $Plan.Entries.Id | Should -Not -Contain 'Local.Reader'
    $Workers = Add-DumplingsTaskPluginSelection -Plan $Plan -TaskPreset $Task.TaskPreset
    $Workers.Entries.Id | Should -Contain 'Local.Reader'
    Initialize-DumplingsTaskProviders
    try { $Loaded = . Import-DumplingsPluginLoadPlan -Plan $Workers -PassThru }
    finally { Clear-DumplingsTaskProviders }
    $Scope = [Dumplings.Core.ResourceScope]::new('task')
    try {
      $RootService = $Loaded.Runtime.Registry.Resolve('fixture.publication', 'shared')
      $Local = Start-DumplingsTaskPluginScope $Task.TaskPreset $Loaded $Scope
      try {
        $Services = $Local.GetServices('Task.Example')
        $Services.publish.Label | Should -Be @('shadowed', 'shared', 'extra')
        [object]::ReferenceEquals($Services.publish[1], $RootService) | Should -BeTrue
        $Services.publish[0].OriginalDirectory | Should -Be $Root
        $Services.publish[0].OverrideDirectory | Should -Be (Split-Path $Config -Parent)
        $Stream = $Services.publish[0].Stream
        $Stream.CanRead | Should -BeTrue
        { $Services.publish[0] = $null } | Should -Throw
        { $Services['new'] = 'invalid' } | Should -Throw
      } finally { $Local.Dispose(); $Local.Dispose() }
      $Stream.CanRead | Should -BeFalse
      $RootService.Stream.CanRead | Should -BeTrue
      $Loaded.Runtime.Registry.Resolve('fixture.publication', 'shadow').Label | Should -Be 'root'
    } finally { $Scope.Dispose(); $Loaded.Runtime.Dispose() }
    $RootService.Stream.CanRead | Should -BeFalse
  }

  It 'rejects <Reason> while planning' -ForEach @(
    @{ Reason = 'task store registration'; Content = "- { id: Task.Example }`n- { id: trusted, config: { path: elsewhere } }"; Error = '*only be registered in the root preset*' }
    @{ Reason = 'a different owner under an inherited ID'; Content = '- { id: Task.Example, name: Reader }'; Error = '*Cannot change the name*' }
    @{ Reason = 'multiple task entries'; Content = "- { id: Task.Example }`n- { id: other, name: Task.Example }"; Error = '*exactly one*' }
    @{ Reason = 'unknown owners'; Content = "- { id: Task.Example }`n- { name: Elsewhere }"; Error = '*Unknown plugin*' }
    @{ Reason = 'multiple YAML documents'; Content = "Type: ExampleTask`n---`nType: ExampleTask"; Error = '*one runner preset row sequence*' }
  ) {
    $Plan = Get-DumplingsPluginLoadPlan $PresetPath
    $Config = New-TestScopedTask 'Invalid' $Content
    { Read-DumplingsTaskConfiguration $Config -Plan $Plan } | Should -Throw $Error
  }

  It 'runs concurrent scoped tasks with different bindings and retains flat provider tasks' {
    $null = New-TestScopedTask 'Legacy' 'Type: ExampleTask'
    $null = New-TestScopedTask 'Empty' '- { id: Task.Example, config: { DependsOn: Legacy }, bind: { publish: [] } }'
    $null = New-TestScopedTask 'Scoped' @'
- { id: Task.Example, bind: { publish: [extra, shared] } }
- { id: extra, name: Local.Reader, config: { Label: extra } }
'@
    $Command = "Set-Location -LiteralPath '$($Root.Replace("'", "''"))'; " +
    "& '$(Join-Path $CoreRoot 'Index.ps1')' -ThrottleLimit 2 -PassThru | ConvertTo-Json -Depth 12 | Set-Content result.json"
    & pwsh -NoProfile -NonInteractive -InputFormat Text -OutputFormat Text -EncodedCommand ([Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($Command))) *> (Join-Path $Root 'runner.log')
    if ($LASTEXITCODE -or !(Test-Path (Join-Path $Root 'result.json'))) { throw (Get-Content (Join-Path $Root 'runner.log') -Raw) }
    $Results = Get-Content (Join-Path $Root 'result.json') -Raw | ConvertFrom-Json
    $Results.Count | Should -Be 3
    $Results.InvocationSucceeded | Should -Not -Contain $false
    ($Results | Where-Object Name -eq 'Legacy').CurrentState.Read | Should -Be @('shared', 'root')
    ($Results | Where-Object Name -eq 'Empty').CurrentState.Read.Count | Should -Be 0
    ($Results | Where-Object Name -eq 'Scoped').CurrentState.Read | Should -Be @('extra', 'shared')
    ($Results | Where-Object Name -eq 'Scoped').Config.LocalHook | Should -BeTrue
    ($Results | Where-Object Name -eq 'Legacy').Config.PSObject.Properties.Name | Should -Not -Contain 'LocalHook'
    $Results.CurrentState.Entry | Select-Object -Unique | Should -Be 'Task.Example'
  }

  It 'does not add a publication role to an existing flat task without configured bindings' {
    $Config = New-TestScopedTask 'Legacy' 'Type: ExampleTask'
    (Get-Content $PresetPath | Where-Object { $_ -notmatch 'bind:' }) | Set-Content $PresetPath
    $Plan = Get-DumplingsPluginLoadPlan $PresetPath
    $Task = Read-DumplingsTaskConfiguration $Config -Plan $Plan
    Initialize-DumplingsTaskProviders
    try { $Loaded = . Import-DumplingsPluginLoadPlan -Plan $Plan -PassThru }
    finally { Clear-DumplingsTaskProviders }
    $Scope = [Dumplings.Core.ResourceScope]::new('task')
    try {
      $Local = Start-DumplingsTaskPluginScope $Task.TaskPreset $Loaded $Scope
      try { $Local.GetServices('Task.Example').ContainsKey('publish') | Should -BeFalse }
      finally { $Local.Dispose() }
    } finally { $Scope.Dispose(); $Loaded.Runtime.Dispose() }
  }

  It 'rejects a flat task whose TaskType exists in the catalog without an enabled root template' {
    $NoDefaultPreset = Join-Path $Root 'NoDefault.yaml'
    Set-Content $NoDefaultPreset @'
- { name: 'core:plugin-store', id: trusted, config: { path: Modules } }
- { name: Reader, id: shared, config: { Label: shared } }
'@
    $null = New-TestScopedTask 'Scoped' '- { id: Task.Example, name: Task.Example, bind: { publish: [shared] } }'
    $null = New-TestScopedTask 'Flat' 'Type: ExampleTask'
    $Plan = Get-DumplingsPluginLoadPlan $NoDefaultPreset
    { Resolve-DumplingsTaskDependency -TaskDirectory (Join-Path $Root 'Tasks') -TaskName @('Scoped', 'Flat') -PluginPlan $Plan } |
      Should -Throw '*not enabled in the root preset''s task defaults*'
  }

  It 'runs task-provider Apply hooks exactly once across flat, scoped, ThreadJob, and ProcessWorker runs' {
    New-TestTaskPresetOwner 'Task.Lifecycle' "TaskType = 'LifecycleTask'; Initialize = 'Initialize.ps1'" @'
@{
  Requires = @{ publish = @{ Capability = 'fixture.publication'; Multiple = $true; Optional = $true } }
  Apply    = {
    param($Context, $Config)
    $Context.On('task:before', {
      param($EventContext)
      Add-Content -LiteralPath (Join-Path $EventContext.Task.Path 'hooks.txt') 'task:before'
    })
    $Context.On('task:after', {
      param($EventContext)
      Add-Content -LiteralPath (Join-Path $EventContext.Task.Path 'hooks.txt') "task:after:$($null -ne $EventContext.InvocationError)"
    })
  }
}
'@ @'
if (Get-Command Register-DumplingsTaskProvider -ErrorAction Ignore) {
  Register-DumplingsTaskProvider -Name LifecycleTask -Create {
    param($Properties)
    @{
      Name = $Properties.Name; Path = $Properties.Path
      Config = $Properties.Config; ScriptPath = Join-Path $Properties.Path 'Script.ps1'
      InvocationSucceeded = $false; InvocationSkipped = $false
      Services = $Properties.Services; TaskPreset = $Properties.TaskPreset
    }
  }
}
'@
    $LifecyclePreset = Join-Path $Root 'Lifecycle.yaml'
    Set-Content $LifecyclePreset @'
- { name: 'core:plugin-store', id: trusted, config: { path: Modules } }
- { name: Reader, id: shared, config: { Label: shared } }
- { name: Task.Lifecycle, bind: { publish: [shared] } }
'@
    foreach ($Spec in @(
        @{ Name = 'FlatOk'; Config = 'Type: LifecycleTask'; Script = 'param($Context)' }
        @{ Name = 'ScopedFail'; Config = '- { id: Task.Lifecycle, bind: { publish: [shared] } }'; Script = 'param($Context); throw "boom"' }
      )) {
      $Dir = New-Item -ItemType Directory -Path (Join-Path $Root "Tasks/$($Spec.Name)") -Force
      Set-Content -LiteralPath (Join-Path $Dir 'Config.yaml') $Spec.Config
      Set-Content -LiteralPath (Join-Path $Dir 'Script.ps1') $Spec.Script
    }

    foreach ($Isolation in 'ThreadJob', 'Process') {
      foreach ($TaskName in 'FlatOk', 'ScopedFail') {
        $LogFile = Join-Path $Root "Tasks/$TaskName/hooks.txt"
        if (Test-Path -LiteralPath $LogFile) { Remove-Item -LiteralPath $LogFile -Force }
      }
      $Command = "Set-Location -LiteralPath '$($Root.Replace("'", "''"))'; " +
        "& '$(Join-Path $CoreRoot 'Index.ps1')' -PresetPath '$($LifecyclePreset.Replace("'", "''"))' -ThrottleLimit 2 -WorkerIsolation $Isolation"
      & pwsh -NoProfile -NonInteractive -InputFormat Text -OutputFormat Text -EncodedCommand ([Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($Command))) *> (Join-Path $Root "lifecycle-$Isolation.log")
      $LASTEXITCODE | Should -Be 0 -Because (Get-Content (Join-Path $Root "lifecycle-$Isolation.log") -Raw)
      Get-Content -LiteralPath (Join-Path $Root 'Tasks/FlatOk/hooks.txt') | Should -BeExactly @('task:before', 'task:after:False')
      Get-Content -LiteralPath (Join-Path $Root 'Tasks/ScopedFail/hooks.txt') | Should -BeExactly @('task:before', 'task:after:True')
    }
  }
}
