# SPDX-License-Identifier: Apache-2.0
#Requires -Version 7.6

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
  PowerShellVersion = '7.6'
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
    $Plan.IncludedFiles.Count | Should -BeGreaterOrEqual 4
    $IncludedNames = @($Plan.IncludedFiles | ForEach-Object { [IO.Path]::GetFileName($_) })
    foreach ($RequiredBundle in @('core.yaml', 'parsers.yaml', 'gpl-parsers.yaml', 'winget-repository.yaml')) {
      $IncludedNames | Should -Contain $RequiredBundle
    }
    if ($IncludedNames -contains 'winget-publication.yaml') {
      $Plan.Instances.Contains('winget-publication') | Should -BeTrue
      $Plan.Instances.Contains('winget-fonts-publication') | Should -BeTrue
      $TpRow = $Plan.Rows | Where-Object { $_.Id -ceq 'Task.Package' } | Select-Object -First 1
      $HasPub = $TpRow.Bind.Contains('publish')
      $HasRec = $TpRow.Bind.Contains('recoveryPublish')
      ($HasPub -xor $HasRec) | Should -BeTrue -Because "Exactly one of Task.Package.bind.publish (present=$HasPub) or recoveryPublish (present=$HasRec) must be configured when winget-publication.yaml is included."
      $ActiveRole = if ($HasPub) { 'publish' } else { 'recoveryPublish' }
      (@($TpRow.Bind[$ActiveRole]) -join ',') | Should -BeExactly 'winget-publication,winget-fonts-publication'
    }
    $Plan.Instances.Contains('Host.StatusReport') | Should -BeTrue
    $Plan.Instances.Contains('winget-read-chain') | Should -BeTrue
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
  PowerShellVersion = '7.6'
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

  It 'hands off bounded per-producer task exports (including empty/singleton arrays, Count=0 key, and ordinal producer names) in <Mode> with PassThru off' -ForEach @(
    @{ Mode = 'ThreadJob' }
    @{ Mode = 'Process' }
  ) {
    $ProdA = (New-Item -ItemType Directory -Path (Join-Path $Root 'Tasks/ProdA')).FullName
    $ProdB = (New-Item -ItemType Directory -Path (Join-Path $Root 'Tasks/ProdB')).FullName
    $Consumer = (New-Item -ItemType Directory -Path (Join-Path $Root 'Tasks/Consumer')).FullName
    $FailProd = (New-Item -ItemType Directory -Path (Join-Path $Root 'Tasks/FailProd')).FullName
    $FailDep = (New-Item -ItemType Directory -Path (Join-Path $Root 'Tasks/FailDep')).FullName

    Set-Content -LiteralPath (Join-Path $ProdA 'Config.yaml') 'Type: SimpleTask'
    Set-Content -LiteralPath (Join-Path $ProdA 'Script.ps1') @'
param($Context)
Publish-DumplingsTaskExport -Key 'SharedValue' -Value 42
Publish-DumplingsTaskExport -Key 'OnlyA' -Value ([pscustomobject]@{ Origin = 'A' })
Publish-DumplingsTaskExport -Key 'EmptyArr' -Value @()
Publish-DumplingsTaskExport -Key 'SingleArr' -Value @('solo')
Publish-DumplingsTaskExport -Key 'Count' -Value 0
'@
    Set-Content -LiteralPath (Join-Path $ProdB 'Config.yaml') 'Type: SimpleTask'
    Set-Content -LiteralPath (Join-Path $ProdB 'Script.ps1') @'
param($Context)
Publish-DumplingsTaskExport -Key 'SharedValue' -Value 99
Publish-DumplingsTaskExport -Key 'Count' -Value 0
'@
    Set-Content -LiteralPath (Join-Path $Consumer 'Config.yaml') "Type: SimpleTask`nDependsOn:`n  - ProdA`n  - ProdB"
    Set-Content -LiteralPath (Join-Path $Consumer 'Script.ps1') @'
param($Context)
$AmbiguousErr = $null
try { $null = Get-DumplingsTaskExport -Key 'SharedValue' } catch { $AmbiguousErr = $_.Exception.Message }
$FromA = Get-DumplingsTaskExport -From 'ProdA' -Key 'SharedValue'
$FromB = Get-DumplingsTaskExport -From 'ProdB' -Key 'SharedValue'
$OnlyA = Get-DumplingsTaskExport -Key 'OnlyA'
$EmptyArr = Get-DumplingsTaskExport -From 'ProdA' -Key 'EmptyArr'
$SingleArr = Get-DumplingsTaskExport -From 'ProdA' -Key 'SingleArr'
$CountKeyVal = Get-DumplingsTaskExport -From 'ProdB' -Key 'Count'
$AllExports = Get-DumplingsTaskExport
@{
  FromA            = $FromA
  FromB            = $FromB
  OnlyAOrigin      = $OnlyA.Origin
  EmptyIsArray     = ($EmptyArr -is [array] -and $EmptyArr.Length -eq 0)
  SingleIsArray    = ($SingleArr -is [array] -and $SingleArr.Length -eq 1 -and $SingleArr[0] -eq 'solo')
  CountKeyVal      = $CountKeyVal
  AllHasBoth       = ($AllExports.Contains('ProdA') -and $AllExports.Contains('ProdB') -and -not $AllExports.Contains('proda'))
  AmbiguousErr     = $AmbiguousErr
} | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $Global:DumplingsOutput 'exports.json')
'@
    Set-Content -LiteralPath (Join-Path $FailProd 'Config.yaml') 'Type: SimpleTask'
    Set-Content -LiteralPath (Join-Path $FailProd 'Script.ps1') @'
param($Context)
Publish-DumplingsTaskExport -Key 'Leaked' -Value 'must-not-commit'
throw 'intentional producer failure'
'@
    Set-Content -LiteralPath (Join-Path $FailDep 'Config.yaml') "Type: SimpleTask`nDependsOn: FailProd"
    Set-Content -LiteralPath (Join-Path $FailDep 'Script.ps1') @'
param($Context)
Set-Content -LiteralPath (Join-Path $Global:DumplingsOutput 'faildep-ran.txt') 'unexpected'
'@

    Push-Location -LiteralPath $Root
    try {
      $null = & (Join-Path $CoreRoot 'Index.ps1') -PresetPath (Join-Path $Root 'Preset.yaml') -WorkerIsolation $Mode -ThrottleLimit 2
      $Out = Get-Content -LiteralPath (Join-Path $Root 'Outputs/exports.json') -Raw | ConvertFrom-Json
      $Out.FromA | Should -Be 42
      $Out.FromB | Should -Be 99
      $Out.OnlyAOrigin | Should -BeExactly 'A'
      $Out.EmptyIsArray | Should -BeTrue
      $Out.SingleIsArray | Should -BeTrue
      $Out.CountKeyVal | Should -Be 0
      $Out.AllHasBoth | Should -BeTrue
      $Out.AmbiguousErr | Should -Match 'exported by multiple dependencies'
      Test-Path -LiteralPath (Join-Path $Root 'Outputs/faildep-ran.txt') | Should -BeFalse
    } finally {
      Pop-Location
    }
  }

  It 'rejects expired RPC requests before handler execution and rejects bad tokens and truncated frames' {
    Import-Module (Join-Path $CoreRoot 'Libraries/CoordinatorRpc.psm1') -Force
    $Broker = New-DumplingsCoordinatorRpcBroker
    try {
      $HandlerCalls = [Collections.Generic.List[string]]::new()
      Register-DumplingsCoordinatorRpcHandler -Broker $Broker -Method 'side.effect' -Handler {
        param($p)
        $HandlerCalls.Add([string]$p['Tag'])
        @{ Ok = $true }
      }.GetNewClosure()

      # 1. Client times out after 250ms while coordinator has NOT drained yet -> draining later must NOT run handler!
      $ClientJob = Start-ThreadJob {
        param($Lib, $Pipe, $Tok)
        Import-Module $Lib -Force
        Set-DumplingsCoordinatorRpcClient -PipeName $Pipe -AuthToken $Tok
        try {
          $null = Invoke-DumplingsCoordinatorRpc -Method 'side.effect' -Params @{ Tag = 'stale' } -TimeoutMilliseconds 250
          'unexpected-success'
        } catch {
          $_.Exception.Message
        }
      } -ArgumentList (Join-Path $CoreRoot 'Libraries/CoordinatorRpc.psm1'), $Broker.PipeName, $Broker.AuthToken
      $ErrMsg = $ClientJob | Receive-Job -Wait -AutoRemoveJob
      $ErrMsg | Should -Match 'Timed out'
      Start-Sleep -Milliseconds 150
      $null = Invoke-DumplingsCoordinatorRpcDrain -Broker $Broker
      $HandlerCalls.Count | Should -Be 0

      # 2. Bad auth token rejected
      Set-DumplingsCoordinatorRpcClient -PipeName $Broker.PipeName -AuthToken '00000000000000000000000000000000'
      try {
        { Invoke-DumplingsCoordinatorRpc -Method 'side.effect' -Params @{ Tag = 'bad' } -TimeoutMilliseconds 2000 } | Should -Throw '*Unauthorized*'
      } finally {
        Clear-DumplingsCoordinatorRpcClient
      }
      $HandlerCalls.Count | Should -Be 0

      # 3. Truncated frame (EOF without newline) dropped cleanly without crashing server
      $RawPipe = [IO.Pipes.NamedPipeClientStream]::new('.', $Broker.PipeName, [IO.Pipes.PipeDirection]::InOut, [IO.Pipes.PipeOptions]::CurrentUserOnly)
      try {
        $RawPipe.Connect(2000)
        $Bytes = [Text.Encoding]::UTF8.GetBytes('{"token":"' + $Broker.AuthToken + '","method":"side.effect"}')
        $RawPipe.Write($Bytes, 0, $Bytes.Length)
        $RawPipe.Flush()
      } finally {
        $RawPipe.Dispose()
      }
      Start-Sleep -Milliseconds 100
      $null = Invoke-DumplingsCoordinatorRpcDrain -Broker $Broker
      $HandlerCalls.Count | Should -Be 0
    } finally {
      $Broker.Server.Dispose()
    }
  }

  It 'arbitrates competing claims, drains accepted messages, and records task statuses via the Coordinator IPC broker in Process mode' {
    $BrokerDir = (New-Item -ItemType Directory -Path (Join-Path $Store 'Proc.BrokerFixture') -Force).FullName
    Set-Content -LiteralPath (Join-Path $BrokerDir 'README.md') '# Proc.BrokerFixture'
    Set-Content -LiteralPath (Join-Path $BrokerDir 'LICENSE') 'Apache-2.0'
    Set-Content -LiteralPath (Join-Path $BrokerDir 'Plugin.psd1') @'
@{
  Id = 'Proc.BrokerFixture'; Version = '1.0.0'; Description = 'Fake delivery broker fixture'
  License = 'Apache-2.0'; PowerShellVersion = '7.6'; Dependencies = @(); Modules = @(); Runtime = 'Runtime.ps1'
}
'@
    Set-Content -LiteralPath (Join-Path $BrokerDir 'Runtime.ps1') @'
@{
  Apply = {
    param($Context)
    $Context.On('runner:starting', {
      param($EventContext)
      $EventContext.Storage['FakeClaims'] = [Collections.Concurrent.ConcurrentDictionary[string, string]]::new([StringComparer]::OrdinalIgnoreCase)
      $EventContext.Storage['FakeMessages'] = [Collections.Concurrent.ConcurrentQueue[string]]::new()
      $EventContext.Storage['FakeStatuses'] = [Collections.Concurrent.ConcurrentDictionary[string, string]]::new([StringComparer]::Ordinal)
      if ($EventContext.Contains('CoordinatorRpc') -and $null -ne $EventContext.CoordinatorRpc) {
        $Claims = $EventContext.Storage['FakeClaims']
        $Msgs = $EventContext.Storage['FakeMessages']
        $Statuses = $EventContext.Storage['FakeStatuses']
        Register-DumplingsCoordinatorRpcHandler -Broker $EventContext.CoordinatorRpc -Method 'fake.claim' -Handler {
          param($p)
          $Key = [string]$p['Key']; $Owner = [string]$p['Owner']
          if ($Claims.TryAdd($Key, $Owner)) { return @{ Acquired = $true; Owner = $Owner } }
          $Existing = $null; $null = $Claims.TryGetValue($Key, [ref]$Existing)
          return @{ Acquired = ($Existing -ceq $Owner); Owner = $Existing }
        }.GetNewClosure()
        Register-DumplingsCoordinatorRpcHandler -Broker $EventContext.CoordinatorRpc -Method 'fake.enqueue' -Handler {
          param($p)
          $Msgs.Enqueue([string]$p['Text'])
          return @{ Accepted = $true }
        }.GetNewClosure()
        Register-DumplingsCoordinatorRpcHandler -Broker $EventContext.CoordinatorRpc -Method 'fake.status' -Handler {
          param($p)
          $Statuses[[string]$p['TaskName']] = [string]$p['Outcome']
          return @{ Saved = $true }
        }.GetNewClosure()
      }
    })
    $Context.On('task:completed', {
      param($EventContext)
      if ((Get-Command -Name Test-DumplingsCoordinatorRpc -ErrorAction Ignore) -and (Test-DumplingsCoordinatorRpc)) {
        $null = Invoke-DumplingsCoordinatorRpc -Method 'fake.status' -Params @{
          TaskName = $EventContext.TaskName
          Outcome  = [string]$EventContext.Outcome
        }
      }
    })
    $Context.On('runner:stopping', {
      param($EventContext)
      $Summary = [ordered]@{
        Claims   = [ordered]@{}
        Messages = @($EventContext.Storage['FakeMessages'].ToArray() | Sort-Object)
        Statuses = [ordered]@{}
      }
      foreach ($K in @($EventContext.Storage['FakeClaims'].Keys | Sort-Object)) { $Summary.Claims[$K] = $EventContext.Storage['FakeClaims'][$K] }
      foreach ($K in @($EventContext.Storage['FakeStatuses'].Keys | Sort-Object)) { $Summary.Statuses[$K] = $EventContext.Storage['FakeStatuses'][$K] }
      $Summary | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $EventContext.OutputPath 'broker-summary.json')
    })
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
- id: broker
  name: Proc.BrokerFixture
'@
    foreach ($Name in 'ClaimOne', 'ClaimTwo') {
      $Dir = (New-Item -ItemType Directory -Path (Join-Path $Root "Tasks/$Name")).FullName
      Set-Content -LiteralPath (Join-Path $Dir 'Config.yaml') 'Type: SimpleTask'
      Set-Content -LiteralPath (Join-Path $Dir 'Script.ps1') @"
param(`$Context)
`$Res = Invoke-DumplingsCoordinatorRpc -Method 'fake.claim' -Params @{ Key = 'Contoso.App'; Owner = `$Context.Name }
`$null = Invoke-DumplingsCoordinatorRpc -Method 'fake.enqueue' -Params @{ Text = "`$(`$Context.Name):acquired=`$(`$Res.Acquired)" }
"@
    }

    Push-Location -LiteralPath $Root
    try {
      $null = & (Join-Path $CoreRoot 'Index.ps1') -PresetPath (Join-Path $Root 'Preset.yaml') -WorkerIsolation Process -ThrottleLimit 2
      $Summary = Get-Content -LiteralPath (Join-Path $Root 'Outputs/broker-summary.json') -Raw | ConvertFrom-Json
      $Summary.Claims.'Contoso.App' | Should -BeIn @('ClaimOne', 'ClaimTwo')
      $AcquiredMsgs = @($Summary.Messages | Where-Object { $_ -like '*:acquired=True' })
      $SkippedMsgs = @($Summary.Messages | Where-Object { $_ -like '*:acquired=False' })
      $AcquiredMsgs.Count | Should -Be 1
      $SkippedMsgs.Count | Should -Be 1
      $Summary.Statuses.ClaimOne | Should -BeExactly 'Succeeded'
      $Summary.Statuses.ClaimTwo | Should -BeExactly 'Succeeded'
    } finally {
      Pop-Location
    }
  }

  It 'treats corrupt CLIXML and abrupt worker exits as failures without leaking exports or breaking unrelated tasks' {
    $Bad = (New-Item -ItemType Directory -Path (Join-Path $Root 'Tasks/BadXml')).FullName
    $Good = (New-Item -ItemType Directory -Path (Join-Path $Root 'Tasks/GoodTask')).FullName
    Set-Content -LiteralPath (Join-Path $Bad 'Config.yaml') 'Type: SimpleTask'
    # Write corrupt CLIXML directly into the process result file and exit immediately
    Set-Content -LiteralPath (Join-Path $Bad 'Script.ps1') @'
param($Context)
Publish-DumplingsTaskExport -Key 'BadLeak' -Value 'nope'
$ArgsLine = [Environment]::GetCommandLineArgs()
$Idx = [Array]::IndexOf($ArgsLine, '-ResultPath')
if ($Idx -ge 0 -and ($Idx + 1) -lt $ArgsLine.Length) {
  Set-Content -LiteralPath $ArgsLine[$Idx + 1] -Value '<<<corrupt-clixml'
}
[Environment]::Exit(0)
'@
    Set-Content -LiteralPath (Join-Path $Good 'Config.yaml') 'Type: SimpleTask'
    Set-Content -LiteralPath (Join-Path $Good 'Script.ps1') @'
param($Context)
Set-Content -LiteralPath (Join-Path $Global:DumplingsOutput 'good-ok.txt') 'ok'
'@

    Push-Location -LiteralPath $Root
    try {
      $Snapshots = @(& (Join-Path $CoreRoot 'Index.ps1') -PresetPath (Join-Path $Root 'Preset.yaml') -WorkerIsolation Process -ThrottleLimit 2 -PassThru)
      Test-Path -LiteralPath (Join-Path $Root 'Outputs/good-ok.txt') | Should -BeTrue
      ($Snapshots | Where-Object Name -EQ 'GoodTask').InvocationSucceeded | Should -BeTrue
      ($Snapshots | Where-Object Name -EQ 'BadXml') | Should -BeNullOrEmpty
    } finally {
      Pop-Location
    }
  }

  It 'preserves ISO-8601 timestamp strings verbatim across CoordinatorRpc without DateTime coercion' {
    Import-Module (Join-Path $CoreRoot 'Libraries/CoordinatorRpc.psm1') -Force -ErrorAction Stop
    $Broker = New-DumplingsCoordinatorRpcBroker
    try {
      $ReceivedVersion = $null
      Register-DumplingsCoordinatorRpcHandler -Broker $Broker -Method 'test.echo' -Handler {
        param($Params)
        $script:CapturedIsoParam = $Params['Version']
        return @{
          EchoVersion = $Params['Version']
          TypeName    = $Params['Version'].GetType().FullName
        }
      }
      $IsoValue = '2026-12-15T08:00:00Z'
      $CoreLibPath = Join-Path $CoreRoot 'Libraries/CoordinatorRpc.psm1'
      $WorkerJob = Start-ThreadJob -ScriptBlock {
        param ($LibPath, $Pipe, $Token, $Val)
        Import-Module $LibPath -Force -ErrorAction Stop
        Set-DumplingsCoordinatorRpcClient -PipeName $Pipe -AuthToken $Token
        try {
          Invoke-DumplingsCoordinatorRpc -Method 'test.echo' -Params @{ Version = $Val } -TimeoutMilliseconds 5000
        } finally {
          Clear-DumplingsCoordinatorRpcClient
        }
      } -ArgumentList $CoreLibPath, $Broker.PipeName, $Broker.AuthToken, $IsoValue
      try {
        $Deadline = [DateTime]::UtcNow.AddSeconds(10)
        while ($WorkerJob.State -in 'NotStarted', 'Running' -and [DateTime]::UtcNow -lt $Deadline) {
          $null = Invoke-DumplingsCoordinatorRpcDrain -Broker $Broker
          Start-Sleep -Milliseconds 10
        }
        $WorkerJob.State | Should -BeExactly 'Completed'
        $Resp = Receive-Job -Job $WorkerJob -ErrorAction Stop
        $Resp['TypeName'] | Should -BeExactly 'System.String'
        $Resp['EchoVersion'] | Should -BeOfType [string]
        $Resp['EchoVersion'] | Should -BeExactly $IsoValue
        $script:CapturedIsoParam | Should -BeOfType [string]
        $script:CapturedIsoParam | Should -BeExactly $IsoValue
      } finally {
        Remove-Job -Job $WorkerJob -Force -ErrorAction SilentlyContinue
      }
    } finally {
      Clear-DumplingsCoordinatorRpcClient
      $Broker.Server.Dispose()
    }
  }
}
