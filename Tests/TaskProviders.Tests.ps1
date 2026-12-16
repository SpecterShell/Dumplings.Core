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
}
