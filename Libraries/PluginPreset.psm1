# SPDX-License-Identifier: Apache-2.0
#Requires -Version 7.4

Import-Module (Join-Path $PSScriptRoot 'Execution.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'Completion.psm1') -Scope Local -ErrorAction Stop

$Script:SecretKeyPattern = '(?i)(?:secret|token|password|passwd|apikey|api_key|api-key|pat|credential|authorization|privatekey|private_key|private-key|cookie|bearer|accesskey|access_key)'
$Script:SecretKeyRegex = [regex]::new($Script:SecretKeyPattern, [Text.RegularExpressions.RegexOptions]::Compiled)
$Script:PresetIdPattern = '\A[A-Za-z][A-Za-z0-9.-]*\z'
$Script:AllowedRowFields = @('id', 'name', 'config', 'bind', 'disabled', 'group', 'isolate', 'insert')

function Merge-PluginPresetMap {
  param ([Collections.IDictionary]$Target, [Collections.IDictionary]$Overlay,
    [Collections.IDictionary]$Origins, [string]$Directory, [string]$Pointer)

  [Dumplings.Core.CoreDataHelper]::MergePresetMap($Target, $Overlay, $Origins, $Directory, $Pointer)
}

function Test-DumplingsPluginInstanceConfiguration {
  <#
  .SYNOPSIS
    Validate resolved plugin configuration without including values in the error.
  #>
  param ([string]$Id, [Collections.IDictionary]$Config, [string]$Schema)
  try {
    $Json = ConvertTo-Json -InputObject $Config -Depth 100 -Compress -ErrorAction Stop
    if (!(Test-Json -Json $Json -SchemaFile $Schema -ErrorAction Stop)) { throw 'Invalid configuration.' }
  } catch { throw "Configuration for plugin instance '$Id' does not satisfy its schema." }
}

function Test-DumplingsPluginBindingValue {
  <#
  .SYNOPSIS
    Check the shape of a preset binding before the declared role is available.
  #>
  param ([AllowNull()]$Value)
  if ($null -eq $Value) { return $true }
  if ($Value -is [string]) { return $Value -cmatch $Script:PresetIdPattern }
  if ($Value -isnot [Collections.IList]) { return $false }
  $Seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  foreach ($Id in $Value) {
    if ($Id -isnot [string] -or $Id -cnotmatch $Script:PresetIdPattern -or !$Seen.Add($Id)) { return $false }
  }
  $true
}

function Copy-PresetGroupRecord {
  param ([Collections.IDictionary]$Group)
  @{
    Id          = $Group.Id
    ParentGroup = $Group.ParentGroup
    Disabled    = [bool]$Group.Disabled
    IsolateAll  = [bool]$Group.IsolateAll
    Isolate     = if ($null -ne $Group.Isolate) { [string[]]@($Group.Isolate) } else { @() }
  }
}

function Copy-PresetRowRecord {
  param ([Collections.IDictionary]$Row)
  $Copy = @{
    Id              = $Row.Id
    Name            = $Row.Name
    Disabled        = [bool]$Row.Disabled
    Config          = Execution\Copy-DumplingsTaskConfiguration $Row.Config
    Group           = $Row.Group
    Origins         = Execution\Copy-DumplingsTaskConfiguration $Row.Origins
    ConfigDirectory = $Row.ConfigDirectory
    Bind            = [Collections.Specialized.OrderedDictionary]::new([StringComparer]::Ordinal)
  }
  foreach ($Role in $Row.Bind.get_Keys()) {
    $Copy.Bind[$Role] = Execution\Copy-DumplingsTaskConfiguration $Row.Bind[$Role]
  }
  $Copy
}

function Test-PresetGroupDisabled {
  param ([string]$GroupName, [Collections.IDictionary]$Groups)
  $Current = $GroupName
  $Visited = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  while ($Current) {
    if (!$Visited.Add($Current)) { throw "Plugin group hierarchy cycle detected at '$Current'." }
    if ($Groups.Contains($Current)) {
      if ($Groups[$Current].Disabled) { return $true }
      $Current = $Groups[$Current].ParentGroup
    } else {
      break
    }
  }
  $false
}

function Resolve-PresetIncludeFile {
  param ([string]$BaseDirectory, $RelativePath, [string]$SourceName)
  if ([string]::IsNullOrWhiteSpace($BaseDirectory)) {
    throw "core:include requires a preset file directory in '$SourceName'."
  }
  if ($RelativePath -isnot [string] -or [string]::IsNullOrWhiteSpace($RelativePath) -or
    [IO.Path]::IsPathRooted($RelativePath) -or $RelativePath -match '[:\x00-\x1f]') {
    throw "Expected a relative preset include path, not '$RelativePath' in '$SourceName'."
  }
  foreach ($Segment in ($RelativePath -split '[/\\]')) {
    if ($Segment -ceq '..') {
      throw "Preset include path '$RelativePath' cannot traverse parent directories in '$SourceName'."
    }
  }
  $BaseFull = [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetFullPath($BaseDirectory)) + [IO.Path]::DirectorySeparatorChar
  $Candidate = [IO.Path]::GetFullPath((Join-Path $BaseDirectory $RelativePath))
  $Comparison = if ($IsWindows) { [StringComparison]::OrdinalIgnoreCase } else { [StringComparison]::Ordinal }
  if (-not $Candidate.StartsWith($BaseFull, $Comparison)) {
    throw "Preset include path '$RelativePath' escapes its preset directory in '$SourceName'."
  }
  $Item = Get-Item -LiteralPath $Candidate -ErrorAction Stop
  if ($Item -isnot [IO.FileInfo]) { throw "Expected a preset include file: '$RelativePath' in '$SourceName'." }
  return $Item
}

function Expand-PresetRowSequence {
  param (
    [Collections.IList]$Sequence,
    [string]$SourceName,
    [string]$SourceDirectory,
    [Collections.IDictionary]$Rows,
    [Collections.IDictionary]$Groups,
    [Collections.IDictionary]$BaseRows,
    [Collections.IDictionary]$BaseGroups,
    $EnclosingGroup,
    [bool]$DisallowStores,
    [bool]$AllowInternalFields,
    [Collections.Generic.HashSet[string]]$IncludeStack,
    [Collections.Generic.List[string]]$IncludedFiles
  )

  if ($EnclosingGroup -is [string] -and $EnclosingGroup.Length -eq 0) { $EnclosingGroup = $null }

  foreach ($Spec in $Sequence) {
    if ($Spec -isnot [Collections.IDictionary]) { throw "Each preset row must be a map in '$SourceName'." }
    foreach ($Key in $Spec.get_Keys()) {
      if ($Key -cin $Script:AllowedRowFields) { continue }
      if ($AllowInternalFields -and $Key -cin 'configDirectory', 'configOrigins') { continue }
      throw "Unknown preset row field '$Key' in '$SourceName'."
    }

    # Pure insert container row (no id, no name): appends child rows into current or target group.
    if (!$Spec.Contains('id') -and !$Spec.Contains('name')) {
      if (!$Spec.Contains('insert')) {
        throw "Preset row without 'id' or 'name' must declare 'insert' in '$SourceName'."
      }
      foreach ($Forbidden in 'config', 'bind', 'disabled', 'isolate') {
        if ($Spec.Contains($Forbidden)) {
          throw "Standalone insert row cannot declare '$Forbidden' in '$SourceName'."
        }
      }
      $TargetGroup = $EnclosingGroup
      if ($Spec.Contains('group')) {
        $TargetGroup = $Spec['group']
        if ($null -ne $TargetGroup -and ($TargetGroup -isnot [string] -or $TargetGroup -cnotmatch $Script:PresetIdPattern)) {
          throw "Invalid group '$TargetGroup' on insert row in '$SourceName'."
        }
      }
      $InsertRows = $Spec['insert']
      if ($InsertRows -isnot [Collections.IList]) { throw "insert must be a sequence of rows in '$SourceName'." }
      Expand-PresetRowSequence -Sequence $InsertRows -SourceName $SourceName -SourceDirectory $SourceDirectory `
        -Rows $Rows -Groups $Groups -BaseRows $BaseRows -BaseGroups $BaseGroups `
        -EnclosingGroup $TargetGroup -DisallowStores $DisallowStores -AllowInternalFields $AllowInternalFields `
        -IncludeStack $IncludeStack -IncludedFiles $IncludedFiles
      continue
    }

    $Name = $Spec['name']

    # Cordis core:include row: expands a preset-relative YAML bundle in place before later overrides.
    if ($Spec.Contains('name') -and $Name -ceq 'core:include') {
      if ($Spec.Contains('id')) {
        $IncludeId = $Spec['id']
        if ($IncludeId -isnot [string] -or $IncludeId -cnotmatch $Script:PresetIdPattern) {
          throw "Invalid preset row ID '$IncludeId' in '$SourceName'."
        }
      } else {
        $IncludeId = 'core:include'
      }
      foreach ($Forbidden in 'bind', 'isolate', 'insert') {
        if ($Spec.Contains($Forbidden)) {
          throw "Include row '$IncludeId' does not accept '$Forbidden' in '$SourceName'."
        }
      }
      if ($Spec.Contains('disabled')) {
        if ($Spec['disabled'] -isnot [bool]) { throw "disabled must be a Boolean on preset row '$IncludeId'." }
        if ($Spec['disabled']) { continue }
      }
      $IncludeGroup = $EnclosingGroup
      if ($Spec.Contains('group')) {
        $IncludeGroup = $Spec['group']
        if ($null -ne $IncludeGroup -and ($IncludeGroup -isnot [string] -or $IncludeGroup -cnotmatch $Script:PresetIdPattern)) {
          throw "Invalid group '$IncludeGroup' on include row '$IncludeId' in '$SourceName'."
        }
      }
      $IncludeConfig = $Spec['config']
      if ($IncludeConfig -isnot [Collections.IDictionary] -or $IncludeConfig.get_Count() -ne 1 -or $IncludeConfig.get_Keys() -cnotcontains 'path') {
        throw "Include row '$IncludeId' must declare only config.path in '$SourceName'."
      }
      $IncludeFile = Resolve-PresetIncludeFile -BaseDirectory $SourceDirectory -RelativePath $IncludeConfig['path'] -SourceName $SourceName
      if ($null -ne $IncludeStack -and !$IncludeStack.Add($IncludeFile.FullName)) {
        throw "Plugin preset include cycle detected at '$($IncludeFile.FullName)'."
      }
      try {
        if ($null -ne $IncludedFiles) { $IncludedFiles.Add($IncludeFile.FullName) }
        $IncludedParsed = Execution\Read-DumplingsYamlDocument -Path $IncludeFile.FullName
        if ($IncludedParsed -isnot [Collections.IList] -or $IncludedParsed -is [array]) {
          throw "Expected one runner preset row sequence in '$($IncludeFile.FullName)'."
        }
        Expand-PresetRowSequence -Sequence $IncludedParsed -SourceName $IncludeFile.FullName -SourceDirectory $IncludeFile.DirectoryName `
          -Rows $Rows -Groups $Groups -BaseRows $BaseRows -BaseGroups $BaseGroups `
          -EnclosingGroup $IncludeGroup -DisallowStores $DisallowStores -AllowInternalFields:$false `
          -IncludeStack $IncludeStack -IncludedFiles $IncludedFiles
      } finally {
        if ($null -ne $IncludeStack) { $null = $IncludeStack.Remove($IncludeFile.FullName) }
      }
      continue
    }

    $Id = if ($Spec.Contains('id')) { $Spec['id'] } else { $Name }
    if ($Id -isnot [string] -or $Id -cnotmatch $Script:PresetIdPattern) {
      throw "Invalid preset row ID '$Id' in '$SourceName'."
    }
    if ($Spec.Contains('name') -and ($Name -isnot [string] -or
        ($Name -cnotin 'core:plugin-store', 'core:group', 'core:include' -and $Name -cnotmatch $Script:PresetIdPattern))) {
      throw "Invalid plugin name on preset row '$Id' in '$SourceName'."
    }

    # Resolve existing row or group, or create a new one.
    $IsGroupRow = ($Spec.Contains('name') -and $Name -ceq 'core:group') -or
    ($Groups.Contains($Id)) -or
    (!$Rows.Contains($Id) -and $null -ne $BaseGroups -and $BaseGroups.Contains($Id))

    if ($IsGroupRow) {
      if (!$Groups.Contains($Id)) {
        if ($null -ne $BaseGroups -and $BaseGroups.Contains($Id)) {
          $Groups.Add($Id, (Copy-PresetGroupRecord $BaseGroups[$Id]))
        } else {
          $Groups.Add($Id, @{
              Id          = $Id
              ParentGroup = $EnclosingGroup
              Disabled    = $false
              IsolateAll  = $true
              Isolate     = @()
            })
        }
      }
      $GroupRow = $Groups[$Id]
      if ($Spec.Contains('name') -and $Name -cne 'core:group') {
        throw "Cannot change the name of preset row '$Id'."
      }
      foreach ($Forbidden in 'config', 'bind') {
        if ($Spec.Contains($Forbidden)) {
          throw "Group row '$Id' does not accept '$Forbidden'."
        }
      }
      if ($Spec.Contains('group')) {
        $ParentGroup = $Spec['group']
        if ($null -ne $ParentGroup -and ($ParentGroup -isnot [string] -or $ParentGroup -cnotmatch $Script:PresetIdPattern)) {
          throw "Invalid parent group on group row '$Id'."
        }
        if ($ParentGroup -ceq $Id) { throw "Group row '$Id' cannot be its own parent." }
        $GroupRow.ParentGroup = $ParentGroup
      }
      if ($Spec.Contains('disabled')) {
        if ($Spec['disabled'] -isnot [bool]) { throw "disabled must be a Boolean on preset row '$Id'." }
        $GroupRow.Disabled = $Spec['disabled']
      }
      if ($Spec.Contains('isolate')) {
        $IsolateValue = $Spec['isolate']
        if ($null -eq $IsolateValue) {
          $GroupRow.IsolateAll = $false
          $GroupRow.Isolate = @()
        } elseif ($IsolateValue -is [Collections.IList]) {
          $Isolated = [Collections.Generic.List[string]]::new()
          $SeenCaps = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
          foreach ($Cap in $IsolateValue) {
            if ($Cap -isnot [string] -or [string]::IsNullOrWhiteSpace($Cap) -or !$SeenCaps.Add($Cap)) {
              throw "Invalid isolate capability '$Cap' on group row '$Id'."
            }
            $Isolated.Add($Cap)
          }
          $GroupRow.IsolateAll = $false
          $GroupRow.Isolate = $Isolated.ToArray()
        } else {
          throw "isolate must be a list of capability names or null on group row '$Id'."
        }
      }
      if ($Spec.Contains('insert')) {
        $InsertRows = $Spec['insert']
        if ($InsertRows -isnot [Collections.IList]) { throw "insert must be a sequence of rows on group row '$Id'." }
        Expand-PresetRowSequence -Sequence $InsertRows -SourceName $SourceName -SourceDirectory $SourceDirectory `
          -Rows $Rows -Groups $Groups -BaseRows $BaseRows -BaseGroups $BaseGroups `
          -EnclosingGroup $Id -DisallowStores $DisallowStores -AllowInternalFields $AllowInternalFields `
          -IncludeStack $IncludeStack -IncludedFiles $IncludedFiles
      }
      continue
    }

    if ($Spec.Contains('isolate')) {
      throw "isolate is only valid on core:group rows, not '$Id'."
    }
    if ($Spec.Contains('insert')) {
      throw "insert is only valid on core:group or standalone insert rows, not '$Id'."
    }

    if (!$Rows.Contains($Id)) {
      if ($null -ne $BaseRows -and $BaseRows.Contains($Id)) {
        $Rows.Add($Id, (Copy-PresetRowRecord $BaseRows[$Id]))
      } else {
        if (!$Spec.Contains('name')) { throw "The first preset row '$Id' must declare a name." }
        $Rows.Add($Id, @{
            Id              = $Id
            Name            = $Name
            Disabled        = $false
            Config          = [ordered]@{}
            Group           = $EnclosingGroup
            Origins         = [ordered]@{}
            ConfigDirectory = $SourceDirectory
            Bind            = [Collections.Specialized.OrderedDictionary]::new([StringComparer]::Ordinal)
          })
      }
    }

    $Row = $Rows[$Id]
    if ($DisallowStores -and $Row.Name -ceq 'core:plugin-store') {
      throw 'Plugin stores can only be registered in the root preset.'
    }
    if ($Spec.Contains('name') -and $Row.Name -cne $Name) {
      throw "Cannot change the name of preset row '$Id'."
    }
    if ($Spec.Contains('disabled')) {
      if ($Spec['disabled'] -isnot [bool]) { throw "disabled must be a Boolean on preset row '$Id'." }
      $Row.Disabled = $Spec['disabled']
    }
    if ($Spec.Contains('config')) {
      if ($Spec['config'] -isnot [Collections.IDictionary]) { throw "config must be a map on preset row '$Id'." }
      Merge-PluginPresetMap $Row.Config $Spec['config'] $Row.Origins $SourceDirectory ''
    }
    if ($AllowInternalFields) {
      if ($Spec.Contains('configDirectory')) { $Row.ConfigDirectory = $Spec['configDirectory'] }
      if ($Spec.Contains('configOrigins') -and $null -ne $Spec['configOrigins']) {
        $Row.Origins = Execution\Copy-DumplingsTaskConfiguration $Spec['configOrigins']
      }
    }
    if ($Spec.Contains('group')) {
      $Group = $Spec['group']
      if ($null -ne $Group -and ($Group -isnot [string] -or $Group -cnotmatch $Script:PresetIdPattern)) {
        throw "Invalid group on preset row '$Id'."
      }
      $Row.Group = $Group
    }
    if ($Spec.Contains('bind')) {
      $Bind = $Spec['bind']
      if ($Bind -isnot [Collections.IDictionary]) { throw "bind must be a map on preset row '$Id'." }
      foreach ($Role in $Bind.get_Keys()) {
        if ($Role -isnot [string] -or [string]::IsNullOrWhiteSpace($Role) -or !(Test-DumplingsPluginBindingValue $Bind[$Role])) {
          throw "Invalid binding for '$Role' on preset row '$Id'."
        }
        $Row.Bind[$Role] = Execution\Copy-DumplingsTaskConfiguration $Bind[$Role]
      }
    }
  }
}

function Read-DumplingsPresetRows {
  <#
  .SYNOPSIS
    Fold one or more layered Cordis preset row-sequence files or an in-memory row list.
  .PARAMETER Path
    Base preset YAML file followed by optional patch files in application order.
  .PARAMETER Document
    In-memory row sequence to fold instead of reading from disk.
  .PARAMETER DocumentDirectory
    Origin directory recorded for relative paths supplied by an in-memory Document.
  .PARAMETER BaseRows
    Optional immutable parent rows for task-scoped overlays.
  .PARAMETER BaseGroups
    Optional immutable parent group metadata for task-scoped overlays.
  .PARAMETER DisallowStores
    Reject core:plugin-store rows (used by task presets and standalone catalog presets).
  .PARAMETER AllowInternalFields
    Allow configDirectory and configOrigins provenance fields on in-memory documents.
  .OUTPUTS
    A folded composition object with ordered Rows, Groups, and SourceFiles.
  #>
  [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '', Justification = 'Folds a Cordis preset row sequence.')]
  [CmdletBinding(DefaultParameterSetName = 'Path')]
  param (
    [Parameter(Mandatory, ParameterSetName = 'Path')]
    [ArgumentCompleter({ param($c, $p, $w, $a, $b) Completion\Complete-DumplingsYamlPath -WordToComplete $w -RoleDescription 'YAML preset or patch file' })]
    [string[]]$Path,
    [Parameter(Mandatory, ParameterSetName = 'Document')][AllowEmptyCollection()][Collections.IList]$Document,
    [Parameter(ParameterSetName = 'Document')][string]$DocumentDirectory,
    [Collections.IDictionary]$BaseRows,
    [Collections.IDictionary]$BaseGroups,
    [switch]$DisallowStores,
    [switch]$AllowInternalFields
  )

  $Rows = [Collections.Specialized.OrderedDictionary]::new([StringComparer]::Ordinal)
  $Groups = [Collections.Specialized.OrderedDictionary]::new([StringComparer]::Ordinal)
  if ($null -ne $BaseGroups) {
    foreach ($GroupId in $BaseGroups.get_Keys()) {
      $Groups.Add($GroupId, (Copy-PresetGroupRecord $BaseGroups[$GroupId]))
    }
  }
  $SourceFiles = [Collections.Generic.List[string]]::new()
  $IncludedFiles = [Collections.Generic.List[string]]::new()
  $PathComparer = if ($IsWindows) { [StringComparer]::OrdinalIgnoreCase } else { [StringComparer]::Ordinal }
  $IncludeStack = [Collections.Generic.HashSet[string]]::new($PathComparer)

  if ($PSCmdlet.ParameterSetName -eq 'Document') {
    Expand-PresetRowSequence -Sequence $Document -SourceName 'the supplied document' -SourceDirectory $DocumentDirectory `
      -Rows $Rows -Groups $Groups -BaseRows $BaseRows -BaseGroups $BaseGroups `
      -EnclosingGroup $null -DisallowStores:$DisallowStores -AllowInternalFields:$AllowInternalFields `
      -IncludeStack $IncludeStack -IncludedFiles $IncludedFiles
  } else {
    foreach ($FilePath in $Path) {
      $File = Get-Item -LiteralPath $FilePath -ErrorAction Stop
      if ($File -isnot [IO.FileInfo]) { throw "Expected a preset file: '$FilePath'." }
      $SourceFiles.Add($File.FullName)
      $Parsed = Execution\Read-DumplingsYamlDocument -Path $File.FullName
      # Single sequence returns List<object>; multiple documents return object[].
      if ($Parsed -isnot [Collections.IList] -or $Parsed -is [array]) {
        throw "Expected one runner preset row sequence in '$($File.FullName)'."
      }
      $null = $IncludeStack.Add($File.FullName)
      try {
        Expand-PresetRowSequence -Sequence $Parsed -SourceName $File.FullName -SourceDirectory $File.DirectoryName `
          -Rows $Rows -Groups $Groups -BaseRows $BaseRows -BaseGroups $BaseGroups `
          -EnclosingGroup $null -DisallowStores:$DisallowStores -AllowInternalFields:$false `
          -IncludeStack $IncludeStack -IncludedFiles $IncludedFiles
      } finally {
        $null = $IncludeStack.Remove($File.FullName)
      }
    }
  }

  # Validate parent group references and cycles after all layers finish folding.
  foreach ($GroupId in $Groups.get_Keys()) {
    $null = Test-PresetGroupDisabled -GroupName $GroupId -Groups $Groups
  }

  [pscustomobject]@{
    Rows          = $Rows
    Groups        = $Groups
    SourceFiles   = $SourceFiles.ToArray()
    IncludedFiles = $IncludedFiles.ToArray()
  }
}

function Read-DumplingsPluginPreset {
  <#
  .SYNOPSIS
    Compose runspace-local plugin definitions from unified Cordis row-sequence presets and patches.
  .PARAMETER Path
    Base YAML sequence of plugin rows (id, name, config, bind, disabled, group, isolate, insert).
  .PARAMETER Document
    An in-memory sequence of plugin rows, such as compiled runner or task instances.
  .PARAMETER Catalog
    Trusted runtime definitions keyed by their Id field. Apply callbacks and capability declarations
    come only from this catalog. Multiple instances may select the same definition.
  .PARAMETER PatchPath
    Optional YAML row-sequence overlays in application order. Maps deep-merge, arrays and scalars
    replace, bind replaces per role, disabled: true excludes an instance, and insert appends rows.
  .OUTPUTS
    One definition dictionary per enabled instance. Collect the output and pass it to
    Start-DumplingsPluginRuntime, which validates the dependency graph before activating anything.
  #>
  [CmdletBinding(DefaultParameterSetName = 'Path')]
  [OutputType([hashtable])]
  param (
    [Parameter(Mandatory, Position = 0, ParameterSetName = 'Path')]
    [ArgumentCompleter({ param($c, $p, $w, $a, $b) Completion\Complete-DumplingsYamlPath -WordToComplete $w -RoleDescription 'YAML preset file' })]
    [string]$Path,
    [Parameter(Mandatory, ParameterSetName = 'Document')][AllowEmptyCollection()][Collections.IList]$Document,
    [Parameter(Mandatory, Position = 1)][AllowEmptyCollection()][Collections.IDictionary[]]$Catalog,
    [Parameter(Position = 2, ParameterSetName = 'Path')]
    [ArgumentCompleter({ param($c, $p, $w, $a, $b) Completion\Complete-DumplingsYamlPath -WordToComplete $w -RoleDescription 'YAML patch overlay' })]
    [string[]]$PatchPath = @(),
    [Parameter(ParameterSetName = 'Document')][string]$BaseDirectory
  )

  $templates = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
  foreach ($template in $Catalog) {
    $id = $template['Id']
    if ($id -isnot [string] -or $id -cnotmatch $Script:PresetIdPattern -or $template['Apply'] -isnot [scriptblock]) {
      throw "Invalid catalog definition '$id'."
    }
    if (!$templates.TryAdd($id, $template)) { throw "Duplicate catalog plugin '$id'." }
  }

  $folded = if ($PSCmdlet.ParameterSetName -eq 'Document') {
    Read-DumplingsPresetRows -Document $Document -DocumentDirectory $BaseDirectory -DisallowStores -AllowInternalFields
  } else {
    Read-DumplingsPresetRows -Path (@($Path) + $PatchPath) -DisallowStores
  }

  foreach ($row in $folded.Rows.get_Values()) {
    $id = $row.Id
    $name = $row.Name
    if (!$templates.ContainsKey($name)) {
      throw "Unknown catalog plugin '$name' for new instance '$id'."
    }
    $template = $templates[$name]
    foreach ($key in 'Config', 'Requires') {
      if ($null -ne $template[$key] -and $template[$key] -isnot [Collections.IDictionary]) {
        throw "Invalid $key in catalog plugin '$name'."
      }
    }

    $requires = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
    foreach ($capability in ($template['Requires'] ?? @{}).get_Keys()) {
      $requires.Add($capability, $template['Requires'][$capability])
    }

    foreach ($role in $row.Bind.get_Keys()) {
      if (!$requires.ContainsKey($role)) {
        throw "Undeclared requirement '$role' on '$id'."
      }
    }

    if ($row.Disabled) { continue }
    if ($row.Group -and (Test-PresetGroupDisabled -GroupName $row.Group -Groups $folded.Groups)) { continue }

    $effectiveConfig = Execution\Copy-DumplingsTaskConfiguration ($template['Config'] ?? @{})
    $origins = [ordered]@{}
    Merge-PluginPresetMap $effectiveConfig $row.Config $origins $null ''
    if ($row.Origins -and $row.Origins.get_Count()) {
      foreach ($pointer in $row.Origins.get_Keys()) { $origins[$pointer] = $row.Origins[$pointer] }
    }

    $bindCopy = [Collections.Specialized.OrderedDictionary]::new([StringComparer]::Ordinal)
    foreach ($role in $row.Bind.get_Keys()) {
      $bindCopy[$role] = Execution\Copy-DumplingsTaskConfiguration $row.Bind[$role]
    }

    $definition = @{
      Id              = $id
      OwnerId         = $name
      Apply           = $template['Apply']
      Provides        = Execution\Copy-DumplingsTaskConfiguration $template['Provides']
      Config          = $effectiveConfig
      Requires        = $requires
      Bind            = $bindCopy
      Group           = $row.Group
      ConfigDirectory = $row.ConfigDirectory
      ConfigOrigins   = $origins
    }
    if ($row.Group -and $folded.Groups.Contains($row.Group)) {
      $definition['GroupSpec'] = Copy-PresetGroupRecord $folded.Groups[$row.Group]
    }
    if ($folded.Groups.get_Count()) {
      $definition['GroupCatalog'] = $folded.Groups
    }
    $definition
  }
}

function ConvertTo-DumplingsPresetRows {
  <#
  .SYNOPSIS
    Project prevalidated runner or task preset instances into unified Cordis rows.
  #>
  [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '', Justification = 'Projects instances into a Cordis preset row sequence.')]
  param ([Collections.IDictionary]$Instances, [Collections.IDictionary]$Owners, [Collections.IDictionary]$Groups)
  $Result = [Collections.Generic.List[object]]::new()
  if ($null -ne $Groups) {
    foreach ($GroupId in $Groups.get_Keys()) {
      $Group = $Groups[$GroupId]
      $Row = [ordered]@{
        id       = $Group.Id
        name     = 'core:group'
        disabled = [bool]$Group.Disabled
      }
      if ($Group.ParentGroup) { $Row['group'] = $Group.ParentGroup }
      if (!$Group.IsolateAll) { $Row['isolate'] = @($Group.Isolate) }
      $Result.Add($Row)
    }
  }
  foreach ($Id in $Instances.get_Keys()) {
    $Spec = $Instances[$Id]
    $Row = [ordered]@{
      id              = $Id
      name            = $Spec.Owner
      config          = $Spec.Config
      bind            = $Spec.Bind
      configDirectory = $Owners[$Spec.Owner].Directory
      configOrigins   = $Spec.ConfigOrigins
    }
    if ($null -ne $Spec.Group -and $Spec.Group.Length -gt 0) { $Row['group'] = $Spec.Group }
    $Result.Add($Row)
  }
  return , $Result
}

function ConvertTo-RedactedAuditValue {
  param ([AllowNull()]$Value)
  $Result = [Dumplings.Core.CoreDataHelper]::RedactAuditValue($Value, $Script:SecretKeyRegex)
  if ($Result -is [array]) { return , $Result }
  return $Result
}

function Format-DumplingsPresetAudit {
  <#
  .SYNOPSIS
    Produce a secret-redacted composition audit for --dump-config / -DumpConfig inspection.
  .PARAMETER Plan
    A pre-resolved load plan returned by Get-DumplingsPluginLoadPlan.
  .PARAMETER Format
    Output format: Yaml (default), Json, or Object.
  .OUTPUTS
    Redacted YAML string, JSON string, or structured ordered dictionary.
  #>
  [CmdletBinding()]
  param (
    [Parameter(Mandatory)]$Plan,
    [ValidateSet('Yaml', 'Json', 'Object')][string]$Format = 'Yaml'
  )

  $AuditRows = [Collections.Generic.List[object]]::new()
  foreach ($Row in $Plan.Rows) {
    $Entry = [ordered]@{
      id       = $Row.Id
      name     = $Row.Name
      disabled = [bool]$Row.Disabled
    }
    if ($Row.Group) { $Entry['group'] = $Row.Group }
    if ($Row.Bind -and $Row.Bind.get_Count()) {
      $BindCopy = [ordered]@{}
      foreach ($Role in $Row.Bind.get_Keys()) { $BindCopy[$Role] = Execution\Copy-DumplingsTaskConfiguration $Row.Bind[$Role] }
      $Entry['bind'] = $BindCopy
    }
    if ($Row.Config -and $Row.Config.get_Count()) {
      $Entry['config'] = ConvertTo-RedactedAuditValue $Row.Config
    }
    if ($Row.Origins -and $Row.Origins.get_Count()) {
      $Entry['origins'] = Execution\Copy-DumplingsTaskConfiguration $Row.Origins
    }
    $AuditRows.Add($Entry)
  }

  $AuditGroups = [ordered]@{}
  if ($Plan.PSObject.Properties['Groups'] -and $null -ne $Plan.Groups) {
    foreach ($GroupId in $Plan.Groups.get_Keys()) {
      $G = $Plan.Groups[$GroupId]
      $AuditGroups[$GroupId] = [ordered]@{
        parent     = $G.ParentGroup
        disabled   = [bool]$G.Disabled
        isolateAll = [bool]$G.IsolateAll
        isolate    = @($G.Isolate)
      }
    }
  }

  $Audit = [ordered]@{
    presetPath    = $Plan.PresetPath
    includedFiles = @(if ($Plan.PSObject.Properties['IncludedFiles']) { $Plan.IncludedFiles })
    patchPaths    = @(if ($Plan.PSObject.Properties['PatchPaths']) { $Plan.PatchPaths })
    loadOrder     = @($Plan.Entries | ForEach-Object { [ordered]@{ id = $_.Id; activation = ($_.Activation ?? 'Eager') } })
    groups        = $AuditGroups
    rows          = $AuditRows.ToArray()
  }

  switch ($Format) {
    'Object' { return $Audit }
    'Json' { return (ConvertTo-Json -InputObject $Audit -Depth 100) }
    default { return (powershell-yaml\ConvertTo-Yaml -Data $Audit) }
  }
}

Export-ModuleMember -Function Read-DumplingsPresetRows, Read-DumplingsPluginPreset,
Test-DumplingsPluginBindingValue, Merge-PluginPresetMap,
Test-DumplingsPluginInstanceConfiguration, ConvertTo-DumplingsPresetRows,
Format-DumplingsPresetAudit
