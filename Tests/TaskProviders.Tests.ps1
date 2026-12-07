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
      $Hooks = Join-Path $Module 'Hooks'
      $null = New-Item -ItemType Directory -Path $Hooks -Force
      Set-Content -LiteralPath "$Module/README.md" 'Offline task provider fixture'
      Set-Content -LiteralPath "$Module/LICENSE" 'Apache-2.0'
      Set-Content -LiteralPath "$Module/Plugin.psd1" @'
@{
  Id = 'Task.Fixture'
  Version = '1.0.0'
  Description = 'Offline task provider fixture'
  License = 'Apache-2.0'
  PowerShellVersion = '7.4'
  Dependencies = @()
  Modules = @()
  Initialize = 'Initialize.ps1'
  Hooks = @('RunnerStarting', 'BeforeTask', 'AfterTask', 'BeforeForcedWorkerStop', 'RunnerStopping')
}
'@
      $Store = if ($NestedStore) { 'Stage' } else { 'Modules' }
      Set-Content -LiteralPath "$Root/Preset.yaml" "- { id: fixture, name: 'core:plugin-store', config: { path: $Store } }`n- { name: Task.Fixture }"
      Set-Content -LiteralPath "$Module/Initialize.ps1" @'
class SimpleTask {
  SimpleTask([Collections.IDictionary]$Properties) { throw 'Built-in task tried the legacy class.' }
}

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
'@
      Set-Content -LiteralPath "$Hooks/RunnerStarting.ps1" @'
param($Context)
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
'@
      Set-Content -LiteralPath "$Hooks/BeforeTask.ps1" @'
param($Context)
if ($Context.TaskName -eq 'Skip') { return }
if (-not [object]::ReferenceEquals($Global:DumplingsSessionStorage.TaskScope, $Context.Scope)) { throw 'Missing task scope.' }
if ($Context.Task.Config.FailBefore) {
  $Path = Join-Path $Context.Task.Path 'artifact.bin'
  [IO.File]::WriteAllText($Path, 'hook-owned fixture')
  $Context.Task.InstallerFiles['fixture'] = $Path
  throw 'Expected before-task failure.'
}
'@
      Set-Content -LiteralPath "$Hooks/AfterTask.ps1" @'
param($Context)
$Path = Join-Path $Context.Task.Path 'artifact.bin'
$ErrorMessage = if ($Context.InvocationError) { $Context.InvocationError.Exception.Message }
[ordered]@{
  ArtifactOpen = Test-Path -LiteralPath $Path
  Error = $ErrorMessage
} | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $Context.Task.Path 'after.json')
'@
      Set-Content -LiteralPath "$Hooks/BeforeForcedWorkerStop.ps1" @'
param($Context)
(Test-Path -LiteralPath (Join-Path $Context.RootPath 'Tasks/Timeout/artifact.bin')) | Set-Content -LiteralPath (Join-Path $Context.OutputPath 'forced.txt')
'@
      Set-Content -LiteralPath "$Hooks/RunnerStopping.ps1" @'
param($Context)
if (Get-Command Register-DumplingsTaskProvider -ErrorAction Ignore) { throw 'Worker registration leaked after shutdown.' }
@{
  States = $Context.TaskStates; StopReason = $Context.StopReason
  ArtifactOpen = Test-Path -LiteralPath (Join-Path $Context.RootPath 'Tasks/Timeout/artifact.bin')
  AfterTaskRan = Test-Path -LiteralPath (Join-Path $Context.RootPath 'Tasks/Timeout/after.json')
} | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $Context.OutputPath 'summary.json')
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
  }
}
