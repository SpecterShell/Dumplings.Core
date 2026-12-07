# SPDX-License-Identifier: Apache-2.0
#Requires -Version 7.4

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
  PowerShellVersion = '7.4'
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
}
