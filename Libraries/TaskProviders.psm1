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

function Get-TaskContextValue ($Task, [string]$Name) {
  if ($Task -is [Collections.IDictionary]) { return , $Task[$Name] }
  $Property = $Task.PSObject.Properties[$Name]
  if ($null -ne $Property) { return , $Property.Value }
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
  .PARAMETER AllowLegacy
    Return no context for unregistered custom types so the worker can try a legacy class.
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
    [switch]$AllowLegacy
  )
  if ($null -eq $Script:TaskProviders) { throw 'The task provider registry is not active.' }
  $Create = $null
  if (!$Script:TaskProviders.TryGetValue($Name, [ref]$Create)) {
    if ($AllowLegacy -and $Script:TaskProviders.Count -eq 0) { return }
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
  $ScriptPath = Get-TaskContextValue $Task ScriptPath
  $ScriptText = Get-TaskContextValue $Task ScriptText
  $HasValidScriptFile = $ScriptPath -is [string] -and -not [string]::IsNullOrWhiteSpace($ScriptPath) -and [IO.Path]::IsPathFullyQualified($ScriptPath) -and (Test-Path -LiteralPath $ScriptPath -PathType Leaf)
  $HasValidScriptText = $ScriptText -is [string] -and -not [string]::IsNullOrWhiteSpace($ScriptText)
  if (-not $HasValidScriptFile -and -not $HasValidScriptText) {
    throw "Task provider '$Name' must return either the absolute path of an existing script or non-empty ScriptText for '$($Task.Name)'."
  }
  return $Task
}

function Get-TaskDefaultParameterDictionary {
  $BoundDefaults = [Management.Automation.DefaultParameterDictionary]::new()
  $Defaults = Get-Variable -Name DumplingsDefaultParameterValues -Scope Global -ValueOnly -ErrorAction Ignore
  if ($Defaults -is [Collections.IDictionary]) {
    foreach ($Entry in $Defaults.GetEnumerator()) {
      $BoundDefaults[$Entry.Key] = $Entry.Value
    }
  }
  return $BoundDefaults
}

function Invoke-DumplingsProviderTask {
  <#
  .SYNOPSIS
    Invoke a provider task's script with its explicit context, honoring skip preferences.
  .PARAMETER Task
    Task context returned by the provider. Invocation flags are updated in place.
  .PARAMETER Preference
    Runner preferences. Force or NoSkip overrides the task's Skip setting.
  #>
  [CmdletBinding()]
  param (
    [Parameter(Mandatory)]$Task,
    [Parameter(Mandatory)][Collections.IDictionary]$Preference
  )
  $Task.InvocationSucceeded = $false
  $Task.InvocationSkipped = !$Preference['Force'] -and !$Preference['NoSkip'] -and [bool]$Task.Config['Skip']
  if ($Task.InvocationSkipped) {
    Write-Log 'Skipped' -Level Info
    return
  }
  Write-Log 'Run!'
  # Bind an invocation-local copy inside the module scope so task scripts and
  # lazy-loaded helpers inherit Preference.yaml DefaultParameterValues without
  # cross-task mutation leaks or stale defaults from earlier runs.
  $PSDefaultParameterValues = Get-TaskDefaultParameterDictionary
  $ScriptPath = Get-TaskContextValue $Task ScriptPath
  if ($ScriptPath -is [string] -and -not [string]::IsNullOrWhiteSpace($ScriptPath)) {
    $null = & $ScriptPath -Context $Task
  } else {
    $ScriptText = Get-TaskContextValue $Task ScriptText
    if ($ScriptText -isnot [string] -or [string]::IsNullOrWhiteSpace($ScriptText)) {
      throw "Task '$($Task.Name)' has neither a ScriptPath nor ScriptText to invoke."
    }
    $Compiled = [scriptblock]::Create($ScriptText)
    $null = & $Compiled -Context $Task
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

Export-ModuleMember -Function Initialize-DumplingsTaskProviders, Clear-DumplingsTaskProviders, Get-DumplingsTaskProviderName, Register-DumplingsTaskProvider, New-DumplingsProviderTask, Invoke-DumplingsProviderTask, New-DumplingsTaskSnapshot, Start-DumplingsTaskPluginScope
