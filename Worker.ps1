# SPDX-License-Identifier: Apache-2.0
#Requires -Version 7.4
<#
.SYNOPSIS
  Execute dependency-ready tasks using one explicit, run-owned context.
.PARAMETER Context
  Shared services and immutable planning inputs prepared by Index.ps1.
.PARAMETER WorkerId
  Numeric worker identity used for logging, ownership, and progress.
.PARAMETER PassThru
  Return task objects and transfer their disposable resources to the caller.
#>
param ([Parameter(Mandatory)]$Context, [int]$WorkerId, [switch]$PassThru)

Set-StrictMode -Version 3
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
if (Test-Path Env:CI) { $ProgressPreference = 'SilentlyContinue' }
$WokName = "DumplingsWok${WorkerId}"
$Global:DumplingsRoot = $Context.RootPath
$Global:DumplingsPreference = $Context.Preference
$Global:DumplingsSecret = $Context.Secret
$Global:DumplingsStorage = $Context.Storage
$Global:DumplingsSessionStorage = [ordered]@{}
$Global:DumplingsDefaultParameterValues = $Context.DefaultParameterValues
$Global:DumplingsCache = $Context.CachePath
$Global:DumplingsOutput = $Context.OutputPath
$Global:DumplingsLogIdentifier = @($WokName)
$Script:DumplingsLogIdentifier = @($WokName)
if ($Global:DumplingsDefaultParameterValues) { $PSDefaultParameterValues = $Global:DumplingsDefaultParameterValues }
$WorkerHookContext = [ordered]@{
  RootPath = $Context.RootPath; ModulePath = $Context.ModulePath; Preference = $Context.Preference
  Storage = $Context.Storage; CachePath = $Context.CachePath; OutputPath = $Context.OutputPath
  IsParallel = $Context.IsParallel; WorkerName = $WokName; WorkerId = $WorkerId
  Items = [ordered]@{}; HookName = $null; HookPath = $null
}
$TaskModuleRoot = $Context.ModulePath.TrimEnd('\', '/') + [IO.Path]::DirectorySeparatorChar
try {
  $StartedAt = [Diagnostics.Stopwatch]::GetTimestamp()
  try {
    foreach ($Library in 'Synchronization', 'ModuleHooks', 'Execution', 'Logging') {
      Import-Module (Join-Path $Context.CorePath 'Libraries' "$Library.psm1") -Global -ErrorAction Stop
    }
    foreach ($ModuleIndex in $Context.ModuleIndexes) { . $ModuleIndex }
  } finally {
    if ($Context.Performance) { $Context.Performance.Record('Imports', $StartedAt) }
  }
  ModuleHooks\Invoke-DumplingsModuleHook -Plan $Context.HookPlan -Name WorkerStarting -Context $WorkerHookContext
  while ($true) {
    $StartedAt = [Diagnostics.Stopwatch]::GetTimestamp()
    $TaskName = $Context.Scheduler.Acquire($WokName)
    if ($Context.Performance) { $Context.Performance.Record('QueueWait', $StartedAt) }
    if ($null -eq $TaskName) { break }
    $Context.Tracker[$WokName] = $TaskName
    $Global:DumplingsLogIdentifier = @($WokName, $TaskName)
    $StartedAt = [Diagnostics.Stopwatch]::GetTimestamp()
    $Task = $null
    $Outcome = 'Failed'
    try {
      $Record = $Context.Plan.Tasks[$TaskName]
      $Task = New-Object -TypeName $Record.Config.Type -ArgumentList @{
        Name = $TaskName; Path = $Record.Path; Config = (Copy-DumplingsTaskConfiguration $Record.Config)
      }
      $TaskHookContext = [ordered]@{
        RootPath = $Context.RootPath; ModulePath = $Context.ModulePath; Preference = $Context.Preference
        Storage = $Context.Storage; CachePath = $Context.CachePath; OutputPath = $Context.OutputPath
        IsParallel = $Context.IsParallel; WorkerName = $WokName; WorkerId = $WorkerId
        Task = $Task; TaskName = $TaskName; InvocationId = [guid]::NewGuid().ToString('N')
        InvocationError = $null; Items = [ordered]@{}; HookName = $null; HookPath = $null
      }
      try {
        ModuleHooks\Invoke-DumplingsModuleHook -Plan $Context.HookPlan -Name BeforeTask -Context $TaskHookContext
        $Task.Invoke()
      } catch {
        $Task.InvocationSucceeded = $false
        $Task.InvocationSkipped = $false
        $TaskHookContext.InvocationError = $_
        Write-Log "A task lifecycle operation failed: $_" -Level Error
      } finally {
        try { ModuleHooks\Invoke-DumplingsModuleHook -Plan $Context.HookPlan -Name AfterTask -Context $TaskHookContext }
        catch {
          $Task.InvocationSucceeded = $false
          $Task.InvocationSkipped = $false
          Write-Log "A task cleanup hook failed: $_" -Level Error
        }
      }
      $Outcome = if ($Task.InvocationSucceeded) { 'Succeeded' } elseif ($Task.InvocationSkipped) { 'Skipped' } else { 'Failed' }
    } catch { Write-Log "Failed to initialize or execute task: $_" -Level Error }
    finally {
      $null = $Context.Scheduler.Complete($WokName, $TaskName, $Outcome)
      if ($Context.Performance) { $Context.Performance.Record('TaskExecution', $StartedAt) }
      if ($Task) {
        if ($PassThru) { Write-Output -InputObject $Task }
        else { try { $Task.Dispose() } catch { Write-Log "Task cleanup failed: $_" -Level Warning } }
      }
      $Global:DumplingsLogIdentifier = @($WokName)
      Write-Progress -Id 0 -Activity Dumplings -PercentComplete (100 * $Context.Scheduler.CompletedCount / $Context.Scheduler.Count) -Status "$($Context.Scheduler.CompletedCount)/$($Context.Scheduler.Count)" -CurrentOperation $TaskName
    }
  }
} finally {
  # A worker can fail during imports or hooks. Release its active task even when
  # ordinary task completion was bypassed, waking other workers and dependents.
  $Context.Scheduler.FailWorker($WokName)
  try {
    if (Get-Command 'ModuleHooks\Invoke-DumplingsModuleHook' -ErrorAction SilentlyContinue) {
      ModuleHooks\Invoke-DumplingsModuleHook -Plan $Context.HookPlan -Name WorkerStopping -Context $WorkerHookContext
    }
  } finally {
    Get-Module | Where-Object { $_.Path -and $_.Path.StartsWith($TaskModuleRoot, [StringComparison]::OrdinalIgnoreCase) } | Remove-Module
  }
}
