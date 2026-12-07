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

function Add-DumplingsTask {
  <#
  .SYNOPSIS
    Dynamically enqueue an in-memory task into the active run's scheduler.
  .DESCRIPTION
    Spawns a detached, in-memory task that runs on an available worker with its own
    resource scope, lifecycle hooks, timeout/telemetry tracking, and isolated data copies.
    ScriptBlock source text is stored as plain text and compiled fresh in the executing
    worker runspace so it is safe across ThreadJob and Process workers.
  .PARAMETER Name
    Unique task name within the current run.
  .PARAMETER Type
    Registered task provider name (sets Config.Type when not already present).
  .PARAMETER Config
    Optional task configuration dictionary (deep-copied).
  .PARAMETER ScriptBlock
    In-memory script body accepting param($Context). Its source text is recompiled in the executing worker.
  .PARAMETER Script
    Alternative plain-text script body accepting param($Context).
  .PARAMETER Data
    Optional detached payload dictionary or value passed to the spawned task context.
  .PARAMETER InitialState
    Optional detached initial current-state dictionary passed to the task provider.
  .PARAMETER LastState
    Optional detached prior-state dictionary passed to the task provider.
  .PARAMETER DependsOn
    Optional task names that must succeed before the spawned task becomes ready.
  #>
  [CmdletBinding(DefaultParameterSetName = 'ScriptBlock')]
  param (
    [Parameter(Mandatory)][ValidateNotNullOrWhiteSpace()][string]$Name,
    [ValidateNotNullOrWhiteSpace()][string]$Type,
    [Collections.IDictionary]$Config = @{},
    [Parameter(Mandatory, ParameterSetName = 'ScriptBlock')][scriptblock]$ScriptBlock,
    [Parameter(Mandatory, ParameterSetName = 'ScriptText')][ValidateNotNullOrWhiteSpace()][string]$Script,
    [AllowNull()]$Data,
    [Collections.IDictionary]$InitialState,
    [Collections.IDictionary]$LastState,
    [string[]]$DependsOn = @()
  )

  $Session = Get-Variable -Name DumplingsSessionStorage -Scope Global -ValueOnly -ErrorAction Ignore
  if ($null -eq $Session -or -not $Session.Contains('TaskSpawner') -or $null -eq $Session['TaskSpawner']) {
    throw 'Add-DumplingsTask can only be called while executing inside an active Dumplings worker task.'
  }

  $ConfigCopy = Copy-DumplingsTaskConfiguration $Config
  if ($null -eq $ConfigCopy) { $ConfigCopy = [ordered]@{} }
  if (-not [string]::IsNullOrWhiteSpace($Type)) {
    $ConfigCopy['Type'] = $Type
  } elseif (-not $ConfigCopy.Contains('Type') -or [string]::IsNullOrWhiteSpace([string]$ConfigCopy['Type'])) {
    throw "Dynamic task '$Name' requires -Type or Config.Type."
  }

  $ScriptText = if ($PSCmdlet.ParameterSetName -eq 'ScriptBlock') { $ScriptBlock.ToString() } else { $Script }
  if ([string]::IsNullOrWhiteSpace($ScriptText)) {
    throw "Dynamic task '$Name' requires a non-empty script body."
  }

  $Descriptor = [ordered]@{
    Name         = $Name
    Config       = $ConfigCopy
    ScriptText   = $ScriptText
    Data         = if ($PSBoundParameters.ContainsKey('Data')) { Copy-DumplingsTaskConfiguration $Data } else { $null }
    InitialState = if ($PSBoundParameters.ContainsKey('InitialState') -and $null -ne $InitialState) { Copy-DumplingsTaskConfiguration $InitialState } else { $null }
    LastState    = if ($PSBoundParameters.ContainsKey('LastState') -and $null -ne $LastState) { Copy-DumplingsTaskConfiguration $LastState } else { $null }
    DependsOn    = [string[]]@($DependsOn | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
  }

  & $Session['TaskSpawner'] $Descriptor
}

Export-ModuleMember -Function Initialize-DumplingsYamlFast, Read-DumplingsYamlDocument, New-DumplingsTaskScheduler, New-DumplingsPerformanceRecorder, New-DumplingsTaskObserverRegistry, Export-DumplingsPerformance, Copy-DumplingsTaskConfiguration, Add-DumplingsTask
