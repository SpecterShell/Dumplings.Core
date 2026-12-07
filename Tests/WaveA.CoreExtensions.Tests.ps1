# SPDX-License-Identifier: Apache-2.0
#Requires -Version 7.4

BeforeAll {
  $CoreRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
  $RepoRoot = (Resolve-Path (Join-Path $CoreRoot '..')).Path
  Import-Module powershell-yaml -ErrorAction Stop
  foreach ($Name in 'Synchronization', 'Execution', 'Framework', 'PluginPreset', 'PluginStore', 'Host', 'TaskLoop') {
    Import-Module (Join-Path $CoreRoot "Libraries/$Name.psm1") -ErrorAction Stop
  }
}

Describe 'Cordis core:include bundle layers and slim Preset.yaml' {
  BeforeEach {
    $Root = (New-Item -ItemType Directory -Path (Join-Path $TestDrive ([guid]::NewGuid().ToString('N')))).FullName
    $BundlesDir = (New-Item -ItemType Directory -Path (Join-Path $Root 'Bundles')).FullName
    $StoreDir = (New-Item -ItemType Directory -Path (Join-Path $Root 'Store/Demo.Svc')).FullName
    Set-Content -LiteralPath (Join-Path $StoreDir 'README.md') '# Demo'
    Set-Content -LiteralPath (Join-Path $StoreDir 'LICENSE') 'Apache-2.0'
    Set-Content -LiteralPath (Join-Path $StoreDir 'Plugin.psd1') @'
@{
  Id                = 'Demo.Svc'
  Version           = '1.0.0'
  Description       = 'Include fixture'
  License           = 'Apache-2.0'
  PowerShellVersion = '7.4'
  Dependencies      = @()
  Modules           = @()
  Runtime           = 'Runtime.ps1'
}
'@
    Set-Content -LiteralPath (Join-Path $StoreDir 'Runtime.ps1') '@{ Provides = @("demo.svc"); Apply = { param($Ctx, $Cfg) $Ctx.Provide("demo.svc", $Cfg) } }'
  }

  It 'expands core:include bundles in order, applies overrides, preserves per-file Origins, and audits includedFiles' {
    $BaseBundle = Join-Path $BundlesDir 'base.yaml'
    Set-Content -LiteralPath $BaseBundle @'
- id: svc
  name: Demo.Svc
  config:
    DataFile: bundle-data.json
    Timeout: 30
'@
    $SkippedBundle = Join-Path $BundlesDir 'skipped.yaml'
    Set-Content -LiteralPath $SkippedBundle 'throw-if-parsed: ['

    $Preset = Join-Path $Root 'Preset.yaml'
    Set-Content -LiteralPath $Preset @'
- id: store
  name: core:plugin-store
  config:
    path: Store
- name: core:include
  config:
    path: Bundles/base.yaml
- name: core:include
  disabled: true
  config:
    path: Bundles/skipped.yaml
- id: svc
  config:
    Timeout: 90
'@

    $Plan = PluginStore\Get-DumplingsPluginLoadPlan -Path $Preset
    $Plan.IncludedFiles | Should -BeExactly @($BaseBundle)
    $Plan.Instances['svc'].Config['DataFile'] | Should -BeExactly 'bundle-data.json'
    $Plan.Instances['svc'].Config['Timeout'] | Should -Be 90
    # Origin for DataFile points to Bundles/, while overridden Timeout points to Root/.
    $Plan.Instances['svc'].ConfigOrigins['/DataFile'] | Should -BeExactly $BundlesDir
    $Plan.Instances['svc'].ConfigOrigins['/Timeout'] | Should -BeExactly $Root

    $Audit = PluginPreset\Format-DumplingsPresetAudit -Plan $Plan -Format Object
    $Audit.includedFiles | Should -BeExactly @($BaseBundle)
    (@($Audit.rows | Where-Object { $_.id -ceq 'svc' })[0].config.Timeout) | Should -Be 90
  }

  It 'rejects include cycles, parent directory traversal, and rooted paths' {
    $A = Join-Path $BundlesDir 'a.yaml'
    $B = Join-Path $BundlesDir 'b.yaml'
    Set-Content -LiteralPath $A "- name: core:include`n  config:`n    path: b.yaml"
    Set-Content -LiteralPath $B "- name: core:include`n  config:`n    path: a.yaml"
    $CyclePreset = Join-Path $Root 'Cycle.yaml'
    Set-Content -LiteralPath $CyclePreset "- name: core:include`n  config:`n    path: Bundles/a.yaml"
    { PluginPreset\Read-DumplingsPresetRows -Path $CyclePreset } | Should -Throw '*include cycle*'

    $TraversalPreset = Join-Path $Root 'Traversal.yaml'
    Set-Content -LiteralPath $TraversalPreset "- name: core:include`n  config:`n    path: ../outside.yaml"
    { PluginPreset\Read-DumplingsPresetRows -Path $TraversalPreset } | Should -Throw '*traverse parent directories*'

    $RootedPreset = Join-Path $Root 'Rooted.yaml'
    $AbsTarget = (Join-Path $Root 'abs.yaml').Replace('\', '/')
    Set-Content -LiteralPath $RootedPreset "- name: core:include`n  config:`n    path: '$AbsTarget'"
    { PluginPreset\Read-DumplingsPresetRows -Path $RootedPreset } | Should -Throw '*relative preset include path*'
  }

  It 'composes the repository slim Preset.yaml across Presets/ bundles cleanly' {
    $RootPreset = Join-Path $RepoRoot 'Preset.yaml'
    if (-not (Test-Path -LiteralPath $RootPreset -PathType Leaf)) {
      Set-ItResult -Skipped -Because 'Standalone Dumplings.Core checkout does not include the parent repository Preset.yaml.'
      return
    }
    $Plan = PluginStore\Get-DumplingsPluginLoadPlan -Path $RootPreset
    $Plan.IncludedFiles.Count | Should -Be 3
    $Plan.Instances.Contains('Host.Telemetry') | Should -BeTrue
    $Plan.Instances['Host.Telemetry'].Config['Enabled'] | Should -BeTrue
    $Plan.Instances['Browser.Playwright'].Config['LeaseDurationSeconds'] | Should -Be 60
    $Plan.Instances['Browser.WebDriver'].Config['LeaseDurationSeconds'] | Should -Be 60
    $Plan.Instances['WinGet.Download'].Config['OperationTimeoutSeconds'] | Should -Be 60
    $Plan.Instances['Installer.AdvancedInstaller'].Bind['installer.msi'] | Should -BeExactly 'msi'
  }
}

Describe 'POSIX-safe Core mutex helpers' {
  It 'normalizes Local\ and Global\ mutex names into distinct, bounded POSIX-safe names' {
    $Local = Synchronization\ConvertTo-DumplingsPosixLockName -Name 'Local\Dumplings-Test/Lock'
    $Global = Synchronization\ConvertTo-DumplingsPosixLockName -Name 'Global\Dumplings-Test/Lock'
    $Plain = Synchronization\ConvertTo-DumplingsPosixLockName -Name 'Dumplings-Test'
    $Local | Should -BeExactly 'l-Dumplings-Test_Lock'
    $Global | Should -BeExactly 'g-Dumplings-Test_Lock'
    $Plain | Should -BeExactly 'n-Dumplings-Test'
    $Local | Should -Not -BeExactly $Global

    $LongName = 'Local\' + ('A' * 120)
    $Bounded = Synchronization\ConvertTo-DumplingsPosixLockName -Name $LongName
    $Bounded.Length | Should -BeLessOrEqual 80
  }

  It 'acquires, releases, and times out cleanly in Use-DumplingsPosixNamedLock' {
    $LockDir = (New-Item -ItemType Directory -Path (Join-Path $TestDrive ([guid]::NewGuid().ToString('N')))).FullName
    $Result = InModuleScope Synchronization -Parameters @{ LockDir = $LockDir } {
      param ($LockDir)
      Use-DumplingsPosixNamedLock -Name 'Local\PosixUnitProbe' -LockDirectory $LockDir -ScriptBlock { 'acquired-ok' }
    }
    $Result | Should -BeExactly 'acquired-ok'

    # Hold the lock file exclusively to verify timeout behavior.
    $Safe = Synchronization\ConvertTo-DumplingsPosixLockName -Name 'Local\PosixTimeoutProbe'
    $LockFile = Join-Path $LockDir "${Safe}.lock"
    $Holder = [IO.FileStream]::new($LockFile, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
    try {
      {
        InModuleScope Synchronization -Parameters @{ LockDir = $LockDir } {
          param ($LockDir)
          Use-DumplingsPosixNamedLock -Name 'Local\PosixTimeoutProbe' -LockDirectory $LockDir -TimeoutMilliseconds 80 -ScriptBlock { 'unreachable' }
        }
      } | Should -Throw '*Timed out waiting for mutex*'
    } finally {
      $Holder.Dispose()
    }
  }
}

Describe 'Supervised child-process worker mode (WorkerIsolation=Process)' {
  BeforeEach {
    $Root = (New-Item -ItemType Directory -Path (Join-Path $TestDrive ([guid]::NewGuid().ToString('N')))).FullName
    $Store = Join-Path $Root 'Store'
    $PluginDir = (New-Item -ItemType Directory -Path (Join-Path $Store 'Proc.Tasks')).FullName
    Set-Content -LiteralPath (Join-Path $PluginDir 'README.md') '# Proc Tasks'
    Set-Content -LiteralPath (Join-Path $PluginDir 'LICENSE') 'Apache-2.0'
    Set-Content -LiteralPath (Join-Path $PluginDir 'Plugin.psd1') @'
@{
  Id                = 'Proc.Tasks'
  Version           = '1.0.0'
  Description       = 'Process worker fixture'
  License           = 'Apache-2.0'
  PowerShellVersion = '7.4'
  Dependencies      = @()
  Modules           = @()
  Initialize        = 'Initialize.ps1'
}
'@
    Set-Content -LiteralPath (Join-Path $PluginDir 'Initialize.ps1') @'
Register-DumplingsTaskProvider -Name SimpleTask -Create {
  param($Properties)
  [pscustomobject]@{
    Name                = $Properties.Name
    Path                = $Properties.Path
    Config              = $Properties.Config
    ScriptPath          = Join-Path $Properties.Path 'Script.ps1'
    InvocationSucceeded = $false
    InvocationSkipped   = $false
    CurrentState        = [ordered]@{}
  }
}
'@
    Set-Content -LiteralPath (Join-Path $Root 'Preset.yaml') @'
- id: store
  name: core:plugin-store
  config:
    path: Store
- id: tasks
  name: Proc.Tasks
'@
  }

  It 'runs dependent tasks in separate supervised child processes and returns detached snapshots' {
    $TaskA = (New-Item -ItemType Directory -Path (Join-Path $Root 'Tasks/First')).FullName
    $TaskB = (New-Item -ItemType Directory -Path (Join-Path $Root 'Tasks/Second')).FullName
    Set-Content -LiteralPath (Join-Path $TaskA 'Config.yaml') 'Type: SimpleTask'
    Set-Content -LiteralPath (Join-Path $TaskA 'Script.ps1') @'
param($Context)
Set-Content -LiteralPath (Join-Path $Global:DumplingsOutput 'order.txt') "First:$PID"
$Context.CurrentState.ChildPid = $PID
'@
    Set-Content -LiteralPath (Join-Path $TaskB 'Config.yaml') "Type: SimpleTask`nDependsOn: First"
    Set-Content -LiteralPath (Join-Path $TaskB 'Script.ps1') @'
param($Context)
Add-Content -LiteralPath (Join-Path $Global:DumplingsOutput 'order.txt') "Second:$PID"
$Context.CurrentState.ChildPid = $PID
'@

    Push-Location -LiteralPath $Root
    try {
      $Snapshots = @(& (Join-Path $CoreRoot 'Index.ps1') -PresetPath (Join-Path $Root 'Preset.yaml') -WorkerIsolation Process -ThrottleLimit 2 -PassThru)
      $Snapshots.Count | Should -Be 2
      $First = @($Snapshots | Where-Object Name -eq 'First')[0]
      $Second = @($Snapshots | Where-Object Name -eq 'Second')[0]
      $First.InvocationSucceeded | Should -BeTrue
      $Second.InvocationSucceeded | Should -BeTrue
      $First.CurrentState.ChildPid | Should -Not -Be $PID
      $Second.CurrentState.ChildPid | Should -Not -Be $PID
      $First.CurrentState.ChildPid | Should -Not -Be $Second.CurrentState.ChildPid

      $Lines = @(Get-Content -LiteralPath (Join-Path $Root 'Outputs/order.txt'))
      $Lines[0] | Should -Match '^First:\d+$'
      $Lines[1] | Should -Match '^Second:\d+$'
    } finally {
      Pop-Location
    }
  }

  It 'hard-terminates a timed-out child process and blocks its dependent task' {
    $Slow = (New-Item -ItemType Directory -Path (Join-Path $Root 'Tasks/Slow')).FullName
    $Blocked = (New-Item -ItemType Directory -Path (Join-Path $Root 'Tasks/Blocked')).FullName
    Set-Content -LiteralPath (Join-Path $Slow 'Config.yaml') 'Type: SimpleTask'
    Set-Content -LiteralPath (Join-Path $Slow 'Script.ps1') @'
param($Context)
Set-Content -LiteralPath (Join-Path $Global:DumplingsOutput 'slow-pid.txt') "$PID"
Start-Sleep -Seconds 30
'@
    Set-Content -LiteralPath (Join-Path $Blocked 'Config.yaml') "Type: SimpleTask`nDependsOn: Slow"
    Set-Content -LiteralPath (Join-Path $Blocked 'Script.ps1') @'
param($Context)
Set-Content -LiteralPath (Join-Path $Global:DumplingsOutput 'blocked-ran.txt') 'unexpected'
'@
    Set-Content -LiteralPath (Join-Path $Root 'Preference.yaml') 'Timeout: 2'

    Push-Location -LiteralPath $Root
    try {
      $Sw = [Diagnostics.Stopwatch]::StartNew()
      $null = & (Join-Path $CoreRoot 'Index.ps1') -PresetPath (Join-Path $Root 'Preset.yaml') -WorkerIsolation Process -ThrottleLimit 1
      $Sw.Stop()
      $Sw.Elapsed.TotalSeconds | Should -BeLessThan 15
      Test-Path -LiteralPath (Join-Path $Root 'Outputs/blocked-ran.txt') | Should -BeFalse
      if (Test-Path -LiteralPath (Join-Path $Root 'Outputs/slow-pid.txt')) {
        $KilledPid = [int](Get-Content -LiteralPath (Join-Path $Root 'Outputs/slow-pid.txt') -Raw).Trim()
        (Get-Process -Id $KilledPid -ErrorAction SilentlyContinue) | Should -BeNullOrEmpty
      }
    } finally {
      Pop-Location
    }
  }
}
