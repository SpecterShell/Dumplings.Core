# SPDX-License-Identifier: Apache-2.0

[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseDeclaredVarsMoreThanAssignments', 'Missing', Justification = 'Pester shares BeforeAll values with It blocks.')]
param ()

Describe 'Core worker task providers' -Tag Offline {
  BeforeAll {
    $CoreRoot = Split-Path $PSScriptRoot -Parent
    $Runner = Join-Path $CoreRoot 'Index.ps1'
    $Missing = @(
      if (!(Get-Module -ListAvailable -Name powershell-yaml)) { 'powershell-yaml' }
      if (!(Get-Command -Name Start-ThreadJob -CommandType Cmdlet -ErrorAction Ignore)) { 'Start-ThreadJob' }
    )

    function Initialize-TaskProviderFixture {
      param ([string]$Root, [switch]$NestedStore)

      $Module = if ($NestedStore) { Join-Path $Root 'Stage/Plugins/Task.Fixture' } else { Join-Path $Root 'Modules/Task.Fixture' }
      $null = New-Item -ItemType Directory -Path $Module -Force
      Set-Content -LiteralPath "$Module/README.md" 'Offline task provider fixture'
      Set-Content -LiteralPath "$Module/LICENSE" 'Apache-2.0'
      Set-Content -LiteralPath "$Module/Plugin.psd1" @'
@{
  Id = 'Task.Fixture'
  Version = '1.0.0'
  Description = 'Offline task provider fixture'
  License = 'Apache-2.0'
  PowerShellVersion = '7.6'
  Dependencies = @()
  Modules = @()
  Initialize = 'Initialize.ps1'
  Runtime = 'Runtime.ps1'
}
'@
      $Store = if ($NestedStore) { 'Stage' } else { 'Modules' }
      Set-Content -LiteralPath "$Root/Preset.yaml" "- { id: fixture, name: 'core:plugin-store', config: { path: $Store } }`n- { name: Task.Fixture }"
      Set-Content -LiteralPath "$Module/Initialize.ps1" @'
class SimpleTask {
  SimpleTask([Collections.IDictionary]$Properties) { throw 'Built-in task tried the legacy class.' }
}

if (Get-Command Register-DumplingsTaskProvider -ErrorAction Ignore) {
  Register-DumplingsTaskProvider -Name PackageTask -Create {
    param([Collections.IDictionary]$Properties)
    if ($args.Count -or ($Properties.get_Keys() | Sort-Object) -join ',' -cne 'Config,Name,Path') {
      throw 'The factory did not receive exactly one properties dictionary.'
    }
    $Files = [ordered]@{}
    [pscustomobject]@{
      Name = $Properties.Name; Path = $Properties.Path; Config = $Properties.Config
      ScriptPath = Join-Path $Properties.Path 'Script.ps1'
      InvocationSucceeded = $false; InvocationSkipped = $false
      LastState = @{ Version = '1.0' }; CurrentState = [ordered]@{}
      Status = [Collections.Generic.List[string]]::new(); Logs = [Collections.Generic.List[string]]::new()
      InstallerFiles = $Files; ArtifactOwner = [CoreTaskProviderFixtureOwner]::new($Files)
    }
  }

  if (!$Global:DumplingsPreference['MissingProvider']) {
    Register-DumplingsTaskProvider -Name SimpleTask -Create {
      param([Collections.IDictionary]$Properties)
      @{
        Name = $Properties.Name; Path = $Properties.Path; Config = $Properties.Config
        ScriptPath = Join-Path $Properties.Path 'Script.ps1'
        InvocationSucceeded = $false; InvocationSkipped = $false
      }
    }
  }
}
'@
      Set-Content -LiteralPath "$Module/Runtime.ps1" @'
@{
  Apply = {
    param($Context, $Config)
    $Context.On('runner:starting', {
      param($EventContext)
      if (Get-Command Register-DumplingsTaskProvider -ErrorAction Ignore) { throw 'Worker registration leaked to the coordinator.' }
      if (-not ('CoreTaskProviderFixtureOwner' -as [type])) {
        Add-Type -TypeDefinition @"
using System;
using System.Collections;
using System.IO;
public sealed class CoreTaskProviderFixtureOwner : IDisposable {
  private readonly IDictionary files;
  public CoreTaskProviderFixtureOwner(IDictionary files) { this.files = files; }
  public void Dispose() { foreach (object path in files.Values) File.Delete(path.ToString()); }
}
"@
      }
    })
    $Context.On('task:before', {
      param($EventContext)
      if ($EventContext.TaskName -eq 'Skip') { return }
      if (-not [object]::ReferenceEquals($Global:DumplingsSessionStorage.TaskScope, $EventContext.Scope)) { throw 'Missing task scope.' }
      if ($EventContext.Task.Config['FailBefore']) {
        $Path = Join-Path $EventContext.Task.Path 'artifact.bin'
        [IO.File]::WriteAllText($Path, 'hook-owned fixture')
        $EventContext.Task.InstallerFiles['fixture'] = $Path
        throw 'Expected before-task failure.'
      }
    })
    $Context.On('task:after', {
      param($EventContext)
      $Path = Join-Path $EventContext.Task.Path 'artifact.bin'
      $ErrorMessage = if ($EventContext.InvocationError) { $EventContext.InvocationError.Exception.Message }
      [ordered]@{
        ArtifactOpen = Test-Path -LiteralPath $Path
        Error = $ErrorMessage
      } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $EventContext.Task.Path 'after.json')
    })
    $Context.On('worker:before-forced-stop', {
      param($EventContext)
      (Test-Path -LiteralPath (Join-Path $EventContext.RootPath 'Tasks/Timeout/artifact.bin')) | Set-Content -LiteralPath (Join-Path $EventContext.OutputPath 'forced.txt')
    })
    $Context.On('runner:stopping', {
      param($EventContext)
      if (Get-Command Register-DumplingsTaskProvider -ErrorAction Ignore) { throw 'Worker registration leaked after shutdown.' }
      @{
        States = $EventContext.TaskStates; StopReason = $EventContext.StopReason
        ArtifactOpen = Test-Path -LiteralPath (Join-Path $EventContext.RootPath 'Tasks/Timeout/artifact.bin')
        AfterTaskRan = Test-Path -LiteralPath (Join-Path $EventContext.RootPath 'Tasks/Timeout/after.json')
      } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $EventContext.OutputPath 'summary.json')
    })
  }
}
'@
      Set-Content -LiteralPath "$Root/Preference.yaml" "Timeout: 10"
      foreach ($Name in 'Package', 'Failure', 'HookFailure', 'Skip', 'Timeout') {
        $Path = Join-Path -Path $Root -ChildPath 'Tasks' -AdditionalChildPath $Name
        $null = New-Item -ItemType Directory -Path $Path -Force
        $Type = if ($Name -eq 'Skip') { 'SimpleTask' } else { 'PackageTask' }
        $FailBefore = $Name -eq 'HookFailure' ? 'true' : 'false'
        $Skip = $Name -eq 'Skip' ? 'true' : 'false'
        Set-Content -LiteralPath "$Path/Config.yaml" "Type: $Type`nSkip: $Skip`nFailBefore: $FailBefore`n"
        Set-Content -LiteralPath "$Path/Script.ps1" @'
param([Parameter(Mandatory)]$Context)
if ($Context.Name -cne (Split-Path $PSScriptRoot -Leaf)) { throw 'Core did not supply the task context.' }
if ($Context.Config.Type -eq 'SimpleTask') {
  Set-Content -LiteralPath (Join-Path $Context.Path 'ran.txt') 'explicit context'
  return
}
$Path = Join-Path $Context.Path 'artifact.bin'
[IO.File]::WriteAllText($Path, 'synthetic artifact')
$Context.InstallerFiles['direct-fixture'] = $Path
if ($Context.Name -eq 'Timeout') { Start-Sleep -Seconds 45 }
if ($Context.Name -eq 'Failure') { throw 'Expected script failure.' }
$Context.CurrentState.Version = '2.0'
$Context.CurrentState.Metadata = [pscustomobject]@{ Architectures = @('x64'); Callback = { throw 'not data' }; Stream = $Context.ArtifactOwner }
$Context.Status.Add('Updated')
$Context.Logs.Add('fixture')
'Do not forward script output.'
'@
      }
    }

    function Invoke-TaskProviderFixture {
      param ([string]$Root, [string]$Names, [int]$Workers, [string]$Mode)

      $Harness = Join-Path $Root 'Invoke-Tasks.ps1'
      Set-Content -LiteralPath $Harness -Value @'
        param($Runner, $Root, $Names, $Workers, $Mode)
        $ErrorActionPreference = 'Stop'
        $ProgressPreference = 'SilentlyContinue'
        Set-Location -LiteralPath $Root
        $env:TMP = $env:TEMP = (New-Item -ItemType Directory -Path "$Root/Temp").FullName
        Remove-Item -LiteralPath Env:\DUMPLINGS_SECRET -ErrorAction Ignore
        $Parameters = @{ Name = $Names.Split(','); ThrottleLimit = [int]$Workers; PassThru = $true }
        if ($Mode -eq 'timeout') {
          # Keep the worker blocked during RunnerStopping to test coordinator-owned cleanup.
          $DeferredJobs = [Collections.Generic.List[object]]::new()
          function Remove-Job {
            [CmdletBinding()]
            param([Parameter(ValueFromPipeline)]$Job, [switch]$Force)
            process { $DeferredJobs.Add($Job) }
          }
        }
        try {
          $Tasks = if ($Mode -eq 'missing') { @(& $Runner @Parameters -MissingProvider) } else { @(& $Runner @Parameters) }
          if (Get-Command Register-DumplingsTaskProvider -ErrorAction Ignore) { throw 'Task provider command escaped the worker scope.' }
          if ($Mode -eq 'direct') {
            $Parameters.Name = 'Skip'
            $Forced = @(& $Runner @Parameters -Force)
            if ($Forced.Count -ne 1 -or !$Forced[0].InvocationSucceeded) { throw 'Force did not override Skip on a subsequent run.' }
          }
          ConvertTo-Json -InputObject @($Tasks) -Depth 15 | Set-Content -LiteralPath "$Root/results.json"
        } finally {
          if ($Mode -eq 'timeout') { $DeferredJobs | Microsoft.PowerShell.Core\Remove-Job -Force }
        }
'@
      & (Get-Process -Id $PID).Path -NoProfile -NonInteractive -File $Harness $Runner $Root $Names $Workers $Mode *> "$Root/runner.log"
      if ($LASTEXITCODE) { throw (Get-Content -LiteralPath "$Root/runner.log" -Raw) }
      @(Get-Content -LiteralPath "$Root/results.json" -Raw | ConvertFrom-Json -AsHashtable)
    }
  }

  It 'runs provider tasks and returns detached results from a <Mode> store with <Workers> worker(s)' -ForEach @(
    @{ Mode = 'direct'; Workers = 1 }
    @{ Mode = 'nested'; Workers = 2 }
  ) {
    if ($Missing) { Set-ItResult -Skipped -Because "Missing offline prerequisites: $Missing"; return }
    $Root = Join-Path $TestDrive "provider fixtures $Mode"
    Initialize-TaskProviderFixture -Root $Root -NestedStore:($Mode -eq 'nested')
    $Results = Invoke-TaskProviderFixture -Root $Root -Names 'Package,Failure,HookFailure,Skip' -Workers $Workers -Mode $Mode
    $Results.Count | Should -Be 4
    $Package = $Results | Where-Object { $_.Name -eq 'Package' }
    $Package.Type | Should -BeExactly 'PackageTask'
    $Package.InvocationSucceeded | Should -BeTrue
    $Package.LastState.Version | Should -Be '1.0'
    $Package.CurrentState.Version | Should -Be '2.0'
    $Package.CurrentState.Metadata.Architectures | Should -Be @('x64')
    $Package.CurrentState.Metadata.Callback | Should -BeNullOrEmpty
    $Package.CurrentState.Metadata.Stream | Should -BeNullOrEmpty
    $Package.Status | Should -Be @('Updated')
    $Package.Logs | Should -Be @('fixture')
    $Package.Contains('ArtifactOwner') | Should -BeFalse
    $Package.Contains('InstallerFiles') | Should -BeFalse
    ($Results | Where-Object Name -eq 'Skip').InvocationSkipped | Should -BeTrue
    $Errors = @{ Package = $null; Failure = 'Expected script failure.'; HookFailure = 'Expected before-task failure.' }
    foreach ($Name in $Errors.Keys) {
      $After = Get-Content -LiteralPath "$Root/Tasks/$Name/after.json" -Raw | ConvertFrom-Json
      $After.ArtifactOpen | Should -BeTrue
      if ($Errors[$Name]) { $After.Error | Should -Match ([regex]::Escape($Errors[$Name])) }
      else { $After.Error | Should -BeNullOrEmpty }
      Test-Path -LiteralPath "$Root/Tasks/$Name/artifact.bin" | Should -BeFalse
      ($Results | Where-Object Name -eq $Name).InvocationSucceeded | Should -Be ($Name -eq 'Package')
    }
    (Test-Path -LiteralPath "$Root/Tasks/Skip/ran.txt") | Should -Be ($Mode -eq 'direct')
  }

  It 'preserves cmdlet-returned strings without copying their file metadata into the snapshot' {
    Import-Module (Join-Path $CoreRoot 'Libraries/TaskProviders.psm1') -Scope Local
    $file = Join-Path $TestDrive 'version.txt'
    Set-Content -LiteralPath $file -Value '2.10'
    $task = @{ CurrentState = @{ Version = Get-Content -LiteralPath $file; Nested = [pscustomobject]@{ Label = 'release' } } }
    $result = New-DumplingsTaskSnapshot -Task $task -Type 'PackageTask'
    $result.CurrentState.Version | Should -BeOfType [string]
    $result.CurrentState.Version | Should -BeExactly '2.10'
    $result.CurrentState.Nested.Label | Should -BeExactly 'release'
    $result.CurrentState.Version.PSObject.Properties['PSPath'] | Should -BeNullOrEmpty
  }

  It 'merges optional provider Snapshot callback fields into detached task snapshots' {
    Import-Module (Join-Path $CoreRoot 'Libraries/TaskProviders.psm1') -Scope Local
    Initialize-DumplingsTaskProviders
    try {
      Register-DumplingsTaskProvider -Name CustomVersionTask -Create { param($p) $p } -Snapshot {
        param($task)
        [ordered]@{
          Version        = $task.CurrentState.Version
          RealVersion    = $task.CurrentState.RealVersion
          PackageVersion = $task.CurrentState.RealVersion ?? $task.CurrentState.Version
        }
      }
      $task = [pscustomobject]@{
        Name                = 'Vendor.App'
        CurrentState        = [ordered]@{ Version = 'v1.2'; RealVersion = '1.2.0.0' }
        InvocationSucceeded = $true
        InvocationSkipped   = $false
      }
      $snap = New-DumplingsTaskSnapshot -Task $task -Type 'CustomVersionTask'
      $snap.Version | Should -BeExactly 'v1.2'
      $snap.RealVersion | Should -BeExactly '1.2.0.0'
      $snap.PackageVersion | Should -BeExactly '1.2.0.0'
    } finally {
      Clear-DumplingsTaskProviders
    }
  }

  It 'fails explicitly when a built-in task provider is missing, even if a legacy class exists' {
    if ($Missing) { Set-ItResult -Skipped -Because "Missing offline prerequisites: $Missing"; return }
    $Root = Join-Path $TestDrive 'missing provider'
    Initialize-TaskProviderFixture -Root $Root
    Invoke-TaskProviderFixture -Root $Root -Names 'Skip' -Workers 1 -Mode missing | Should -BeNullOrEmpty
    $Report = Get-Content -LiteralPath "$Root/Outputs/summary.json" -Raw | ConvertFrom-Json
    $Report.States.Skip | Should -Be 'Failed'
    Get-Content -LiteralPath "$Root/runner.log" -Raw | Should -Match "No task provider registered for 'SimpleTask'"
  }

  It 'disposes an artifact owner from the coordinator when the worker cannot clean up' {
    if ($Missing) { Set-ItResult -Skipped -Because "Missing offline prerequisites: $Missing"; return }
    $Root = Join-Path $TestDrive 'forced provider cleanup'
    Initialize-TaskProviderFixture -Root $Root
    $null = Invoke-TaskProviderFixture -Root $Root -Names 'Timeout' -Workers 2 -Mode timeout
    Get-Content -LiteralPath "$Root/Outputs/forced.txt" | Should -Be 'True'
    $Report = Get-Content -LiteralPath "$Root/Outputs/summary.json" -Raw | ConvertFrom-Json
    $Report.StopReason | Should -Be 'Timeout'
    $Report.AfterTaskRan | Should -BeFalse
    $Report.ArtifactOpen | Should -BeFalse
    $Log = Get-Content -LiteralPath "$Root/runner.log" -Raw
    $Log | Should -Match "timed out while running task 'Timeout'"
    $Log | Should -Match 'timed out while idle \(last task:'
  }

  It 'propagates and isolates DefaultParameterValues across <Mode> for file-backed, dynamic, and lazy-loaded task calls' -ForEach @(
    @{ Mode = 'inline'; Workers = 1; Isolation = 'ThreadJob' }
    @{ Mode = 'threadjob'; Workers = 2; Isolation = 'ThreadJob' }
    @{ Mode = 'process'; Workers = 2; Isolation = 'Process' }
  ) {
    if ($Missing) { Set-ItResult -Skipped -Because "Missing offline prerequisites: $Missing"; return }
    $Root = Join-Path $TestDrive "defaults-$Mode"

    # Plugin 1: Task provider supporting both file-backed ScriptPath and dynamic ScriptText
    $ProviderDir = Join-Path $Root 'Modules/Task.DefaultsProbe'
    $null = New-Item -ItemType Directory -Path $ProviderDir -Force
    Set-Content -LiteralPath "$ProviderDir/README.md" 'Offline defaults probe provider'
    Set-Content -LiteralPath "$ProviderDir/LICENSE" 'Apache-2.0'
    Set-Content -LiteralPath "$ProviderDir/Plugin.psd1" @'
@{
  Id = 'Task.DefaultsProbe'
  Version = '1.0.0'
  Description = 'Offline defaults probe provider'
  License = 'Apache-2.0'
  PowerShellVersion = '7.6'
  Dependencies = @()
  Modules = @()
  Initialize = 'Initialize.ps1'
}
'@
    Set-Content -LiteralPath "$ProviderDir/Initialize.ps1" @'
Register-DumplingsTaskProvider -Name ProbeTask -Create {
  param([Collections.IDictionary]$Properties)
  $ScriptPath = if ($Properties['Path']) { Join-Path $Properties['Path'] 'Script.ps1' } else { $null }
  [pscustomobject]@{
    Name                = $Properties.Name
    Path                = $Properties['Path']
    Config              = $Properties.Config
    ScriptPath          = $ScriptPath
    ScriptText          = $Properties['ScriptText']
    IsDynamic           = [bool]$Properties['IsDynamic']
    InvocationSucceeded = $false
    InvocationSkipped   = $false
    CurrentState        = [ordered]@{}
  }
}
'@

    # Plugin 2: Lazy-loaded helper module (no Initialize/Hooks)
    $LazyDir = Join-Path $Root 'Modules/Lazy.TimeoutProbe'
    $null = New-Item -ItemType Directory -Path (Join-Path $LazyDir 'Libraries') -Force
    Set-Content -LiteralPath "$LazyDir/README.md" 'Offline lazy command probe'
    Set-Content -LiteralPath "$LazyDir/LICENSE" 'Apache-2.0'
    Set-Content -LiteralPath "$LazyDir/Plugin.psd1" @'
@{
  Id = 'Lazy.TimeoutProbe'
  Version = '1.0.0'
  Description = 'Offline lazy command probe'
  License = 'Apache-2.0'
  PowerShellVersion = '7.6'
  Dependencies = @()
  Modules = @('Libraries/Probe.psm1')
}
'@
    Set-Content -LiteralPath "$LazyDir/Libraries/Probe.psm1" @'
function Get-LazyTimeoutProbe {
  [CmdletBinding()]
  param (
    [int]$ConnectionTimeoutSeconds = 0
  )
  return $ConnectionTimeoutSeconds
}
Export-ModuleMember -Function Get-LazyTimeoutProbe
'@

    Set-Content -LiteralPath "$Root/Preset.yaml" @"
- { id: fixture, name: 'core:plugin-store', config: { path: Modules } }
- { name: Task.DefaultsProbe }
- { name: Lazy.TimeoutProbe }
"@
    Set-Content -LiteralPath "$Root/Preference.yaml" @'
Timeout: 60
DefaultParameterValues:
  "Invoke-WebRequest:ConnectionTimeoutSeconds": 15
  "Invoke-WebRequest:OperationTimeoutSeconds": 15
  "Invoke-WebRequest:MaximumRetryCount": 3
  "Invoke-WebRequest:RetryIntervalSec": 3
  "Invoke-RestMethod:ConnectionTimeoutSeconds": 15
  "Invoke-RestMethod:OperationTimeoutSeconds": 15
  "Invoke-RestMethod:MaximumRetryCount": 3
  "Invoke-RestMethod:RetryIntervalSec": 3
  "Get-LazyTimeoutProbe:ConnectionTimeoutSeconds": 15
'@

    $FileTaskDir = Join-Path $Root 'Tasks/FileTask'
    $null = New-Item -ItemType Directory -Path $FileTaskDir -Force
    Set-Content -LiteralPath "$FileTaskDir/Config.yaml" "Type: ProbeTask`n"
    Set-Content -LiteralPath "$FileTaskDir/Script.ps1" @'
param([Parameter(Mandatory)]$Context)
function Invoke-RestMethod {
  [CmdletBinding()]
  param(
    [Alias('TimeoutSec')][int]$ConnectionTimeoutSeconds = 0,
    [int]$OperationTimeoutSeconds = 0,
    [int]$MaximumRetryCount = 0,
    [int]$RetryIntervalSec = 0
  )
  [ordered]@{
    ConnectionTimeoutSeconds = $ConnectionTimeoutSeconds
    OperationTimeoutSeconds  = $OperationTimeoutSeconds
    MaximumRetryCount        = $MaximumRetryCount
    RetryIntervalSec         = $RetryIntervalSec
  }
}
function Invoke-WebRequest {
  [CmdletBinding()]
  param(
    [Alias('TimeoutSec')][int]$ConnectionTimeoutSeconds = 0,
    [int]$OperationTimeoutSeconds = 0,
    [int]$MaximumRetryCount = 0,
    [int]$RetryIntervalSec = 0
  )
  [ordered]@{
    ConnectionTimeoutSeconds = $ConnectionTimeoutSeconds
    OperationTimeoutSeconds  = $OperationTimeoutSeconds
    MaximumRetryCount        = $MaximumRetryCount
    RetryIntervalSec         = $RetryIntervalSec
  }
}
$Context.CurrentState.RestDefaults = Invoke-RestMethod
$Context.CurrentState.WebWithTimeoutSec = Invoke-WebRequest -TimeoutSec 30
$Context.CurrentState.LazyBeforeMutate = Get-LazyTimeoutProbe
# Mutate task-local defaults and verify neither sibling nor dynamic child tasks see the mutation.
$PSDefaultParameterValues['Get-LazyTimeoutProbe:ConnectionTimeoutSeconds'] = 999
$Context.CurrentState.LazyAfterMutate = Get-LazyTimeoutProbe
Add-DumplingsTask -Name 'DynamicChild' -Type 'ProbeTask' -DependsOn @('FileTask') -ScriptBlock {
  param([Parameter(Mandatory)]$Context)
  function Invoke-RestMethod {
    [CmdletBinding()]
    param(
      [int]$ConnectionTimeoutSeconds = 0,
      [int]$OperationTimeoutSeconds = 0,
      [int]$MaximumRetryCount = 0,
      [int]$RetryIntervalSec = 0
    )
    [ordered]@{
      ConnectionTimeoutSeconds = $ConnectionTimeoutSeconds
      OperationTimeoutSeconds  = $OperationTimeoutSeconds
      MaximumRetryCount        = $MaximumRetryCount
      RetryIntervalSec         = $RetryIntervalSec
    }
  }
  $Context.CurrentState.RestDefaults = Invoke-RestMethod
  $Context.CurrentState.LazyTimeout = Get-LazyTimeoutProbe
}
'@

    $SiblingDir = Join-Path $Root 'Tasks/SiblingTask'
    $null = New-Item -ItemType Directory -Path $SiblingDir -Force
    Set-Content -LiteralPath "$SiblingDir/Config.yaml" "Type: ProbeTask`nDependsOn:`n- FileTask`n"
    Set-Content -LiteralPath "$SiblingDir/Script.ps1" @'
param([Parameter(Mandatory)]$Context)
$Context.CurrentState.LazyTimeout = Get-LazyTimeoutProbe
'@

    $Harness = Join-Path $Root 'Invoke-DefaultsProbe.ps1'
    Set-Content -LiteralPath $Harness -Value @'
param($Runner, $Root, $Workers, $Isolation)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
Set-Location -LiteralPath $Root
$env:TMP = $env:TEMP = (New-Item -ItemType Directory -Path "$Root/Temp" -Force).FullName
Remove-Item -LiteralPath Env:\DUMPLINGS_SECRET -ErrorAction Ignore
$First = @(& $Runner -Name 'FileTask','SiblingTask' -ThrottleLimit ([int]$Workers) -WorkerIsolation $Isolation -PassThru)
$Second = $null
if ([int]$Workers -eq 1) {
  # Re-run in the same runspace with empty DefaultParameterValues to verify no stale defaults linger.
  Set-Content -LiteralPath "$Root/Preference.yaml" "Timeout: 60`n"
  $Second = @(& $Runner -Name 'SiblingTask' -ThrottleLimit 1 -WorkerIsolation $Isolation -PassThru)
}
@{ First = $First; Second = $Second } | ConvertTo-Json -Depth 15 | Set-Content -LiteralPath "$Root/results.json"
'@
    & (Get-Process -Id $PID).Path -NoProfile -NonInteractive -File $Harness $Runner $Root $Workers $Isolation *> "$Root/runner.log"
    if ($LASTEXITCODE) { throw (Get-Content -LiteralPath "$Root/runner.log" -Raw) }

    $Payload = Get-Content -LiteralPath "$Root/results.json" -Raw | ConvertFrom-Json -AsHashtable
    $First = @($Payload.First)
    $First.Count | Should -Be 3

    $FileRes = $First | Where-Object { $_.Name -eq 'FileTask' }
    $FileRes.InvocationSucceeded | Should -BeTrue
    $FileRes.CurrentState.RestDefaults.ConnectionTimeoutSeconds | Should -Be 15
    $FileRes.CurrentState.RestDefaults.OperationTimeoutSeconds | Should -Be 15
    $FileRes.CurrentState.RestDefaults.MaximumRetryCount | Should -Be 3
    $FileRes.CurrentState.RestDefaults.RetryIntervalSec | Should -Be 3
    $FileRes.CurrentState.WebWithTimeoutSec.ConnectionTimeoutSeconds | Should -Be 30
    $FileRes.CurrentState.WebWithTimeoutSec.OperationTimeoutSeconds | Should -Be 15
    $FileRes.CurrentState.WebWithTimeoutSec.MaximumRetryCount | Should -Be 3
    $FileRes.CurrentState.WebWithTimeoutSec.RetryIntervalSec | Should -Be 3
    $FileRes.CurrentState.LazyBeforeMutate | Should -Be 15
    $FileRes.CurrentState.LazyAfterMutate | Should -Be 999

    $DynamicRes = $First | Where-Object { $_.Name -eq 'DynamicChild' }
    $DynamicRes.InvocationSucceeded | Should -BeTrue
    $DynamicRes.CurrentState.RestDefaults.ConnectionTimeoutSeconds | Should -Be 15
    $DynamicRes.CurrentState.RestDefaults.OperationTimeoutSeconds | Should -Be 15
    $DynamicRes.CurrentState.LazyTimeout | Should -Be 15

    $SiblingRes = $First | Where-Object { $_.Name -eq 'SiblingTask' }
    $SiblingRes.InvocationSucceeded | Should -BeTrue
    $SiblingRes.CurrentState.LazyTimeout | Should -Be 15

    if ($Mode -eq 'inline') {
      $Second = @($Payload.Second)
      $Second.Count | Should -Be 3
      $SecondSibling = $Second | Where-Object { $_.Name -eq 'SiblingTask' }
      $SecondSibling.InvocationSucceeded | Should -BeTrue
      $SecondSibling.CurrentState.LazyTimeout | Should -Be 0
      $SecondFile = $Second | Where-Object { $_.Name -eq 'FileTask' }
      $SecondFile.CurrentState.LazyBeforeMutate | Should -Be 0
      $SecondFile.CurrentState.RestDefaults.OperationTimeoutSeconds | Should -Be 0
    }
  }

  It 'aborts a stalled loopback HTTP response via Preference.yaml OperationTimeoutSeconds instead of hanging the worker' {
    if ($Missing) { Set-ItResult -Skipped -Because "Missing offline prerequisites: $Missing"; return }
    $Root = Join-Path $TestDrive 'stalled-http'
    Initialize-TaskProviderFixture -Root $Root
    Set-Content -LiteralPath "$Root/Preference.yaml" @'
Timeout: 60
DefaultParameterValues:
  "Invoke-RestMethod:ConnectionTimeoutSeconds": 2
  "Invoke-RestMethod:OperationTimeoutSeconds": 1
  "Invoke-RestMethod:MaximumRetryCount": 0
'@

    foreach ($Name in 'StalledHttp', 'BlockedChild', 'IndependentOk') {
      $Dir = Join-Path $Root "Tasks/$Name"
      $null = New-Item -ItemType Directory -Path $Dir -Force
      $Depends = if ($Name -eq 'BlockedChild') { "DependsOn:`n- StalledHttp`n" } else { '' }
      Set-Content -LiteralPath "$Dir/Config.yaml" "Type: SimpleTask`n$Depends"
    }
    Set-Content -LiteralPath "$Root/Tasks/StalledHttp/Script.ps1" @'
param([Parameter(Mandatory)]$Context)
$Uri = Get-Content -LiteralPath (Join-Path $Global:DumplingsRoot 'stalled-uri.txt') -Raw
$Sw = [Diagnostics.Stopwatch]::StartNew()
try {
  $null = Invoke-RestMethod -Uri $Uri.Trim()
} finally {
  $Sw.Stop()
  Set-Content -LiteralPath (Join-Path $Global:DumplingsRoot 'request-elapsed-ms.txt') ([string]$Sw.ElapsedMilliseconds)
}
'@
    Set-Content -LiteralPath "$Root/Tasks/BlockedChild/Script.ps1" @'
param([Parameter(Mandatory)]$Context)
$Context.CurrentState.Ran = $true
'@
    Set-Content -LiteralPath "$Root/Tasks/IndependentOk/Script.ps1" @'
param([Parameter(Mandatory)]$Context)
Set-Content -LiteralPath (Join-Path $Context.Path 'ok.txt') 'done'
'@

    $Harness = Join-Path $Root 'Invoke-StalledHttp.ps1'
    Set-Content -LiteralPath $Harness -Value @'
param($Runner, $Root)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
if (-not ('CoreStalledHttpFixtureServer' -as [type])) {
  Add-Type -TypeDefinition @"
using System;
using System.Net;
using System.Net.Sockets;
using System.Text;
using System.Threading;
using System.Threading.Tasks;

public sealed class CoreStalledHttpFixtureServer : IDisposable {
  private readonly TcpListener listener;
  private readonly CancellationTokenSource cts = new CancellationTokenSource();
  public int Port { get; }

  public CoreStalledHttpFixtureServer() {
    listener = new TcpListener(IPAddress.Loopback, 0);
    listener.Start();
    Port = ((IPEndPoint)listener.LocalEndpoint).Port;
    Task.Run(AcceptLoop);
  }

  private async Task AcceptLoop() {
    while (!cts.IsCancellationRequested) {
      TcpClient client;
      try { client = await listener.AcceptTcpClientAsync(cts.Token).ConfigureAwait(false); }
      catch { break; }
      _ = Task.Run(() => HandleClient(client));
    }
  }

  private async Task HandleClient(TcpClient client) {
    using (client) {
      try {
        NetworkStream stream = client.GetStream();
        byte[] buf = new byte[1024];
        int total = 0;
        string req = string.Empty;
        while (!req.Contains("\r\n\r\n") && total < 4096) {
          int read = await stream.ReadAsync(buf, 0, buf.Length, cts.Token).ConfigureAwait(false);
          if (read <= 0) break;
          total += read;
          req += Encoding.ASCII.GetString(buf, 0, read);
        }
        byte[] headerAndPartial = Encoding.ASCII.GetBytes(
          "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 10000\r\n\r\n{\"partial\":");
        await stream.WriteAsync(headerAndPartial, 0, headerAndPartial.Length, cts.Token).ConfigureAwait(false);
        await stream.FlushAsync(cts.Token).ConfigureAwait(false);
        await Task.Delay(TimeSpan.FromSeconds(30), cts.Token).ConfigureAwait(false);
      } catch { }
    }
  }

  public void Dispose() {
    try { cts.Cancel(); } catch { }
    try { listener.Stop(); } catch { }
    cts.Dispose();
  }
}
"@
}
Set-Location -LiteralPath $Root
$env:TMP = $env:TEMP = (New-Item -ItemType Directory -Path "$Root/Temp" -Force).FullName
Remove-Item -LiteralPath Env:\DUMPLINGS_SECRET -ErrorAction Ignore
$Server = [CoreStalledHttpFixtureServer]::new()
try {
  Set-Content -LiteralPath "$Root/stalled-uri.txt" "http://127.0.0.1:$($Server.Port)/hang"
  $null = & $Runner -Name 'StalledHttp','BlockedChild','IndependentOk' -ThrottleLimit 2
} finally {
  $Server.Dispose()
}
'@
    & (Get-Process -Id $PID).Path -NoProfile -NonInteractive -File $Harness $Runner $Root *> "$Root/runner.log"
    if ($LASTEXITCODE) { throw (Get-Content -LiteralPath "$Root/runner.log" -Raw) }

    $Report = Get-Content -LiteralPath "$Root/Outputs/summary.json" -Raw | ConvertFrom-Json
    $Report.StopReason | Should -Be 'Completed'
    $Report.States.StalledHttp | Should -Be 'Failed'
    $Report.States.BlockedChild | Should -Be 'Blocked'
    $Report.States.IndependentOk | Should -Be 'Succeeded'
    (Test-Path -LiteralPath "$Root/Tasks/IndependentOk/ok.txt") | Should -BeTrue
    ([int](Get-Content -LiteralPath "$Root/request-elapsed-ms.txt" -Raw)) | Should -BeLessThan 10000
  }

  It 'rejects an invalid relative ScriptPath even when valid ScriptText is also supplied' {
    Import-Module (Join-Path $CoreRoot 'Libraries/Logging.psm1') -Global -ErrorAction Stop
    Import-Module (Join-Path $CoreRoot 'Libraries/TaskProviders.psm1') -Scope Local -ErrorAction Stop
    Initialize-DumplingsTaskProviders
    $Scope = [pscustomobject]@{}
    $Scope | Add-Member -MemberType ScriptMethod -Name Own -Value { param($x) $null = $x }
    try {
      Register-DumplingsTaskProvider -Name BadPathTask -Create {
        param($p)
        [pscustomobject]@{
          Name                = $p.Name
          Path                = $p.Path
          Config              = $p.Config
          ScriptPath          = 'relative/script.ps1'
          ScriptText          = 'param($Context) $null = $Context'
          InvocationSucceeded = $false
          InvocationSkipped   = $false
        }
      }
      { New-DumplingsProviderTask -Name BadPathTask -Properties @{ Name = 'BadPath'; Path = $null; Config = @{} } -Scope $Scope } | Should -Throw '*invalid ScriptPath*'

      $DirectTask = [pscustomobject]@{
        Name                = 'DirectBadPath'
        Config              = @{}
        ScriptPath          = 'relative/script.ps1'
        ScriptText          = 'param($Context) $null = $Context'
        InvocationSucceeded = $false
        InvocationSkipped   = $false
      }
      { Invoke-DumplingsProviderTask -Task $DirectTask -Preference @{} } | Should -Throw '*invalid ScriptPath*'
    } finally {
      Clear-DumplingsTaskProviders
    }
  }

  It 'rejects ambiguous providers returning both ScriptPath and ScriptText' {
    Import-Module (Join-Path $CoreRoot 'Libraries/TaskProviders.psm1') -Scope Local -ErrorAction Stop
    Initialize-DumplingsTaskProviders
    $Scope = [pscustomobject]@{}
    $Scope | Add-Member -MemberType ScriptMethod -Name Own -Value { param($x) $null = $x }
    $ScriptFile = Join-Path $TestDrive 'both-script.ps1'
    Set-Content -LiteralPath $ScriptFile -Value 'param($Context) $null = $Context'
    try {
      Register-DumplingsTaskProvider -Name BothTask -Create {
        param($p)
        [pscustomobject]@{
          Name                = $p.Name
          Path                = $p.Path
          Config              = $p.Config
          ScriptPath          = $p.Config.ScriptFile
          ScriptText          = 'param($Context) $null = $Context'
          InvocationSucceeded = $false
          InvocationSkipped   = $false
        }
      }
      { New-DumplingsProviderTask -Name BothTask -Properties @{ Name = 'Both'; Path = $null; Config = @{ ScriptFile = $ScriptFile } } -Scope $Scope } | Should -Throw '*not both*'
    } finally {
      Clear-DumplingsTaskProviders
    }
  }

  It 'dispatches from the pre-validated immutable ExecutionTarget even if task:before mutates ScriptPath' {
    Import-Module (Join-Path $CoreRoot 'Libraries/Logging.psm1') -Global -ErrorAction Stop
    Import-Module (Join-Path $CoreRoot 'Libraries/TaskProviders.psm1') -Scope Local -ErrorAction Stop
    Initialize-DumplingsTaskProviders
    $Scope = [pscustomobject]@{}
    $Scope | Add-Member -MemberType ScriptMethod -Name Own -Value { param($x) $null = $x }
    $Marker = Join-Path $TestDrive 'exec-target-ran.txt'
    $ScriptFile = Join-Path $TestDrive 'exec-target-script.ps1'
    Set-Content -LiteralPath $ScriptFile -Value "param(`$Context) Set-Content -LiteralPath '$Marker' -Value `$Context.Name"
    try {
      Register-DumplingsTaskProvider -Name MutatedTask -Create {
        param($p)
        [pscustomobject]@{
          Name                = $p.Name
          Path                = $p.Path
          Config              = $p.Config
          ScriptPath          = $p.Config.ScriptFile
          InvocationSucceeded = $false
          InvocationSkipped   = $false
        }
      }
      $Target = $null
      $Task = New-DumplingsProviderTask -Name MutatedTask -Properties @{ Name = 'Mutated'; Path = $null; Config = @{ ScriptFile = $ScriptFile } } -Scope $Scope -ExecutionTarget ([ref]$Target)
      $Target | Should -Not -BeNullOrEmpty
      $Target['Kind'] | Should -BeExactly 'File'
      $Target['Value'] | Should -BeExactly $ScriptFile
      # Simulate post-validation mutation (e.g., array wrapping or clearing) between construction and invocation
      $Task.ScriptPath = @($ScriptFile)
      Invoke-DumplingsProviderTask -Task $Task -Preference @{} -ExecutionTarget $Target
      $Task.InvocationSucceeded | Should -BeTrue
      Get-Content -LiteralPath $Marker -Raw | Should -Match 'Mutated'
    } finally {
      Clear-DumplingsTaskProviders
    }
  }

  It 'raises a bounded worker invariant failure without leaking secrets or script text on corrupted or mutable ExecutionTarget' {
    Import-Module (Join-Path $CoreRoot 'Libraries/Logging.psm1') -Global -ErrorAction Stop
    Import-Module (Join-Path $CoreRoot 'Libraries/TaskProviders.psm1') -Scope Local -ErrorAction Stop
    $SecretText = 'SUPER_SECRET_SCRIPT_BODY_12345'
    $HostileType = "ghp_1234567890abcdef123456`r`n" + ('X' * 10000)
    $Task = [pscustomobject]@{
      Name                = 'CorruptedTarget'
      Type                = $HostileType
      Config              = @{}
      ScriptPath          = $null
      ScriptText          = $SecretText
      InvocationSucceeded = $false
      InvocationSkipped   = $false
    }
    # 1. Mutable Dictionary[string,string] must be rejected (exact ReadOnlyDictionary required)
    $MutableTarget = [Collections.Generic.Dictionary[string, string]]::new([StringComparer]::Ordinal)
    $MutableTarget['Kind'] = 'Text'
    $MutableTarget['Value'] = 'param($Context) $null = $Context'
    $Caught = $null
    try {
      Invoke-DumplingsProviderTask -Task $Task -Preference @{} -ExecutionTarget $MutableTarget
    } catch {
      $Caught = $_
    }
    $Caught | Should -Not -BeNullOrEmpty
    $Caught.FullyQualifiedErrorId | Should -BeLike 'DumplingsWorkerInvariantFailure*'
    $Caught.Exception.Data['DumplingsWorkerInvariantFailure'] | Should -BeTrue
    $Caught.TargetObject | Should -BeNullOrEmpty
    $Caught.Exception.Message.Length | Should -BeLessOrEqual 640
    $Caught.Exception.Message | Should -Match 'Invalid execution target'
    $Caught.Exception.Message | Should -Match 'runspace='
    $Caught.Exception.Message | Should -Match 'scriptText=string\(len='
    $Caught.Exception.Message | Should -Not -Match ([regex]::Escape($SecretText))
    $Caught.Exception.Message | Should -Not -Match 'ghp_1234567890abcdef123456'

    # 2. Subclass of ReadOnlyDictionary[string,string] must also be rejected (exact runtime type required)
    class DerivedTestTarget : Collections.ObjectModel.ReadOnlyDictionary[string, string] {
      DerivedTestTarget([Collections.Generic.IDictionary[string, string]]$d) : base($d) {}
    }
    $DerivedTarget = [DerivedTestTarget]::new($MutableTarget)
    $CaughtSub = $null
    try {
      Invoke-DumplingsProviderTask -Task $Task -Preference @{} -ExecutionTarget $DerivedTarget
    } catch { $CaughtSub = $_ }
    $CaughtSub | Should -Not -BeNullOrEmpty
    $CaughtSub.FullyQualifiedErrorId | Should -BeLike 'DumplingsWorkerInvariantFailure*'

    # 3. Hostile task Name with Authorization header + GitHub token + 10k chars on no-target failure must be bounded and redacted
    $HostileNameTask = [pscustomobject]@{
      Name = "Authorization: Bearer MYSECRET123456789 ghp_abcdef1234567890`r`n" + ('Z' * 10000)
      Type = 'PackageTask'; Config = @{}; ScriptPath = $null; ScriptText = $null
      InvocationSucceeded = $false; InvocationSkipped = $false
    }
    $CaughtNoTarget = $null
    try {
      Invoke-DumplingsProviderTask -Task $HostileNameTask -Preference @{}
    } catch { $CaughtNoTarget = $_ }
    $CaughtNoTarget | Should -Not -BeNullOrEmpty
    $CaughtNoTarget.FullyQualifiedErrorId | Should -BeLike 'DumplingsWorkerInvariantFailure*'
    $CaughtNoTarget.TargetObject | Should -BeNullOrEmpty
    $CaughtNoTarget.Exception.Message.Length | Should -BeLessOrEqual 720
    $CaughtNoTarget.Exception.Message | Should -Not -Match 'MYSECRET123456789|ghp_abcdef1234567890'
    $CaughtNoTarget.Exception.Message | Should -Not -Match "`r|`n"
  }

  It 'isolates worker-owned DumplingsDefaultParameterValues across 6 concurrent ThreadJob workers' {
    if ($Missing) { Set-ItResult -Skipped -Because "Missing offline prerequisites: $Missing"; return }
    $Root = Join-Path $TestDrive 'six-worker-isolation'
    $ProviderDir = Join-Path $Root 'Modules/Task.SixWorker'
    $null = New-Item -ItemType Directory -Path $ProviderDir -Force
    Set-Content -LiteralPath "$ProviderDir/README.md" 'Six-worker isolation probe'
    Set-Content -LiteralPath "$ProviderDir/LICENSE" 'Apache-2.0'
    Set-Content -LiteralPath "$ProviderDir/Plugin.psd1" @'
@{
  Id = 'Task.SixWorker'
  Version = '1.0.0'
  Description = 'Six-worker isolation probe'
  License = 'Apache-2.0'
  PowerShellVersion = '7.6'
  Dependencies = @()
  Modules = @()
  Initialize = 'Initialize.ps1'
}
'@
    Set-Content -LiteralPath "$ProviderDir/Initialize.ps1" @'
Register-DumplingsTaskProvider -Name IsoTask -Create {
  param([Collections.IDictionary]$Properties)
  $ScriptPath = if ($Properties['Path']) { Join-Path $Properties['Path'] 'Script.ps1' } else { $null }
  [pscustomobject]@{
    Name                = $Properties.Name
    Path                = $Properties['Path']
    Config              = $Properties.Config
    ScriptPath          = $ScriptPath
    InvocationSucceeded = $false
    InvocationSkipped   = $false
  }
}
'@
    Set-Content -LiteralPath "$Root/Preset.yaml" @'
- { id: fixture, name: 'core:plugin-store', config: { path: Modules } }
- { name: Task.SixWorker }
'@
    Set-Content -LiteralPath "$Root/Preference.yaml" @'
DefaultParameterValues:
  "Invoke-WebRequest:ConnectionTimeoutSeconds": 15
'@
    $IsoRunsDir = Join-Path $Root 'iso-runs'
    $null = New-Item -ItemType Directory -Path $IsoRunsDir -Force
    foreach ($Idx in 1..24) {
      $TaskDir = Join-Path $Root "Tasks/Iso$Idx"
      $null = New-Item -ItemType Directory -Path $TaskDir -Force
      Set-Content -LiteralPath "$TaskDir/Config.yaml" "Type: IsoTask`nSkip: false"
      Set-Content -LiteralPath "$TaskDir/Script.ps1" @'
param($Context)
$Wok = $Global:DumplingsLogIdentifier[0]
$RunsRoot = Join-Path (Split-Path -Parent (Split-Path -Parent $Context.Path)) 'iso-runs'
[IO.File]::WriteAllText((Join-Path $RunsRoot "$($Context.Name).txt"), $Wok)
$WaitSw = [Diagnostics.Stopwatch]::StartNew()
while ($WaitSw.ElapsedMilliseconds -lt 4000) {
  $Seen = @([IO.Directory]::GetFiles($RunsRoot, '*.txt') | ForEach-Object { [IO.File]::ReadAllText($_).Trim() } | Sort-Object -Unique)
  if ($Seen.Count -ge 6) { break }
  Start-Sleep -Milliseconds 60
}
Start-Sleep -Milliseconds 120
# Mutate worker-local global defaults dictionary; must never leak to coordinator or other workers
$Global:DumplingsDefaultParameterValues["Probe:${Wok}:$($Context.Name)"] = $Wok
$Leaked = @($Global:DumplingsDefaultParameterValues.Keys | Where-Object { $_ -like 'Probe:*' -and $_ -notlike "Probe:${Wok}:*" })
if ($Leaked.Count -gt 0) { throw "DefaultParameterValues leaked across workers: $($Leaked -join ', ')" }
if ($PSDefaultParameterValues['Invoke-WebRequest:ConnectionTimeoutSeconds'] -ne 15) {
  throw 'Missing base default parameter value'
}
'@
    }
    $Harness = Join-Path $Root 'run.ps1'
    Set-Content -LiteralPath $Harness @'
param($Runner, $Root)
$ErrorActionPreference = 'Stop'
Set-Location -LiteralPath $Root
$env:TMP = $env:TEMP = (New-Item -ItemType Directory -Path "$Root/Temp" -Force).FullName
Remove-Item -LiteralPath Env:\DUMPLINGS_SECRET -ErrorAction Ignore
$Res = & $Runner -ThrottleLimit 6 -PassThru
$Failed = @($Res | Where-Object { -not $_.InvocationSucceeded })
if ($Failed.Count -gt 0) { throw "Failed tasks: $($Failed.Name -join ', ')" }
if ($Res.Count -ne 24) { throw "Expected 24 task results, got $($Res.Count)" }
'@
    & (Get-Process -Id $PID).Path -NoProfile -NonInteractive -File $Harness $Runner $Root *> "$Root/runner.log"
    if ($LASTEXITCODE) { throw (Get-Content -LiteralPath "$Root/runner.log" -Raw) }
    $DistinctWorkers = @(Get-ChildItem -LiteralPath $IsoRunsDir -Filter '*.txt' | ForEach-Object { (Get-Content -LiteralPath $_.FullName -Raw).Trim() } | Sort-Object -Unique)
    $DistinctWorkers.Count | Should -Be 6 -Because 'all 6 distinct ThreadJob workers must execute tasks during the isolation probe'
  }

  It 'retires a ThreadJob worker cleanly upon DumplingsWorkerInvariantFailure while remaining workers complete the queue' {
    if ($Missing) { Set-ItResult -Skipped -Because "Missing offline prerequisites: $Missing"; return }
    $Root = Join-Path $TestDrive 'worker-retirement'
    $ProviderDir = Join-Path $Root 'Modules/Task.RetireProbe'
    $null = New-Item -ItemType Directory -Path $ProviderDir -Force
    Set-Content -LiteralPath "$ProviderDir/README.md" 'Worker retirement probe'
    Set-Content -LiteralPath "$ProviderDir/LICENSE" 'Apache-2.0'
    Set-Content -LiteralPath "$ProviderDir/Plugin.psd1" @'
@{
  Id = 'Task.RetireProbe'
  Version = '1.0.0'
  Description = 'Worker retirement probe'
  License = 'Apache-2.0'
  PowerShellVersion = '7.6'
  Dependencies = @()
  Modules = @()
  Initialize = 'Initialize.ps1'
  Runtime = 'Runtime.ps1'
}
'@
    Set-Content -LiteralPath "$ProviderDir/Runtime.ps1" @'
@{
  Apply = {
    param($Context, $Config)
    $Context.On('task:completed', {
      param($EventContext)
      if ($EventContext.TaskName -eq 'BadInvariant' -and $null -ne $EventContext.InvocationError) {
        [IO.File]::WriteAllText((Join-Path $EventContext.RootPath 'runs/completed-error.txt'), [string]$EventContext.InvocationError)
      }
    })
  }
}
'@
    Set-Content -LiteralPath "$ProviderDir/Initialize.ps1" @'
Register-DumplingsTaskProvider -Name RetireProbeTask -Create {
  param([Collections.IDictionary]$Properties)
  [pscustomobject]@{
    Name                = $Properties.Name
    Path                = $Properties['Path']
    Config              = $Properties.Config
    ScriptPath          = (Join-Path $Properties['Path'] 'Script.ps1')
    InvocationSucceeded = $false
    InvocationSkipped   = $false
  }
}
'@
    Set-Content -LiteralPath "$Root/Preset.yaml" @'
- { id: fixture, name: 'core:plugin-store', config: { path: Modules } }
- { name: Task.RetireProbe }
'@
    Set-Content -LiteralPath "$Root/Preference.yaml" '{}'
    $RunsDir = Join-Path $Root 'runs'
    $null = New-Item -ItemType Directory -Path $RunsDir -Force
    $BadDir = Join-Path $Root 'Tasks/BadInvariant'
    $null = New-Item -ItemType Directory -Path $BadDir -Force
    Set-Content -LiteralPath "$BadDir/Config.yaml" "Type: RetireProbeTask`nSkip: false"
    Set-Content -LiteralPath "$BadDir/Script.ps1" @'
param($Context)
$Wok = $Global:DumplingsLogIdentifier[0]
$Ts = [Diagnostics.Stopwatch]::GetTimestamp()
[IO.File]::WriteAllText((Join-Path (Split-Path -Parent (Split-Path -Parent $Context.Path)) 'runs/BadInvariant.txt'), "${Wok}|${Ts}")
$Ex = [InvalidOperationException]::new('Simulated corrupted ExecutionTarget password="Example Six" client_secret="Example Five" api_key=example4 token = "TokSpaceSix" authorization=Basic BasicAuthVal9988 ghp_DummySecretToken987654')
$Ex.Data['DumplingsWorkerInvariantFailure'] = $true
throw $Ex
'@
    foreach ($Idx in 1..6) {
      $GoodDir = Join-Path $Root "Tasks/Good$Idx"
      $null = New-Item -ItemType Directory -Path $GoodDir -Force
      Set-Content -LiteralPath "$GoodDir/Config.yaml" "Type: RetireProbeTask`nSkip: false"
      Set-Content -LiteralPath "$GoodDir/Script.ps1" @'
param($Context)
$Wok = $Global:DumplingsLogIdentifier[0]
$Ts = [Diagnostics.Stopwatch]::GetTimestamp()
[IO.File]::WriteAllText((Join-Path (Split-Path -Parent (Split-Path -Parent $Context.Path)) "runs/$($Context.Name).txt"), "${Wok}|${Ts}")
Start-Sleep -Milliseconds 120
'@
    }
    $Harness = Join-Path $Root 'run.ps1'
    Set-Content -LiteralPath $Harness @'
param($Runner, $Root)
$ErrorActionPreference = 'Stop'
Set-Location -LiteralPath $Root
$env:TMP = $env:TEMP = (New-Item -ItemType Directory -Path "$Root/Temp" -Force).FullName
Remove-Item -LiteralPath Env:\DUMPLINGS_SECRET -ErrorAction Ignore
$Res = & $Runner -ThrottleLimit 2 -PassThru
$Bad = @($Res | Where-Object Name -EQ 'BadInvariant')
$Good = @($Res | Where-Object { $_.Name -like 'Good*' -and $_.InvocationSucceeded })
if ($Bad.Count -ne 1 -or $Bad[0].InvocationSucceeded) { throw 'Expected BadInvariant to fail' }
if ($Good.Count -ne 6) { throw "Expected 6 Good tasks to succeed, got $($Good.Count)" }
'@
    & (Get-Process -Id $PID).Path -NoProfile -NonInteractive -File $Harness $Runner $Root *> "$Root/runner.log"
    if ($LASTEXITCODE) { throw (Get-Content -LiteralPath "$Root/runner.log" -Raw) }
    $RunLog = Get-Content -LiteralPath "$Root/runner.log" -Raw
    $RetireMatch = [regex]::Match($RunLog, 'Worker infrastructure invariant failed; retiring (DumplingsWok\d+)')
    $RetireMatch.Success | Should -BeTrue
    $RetiredWok = $RetireMatch.Groups[1].Value
    $BadParts = (Get-Content -LiteralPath "$RunsDir/BadInvariant.txt" -Raw).Trim().Split('|')
    $BadParts[0] | Should -BeExactly $RetiredWok
    $BadTs = [long]$BadParts[1]
    $GoodAfterOnRetired = [Collections.Generic.List[string]]::new()
    $GoodAfterOnSurvivor = [Collections.Generic.List[string]]::new()
    foreach ($Idx in 1..6) {
      $P = (Get-Content -LiteralPath "$RunsDir/Good$Idx.txt" -Raw).Trim().Split('|')
      if ([long]$P[1] -gt $BadTs) {
        if ($P[0] -ceq $RetiredWok) { $GoodAfterOnRetired.Add("Good$Idx") }
        else { $GoodAfterOnSurvivor.Add("Good$Idx") }
      }
    }
    $GoodAfterOnRetired.Count | Should -Be 0 -Because 'retired worker must not claim or execute any further tasks after retirement'
    $GoodAfterOnSurvivor.Count | Should -BeGreaterThan 0 -Because 'at least one task must start after BadInvariant on the surviving worker so the test is non-vacuous'
    $RunLog | Should -Not -Match 'Example Five|Example Six|example4|TokSpaceSix|BasicAuthVal9988|ghp_DummySecretToken987654'
    $CompletedErr = Get-Content -LiteralPath "$RunsDir/completed-error.txt" -Raw
    $CompletedErr | Should -Not -Match 'Example Five|Example Six|example4|TokSpaceSix|BasicAuthVal9988|ghp_DummySecretToken987654'
    $CompletedErr | Should -Match 'password=<redacted>'
    $CompletedErr | Should -Match 'client_secret=<redacted>'
    $CompletedErr | Should -Match 'api_key=<redacted>'
    $CompletedErr | Should -Match 'token = <redacted>'
    $CompletedErr | Should -Match 'authorization=Basic <redacted>'
  }
}
