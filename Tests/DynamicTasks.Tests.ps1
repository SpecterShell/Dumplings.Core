# SPDX-License-Identifier: Apache-2.0
#Requires -Version 7.6

BeforeAll {
  $Script:CoreRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
  Import-Module (Join-Path $Script:CoreRoot 'Libraries/Host.psm1') -Force -ErrorAction Stop
  Import-Module (Join-Path $Script:CoreRoot 'Libraries/TaskLoop.psm1') -Force -ErrorAction Stop

  function Script:New-DynamicTaskWorkspace {
    param([string]$Root)
    $Store = (New-Item -ItemType Directory -Path (Join-Path $Root 'Store/Plugins/Task.DynFixture') -Force).FullName
    Set-Content -LiteralPath (Join-Path $Store 'README.md') '# Task.DynFixture'
    Set-Content -LiteralPath (Join-Path $Store 'LICENSE') 'Apache-2.0'
    Set-Content -LiteralPath (Join-Path $Store 'Plugin.psd1') @'
# SPDX-License-Identifier: Apache-2.0
@{
  Id                = 'Task.DynFixture'
  Version           = '0.1.0'
  Description       = 'Fixture task provider supporting disk and in-memory dynamic tasks.'
  License           = 'Apache-2.0'
  PowerShellVersion = '7.6'
  Dependencies      = @()
  Modules           = @()
  Initialize        = 'Initialize.ps1'
}
'@
    Set-Content -LiteralPath (Join-Path $Store 'Initialize.ps1') @'
if (Get-Command -Name Register-DumplingsTaskProvider -ErrorAction Ignore) {
  Register-DumplingsTaskProvider -Name DynTask -Create {
    param($Properties)
    $HasText = $Properties.ContainsKey('ScriptText') -and -not [string]::IsNullOrWhiteSpace([string]$Properties['ScriptText'])
    $ScriptPath = if (-not $HasText -and $Properties['Path']) { Join-Path $Properties['Path'] 'Script.ps1' } else { $null }
    [pscustomobject]@{
      Name                = $Properties['Name']
      Path                = $Properties['Path']
      ScriptPath          = $ScriptPath
      ScriptText          = if ($HasText) { [string]$Properties['ScriptText'] } else { $null }
      IsDynamic           = [bool]($Properties.ContainsKey('IsDynamic') -and $Properties['IsDynamic'])
      ParentTask          = if ($Properties.ContainsKey('ParentTask')) { $Properties['ParentTask'] } else { $null }
      Data                = if ($Properties.ContainsKey('Data')) { $Properties['Data'] } else { $null }
      Config              = $Properties['Config']
      CurrentState        = if ($Properties.ContainsKey('InitialState') -and $null -ne $Properties['InitialState']) { $Properties['InitialState'] } else { [ordered]@{} }
      LastState           = if ($Properties.ContainsKey('LastState') -and $null -ne $Properties['LastState']) { $Properties['LastState'] } else { [ordered]@{} }
      InvocationSucceeded = $false
      InvocationSkipped   = $false
    }
  }
}
'@

    $ParentDir = (New-Item -ItemType Directory -Path (Join-Path $Root 'Tasks/Parent') -Force).FullName
    Set-Content -LiteralPath (Join-Path $ParentDir 'Config.yaml') "Type: DynTask`nTag: parent-cfg`n"
    Set-Content -LiteralPath (Join-Path $ParentDir 'Script.ps1') @'
param($Context)
$Context.CurrentState['Observed'] = 'parent-ran'
Add-DumplingsTask -Name 'Parent#Immediate' -Type 'DynTask' -Config @{ Role = 'immediate' } -Data @{ Value = 42 } -InitialState ([ordered]@{ Seed = 'imm' }) -ScriptBlock {
  param($Context)
  $Context.CurrentState['Observed'] = "child:$($Context.Config.Role):$($Context.Data.Value):$($Context.CurrentState.Seed)"
}
Add-DumplingsTask -Name 'Parent#After' -Type 'DynTask' -Config @{ Role = 'after' } -DependsOn @($Context.Name) -ScriptBlock {
  param($Context)
  $Context.CurrentState['Observed'] = "after:$($Context.ParentTask)"
}
'@

    $Preset = Join-Path $Root 'Preset.yaml'
    Set-Content -LiteralPath $Preset @'
- { id: store, name: 'core:plugin-store', config: { path: Store } }
- { id: dyn, name: Task.DynFixture }
'@
    return $Preset
  }
}

Describe 'Dynamic in-memory tasks via Add-DumplingsTask' {
  It 'spawns and executes in-memory child tasks with <Mode> (ThrottleLimit=<Workers>)' -ForEach @(
    @{ Mode = 'ThreadJob'; Workers = 1 }
    @{ Mode = 'ThreadJob'; Workers = 2 }
    @{ Mode = 'Process'; Workers = 2 }
  ) {
    $Root = (New-Item -ItemType Directory -Path (Join-Path $TestDrive "dyn-$Mode-$Workers") -Force).FullName
    $Preset = New-DynamicTaskWorkspace -Root $Root
    $Observed = [Collections.Concurrent.ConcurrentBag[string]]::new()

    Push-Location -LiteralPath $Root
    try {
      $Snapshots = @(Start-DumplingsHost -PresetPath $Preset -PassThru -FallbackEntrypoint {
          param($HostContext, $ArgsMap)
          $Sub = $HostContext.TaskObservers.Register(
            [Action[string, string, long]] { param($t, $w, $s) $Observed.Add("start:$t") },
            [Action[string, string, string, long]] { param($t, $w, $o, $s) $Observed.Add("complete:${t}:${o}") }
          )
          try {
            TaskLoop\Invoke-DumplingsTaskLoop -HostContext $HostContext -Path (Join-Path $HostContext.RootPath 'Tasks') -ThrottleLimit $Workers -WorkerIsolation $Mode -PassThru
          } finally {
            $Sub.Dispose()
          }
        })

      $Snapshots.Count | Should -Be 3
      $Parent = $Snapshots | Where-Object Name -EQ 'Parent'
      $Imm = $Snapshots | Where-Object Name -EQ 'Parent#Immediate'
      $After = $Snapshots | Where-Object Name -EQ 'Parent#After'

      $Parent.InvocationSucceeded | Should -BeTrue
      $Parent.IsDynamic | Should -BeFalse
      $Parent.CurrentState.Observed | Should -BeExactly 'parent-ran'

      $Imm.InvocationSucceeded | Should -BeTrue
      $Imm.IsDynamic | Should -BeTrue
      $Imm.Path | Should -BeNullOrEmpty
      $Imm.CurrentState.Observed | Should -BeExactly 'child:immediate:42:imm'

      $After.InvocationSucceeded | Should -BeTrue
      $After.IsDynamic | Should -BeTrue
      $After.CurrentState.Observed | Should -BeExactly 'after:Parent'

      $AllObs = @($Observed.ToArray())
      $AllObs | Should -Contain 'complete:Parent:Succeeded'
      $AllObs | Should -Contain 'complete:Parent#Immediate:Succeeded'
      $AllObs | Should -Contain 'complete:Parent#After:Succeeded'
    } finally {
      Pop-Location
    }
  }

  It 'detaches PSCustomObject Data, Config, and State after enqueue in <Mode> (ThrottleLimit=<Workers>)' -ForEach @(
    @{ Mode = 'ThreadJob'; Workers = 1 }
    @{ Mode = 'ThreadJob'; Workers = 2 }
    @{ Mode = 'Process'; Workers = 2 }
  ) {
    $Root = (New-Item -ItemType Directory -Path (Join-Path $TestDrive "dyn-detach-$Mode-$Workers") -Force).FullName
    $Preset = New-DynamicTaskWorkspace -Root $Root
    Set-Content -LiteralPath (Join-Path $Root 'Tasks/Parent/Script.ps1') @'
param($Context)
$Payload = [pscustomobject]@{ Version = 'original'; Nested = [pscustomobject]@{ Tag = 'v1' } }
$Cfg = [ordered]@{ Role = 'initial-role' }
$InitState = [ordered]@{ Seed = 'initial-seed' }
$PriorState = [ordered]@{ Prev = 'initial-prev' }
Add-DumplingsTask -Name 'Parent#Mutated' -Type 'DynTask' -Config $Cfg -Data $Payload -InitialState $InitState -LastState $PriorState -DependsOn @($Context.Name) -ScriptBlock {
  param($Context)
  $Context.CurrentState['Observed'] = "$($Context.Data.Version)|$($Context.Data.Nested.Tag)|$($Context.Config.Role)|$($Context.CurrentState.Seed)|$($Context.LastState.Prev)"
}
$Payload.Version = 'mutated-after-enqueue'
$Payload.Nested.Tag = 'mutated-nested'
$Cfg['Role'] = 'mutated-role'
$InitState['Seed'] = 'mutated-seed'
$PriorState['Prev'] = 'mutated-prev'
$Context.CurrentState['Observed'] = 'parent-done'
'@
    Push-Location -LiteralPath $Root
    try {
      $Snapshots = @(Start-DumplingsHost -PresetPath $Preset -PassThru -FallbackEntrypoint {
          param($HostContext, $ArgsMap)
          TaskLoop\Invoke-DumplingsTaskLoop -HostContext $HostContext -Path (Join-Path $HostContext.RootPath 'Tasks') -ThrottleLimit $Workers -WorkerIsolation $Mode -PassThru
        })
      $Child = $Snapshots | Where-Object Name -EQ 'Parent#Mutated'
      $Child.InvocationSucceeded | Should -BeTrue
      $Child.CurrentState.Observed | Should -BeExactly 'original|v1|initial-role|initial-seed|initial-prev'
    } finally {
      Pop-Location
    }
  }

  It 'resolves root TaskPreset defaults, bindings, origins, and lazy owners for dynamic tasks in <Mode> (ThrottleLimit=<Workers>)' -ForEach @(
    @{ Mode = 'ThreadJob'; Workers = 1 }
    @{ Mode = 'ThreadJob'; Workers = 2 }
    @{ Mode = 'Process'; Workers = 2 }
  ) {
    $Root = (New-Item -ItemType Directory -Path (Join-Path $TestDrive "dyn-preset-$Mode-$Workers") -Force).FullName
    $Store = Join-Path $Root 'Store'

    # Delivery service plugin
    $PubDir = (New-Item -ItemType Directory -Path (Join-Path $Store 'Svc.Delivery') -Force).FullName
    Set-Content -LiteralPath (Join-Path $PubDir 'README.md') '# Svc.Delivery'
    Set-Content -LiteralPath (Join-Path $PubDir 'LICENSE') 'Apache-2.0'
    Set-Content -LiteralPath (Join-Path $PubDir 'Plugin.psd1') @'
@{
  Id = 'Svc.Delivery'; Version = '0.1.0'; Description = 'Fake delivery service'
  License = 'Apache-2.0'; PowerShellVersion = '7.6'; Dependencies = @(); Modules = @(); Runtime = 'Runtime.ps1'
}
'@
    Set-Content -LiteralPath (Join-Path $PubDir 'Runtime.ps1') @'
@{
  Provides = @('delivery.publish')
  Apply = {
    param($Context, $Config)
    $Label = if ($Config.Contains('Label')) { $Config['Label'] } else { $Context.Id }
    $Context.Provide('delivery.publish', [pscustomobject]@{ Id = $Context.Id; Label = $Label })
  }
}
'@

    # Lazy task-provider plugin declaring TaskType + Defaults + Requires
    $TaskDir = (New-Item -ItemType Directory -Path (Join-Path $Store 'Task.ScopedDyn') -Force).FullName
    Set-Content -LiteralPath (Join-Path $TaskDir 'README.md') '# Task.ScopedDyn'
    Set-Content -LiteralPath (Join-Path $TaskDir 'LICENSE') 'Apache-2.0'
    Set-Content -LiteralPath (Join-Path $TaskDir 'Plugin.psd1') @'
@{
  Id = 'Task.ScopedDyn'; Version = '0.1.0'; Description = 'Scoped dynamic task provider'
  License = 'Apache-2.0'; PowerShellVersion = '7.6'; Dependencies = @(); Modules = @(); Activation = 'Lazy'
  TaskType = 'ScopedDyn'; Defaults = 'Defaults.psd1'; Runtime = 'Runtime.ps1'; Initialize = 'Initialize.ps1'
}
'@
    Set-Content -LiteralPath (Join-Path $TaskDir 'Defaults.psd1') @'
@{
  Nested   = @{ FromDefault = 'def-nested'; Overridden = 'root-val' }
  EmptyArr = @()
  Nullable = 'default-non-null'
}
'@
    Set-Content -LiteralPath (Join-Path $TaskDir 'Runtime.ps1') @'
@{
  Requires = @{
    publish = @{ Capability = 'delivery.publish'; Multiple = $true; Optional = $true }
  }
}
'@
    Set-Content -LiteralPath (Join-Path $TaskDir 'Initialize.ps1') @'
Register-DumplingsTaskProvider -Name ScopedDyn -Create {
  param($Properties)
  $HasText = $Properties.ContainsKey('ScriptText') -and -not [string]::IsNullOrWhiteSpace([string]$Properties['ScriptText'])
  $ScriptPath = if (-not $HasText -and $Properties['Path']) { Join-Path $Properties['Path'] 'Script.ps1' } else { $null }
  [pscustomobject]@{
    Name                = $Properties['Name']
    Path                = $Properties['Path']
    ScriptPath          = $ScriptPath
    ScriptText          = if ($HasText) { [string]$Properties['ScriptText'] } else { $null }
    IsDynamic           = [bool]($Properties.ContainsKey('IsDynamic') -and $Properties['IsDynamic'])
    ParentTask          = if ($Properties.ContainsKey('ParentTask')) { $Properties['ParentTask'] } else { $null }
    Config              = $Properties['Config']
    Services            = if ($Properties.ContainsKey('Services')) { $Properties['Services'] } else { $null }
    TaskPreset          = if ($Properties.ContainsKey('TaskPreset')) { $Properties['TaskPreset'] } else { $null }
    CurrentState        = [ordered]@{}
    InvocationSucceeded = $false
    InvocationSkipped   = $false
  }
}
'@

    # Task-local-only provider (NOT in root Preset.yaml)
    $LocalOnlyDir = (New-Item -ItemType Directory -Path (Join-Path $Store 'Task.LocalOnly') -Force).FullName
    Set-Content -LiteralPath (Join-Path $LocalOnlyDir 'README.md') '# Task.LocalOnly'
    Set-Content -LiteralPath (Join-Path $LocalOnlyDir 'LICENSE') 'Apache-2.0'
    Set-Content -LiteralPath (Join-Path $LocalOnlyDir 'Plugin.psd1') @'
@{
  Id = 'Task.LocalOnly'; Version = '0.1.0'; Description = 'Task-local-only provider'
  License = 'Apache-2.0'; PowerShellVersion = '7.6'; Dependencies = @(); Modules = @()
  TaskType = 'LocalOnlyTask'; Initialize = 'Initialize.ps1'
}
'@
    Set-Content -LiteralPath (Join-Path $LocalOnlyDir 'Initialize.ps1') @'
Register-DumplingsTaskProvider -Name LocalOnlyTask -Create {
  param($Properties)
  [pscustomobject]@{ Name = $Properties.Name; Path = $Properties.Path; Config = $Properties.Config; ScriptText = $Properties.ScriptText; InvocationSucceeded = $false; InvocationSkipped = $false; CurrentState = [ordered]@{} }
}
'@

    # Parent disk task overrides root publish with a parent-local service shadow
    $ParentDir = (New-Item -ItemType Directory -Path (Join-Path $Root 'Tasks/Parent') -Force).FullName
    Set-Content -LiteralPath (Join-Path $ParentDir 'Config.yaml') @'
- id: parentShadow
  name: Svc.Delivery
  config:
    Label: parent-shadow
- id: scoped
  bind:
    publish: [parentShadow]
'@
    Set-Content -LiteralPath (Join-Path $ParentDir 'Script.ps1') @'
param($Context)
$Context.CurrentState['ParentPubCount'] = @($Context.Services['publish']).Count
$Context.CurrentState['ParentPubLabel'] = @($Context.Services['publish'])[0].Label
Add-DumplingsTask -Name 'Parent#Child' -Type 'ScopedDyn' -Config ([ordered]@{
  Nested   = [ordered]@{ Overridden = 'child-val' }
  Nullable = $null
}) -DependsOn @($Context.Name) -ScriptBlock {
  param($Context)
  $HasPublish = $null -ne $Context.Services -and ($Context.Services.Keys -ccontains 'publish')
  $PubCount = if ($HasPublish) { @($Context.Services['publish']).Count } else { -1 }
  $HasOverriddenOrigin = $null -ne $Context.TaskPreset -and $Context.TaskPreset.ConfigOrigins.Contains('/Nested/Overridden')
  $Context.CurrentState['HasPublish'] = $HasPublish
  $Context.CurrentState['PubCount'] = $PubCount
  $Context.CurrentState['FromDefault'] = $Context.Config.Nested.FromDefault
  $Context.CurrentState['Overridden'] = $Context.Config.Nested.Overridden
  $Context.CurrentState['EmptyCount'] = @($Context.Config.EmptyArr).Count
  $Context.CurrentState['NullableIsNull'] = ($null -eq $Context.Config['Nullable'])
  $Context.CurrentState['HasOverriddenOrigin'] = $HasOverriddenOrigin
}
Add-DumplingsTask -Name 'Parent#BadLocalOnly' -Type 'LocalOnlyTask' -ScriptBlock {
  param($Context)
  $Context.CurrentState['ShouldNotRun'] = $true
}
'@

    # Root preset disables publication explicitly with publish: [] and sets root Nested.Overridden
    $Preset = Join-Path $Root 'Preset.yaml'
    Set-Content -LiteralPath $Preset @'
- { id: store, name: 'core:plugin-store', config: { path: Store } }
- { id: rootPub, name: Svc.Delivery, config: { Label: root-service } }
- id: scoped
  name: Task.ScopedDyn
  config:
    Nested:
      Overridden: from-root-preset
  bind:
    publish: []
'@

    Push-Location -LiteralPath $Root
    try {
      $Snapshots = @(Start-DumplingsHost -PresetPath $Preset -PassThru -FallbackEntrypoint {
          param($HostContext, $ArgsMap)
          TaskLoop\Invoke-DumplingsTaskLoop -HostContext $HostContext -Path (Join-Path $HostContext.RootPath 'Tasks') -ThrottleLimit $Workers -WorkerIsolation $Mode -PassThru
        })
      $Parent = $Snapshots | Where-Object Name -EQ 'Parent'
      $Child = $Snapshots | Where-Object Name -EQ 'Parent#Child'
      $BadLocal = $Snapshots | Where-Object Name -EQ 'Parent#BadLocalOnly'

      $Parent.InvocationSucceeded | Should -BeTrue
      $Parent.CurrentState.ParentPubCount | Should -Be 1
      $Parent.CurrentState.ParentPubLabel | Should -BeExactly 'parent-shadow'

      # Child gets root bind (publish: []), NOT parent's shadow, plus nested defaults, explicit null, empty array, and cleared displaced origin
      $Child.InvocationSucceeded | Should -BeTrue
      $Child.CurrentState.HasPublish | Should -BeTrue
      $Child.CurrentState.PubCount | Should -Be 0
      $Child.CurrentState.FromDefault | Should -BeExactly 'def-nested'
      $Child.CurrentState.Overridden | Should -BeExactly 'child-val'
      $Child.CurrentState.EmptyCount | Should -Be 0
      $Child.CurrentState.NullableIsNull | Should -BeTrue
      $Child.CurrentState.HasOverriddenOrigin | Should -BeFalse

      # Task-local-only provider is rejected consistently in every mode
      if ($null -ne $BadLocal) { $BadLocal.InvocationSucceeded | Should -BeFalse }
    } finally {
      Pop-Location
    }
  }

  It 'arbitrates Request-DumplingsClaim across competing tasks and AllowOwner children in <Mode> (ThrottleLimit=<Workers>)' -ForEach @(
    @{ Mode = 'ThreadJob'; Workers = 1 }
    @{ Mode = 'ThreadJob'; Workers = 2 }
    @{ Mode = 'Process'; Workers = 2 }
  ) {
    $Root = (New-Item -ItemType Directory -Path (Join-Path $TestDrive "claims-$Mode-$Workers") -Force).FullName
    $Preset = New-DynamicTaskWorkspace -Root $Root

    # Replace Parent with two competing tasks Alpha and Beta + a dynamic child spawned by the winner
    Remove-Item -LiteralPath (Join-Path $Root 'Tasks/Parent') -Recurse -Force
    foreach ($Name in 'Alpha', 'Beta') {
      $Dir = (New-Item -ItemType Directory -Path (Join-Path $Root "Tasks/$Name") -Force).FullName
      Set-Content -LiteralPath (Join-Path $Dir 'Config.yaml') "Type: DynTask`n"
      Set-Content -LiteralPath (Join-Path $Dir 'Script.ps1') @'
param($Context)
$Claim = Request-DumplingsClaim -Namespace 'winget.destination' -Key 'shared-slot' -Owner $Context.Name
$Context.CurrentState['Won'] = $Claim.Acquired
$Context.CurrentState['ClaimOwner'] = $Claim.Owner
if ($Claim.Acquired) {
  Add-DumplingsTask -Name "$($Context.Name)#Child" -Type 'DynTask' -DependsOn @($Context.Name) -ScriptBlock {
    param($Context)
    $ChildClaim = Request-DumplingsClaim -Namespace 'winget.destination' -Key 'SHARED-SLOT' -Owner $Context.Name -AllowOwner @($Context.ParentTask)
    $Context.CurrentState['ChildWon'] = $ChildClaim.Acquired
    $Context.CurrentState['ChildOwner'] = $ChildClaim.Owner
  }
}
'@
    }

    Push-Location -LiteralPath $Root
    try {
      $Snapshots = @(Start-DumplingsHost -PresetPath $Preset -PassThru -FallbackEntrypoint {
          param($HostContext, $ArgsMap)
          TaskLoop\Invoke-DumplingsTaskLoop -HostContext $HostContext -Path (Join-Path $HostContext.RootPath 'Tasks') -ThrottleLimit $Workers -WorkerIsolation $Mode -PassThru
        })
      $Alpha = $Snapshots | Where-Object Name -EQ 'Alpha'
      $Beta = $Snapshots | Where-Object Name -EQ 'Beta'
      $Alpha.InvocationSucceeded | Should -BeTrue
      $Beta.InvocationSucceeded | Should -BeTrue

      $Winners = @($Alpha, $Beta | Where-Object { $_.CurrentState.Won })
      $Losers = @($Alpha, $Beta | Where-Object { -not $_.CurrentState.Won })
      $Winners.Count | Should -Be 1
      $Losers.Count | Should -Be 1
      $WinnerName = $Winners[0].Name
      $Losers[0].CurrentState.ClaimOwner | Should -BeExactly $WinnerName

      $Child = $Snapshots | Where-Object Name -EQ "$WinnerName#Child"
      $Child | Should -Not -BeNullOrEmpty
      $Child.InvocationSucceeded | Should -BeTrue
      $Child.CurrentState.ChildWon | Should -BeTrue
      $Child.CurrentState.ChildOwner | Should -BeExactly $WinnerName
    } finally {
      Pop-Location
    }
  }
}
