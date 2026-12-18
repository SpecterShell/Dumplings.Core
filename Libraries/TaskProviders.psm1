# SPDX-License-Identifier: Apache-2.0

Import-Module (Join-Path $PSScriptRoot 'Execution.psm1') -Scope Local -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'Completion.psm1') -Scope Local -ErrorAction Stop

$Script:TaskProviders = $null
$Script:TaskProviderSnapshots = $null

function Get-DumplingsTaskProviderName {
  <#
  .SYNOPSIS
    Return the currently registered task provider names in this runspace.
  #>
  [OutputType([string[]])]
  param ()
  if ($null -eq $Script:TaskProviders -or $Script:TaskProviders.Count -eq 0) { return [string[]]@() }
  return [string[]]@($Script:TaskProviders.Keys | Sort-Object)
}

function Start-DumplingsTaskPluginScope {
  <#
  .SYNOPSIS
    Compile and activate one task's plugin overlay in the executing worker.
  .PARAMETER TaskPreset
    Data-only task overlay from Read-DumplingsTaskConfiguration.
  .PARAMETER PluginLoad
    The worker's loaded root runtime and trusted catalog.
  .PARAMETER Scope
    Managed task resource owner. Dispose the returned runtime first, in this runspace.
  .OUTPUTS
    A task runtime. Its GetServices(EntryId) supplies the task factory's services.
  #>
  [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Starts an explicitly selected task scope in memory.')]
  param ([Parameter(Mandatory)]$TaskPreset, [Parameter(Mandatory)]$PluginLoad, [Parameter(Mandatory)]$Scope)

  $Groups = if ($TaskPreset.Contains('Groups')) { $TaskPreset.Groups } else { $null }
  $Rows = PluginPreset\ConvertTo-DumplingsPresetRows -Instances $TaskPreset.Instances -Owners $PluginLoad.Owners -Groups $Groups
  $Definitions = @(PluginPreset\Read-DumplingsPluginPreset -Document $Rows -Catalog $PluginLoad.Catalog)
  foreach ($Definition in $Definitions) {
    # The task entry's effective configuration was validated before dependency planning.
    if ($Definition.Id -ceq $TaskPreset.EntryId) { continue }
    $Owner = $TaskPreset.Instances[$Definition.Id].Owner
    $Schema = $PluginLoad.Owners[$Owner].ConfigSchema
    if ($Schema) { PluginPreset\Test-DumplingsPluginInstanceConfiguration -Id $Definition.Id -Config $Definition.Config -Schema $Schema }
  }
  PluginRuntime\Start-DumplingsPluginRuntime -Plugin $Definitions -Parent $PluginLoad.Runtime -Scope $Scope -Name "task:$($TaskPreset.EntryId)" -HideParentId $TaskPreset.HiddenIds -Confirm:$false
}

function Initialize-DumplingsTaskProviders {
  <#
  .SYNOPSIS
    Open an empty task provider registry for this worker runspace.
  #>
  [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '', Justification = 'Initializes the registry of task providers.')]
  param ()
  if ($null -ne $Script:TaskProviders) { throw 'The task provider registry is already active in this runspace.' }
  $Script:TaskProviders = [Collections.Generic.Dictionary[string, scriptblock]]::new([StringComparer]::OrdinalIgnoreCase)
  $Script:TaskProviderSnapshots = [Collections.Generic.Dictionary[string, scriptblock]]::new([StringComparer]::OrdinalIgnoreCase)
}

function Clear-DumplingsTaskProviders {
  <#
  .SYNOPSIS
    Close the runspace-local registry and release its factory scriptblocks.
  #>
  [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '', Justification = 'Clears the registry of task providers.')]
  param ()
  $Script:TaskProviders = $null
  $Script:TaskProviderSnapshots = $null
}

function Register-DumplingsTaskProvider {
  <#
  .SYNOPSIS
    Register the factory for a task type in the current worker.
  .PARAMETER Name
    Type name specified by the task's configuration (Config.yaml Type field).
  .PARAMETER Create
    Scriptblock that accepts one Name, Path, Config dictionary and returns one task context.
  .PARAMETER Snapshot
    Optional scriptblock that accepts a completed task context and returns a dictionary of
    additional detached summary fields to include on New-DumplingsTaskSnapshot output.
  .PARAMETER IfActive
    Skip registration when the registry is inactive, for standalone plugin imports.
  #>
  param (
    [Parameter(Mandatory)][ValidateNotNullOrWhiteSpace()][string]$Name,
    [Parameter(Mandatory)][scriptblock]$Create,
    [scriptblock]$Snapshot,
    [switch]$IfActive
  )
  if ($null -eq $Script:TaskProviders) {
    if ($IfActive) { return }
    throw 'Task providers can only register in an initialized worker or standalone registry.'
  }
  if (!$Script:TaskProviders.TryAdd($Name, $Create)) { throw "A task provider for '$Name' is already registered in this runspace." }
  if ($null -ne $Snapshot) { $Script:TaskProviderSnapshots[$Name] = $Snapshot }
}

function Get-TaskContextPropertyInfo {
  param ($Task, [string]$Name)
  if ($null -eq $Task) { return [ordered]@{ Exists = $false; Value = $null } }
  if ($Task -is [Collections.IDictionary]) {
    if (([Collections.IDictionary]$Task).Contains($Name)) {
      return [ordered]@{ Exists = $true; Value = $Task[$Name] }
    }
    return [ordered]@{ Exists = $false; Value = $null }
  }
  $Property = $Task.PSObject.Properties[$Name]
  if ($null -ne $Property) {
    return [ordered]@{ Exists = $true; Value = $Property.Value }
  }
  return [ordered]@{ Exists = $false; Value = $null }
}

function Get-TaskContextValue ($Task, [string]$Name) {
  $Info = Get-TaskContextPropertyInfo -Task $Task -Name $Name
  if ($Info.Exists) { return , $Info.Value }
}

function New-DumplingsExecutionTarget {
  param (
    [Parameter(Mandatory)][ValidateSet('File', 'Text')][string]$Kind,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string]$Value
  )
  $Map = [Collections.Generic.Dictionary[string, string]]::new(2, [StringComparer]::Ordinal)
  $Map['Kind'] = $Kind
  $Map['Value'] = $Value
  return [Collections.ObjectModel.ReadOnlyDictionary[string, string]]::new($Map)
}

function New-DumplingsWorkerInvariantException {
  param ([Parameter(Mandatory)][string]$Message)
  $Ex = [InvalidOperationException]::new($Message)
  $Ex.Data['DumplingsWorkerInvariantFailure'] = $true
  return $Ex
}

function Format-DumplingsDiagnosticToken {
  param (
    [AllowNull()][object]$Value,
    [int]$MaxLength = 64
  )
  if ($null -eq $Value) { return 'null' }
  $Text = [regex]::Replace([string]$Value, '[\p{Cc}\p{Cf}]+', ' ').Trim()
  if ([string]::IsNullOrEmpty($Text)) { return 'empty' }
  $Text = [regex]::Replace($Text, '(?i)\b(authorization\s*[:=]\s*(?:Bearer|Basic|Token)\s+)(?!<redacted>|\[REDACTED\])(?:"[^"]*"|''[^'']*''|[^\s,;''"&)}\]]+)', '$1<redacted>')
  $Text = [regex]::Replace($Text, '(?i)\b((?:password|passwd|pwd|secret|client_secret|token|access_token|refresh_token|id_token|auth_token|private_token|api_key|apikey|authorization)\s*[:=]\s*)(?!<redacted>|\[REDACTED\]|(?:Bearer|Basic|Token)\s+(?:<redacted>|\[REDACTED\]))(?:"[^"]*"|''[^'']*''|[^\s,;''"&)}\]]+)', '$1<redacted>')
  $Text = [regex]::Replace($Text, '(?<![A-Za-z0-9])(?:gh[pousr]_[A-Za-z0-9_]{8,}|github_pat_[A-Za-z0-9_]{8,}|syt_[A-Za-z0-9_=-]{8,}|bot\d+:[A-Za-z0-9_-]{8,})(?![A-Za-z0-9_-])', '<redacted>')
  $Text = [regex]::Replace($Text, '(?i)\b((?:Bearer|Basic|Token)\s+)(?![:=]|<redacted>|\[REDACTED\])(?:"[^"]*"|''[^'']*''|[^\s,;''"&)}\]]+)', '$1<redacted>')
  if ($Text.Length -gt $MaxLength) {
    return $Text.Substring(0, $MaxLength) + '...'
  }
  return $Text
}

function Format-DumplingsExecutionTargetDiagnostic {
  param (
    $Task,
    $ExecutionTarget
  )
  $Describe = {
    param ($Info)
    if (-not $Info.Exists) { return 'missing' }
    $V = $Info.Value
    if ($null -eq $V) { return 'null' }
    $TypeName = Format-DumplingsDiagnosticToken -Value $V.GetType().Name -MaxLength 48
    if ($V -is [string]) { return "string(len=$($V.Length))" }
    if ($V -is [Collections.ICollection]) { return "${TypeName}(count=$($V.Count))" }
    return $TypeName
  }
  $LogId = Get-Variable -Name DumplingsLogIdentifier -Scope Global -ValueOnly -ErrorAction Ignore
  $RawWorker = if ($LogId -is [array] -and $LogId.Count -gt 0 -and $null -ne $LogId[0]) { [string]$LogId[0] } else { 'unknown' }
  $Worker = Format-DumplingsDiagnosticToken -Value $RawWorker -MaxLength 48
  $RunspaceId = try {
    $Rs = [Management.Automation.Runspaces.Runspace]::DefaultRunspace
    if ($null -ne $Rs) { [string]$Rs.Id } else { 'none' }
  } catch { 'error' }
  $ThreadId = [Environment]::CurrentManagedThreadId
  $CtxType = if ($null -ne $Task) { Format-DumplingsDiagnosticToken -Value $Task.GetType().Name -MaxLength 48 } else { 'null' }
  $PathInfo = Get-TaskContextPropertyInfo -Task $Task -Name 'ScriptPath'
  $TextInfo = Get-TaskContextPropertyInfo -Task $Task -Name 'ScriptText'
  $TypeInfo = Get-TaskContextPropertyInfo -Task $Task -Name 'Type'
  $TaskTypeName = if ($TypeInfo.Exists -and $TypeInfo.Value -is [string] -and -not [string]::IsNullOrWhiteSpace($TypeInfo.Value)) {
    Format-DumplingsDiagnosticToken -Value $TypeInfo.Value -MaxLength 48
  } else { 'unknown' }
  $Defaults = Get-Variable -Name DumplingsDefaultParameterValues -Scope Global -ValueOnly -ErrorAction Ignore
  $DefaultsDesc = if ($null -eq $Defaults) { 'null' }
  elseif ($Defaults -is [Collections.IDictionary]) { "$(Format-DumplingsDiagnosticToken -Value $Defaults.GetType().Name -MaxLength 48)(count=$($Defaults.Count))" }
  else { Format-DumplingsDiagnosticToken -Value $Defaults.GetType().Name -MaxLength 48 }
  $TargetDesc = if ($null -eq $ExecutionTarget) { 'null' }
  elseif ($ExecutionTarget -is [Collections.ObjectModel.ReadOnlyDictionary[string, string]]) {
    [string]$K = $null
    [string]$V = $null
    $HasK = $ExecutionTarget.TryGetValue('Kind', [ref]$K)
    $HasV = $ExecutionTarget.TryGetValue('Value', [ref]$V)
    $KindLabel = if (-not $HasK) { 'missing' }
    elseif ([string]::Equals($K, 'File', [StringComparison]::Ordinal)) { 'File' }
    elseif ([string]::Equals($K, 'Text', [StringComparison]::Ordinal)) { 'Text' }
    else { 'invalid' }
    $Matches = $false
    if ($HasK -and $HasV) {
      if ($KindLabel -ceq 'File') { $Matches = ($PathInfo.Exists -and $PathInfo.Value -is [string] -and [string]::Equals($PathInfo.Value, $V, [StringComparison]::Ordinal)) }
      elseif ($KindLabel -ceq 'Text') { $Matches = ($TextInfo.Exists -and $TextInfo.Value -is [string] -and [string]::Equals($TextInfo.Value, $V, [StringComparison]::Ordinal)) }
    }
    "ReadOnlyDict(kind=$KindLabel,hasVal=$HasV,matchesContext=$Matches)"
  } else {
    Format-DumplingsDiagnosticToken -Value $ExecutionTarget.GetType().Name -MaxLength 48
  }
  $Diag = "worker=$Worker runspace=$RunspaceId thread=$ThreadId ps=$($PSVersionTable.PSVersion) dotnet=$([Environment]::Version) taskType=$TaskTypeName ctx=$CtxType scriptPath=$(& $Describe $PathInfo) scriptText=$(& $Describe $TextInfo) target=$TargetDesc defaults=$DefaultsDesc"
  if ($Diag.Length -gt 512) { return $Diag.Substring(0, 512) + '...' }
  return $Diag
}

function Resolve-DumplingsTaskExecutionTarget {
  param (
    [Parameter(Mandatory)]$Task,
    [AllowNull()][string]$ProviderName,
    [switch]$RequireExistingFile
  )
  $PathInfo = Get-TaskContextPropertyInfo -Task $Task -Name 'ScriptPath'
  $TextInfo = Get-TaskContextPropertyInfo -Task $Task -Name 'ScriptText'
  $NameInfo = Get-TaskContextPropertyInfo -Task $Task -Name 'Name'
  $TaskName = if ($NameInfo.Exists -and $NameInfo.Value -is [string] -and -not [string]::IsNullOrWhiteSpace($NameInfo.Value)) {
    Format-DumplingsDiagnosticToken -Value $NameInfo.Value -MaxLength 128
  } else { '<unknown>' }

  $RawPath = $PathInfo.Value
  $RawText = $TextInfo.Value
  $HasPathValue = $PathInfo.Exists -and $null -ne $RawPath -and -not ($RawPath -is [string] -and [string]::IsNullOrWhiteSpace($RawPath))
  $HasTextValue = $TextInfo.Exists -and $null -ne $RawText -and -not ($RawText -is [string] -and [string]::IsNullOrWhiteSpace($RawText))

  if ($HasPathValue) {
    if ($RawPath -isnot [string] -or -not [IO.Path]::IsPathFullyQualified($RawPath) -or ($RequireExistingFile -and -not (Test-Path -LiteralPath $RawPath -PathType Leaf))) {
      if ($ProviderName) {
        throw "Task provider '$ProviderName' returned an invalid ScriptPath for '$TaskName'; expected the absolute path of an existing script."
      }
      throw "Task '$TaskName' has an invalid ScriptPath; expected a fully-qualified script path."
    }
    if ($HasTextValue) {
      if ($ProviderName) {
        throw "Task provider '$ProviderName' must return either ScriptPath or ScriptText for '$TaskName', not both."
      }
      throw "Task '$TaskName' specifies both ScriptPath and ScriptText."
    }
    return (New-DumplingsExecutionTarget -Kind 'File' -Value $RawPath)
  }

  if ($HasTextValue) {
    if ($RawText -isnot [string]) {
      if ($ProviderName) {
        throw "Task provider '$ProviderName' returned a non-string ScriptText for '$TaskName'."
      }
      throw "Task '$TaskName' has a non-string ScriptText."
    }
    return (New-DumplingsExecutionTarget -Kind 'Text' -Value $RawText)
  }

  if ($ProviderName) {
    throw "Task provider '$ProviderName' must return either the absolute path of an existing script or non-empty ScriptText for '$TaskName'."
  }
  $Diag = Format-DumplingsExecutionTargetDiagnostic -Task $Task -ExecutionTarget $null
  $Ex = New-DumplingsWorkerInvariantException -Message "Task '$TaskName' has neither a ScriptPath nor ScriptText to invoke. [$Diag]"
  throw $Ex
}

function Copy-DumplingsDefaultParameterDictionary {
  <#
  .SYNOPSIS
    Create an isolated DefaultParameterDictionary copy from a source dictionary.
  #>
  [CmdletBinding()]
  [OutputType([Management.Automation.DefaultParameterDictionary])]
  param ([AllowNull()][Collections.IDictionary]$Source)

  $BoundDefaults = [Management.Automation.DefaultParameterDictionary]::new()
  if ($Source -is [Collections.IDictionary]) {
    foreach ($Entry in $Source.GetEnumerator()) {
      $BoundDefaults[$Entry.Key] = $Entry.Value
    }
  }
  return $BoundDefaults
}

function New-DumplingsProviderTask {
  <#
  .SYNOPSIS
    Create a task context and transfer its optional artifact owner to the invocation scope.
  .PARAMETER Name
    Registered task type, not the task's name.
  .PARAMETER Properties
    Name, Path, and Config supplied as a single positional argument to the factory.
    Scoped tasks also receive the read-only Services role map and TaskPreset provenance.
  .PARAMETER Scope
    Invocation resource scope. The artifact owner must support disposal without a runspace.
  .PARAMETER ExecutionTarget
    Optional reference receiving the validated, immutable execution target for Invoke-DumplingsProviderTask.
  #>
  [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Creates a context and attaches its owner to the supplied scope.')]
  param (
    [Parameter(Mandatory)][ValidateNotNullOrWhiteSpace()]
    [ArgumentCompleter({
        param($c, $p, $w, $a, $b)
        $Candidates = [Collections.Generic.List[object]]::new()
        $Active = @(Get-DumplingsTaskProviderName)
        foreach ($TypeName in $Active) {
          $Candidates.Add([pscustomobject]@{ Value = $TypeName; ToolTip = "Registered task provider '$TypeName'" })
        }
        Completion\Find-DumplingsCompletionMatch -Candidate $Candidates.ToArray() -WordToComplete $w
      })]
    [string]$Name,
    [Parameter(Mandatory)][Collections.IDictionary]$Properties,
    [Parameter(Mandatory)]$Scope,
    [ref]$ExecutionTarget
  )
  if ($null -eq $Script:TaskProviders) { throw 'The task provider registry is not active.' }
  $Create = $null
  if (!$Script:TaskProviders.TryGetValue($Name, [ref]$Create)) {
    throw "No task provider registered for '$Name' (task '$($Properties['Name'])'). Load the corresponding task plugin or module."
  }

  $Contexts = @(& $Create $Properties)
  foreach ($Task in $Contexts) {
    if ($null -eq $Task) { continue }
    $Owner = Get-TaskContextValue $Task ArtifactOwner
    if ($null -ne $Owner) {
      if ($Owner -isnot [IDisposable]) { throw "The artifact owner for '$Name' must implement IDisposable." }
      $Scope.Own($Owner)
    }
  }
  if ($Contexts.Count -ne 1 -or $null -eq $Contexts[0] -or ($Contexts[0] -isnot [Collections.IDictionary] -and $Contexts[0].GetType() -ne [Management.Automation.PSCustomObject])) {
    throw "Task provider '$Name' must return exactly one task context dictionary or PSCustomObject."
  }
  $Task = $Contexts[0]
  $ExpectedPath = $Properties['Path']
  $ActualPath = Get-TaskContextValue $Task Path
  $PathMatches = if ([string]::IsNullOrEmpty($ExpectedPath)) { [string]::IsNullOrEmpty($ActualPath) } else { $ActualPath -ceq $ExpectedPath }
  if ((Get-TaskContextValue $Task Name) -cne $Properties['Name'] -or -not $PathMatches -or
    (Get-TaskContextValue $Task Config) -isnot [Collections.IDictionary] -or
    (Get-TaskContextValue $Task InvocationSucceeded) -isnot [bool] -or (Get-TaskContextValue $Task InvocationSkipped) -isnot [bool]) {
    throw "Task provider '$Name' must return the requested Name and Path, a Config dictionary, and Boolean invocation flags."
  }
  $ValidatedTarget = Resolve-DumplingsTaskExecutionTarget -Task $Task -ProviderName $Name -RequireExistingFile
  if ($null -ne $ExecutionTarget) {
    $ExecutionTarget.Value = $ValidatedTarget
  }
  return $Task
}

function Get-TaskDefaultParameterDictionary {
  $Defaults = Get-Variable -Name DumplingsDefaultParameterValues -Scope Global -ValueOnly -ErrorAction Ignore
  return (Copy-DumplingsDefaultParameterDictionary -Source $(if ($Defaults -is [Collections.IDictionary]) { $Defaults } else { $null }))
}

function Invoke-DumplingsProviderTask {
  <#
  .SYNOPSIS
    Invoke a provider task's script with its explicit context, honoring skip preferences.
  .PARAMETER Task
    Task context returned by the provider. Invocation flags are updated in place.
  .PARAMETER Preference
    Runner preferences. Force or NoSkip overrides the task's Skip setting.
  .PARAMETER ExecutionTarget
    Optional validated execution target captured during New-DumplingsProviderTask so
    invocation dispatches independently of later context mutations.
  #>
  [CmdletBinding()]
  param (
    [Parameter(Mandatory)]$Task,
    [Parameter(Mandatory)][Collections.IDictionary]$Preference,
    [AllowNull()][object]$ExecutionTarget
  )
  $Task.InvocationSucceeded = $false
  $Task.InvocationSkipped = !$Preference['Force'] -and !$Preference['NoSkip'] -and [bool]$Task.Config['Skip']
  if ($Task.InvocationSkipped) {
    Write-Log 'Skipped' -Level Info
    return
  }
  Write-Log 'Run!'
  $TargetKind = $null
  $TargetValue = $null
  $SafeTaskName = Format-DumplingsDiagnosticToken -Value $Task.Name -MaxLength 128
  if ($PSBoundParameters.ContainsKey('ExecutionTarget')) {
    [string]$Kind = $null
    [string]$Value = $null
    $ValidTarget = $null -ne $ExecutionTarget -and
      $ExecutionTarget.GetType() -eq [Collections.ObjectModel.ReadOnlyDictionary[string, string]] -and
      $ExecutionTarget.TryGetValue('Kind', [ref]$Kind) -and
      $ExecutionTarget.TryGetValue('Value', [ref]$Value) -and
      -not [string]::IsNullOrWhiteSpace($Value) -and (
        ([string]::Equals($Kind, 'File', [StringComparison]::Ordinal) -and [IO.Path]::IsPathFullyQualified($Value)) -or
        [string]::Equals($Kind, 'Text', [StringComparison]::Ordinal)
      )
    if (-not $ValidTarget) {
      $Diag = Format-DumplingsExecutionTargetDiagnostic -Task $Task -ExecutionTarget $ExecutionTarget
      $Ex = New-DumplingsWorkerInvariantException -Message "Invalid execution target for task '$SafeTaskName'. [$Diag]"
      $PSCmdlet.ThrowTerminatingError([Management.Automation.ErrorRecord]::new($Ex, 'DumplingsWorkerInvariantFailure', [Management.Automation.ErrorCategory]::InvalidOperation, $null))
    }
    $TargetKind = $Kind
    $TargetValue = $Value
  } else {
    try {
      $ResolvedTarget = Resolve-DumplingsTaskExecutionTarget -Task $Task
      $TargetKind = $ResolvedTarget['Kind']
      $TargetValue = $ResolvedTarget['Value']
    } catch {
      if ($_.Exception -and $_.Exception.Data -and $_.Exception.Data.Contains('DumplingsWorkerInvariantFailure') -and $_.Exception.Data['DumplingsWorkerInvariantFailure'] -eq $true) {
        $PSCmdlet.ThrowTerminatingError([Management.Automation.ErrorRecord]::new($_.Exception, 'DumplingsWorkerInvariantFailure', [Management.Automation.ErrorCategory]::InvalidOperation, $null))
      }
      throw
    }
  }
  # Bind an invocation-local copy inside the module scope so task scripts and
  # lazy-loaded helpers inherit Preference.yaml DefaultParameterValues without
  # cross-task mutation leaks or stale defaults from earlier runs.
  $PSDefaultParameterValues = Get-TaskDefaultParameterDictionary
  if ([string]::Equals($TargetKind, 'File', [StringComparison]::Ordinal)) {
    $null = & $TargetValue -Context $Task
  } elseif ([string]::Equals($TargetKind, 'Text', [StringComparison]::Ordinal)) {
    $Compiled = [scriptblock]::Create($TargetValue)
    $null = & $Compiled -Context $Task
  } else {
    $Diag = Format-DumplingsExecutionTargetDiagnostic -Task $Task -ExecutionTarget $ExecutionTarget
    $Ex = New-DumplingsWorkerInvariantException -Message "Unsupported execution target kind for task '$SafeTaskName'. [$Diag]"
    $PSCmdlet.ThrowTerminatingError([Management.Automation.ErrorRecord]::new($Ex, 'DumplingsWorkerInvariantFailure', [Management.Automation.ErrorCategory]::InvalidOperation, $null))
  }
  $Task.InvocationSucceeded = $true
}

function Copy-TaskSnapshotValue ($Value) {
  # Snapshot payloads are data, not PSObject members, callbacks, or resource handles.
  $Result = [Dumplings.Core.CoreDataHelper]::CopySnapshotValue($Value, 32)
  if ($Result -is [array]) { return , $Result }
  return $Result
}

function New-DumplingsTaskSnapshot {
  <#
  .SYNOPSIS
    Return detached, data-only task outcome details suitable for use in another runspace.
  .PARAMETER Task
    Completed provider task context. Artifact owners, arbitrary members, and callbacks are not retained.
  .PARAMETER Type
    Task type from the execution plan.
  #>
  [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Copies task data in memory without changing state.')]
  param ([Parameter(Mandatory)]$Task, [Parameter(Mandatory)][string]$Type)

  $RawPath = Get-TaskContextValue $Task Path
  $RawScriptPath = Get-TaskContextValue $Task ScriptPath
  $Snapshot = [ordered]@{
    Name       = [string]$Task.Name
    Type       = $Type
    Path       = if ($null -ne $RawPath) { [string]$RawPath } else { $null }
    ScriptPath = if ($null -ne $RawScriptPath) { [string]$RawScriptPath } else { $null }
    IsDynamic  = [bool](Get-TaskContextValue $Task IsDynamic)
  }
  foreach ($Name in 'Config', 'LastState', 'CurrentState', 'Status', 'Logs', 'WrittenStatePath') {
    $Snapshot[$Name] = Copy-TaskSnapshotValue (Get-TaskContextValue $Task $Name)
  }
  $Snapshot.InvocationSucceeded = [bool]$Task.InvocationSucceeded
  $Snapshot.InvocationSkipped = [bool]$Task.InvocationSkipped
  if ($null -ne $Script:TaskProviderSnapshots) {
    $SnapshotHandler = $null
    if ($Script:TaskProviderSnapshots.TryGetValue($Type, [ref]$SnapshotHandler) -and $null -ne $SnapshotHandler) {
      $Extra = & $SnapshotHandler $Task
      if ($Extra -is [Collections.IDictionary]) {
        foreach ($Entry in $Extra.GetEnumerator()) {
          $Snapshot[[string]$Entry.Key] = Copy-TaskSnapshotValue $Entry.Value
        }
      }
    }
  }
  [pscustomobject]$Snapshot
}

Export-ModuleMember -Function Initialize-DumplingsTaskProviders, Clear-DumplingsTaskProviders, Get-DumplingsTaskProviderName, Register-DumplingsTaskProvider, Format-DumplingsDiagnosticToken, Copy-DumplingsDefaultParameterDictionary, New-DumplingsProviderTask, Invoke-DumplingsProviderTask, New-DumplingsTaskSnapshot, Start-DumplingsTaskPluginScope
