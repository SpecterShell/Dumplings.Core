# SPDX-License-Identifier: Apache-2.0
#Requires -Version 7.4

Import-Module (Join-Path $PSScriptRoot 'AssemblyCache.psm1') -Scope Local -ErrorAction Stop

# Load Core execution managed types through the content-hash disk assembly cache.
$ExecutionSourcePath = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..' 'Assets' 'Execution.cs'))
AssemblyCache\Import-DumplingsManagedAssembly `
  -Name 'Dumplings.Core.Execution' `
  -Path $ExecutionSourcePath `
  -RequiredType @('Dumplings.Core.ReadyTaskScheduler', 'Dumplings.Core.PerformanceRecorder', 'Dumplings.Core.TaskExecutionObserverRegistry', 'Dumplings.Core.CoreDataHelper', 'Dumplings.Core.TaskDependencyPlanner')

$Script:YamlFastProbeState = 0 # 0 = unprobed, 1 = available, -1 = unavailable

function Initialize-DumplingsYamlFast {
  <#
  .SYNOPSIS
    Bind TaskDependencyPlanner's compiled YamlDotNet delegates to powershell-yaml's AssemblyLoadContext.
  .OUTPUTS
    $true when the compiled YamlDotNet reader is active; $false when callers should fall back to ConvertFrom-Yaml.
  #>
  [CmdletBinding()]
  [OutputType([bool])]
  param ()

  if ([Dumplings.Core.TaskDependencyPlanner]::IsYamlFastInitialized) {
    $Script:YamlFastProbeState = 1
    return $true
  }
  if ($Script:YamlFastProbeState -eq -1) { return $false }

  $YamlStreamType = ([System.Management.Automation.PSTypeName]'YamlDotNet.RepresentationModel.YamlStream').Type
  if (-not $YamlStreamType) {
    $null = Import-Module -Name 'powershell-yaml' -Scope Local -ErrorAction Ignore
    $YamlStreamType = ([System.Management.Automation.PSTypeName]'YamlDotNet.RepresentationModel.YamlStream').Type
  }
  if ($YamlStreamType) {
    try {
      [Dumplings.Core.TaskDependencyPlanner]::InitializeYamlFast($YamlStreamType)
      $Script:YamlFastProbeState = 1
      return $true
    } catch {
      $Script:YamlFastProbeState = -1
      return $false
    }
  }
  $Script:YamlFastProbeState = -1
  return $false
}

function Read-DumplingsYamlDocument {
  <#
  .SYNOPSIS
    Parse a YAML file or string matching ConvertFrom-Yaml -Ordered -AllDocuments semantics.
  .DESCRIPTION
    Uses TaskDependencyPlanner's compiled YamlDotNet Expression delegates when powershell-yaml's
    YamlStream is available, falling back automatically to powershell-yaml\ConvertFrom-Yaml.
  .PARAMETER Path
    Filesystem path to a YAML document file.
  .PARAMETER Yaml
    Raw YAML text to parse.
  .OUTPUTS
    OrderedDictionary for a single mapping, List[object] for a single sequence, object[] for
    multiple documents, scalar for a single scalar, or $null for empty YAML.
  #>
  [CmdletBinding(DefaultParameterSetName = 'Path')]
  param (
    [Parameter(Mandatory, ParameterSetName = 'Path')][string]$Path,
    [Parameter(Mandatory, ParameterSetName = 'Yaml')][AllowEmptyString()][string]$Yaml
  )

  if (Initialize-DumplingsYamlFast) {
    if ($PSCmdlet.ParameterSetName -eq 'Path') {
      $Doc = [Dumplings.Core.TaskDependencyPlanner]::ReadYamlDocumentFile($Path)
    } else {
      $Doc = [Dumplings.Core.TaskDependencyPlanner]::ParseYamlDocument($Yaml)
    }
    $PSCmdlet.WriteObject($Doc, $false)
    return
  }

  $RawYaml = if ($PSCmdlet.ParameterSetName -eq 'Path') { [IO.File]::ReadAllText($Path) } else { $Yaml }
  $FallbackDoc = powershell-yaml\ConvertFrom-Yaml -Yaml $RawYaml -Ordered -AllDocuments -ErrorAction Stop
  $PSCmdlet.WriteObject($FallbackDoc, $false)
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
    Create a bounded, thread-safe collector of aggregate stage timings and optional breakdowns.
  .OUTPUTS
    A PerformanceRecorder with no task, URL, credential, or message labels.
  #>
  param ()
  [Dumplings.Core.PerformanceRecorder]::new()
}

function New-DumplingsTaskObserverRegistry {
  <#
  .SYNOPSIS
    Create a thread-safe, runspace-free observer registry for worker task start and completion events.
  .OUTPUTS
    A TaskExecutionObserverRegistry that host plugins can subscribe to without coupling Core to plugins.
  #>
  param ()
  [Dumplings.Core.TaskExecutionObserverRegistry]::new()
}

function Export-DumplingsPerformance {
  <#
  .SYNOPSIS
    Write aggregate timings and process peak working set to a JSON artifact.
    Include registered breakdowns only when they contain measurements.
  .PARAMETER Recorder
    The run-owned recorder. No output is written when measurement is disabled.
  .PARAMETER Path
    Destination JSON file owned by the current run.
  #>
  param ($Recorder, [Parameter(Mandatory)][string]$Path)
  if ($null -eq $Recorder) { return }
  $Result = [ordered]@{
    SchemaVersion       = 1
    Stages              = @($Recorder.Snapshot())
    PeakWorkingSetBytes = [Diagnostics.Process]::GetCurrentProcess().PeakWorkingSet64
  }
  foreach ($Section in $Recorder.SnapshotBreakdowns().GetEnumerator()) {
    if ($Result.Contains($Section.Key)) { throw 'Performance breakdown conflicts with an existing output field.' }
    $Result.Add($Section.Key, $Section.Value)
  }
  $Result | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $Path -Encoding utf8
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
  $Result = [Dumplings.Core.CoreDataHelper]::CopyConfiguration($Value)
  if ($Result -is [array]) { return , $Result }
  return $Result
}

Export-ModuleMember -Function Initialize-DumplingsYamlFast, Read-DumplingsYamlDocument, New-DumplingsTaskScheduler, New-DumplingsPerformanceRecorder, New-DumplingsTaskObserverRegistry, Export-DumplingsPerformance, Copy-DumplingsTaskConfiguration
