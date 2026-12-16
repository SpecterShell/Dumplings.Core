# SPDX-License-Identifier: Apache-2.0
#Requires -Version 7.6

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
    YAML dictionaries, arrays, PSCustomObject note graphs, or immutable scalar values from the execution plan.
  .OUTPUTS
    A detached configuration preserving ordering and empty arrays.
  #>
  param ([AllowNull()][psobject]$Value)
  $Result = [Dumplings.Core.CoreDataHelper]::CopyConfigurationPreservingWrapper($Value)
  if ($Result -is [array]) { return , $Result }
  return $Result
}

function Copy-DumplingsDetachedPayload {
  <#
  .SYNOPSIS
    Strictly validate and deep-copy a bounded, wire-safe payload for dynamic tasks or cross-process exports.
  .PARAMETER Value
    Detached dictionaries, lists, PSCustomObject note-property graphs, or wire-safe scalars.
  .PARAMETER RootPath
    Logical field name prefix used in validation error messages.
  .PARAMETER MaxDepth
    Maximum allowed nesting depth (default 32).
  .OUTPUTS
    A fully detached, wire-safe copy.
  #>
  param (
    [AllowNull()][psobject]$Value,
    [string]$RootPath = '$',
    [ValidateRange(1, 256)][int]$MaxDepth = 32
  )
  $Result = [Dumplings.Core.CoreDataHelper]::CopyDetachedPayloadPreservingWrapper($Value, $RootPath, $MaxDepth, $true)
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
    [AllowNull()][psobject]$Data,
    [Collections.IDictionary]$InitialState,
    [Collections.IDictionary]$LastState,
    [string[]]$DependsOn = @()
  )

  $Session = Get-Variable -Name DumplingsSessionStorage -Scope Global -ValueOnly -ErrorAction Ignore
  if ($null -eq $Session -or -not $Session.Contains('TaskSpawner') -or $null -eq $Session['TaskSpawner']) {
    throw 'Add-DumplingsTask can only be called while executing inside an active Dumplings worker task.'
  }

  $ConfigCopy = Copy-DumplingsDetachedPayload -Value $Config -RootPath 'Config'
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
    Data         = if ($PSBoundParameters.ContainsKey('Data')) { Copy-DumplingsDetachedPayload -Value $Data -RootPath 'Data' } else { $null }
    InitialState = if ($PSBoundParameters.ContainsKey('InitialState') -and $null -ne $InitialState) { Copy-DumplingsDetachedPayload -Value $InitialState -RootPath 'InitialState' } else { $null }
    LastState    = if ($PSBoundParameters.ContainsKey('LastState') -and $null -ne $LastState) { Copy-DumplingsDetachedPayload -Value $LastState -RootPath 'LastState' } else { $null }
    DependsOn    = [string[]]@($DependsOn | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
  }

  & $Session['TaskSpawner'] $Descriptor
}

function Publish-DumplingsTaskExport {
  <#
  .SYNOPSIS
    Publish bounded, wire-safe data from the current task for consumption by declared dependents.
  .DESCRIPTION
    Exports are buffered per task and committed only when the task succeeds, before dependent
    tasks become ready. Failed, skipped, timed-out, or malformed tasks publish no exports.
  .PARAMETER Key
    Export key name (case-insensitive within the producer task's export map).
  .PARAMETER Value
    Bounded, wire-safe value (dictionaries, lists, PSCustomObject note graphs, or wire-safe scalars).
  .PARAMETER Data
    Dictionary of key/value pairs to export.
  #>
  [CmdletBinding(DefaultParameterSetName = 'ByKey')]
  param (
    [Parameter(Mandatory, ParameterSetName = 'ByKey')][ValidateNotNullOrWhiteSpace()][string]$Key,
    [Parameter(Mandatory, ParameterSetName = 'ByKey')][AllowNull()][psobject]$Value,
    [Parameter(Mandatory, ParameterSetName = 'ByMap')][Collections.IDictionary]$Data
  )

  $Session = Get-Variable -Name DumplingsSessionStorage -Scope Global -ValueOnly -ErrorAction Ignore
  if ($null -eq $Session -or -not $Session.Contains('TaskExports') -or $null -eq $Session['TaskExports']) {
    throw 'Publish-DumplingsTaskExport can only be called while executing inside an active Dumplings worker task.'
  }

  $Exports = $Session['TaskExports']
  if ($PSCmdlet.ParameterSetName -eq 'ByKey') {
    $Copied = Copy-DumplingsDetachedPayload -Value $Value -RootPath "Export.$Key"
    $Exports[$Key] = $Copied
    return
  }

  $CopiedMap = Copy-DumplingsDetachedPayload -Value $Data -RootPath 'Export'
  foreach ($Entry in $CopiedMap.GetEnumerator()) {
    $EntryKey = [string]$Entry.Key
    if ([string]::IsNullOrWhiteSpace($EntryKey)) {
      throw 'Publish-DumplingsTaskExport keys must be non-empty strings.'
    }
    $Exports[$EntryKey] = $Entry.Value
  }
}

function Get-DumplingsTaskExport {
  <#
  .SYNOPSIS
    Read committed exports published by declared DependsOn producer tasks.
  .PARAMETER From
    Specific declared dependency task name to read from.
  .PARAMETER Key
    Specific export key to retrieve. When -From is omitted and multiple dependencies export the same key, an error is thrown.
  .OUTPUTS
    A detached copy of the requested export value or export dictionary, or $null when the key is absent.
  #>
  [CmdletBinding()]
  param (
    [ValidateNotNullOrWhiteSpace()][string]$From,
    [ValidateNotNullOrWhiteSpace()][string]$Key
  )

  $Session = Get-Variable -Name DumplingsSessionStorage -Scope Global -ValueOnly -ErrorAction Ignore
  if ($null -eq $Session -or -not $Session.Contains('TaskDependencyExports') -or $null -eq $Session['TaskDependencyExports']) {
    throw 'Get-DumplingsTaskExport can only be called while executing inside an active Dumplings worker task.'
  }

  $DepExports = $Session['TaskDependencyExports']
  if ($PSBoundParameters.ContainsKey('From')) {
    if (-not $DepExports.Contains($From)) {
      throw "Task '$From' is not a declared dependency of the current task."
    }
    $ProducerMap = $DepExports[$From]
    if ($PSBoundParameters.ContainsKey('Key')) {
      if ($null -eq $ProducerMap -or -not $ProducerMap.Contains($Key)) { return $null }
      $Copied = Copy-DumplingsTaskConfiguration $ProducerMap[$Key]
      if ($Copied -is [array]) { return , $Copied }
      return $Copied
    }
    if ($null -eq $ProducerMap) { return [ordered]@{} }
    return (Copy-DumplingsTaskConfiguration $ProducerMap)
  }

  if ($PSBoundParameters.ContainsKey('Key')) {
    $Matches = [Collections.Generic.List[string]]::new()
    $MatchedValue = $null
    foreach ($ProducerName in $DepExports.get_Keys()) {
      $ProducerMap = $DepExports[$ProducerName]
      if ($null -ne $ProducerMap -and $ProducerMap.Contains($Key)) {
        $Matches.Add([string]$ProducerName)
        $MatchedValue = $ProducerMap[$Key]
      }
    }
    if ($Matches.Count -eq 0) { return $null }
    if ($Matches.Count -gt 1) {
      throw "Export key '$Key' is exported by multiple dependencies ($($Matches -join ', ')). Specify -From to select one producer."
    }
    $Copied = Copy-DumplingsTaskConfiguration $MatchedValue
    if ($Copied -is [array]) { return , $Copied }
    return $Copied
  }

  # Preserve ordinal producer names when returning all dependency exports.
  $AllCopy = [Collections.Specialized.OrderedDictionary]::new([StringComparer]::Ordinal)
  foreach ($ProducerName in $DepExports.get_Keys()) {
    $ProducerMap = $DepExports[$ProducerName]
    $AllCopy[[string]$ProducerName] = if ($null -ne $ProducerMap) { Copy-DumplingsTaskConfiguration $ProducerMap } else { [ordered]@{} }
  }
  return $AllCopy
}

function Request-DumplingsClaim {
  <#
  .SYNOPSIS
    Atomically acquire a run-scoped exclusive claim across Inline, ThreadJob, and Process workers.
  .DESCRIPTION
    Namespace comparison is ordinal, Key comparison is case-insensitive, and Owner comparison is
    case-sensitive. Re-acquiring an existing claim succeeds when the caller is the existing owner
    or when the existing owner is listed in -AllowOwner (for example, a scheduler-proven dynamic
    child reusing its parent task's claim).
  .PARAMETER Namespace
    Ordinal claim namespace (e.g., 'winget.destination' or 'task.mozilla').
  .PARAMETER Key
    Case-insensitive claim key within the namespace.
  .PARAMETER Owner
    Case-sensitive owner identifier (typically the task name).
  .PARAMETER AllowOwner
    Optional additional owner names whose existing ownership satisfies the claim.
  .OUTPUTS
    Hashtable with Acquired ([bool]) and Owner ([string]).
  #>
  [CmdletBinding()]
  [OutputType([hashtable])]
  param (
    [Parameter(Mandatory)][ValidateNotNullOrWhiteSpace()][string]$Namespace,
    [Parameter(Mandatory)][ValidateNotNullOrWhiteSpace()][string]$Key,
    [Parameter(Mandatory)][ValidateNotNullOrWhiteSpace()][string]$Owner,
    [AllowEmptyCollection()][string[]]$AllowOwner = @()
  )

  $FilteredAllow = [string[]]@($AllowOwner | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
  if ((Get-Command -Name 'Test-DumplingsCoordinatorRpc' -ErrorAction Ignore) -and (Test-DumplingsCoordinatorRpc)) {
    $RpcResult = Invoke-DumplingsCoordinatorRpc -Method 'core.claim.acquire' -Params @{
      Namespace  = $Namespace
      Key        = $Key
      Owner      = $Owner
      AllowOwner = $FilteredAllow
    }
    return @{
      Acquired = [bool]$RpcResult['Acquired']
      Owner    = [string]$RpcResult['Owner']
    }
  }

  $ClaimNamespaces = $null
  $Session = Get-Variable -Name DumplingsSessionStorage -Scope Global -ValueOnly -ErrorAction Ignore
  if ($Session -is [Collections.IDictionary] -and $Session.Contains('ClaimNamespaces')) {
    $ClaimNamespaces = $Session['ClaimNamespaces']
  }
  if ($null -eq $ClaimNamespaces) {
    $Storage = Get-Variable -Name DumplingsStorage -Scope Global -ValueOnly -ErrorAction Ignore
    if ($Storage -is [Collections.IDictionary]) {
      $SyncRoot = $Storage.SyncRoot
      if ($null -ne $SyncRoot) { [Threading.Monitor]::Enter($SyncRoot) }
      try {
        if (-not $Storage.Contains('__DumplingsCoordinatorClaims') -or $null -eq $Storage['__DumplingsCoordinatorClaims']) {
          $Storage['__DumplingsCoordinatorClaims'] = [Collections.Concurrent.ConcurrentDictionary[string, Collections.Concurrent.ConcurrentDictionary[string, string]]]::new([StringComparer]::Ordinal)
        }
        $ClaimNamespaces = $Storage['__DumplingsCoordinatorClaims']
      } finally {
        if ($null -ne $SyncRoot) { [Threading.Monitor]::Exit($SyncRoot) }
      }
    }
  }
  if ($ClaimNamespaces -isnot [Collections.Concurrent.ConcurrentDictionary[string, Collections.Concurrent.ConcurrentDictionary[string, string]]]) {
    throw 'The runner-wide claim registry is unavailable.'
  }

  $Table = $ClaimNamespaces.GetOrAdd(
    $Namespace,
    [Func[string, Collections.Concurrent.ConcurrentDictionary[string, string]]] {
      param($ns)
      [Collections.Concurrent.ConcurrentDictionary[string, string]]::new([StringComparer]::OrdinalIgnoreCase)
    }
  )
  [string]$ExistingOwner = $null
  if ($Table.TryAdd($Key, $Owner)) {
    return @{ Acquired = $true; Owner = $Owner }
  }
  $null = $Table.TryGetValue($Key, [ref]$ExistingOwner)
  $Allowed = ($ExistingOwner -ceq $Owner) -or (@($FilteredAllow | Where-Object { $ExistingOwner -ceq $_ }).Count -gt 0)
  return @{ Acquired = $Allowed; Owner = $ExistingOwner }
}

Export-ModuleMember -Function Initialize-DumplingsYamlFast, Read-DumplingsYamlDocument, New-DumplingsTaskScheduler, New-DumplingsPerformanceRecorder, New-DumplingsTaskObserverRegistry, Export-DumplingsPerformance, Copy-DumplingsTaskConfiguration, Copy-DumplingsDetachedPayload, Add-DumplingsTask, Publish-DumplingsTaskExport, Get-DumplingsTaskExport, Request-DumplingsClaim
