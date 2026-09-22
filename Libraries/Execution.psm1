# SPDX-License-Identifier: Apache-2.0

# Add-Type is process-wide while imports are runspace-local. Serialize the first
# compilation and recheck inside the lock before publishing the managed types.
$Gate = [Threading.Mutex]::new($false, 'Local\Dumplings-CoreExecutionTypes')
$Acquired = $false
try {
  try { $Acquired = $Gate.WaitOne(120000) } catch [Threading.AbandonedMutexException] { $Acquired = $true }
  if (-not $Acquired) { throw 'Timed out loading Core execution types.' }
  if (-not ('Dumplings.Core.ReadyTaskScheduler' -as [type])) {
    Add-Type -Path (Join-Path $PSScriptRoot '..' 'Assets' 'Execution.cs') -ErrorAction Stop
  }
} finally {
  if ($Acquired) { $Gate.ReleaseMutex() }
  $Gate.Dispose()
}

function New-DumplingsTaskScheduler {
  <#
  .SYNOPSIS
    Create a run-owned scheduler whose workers acquire only dependency-ready tasks.
  .PARAMETER Plan
    The validated task dependency plan, including task order and dependency names.
  .OUTPUTS
    A thread-safe ReadyTaskScheduler. Call Cancel before forcibly stopping workers.
  #>
  param ([Parameter(Mandatory)]$Plan)
  [Dumplings.Core.ReadyTaskScheduler]::new([string[]]$Plan.TaskNames, $Plan.Dependencies)
}

function New-DumplingsPerformanceRecorder {
  <#
  .SYNOPSIS
    Create a bounded, thread-safe collector of aggregate stage timings.
  .OUTPUTS
    A PerformanceRecorder with no task, URL, credential, or message labels.
  #>
  param ()
  [Dumplings.Core.PerformanceRecorder]::new()
}

function Export-DumplingsPerformance {
  <#
  .SYNOPSIS
    Write aggregate timings and process peak working set to a JSON artifact.
  .PARAMETER Recorder
    The run-owned recorder. No output is written when measurement is disabled.
  .PARAMETER Path
    Destination JSON file owned by the current run.
  #>
  param ($Recorder, [Parameter(Mandatory)][string]$Path)
  if ($null -eq $Recorder) { return }
  [ordered]@{
    SchemaVersion       = 1
    Stages              = @($Recorder.Snapshot())
    PeakWorkingSetBytes = [Diagnostics.Process]::GetCurrentProcess().PeakWorkingSet64
  } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $Path -Encoding utf8
}

function Copy-DumplingsTaskConfiguration {
  <#
  .SYNOPSIS
    Give a worker its own copy of YAML configuration without reparsing the file.
  .PARAMETER Value
    YAML dictionaries, arrays, or immutable scalar values from the execution plan.
  .OUTPUTS
    A detached configuration preserving ordering and empty arrays.
  #>
  param ([AllowNull()]$Value)
  if ($Value -is [Collections.IDictionary]) {
    $Copy = [ordered]@{}
    foreach ($Key in $Value.Keys) { $Copy[$Key] = Copy-DumplingsTaskConfiguration $Value[$Key] }
    return $Copy
  }
  if ($Value -is [array] -or $Value -is [Collections.IList]) {
    $Copy = [object[]]::new($Value.Count)
    for ($i = 0; $i -lt $Value.Count; $i++) { $Copy[$i] = Copy-DumplingsTaskConfiguration $Value[$i] }
    return , $Copy
  }
  return $Value
}

Export-ModuleMember -Function New-DumplingsTaskScheduler, New-DumplingsPerformanceRecorder, Export-DumplingsPerformance, Copy-DumplingsTaskConfiguration
