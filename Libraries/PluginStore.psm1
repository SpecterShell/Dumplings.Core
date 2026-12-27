# SPDX-License-Identifier: Apache-2.0
#Requires -Version 7.6

Import-Module (Join-Path $PSScriptRoot 'PluginLayout.psm1') -Scope Local -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'PluginPreset.psm1') -Scope Local -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'Execution.psm1') -Scope Local -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'Completion.psm1') -Scope Local -ErrorAction Stop

function Read-PluginConfigurationDocument {
  param ([IO.FileInfo]$File)
  $Document = Execution\Read-DumplingsYamlDocument -Path $File.FullName
  return , $Document
}

function ConvertTo-PluginInstanceSpec {
  param ($Row)
  @{ Owner = $Row.Name; Config = $Row.Config; Bind = $Row.Bind; Group = $Row.Group; ConfigOrigins = $Row.Origins }
}

function Resolve-PluginPresetItem {
  param([string]$Root, $Path)
  if ($Path -isnot [string] -or [string]::IsNullOrWhiteSpace($Path) -or
    [IO.Path]::IsPathRooted($Path) -or $Path -match '[:\x00-\x1f]') {
    throw "Expected a literal, preset-relative path, not '$Path'."
  }
  Get-Item -LiteralPath (Join-Path $Root $Path) -ErrorAction Stop
}

function Add-PluginStoreEntry {
  param($Catalog, [string]$Id, [string]$Directory, [Collections.IDictionary]$Definition)
  if ($Id -cnotmatch '\A[A-Za-z][A-Za-z0-9.-]*\z') { throw "Invalid plugin ID '$Id'." }
  if ($Catalog.Contains($Id)) { throw "Duplicate plugin '$Id' in registered stores." }
  foreach ($Key in 'Requires', 'Modules') {
    if ($Definition.Contains($Key) -and ($Definition[$Key] -isnot [array] -or
        @($Definition[$Key] | Where-Object { $_ -isnot [string] -or [string]::IsNullOrWhiteSpace($_) }).Count)) {
      throw "Plugin '$Id' must declare '$Key' as an array of nonempty strings."
    }
  }
  foreach ($Key in 'Initialize', 'Runtime', 'Defaults', 'ConfigSchema') {
    if ($Definition.Contains($Key) -and ($Definition[$Key] -isnot [string] -or
        [string]::IsNullOrWhiteSpace($Definition[$Key]))) { throw "Plugin '$Id' has an invalid $Key declaration." }
  }
  $Catalog.Add($Id, @{
      Id           = $Id
      Directory    = $Directory
      Requires     = $Definition['Requires']
      Initialize   = $Definition['Initialize']
      Runtime      = $Definition['Runtime']
      Modules      = $Definition['Modules']
      Defaults     = $Definition['Defaults']
      ConfigSchema = $Definition['ConfigSchema']
      Metadata     = $Definition['Metadata']
      Activation   = ($Definition['Activation'] ?? 'Eager')
    })
}

function Resolve-PluginStoreEntryPoint {
  param($Plugin, [string]$Path, [string[]]$Extension)
  if ([IO.Path]::GetExtension($Path) -notin $Extension) { throw "Plugin '$($Plugin.Id)' has an invalid entry point '$Path'." }
  $FullName = Resolve-DumplingsPluginRelativePath -Root $Plugin.Directory -RelativePath $Path
  if (!(Test-Path -LiteralPath $FullName -PathType Leaf)) { throw "Plugin '$($Plugin.Id)' is missing its entry point '$Path'." }
  $FullName
}

function Get-PluginStoreCatalog {
  <# Read registered owner directories as data. Export and runner planning share this path. #>
  param([Parameter(Mandatory)][string[]]$StorePath)

  $Catalog = [Collections.Specialized.OrderedDictionary]::new([StringComparer]::Ordinal)
  foreach ($Path in $StorePath) {
    $Store = Read-DumplingsPluginStore -Path $Path -Plugin @()
    foreach ($Id in $Store.Plugins.Keys) {
      $Definition = $Store.Plugins[$Id]
      Add-PluginStoreEntry -Catalog $Catalog -Id $Id -Directory $Definition.Directory -Definition $Definition
    }
  }
  $Catalog
}

function Export-DumplingsPluginStore {
  <#
  .SYNOPSIS
    Copy a selected dependency closure without changing any owner-relative paths.
  .PARAMETER StorePath
    Trusted store directories. Each contains Plugins, or contains the owners directly.
  .PARAMETER Plugin
    Selected plugin IDs. Dependencies are included once and validated before copying.
  .PARAMETER DestinationPath
    New filesystem directory outside every input store. Existing paths are never overwritten.
  .PARAMETER IncludeDevelopment
    Include owner Tests and Tools. Runtime exports always retain source and legal files.
  .PARAMETER IncludeCore
    Include this Core checkout as an explicit host dependency. Command-only exports omit it.
  .OUTPUTS
    The completed directory, containing Plugins and a command-only import helper.
    Configured runtime activation and lifecycle hooks remain owned by the host.
  #>
  [CmdletBinding()]
  [OutputType([IO.DirectoryInfo])]
  param(
    [Parameter(Mandatory)][string[]]$StorePath,

    [Parameter(Mandatory)]
    [ArgumentCompleter({
        param($c, $p, $w, $a, $b)
        $Stores = if ($b.ContainsKey('StorePath')) { [string[]]@($b['StorePath']) } else { @() }
        Completion\Complete-DumplingsPluginId -WordToComplete $w -StorePath $Stores
      })]
    [string[]]$Plugin,

    [Parameter(Mandatory)][string]$DestinationPath,
    [switch]$IncludeDevelopment,
    [switch]$IncludeCore
  )

  $Provider = $Drive = $null
  $Destination = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($DestinationPath, [ref]$Provider, [ref]$Drive)
  if ($Provider.Name -ne 'FileSystem') { throw 'The export destination must be a filesystem path.' }
  if (Test-Path -LiteralPath $Destination) { throw "Destination already exists: '$DestinationPath'." }
  foreach ($Path in $StorePath) {
    $Relative = [IO.Path]::GetRelativePath((Get-Item -LiteralPath $Path -ErrorAction Stop).FullName, $Destination)
    if (![IO.Path]::IsPathRooted($Relative) -and $Relative.Split([IO.Path]::DirectorySeparatorChar)[0] -ne '..') {
      throw 'Export outside the source plugin stores.'
    }
  }
  $Catalog = Get-PluginStoreCatalog -StorePath $StorePath
  $Order = @(Get-DumplingsPluginOrder -Definition $Catalog -Plugin $Plugin)
  $Copies = [Collections.Generic.Dictionary[string, string]]::new([StringComparer]::OrdinalIgnoreCase)
  foreach ($Id in $Order) {
    $Owner = $Catalog[$Id]
    $EntryFiles = @($Owner.Modules) + @('README.md', 'LICENSE')
    foreach ($Field in 'Initialize', 'Runtime', 'Defaults', 'ConfigSchema') { if ($Owner[$Field]) { $EntryFiles += $Owner[$Field] } }
    foreach ($Required in $EntryFiles) {
      if (!(Test-Path -LiteralPath (Join-Path $Owner.Directory $Required) -PathType Leaf)) { throw "Plugin '$Id' is missing '$Required'." }
    }
    foreach ($File in Get-ChildItem -LiteralPath $Owner.Directory -File -Recurse -Force) {
      $Relative = [IO.Path]::GetRelativePath($Owner.Directory, $File.FullName).Replace('\', '/')
      if (!$IncludeDevelopment -and $Relative -cmatch '\A(?:Tests|Tools)/') { continue }
      $null = Resolve-DumplingsPluginRelativePath -Root $Owner.Directory -RelativePath $Relative
      $Copies.Add((Join-Path $Destination "Plugins/$Id/$Relative"), $File.FullName)
    }
  }
  # No output directory is created until the complete dependency closure is valid.
  $null = [IO.Directory]::CreateDirectory($Destination)
  foreach ($Copy in $Copies.GetEnumerator()) {
    $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($Copy.Key))
    [IO.File]::Copy($Copy.Value, $Copy.Key)
  }
  foreach ($Name in 'PluginLayout.psm1', 'Import-DumplingsPluginStore.ps1') {
    $Target = $Name -ceq 'Import-DumplingsPluginStore.ps1' ? 'Import-Plugins.ps1' : $Name
    [IO.File]::Copy((Join-Path $PSScriptRoot $Name), (Join-Path $Destination $Target))
  }
  foreach ($Name in 'LICENSE', 'NOTICE') {
    [IO.File]::Copy((Join-Path $PSScriptRoot "../$Name"), (Join-Path $Destination $Name))
  }
  if ($IncludeCore) {
    $Core = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
    foreach ($Name in 'Libraries', 'Assets', 'Host.ps1', 'Index.ps1', 'Worker.ps1', 'ProcessWorker.ps1', 'LICENSE', 'NOTICE', 'README.md') {
      $Source = Join-Path $Core $Name
      if (!(Test-Path -LiteralPath $Source)) { continue }
      $Target = Join-Path $Destination "Core/$Name"
      $null = [IO.Directory]::CreateDirectory((Split-Path -Parent $Target))
      Copy-Item -LiteralPath $Source -Destination $Target -Recurse -ErrorAction Stop
    }
  }
  Get-Item -LiteralPath $Destination
}

function Test-EffectiveRowDisabled {
  param ($Row, [Collections.IDictionary]$Groups)
  if ($Row.Disabled) { return $true }
  $Current = $Row.Group
  while ($Current) {
    if ($Groups.Contains($Current)) {
      if ($Groups[$Current].Disabled) { return $true }
      $Current = $Groups[$Current].ParentGroup
    } else {
      break
    }
  }
  $false
}

function Get-DumplingsPluginLoadPlan {
  <#
  .SYNOPSIS
    Plan imports and lifecycle owners from a layered Cordis preset without executing plugin code.
  .PARAMETER Path
    Base YAML sequence of rows selecting plugin stores, groups, and plugin owners.
    Store paths are relative to the preset file that declared them.
  .PARAMETER PatchPath
    Optional YAML row-sequence patch files layered in order over Path.
  .OUTPUTS
    A data-only plan with folded Rows, Groups, ordered Entries, hook Directories, and explicit Instances.
  #>
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)]
    [ArgumentCompleter({ param($c, $p, $w, $a, $b) Completion\Complete-DumplingsYamlPath -WordToComplete $w -RoleDescription 'YAML preset file' })]
    [string]$Path,

    [ArgumentCompleter({ param($c, $p, $w, $a, $b) Completion\Complete-DumplingsYamlPath -WordToComplete $w -RoleDescription 'YAML patch overlay' })]
    [string[]]$PatchPath = @()
  )

  $InputPaths = @($Path) + @($PatchPath)
  $Folded = PluginPreset\Read-DumplingsPresetRows -Path $InputPaths
  $Rows = $Folded.Rows
  $Groups = $Folded.Groups
  $PresetPath = $Folded.SourceFiles[0]
  $PresetDirectory = Split-Path -Parent $PresetPath
  $ResolvedPatchPaths = if ($Folded.SourceFiles.Count -gt 1) { @($Folded.SourceFiles[1..($Folded.SourceFiles.Count - 1)]) } else { @() }

  $Stores = [Collections.Generic.List[string]]::new()
  foreach ($Row in $Rows.get_Values()) {
    if ($Row.Disabled -or $Row.Name -cne 'core:plugin-store') { continue }
    if ($Row.Config.get_Count() -ne 1 -or $Row.Config.get_Keys() -cnotcontains 'path' -or $Row.Bind.get_Count() -or $Row.Group) {
      throw "Store '$($Row.Id)' must declare only config.path."
    }
    $StoreBaseDir = if ($Row.Origins -and $Row.Origins.Contains('/path')) { $Row.Origins['/path'] } else { $PresetDirectory }
    $Store = Resolve-PluginPresetItem -Root $StoreBaseDir -Path $Row.Config['path']
    if ($Store -isnot [IO.DirectoryInfo]) { throw "Store '$($Row.Id)' must be a directory." }
    $Stores.Add($Store.FullName)
  }
  $Catalog = if ($Stores.Count) { Get-PluginStoreCatalog -StorePath $Stores.ToArray() }
  else { [Collections.Specialized.OrderedDictionary]::new([StringComparer]::Ordinal) }

  $PluginRows = @($Rows.get_Values() | Where-Object { !(Test-EffectiveRowDisabled $_ $Groups) -and $_.Name -cne 'core:plugin-store' })
  $Instances = [Collections.Specialized.OrderedDictionary]::new([StringComparer]::Ordinal)
  $TaskDefaults = [Collections.Specialized.OrderedDictionary]::new([StringComparer]::Ordinal)
  foreach ($Row in $PluginRows) {
    $Owner = $Catalog[$Row.Name]
    if (!$Owner) { throw "Unknown plugin '$($Row.Name)'." }
    if ($Owner.Metadata['TaskType']) {
      if ($Row.Group) { throw "Task-provider row '$($Row.Id)' cannot declare a service group." }
      $TaskDefaults.Add($Row.Id, $Row)
    } elseif ($Owner.Runtime) {
      $Instances.Add($Row.Id, (ConvertTo-PluginInstanceSpec $Row))
    } elseif ($Row.Config.get_Count() -or $Row.Bind.get_Count() -or $Row.Group) {
      throw "Command-only plugin '$($Row.Name)' on row '$($Row.Id)' does not accept config, bind or group."
    }
  }
  $Selections = @($PluginRows | ForEach-Object Name)
  $DefaultsCache = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::OrdinalIgnoreCase)
  $Entries = @(Resolve-PluginLoadEntry -Catalog $Catalog -Selection $Selections -RuntimeOwner @($Instances.get_Values() | ForEach-Object Owner) -TaskOwner @($TaskDefaults.get_Values() | ForEach-Object Name) -DefaultsCache $DefaultsCache)
  [pscustomobject]@{
    PresetPath    = $PresetPath
    IncludedFiles = $Folded.IncludedFiles
    PatchPaths    = $ResolvedPatchPaths
    Entries       = $Entries
    Directories   = @($Entries | ForEach-Object Directory)
    Rows          = @($Rows.get_Values())
    Groups        = $Groups
    Instances     = $Instances
    Catalog       = $Catalog
    RowIndex      = $Rows
    TaskDefaults  = $TaskDefaults
    DefaultsCache = $DefaultsCache
  }
}

function Resolve-PluginLoadEntry {
  param ($Catalog, [string[]]$Selection, [string[]]$RuntimeOwner, [string[]]$TaskOwner, [Collections.IDictionary]$DefaultsCache)
  $Order = @(if ($Selection.Count) { Get-DumplingsPluginOrder -Definition $Catalog -Plugin $Selection })
  $RuntimeSet = [Collections.Generic.HashSet[string]]::new([string[]]@($RuntimeOwner), [StringComparer]::Ordinal)
  $TaskSet = [Collections.Generic.HashSet[string]]::new([string[]]@($TaskOwner), [StringComparer]::Ordinal)

  # Promote Lazy dependencies of Eager plugins so eager module imports always have their prerequisites loaded.
  $EffectiveActivation = [Collections.Generic.Dictionary[string, string]]::new([StringComparer]::Ordinal)
  foreach ($Id in $Order) {
    $EffectiveActivation[$Id] = $Catalog[$Id].Activation ?? 'Eager'
  }
  for ($i = $Order.Count - 1; $i -ge 0; $i--) {
    $Id = $Order[$i]
    if ($EffectiveActivation[$Id] -ceq 'Eager') {
      foreach ($Dep in $Catalog[$Id].Requires) {
        if ($EffectiveActivation[$Dep] -ceq 'Lazy') { $EffectiveActivation[$Dep] = 'Eager' }
      }
    }
  }

  $Entries = @(foreach ($Id in $Order) {
      $Plugin = $Catalog[$Id]
      if (!(Test-Path -LiteralPath $Plugin.Directory -PathType Container)) { throw "Plugin '$Id' is missing its registered directory." }
      if ($Plugin.Metadata) {
        if ($PSVersionTable.PSVersion -lt [version]$Plugin.Metadata.PowerShellVersion) {
          throw "Plugin '$Id' requires PowerShell $($Plugin.Metadata.PowerShellVersion) or later."
        }
        foreach ($Required in @('README.md', 'LICENSE')) {
          $null = Resolve-PluginStoreEntryPoint -Plugin $Plugin -Path $Required -Extension @('.md', '')
        }
      }
      $DefaultsPath = if ($Plugin.Defaults) { Resolve-PluginStoreEntryPoint -Plugin $Plugin -Path $Plugin.Defaults -Extension '.psd1' }
      $DefaultsData = $null
      if ($DefaultsPath) {
        if ($null -ne $DefaultsCache -and $DefaultsCache.ContainsKey($DefaultsPath)) {
          $DefaultsData = $DefaultsCache[$DefaultsPath]
        } else {
          $DefaultsData = Import-PowerShellDataFile -LiteralPath $DefaultsPath -ErrorAction Stop
          if ($null -ne $DefaultsCache) { $DefaultsCache[$DefaultsPath] = $DefaultsData }
        }
      }
      [pscustomobject]@{
        Id           = $Id
        Directory    = $Plugin.Directory
        Metadata     = $Plugin.Metadata
        Activation   = $EffectiveActivation[$Id]
        Requires     = @($Plugin.Requires)
        Initialize   = if ($Plugin.Initialize) { Resolve-PluginStoreEntryPoint -Plugin $Plugin -Path $Plugin.Initialize -Extension '.ps1' }
        Runtime      = if ($Plugin.Runtime -and ($RuntimeSet.Contains($Id) -or $TaskSet.Contains($Id))) { Resolve-PluginStoreEntryPoint -Plugin $Plugin -Path $Plugin.Runtime -Extension '.ps1' }
        TaskType     = $Plugin.Metadata['TaskType']
        Modules      = @(foreach ($Module in $Plugin.Modules) { Resolve-PluginStoreEntryPoint -Plugin $Plugin -Path $Module -Extension @('.psm1', '.psd1') })
        Defaults     = $DefaultsPath
        DefaultsData = $DefaultsData
        ConfigSchema = if ($Plugin.ConfigSchema) { Resolve-PluginStoreEntryPoint -Plugin $Plugin -Path $Plugin.ConfigSchema -Extension '.json' }
      }
    })
  $Entries
}

function Resolve-DumplingsTaskConfiguration {
  <#
  .SYNOPSIS
    Fold a task configuration document (disk map/sequence or in-memory dynamic map) against root runner defaults.
  .PARAMETER Document
    Parsed YAML document (IDictionary or IList) or in-memory dynamic task config dictionary.
  .PARAMETER Plan
    The root load plan. Required for scoped rows. Its store catalog is the trust boundary.
  .PARAMETER DocumentPath
    Optional file path when loaded from disk; $null for in-memory dynamic tasks.
  .PARAMETER DocumentDirectory
    Optional origin directory for relative paths in Document; omit or $null for in-memory overrides.
  .PARAMETER SourceLabel
    Human-readable task/file label used in error messages.
  .PARAMETER RootOnly
    Enforce root-only provider eligibility (rejects task-provider types declared only in the store catalog without a root TaskDefaults row).
  #>
  [CmdletBinding()]
  param (
    [Parameter(Mandatory)]$Document,
    $Plan,
    [AllowNull()][string]$DocumentPath,
    [AllowNull()][string]$DocumentDirectory,
    [string]$SourceLabel,
    [switch]$RootOnly
  )

  $EffectiveLabel = if (-not [string]::IsNullOrWhiteSpace($SourceLabel)) {
    $SourceLabel
  } elseif (-not [string]::IsNullOrWhiteSpace($DocumentPath)) {
    $DocumentPath
  } else {
    'in-memory task configuration'
  }

  $WorkingDocument = $Document
  if ($WorkingDocument -is [Collections.IDictionary] -and $WorkingDocument.get_Count()) {
    $MapCopy = Execution\Copy-DumplingsTaskConfiguration $WorkingDocument
    $TaskType = [string]$MapCopy['Type']
    $Defaults = @(if ($Plan -and $Plan.TaskDefaults.Count) {
        $Plan.TaskDefaults.get_Values() | Where-Object { $Plan.Catalog[$_.Name].Metadata.TaskType -eq $TaskType }
      })
    if ($Defaults.Count -gt 1) { throw "Multiple task-provider defaults match the legacy task in '$EffectiveLabel'. Select a row by ID." }
    if (!$Defaults.Count) {
      if ($Plan -and $Plan.Catalog -and -not [string]::IsNullOrWhiteSpace($TaskType)) {
        $CatalogMatch = @($Plan.Catalog.get_Values() | Where-Object { $_.Metadata -and $_.Metadata.Contains('TaskType') -and $_.Metadata.TaskType -eq $TaskType })
        if ($CatalogMatch.Count -gt 0) {
          $KindLabel = if ($RootOnly) { "Dynamic task '$EffectiveLabel'" } else { "Task '$EffectiveLabel'" }
          throw "$KindLabel requests task type '$TaskType' which is not enabled in the root preset's task defaults."
        }
      }
      return @{ Config = $MapCopy; TaskPreset = $null }
    }
    $MapCopy.Remove('Type')
    $LegacyRow = [ordered]@{ id = $Defaults[0].Id; config = $MapCopy }
    $WorkingDocument = [Collections.Generic.List[object]]::new()
    $WorkingDocument.Add($LegacyRow)
  } elseif ($WorkingDocument -isnot [Collections.IList] -or $WorkingDocument -is [array]) {
    throw "Expected one runner preset row sequence in '$EffectiveLabel'."
  } elseif (!$Plan) {
    throw "Task configuration '$EffectiveLabel' requires a root plugin plan for preset rows."
  }

  $BaseGroups = if ($Plan.PSObject.Properties['Groups']) { $Plan.Groups } else { $null }
  $Folded = PluginPreset\Read-DumplingsPresetRows -Document $WorkingDocument -DocumentDirectory $DocumentDirectory `
    -BaseRows $Plan.RowIndex -BaseGroups $BaseGroups -DisallowStores
  $Rows = $Folded.Rows
  $Groups = $Folded.Groups

  foreach ($Row in $Rows.get_Values()) {
    if (!$Plan.Catalog.Contains($Row.Name)) { throw "Unknown plugin '$($Row.Name)' on task row '$($Row.Id)'." }
  }
  $Tasks = @($Rows.get_Values() | Where-Object { !(Test-EffectiveRowDisabled $_ $Groups) -and $Plan.Catalog[$_.Name].Metadata.Contains('TaskType') })
  if ($Tasks.Count -ne 1) { throw "Expected exactly one enabled task-provider row in '$EffectiveLabel'." }
  $Entry = $Tasks[0]
  if ($Entry.Group) { throw "Task-provider row '$($Entry.Id)' cannot declare a service group." }
  $Descriptor = $Plan.Catalog[$Entry.Name]
  $Config = if ($Descriptor.Defaults) {
    $DefaultsPath = Resolve-PluginStoreEntryPoint $Descriptor $Descriptor.Defaults '.psd1'
    $DefaultsCache = if ($Plan.PSObject.Properties['DefaultsCache']) { $Plan.DefaultsCache } else { $null }
    if ($null -ne $DefaultsCache -and $DefaultsCache.ContainsKey($DefaultsPath)) {
      Execution\Copy-DumplingsTaskConfiguration $DefaultsCache[$DefaultsPath]
    } else {
      $ParsedDefaults = Import-PowerShellDataFile -LiteralPath $DefaultsPath -ErrorAction Stop
      if ($null -ne $DefaultsCache) { $DefaultsCache[$DefaultsPath] = $ParsedDefaults }
      Execution\Copy-DumplingsTaskConfiguration $ParsedDefaults
    }
  } else { [ordered]@{} }
  PluginPreset\Merge-PluginPresetMap $Config $Entry.Config
  if ($Descriptor.ConfigSchema) {
    $Schema = Resolve-PluginStoreEntryPoint $Descriptor $Descriptor.ConfigSchema '.json'
    PluginPreset\Test-DumplingsPluginInstanceConfiguration -Id $Entry.Id -Config $Config -Schema $Schema
  }
  $Config['Type'] = $Descriptor.Metadata.TaskType
  $Instances = [Collections.Specialized.OrderedDictionary]::new([StringComparer]::Ordinal)
  $HiddenIds = [Collections.Generic.List[string]]::new()
  foreach ($Row in $Rows.get_Values()) {
    if (Test-EffectiveRowDisabled $Row $Groups) {
      $HiddenIds.Add($Row.Id)
      continue
    }
    $Owner = $Plan.Catalog[$Row.Name]
    if ($Row.Id -cne $Entry.Id -and !$Owner.Runtime) { throw "Task-local plugin '$($Row.Name)' needs a Runtime entry." }
    $Instances.Add($Row.Id, (ConvertTo-PluginInstanceSpec $Row))
  }
  @{
    Config     = $Config
    TaskPreset = @{
      Path      = $DocumentPath
      RootPath  = $Plan.PresetPath
      EntryId   = $Entry.Id
      Origin    = $Entry.Origins
      Instances = $Instances
      Groups    = $Groups
      HiddenIds = $HiddenIds.ToArray()
    }
  }
}

function Read-DumplingsTaskConfiguration {
  <#
  .SYNOPSIS
    Read a legacy task map or fold task-local preset rows against immutable runner defaults.
  .PARAMETER Path
    The task's Config.yaml.
  .PARAMETER Plan
    The root load plan. Required for scoped rows. Its store catalog is the trust boundary.
  #>
  [CmdletBinding()]
  param (
    [Parameter(Mandatory)]
    [ArgumentCompleter({ param($c, $p, $w, $a, $b) Completion\Complete-DumplingsYamlPath -WordToComplete $w -RoleDescription 'Task Config.yaml file' })]
    [string]$Path,
    $Plan
  )

  $File = Get-Item -LiteralPath $Path -ErrorAction Stop
  $Document = Read-PluginConfigurationDocument $File
  Resolve-DumplingsTaskConfiguration -Document $Document -Plan $Plan -DocumentPath $File.FullName -DocumentDirectory $File.DirectoryName -SourceLabel $File.FullName
}

function Add-DumplingsTaskPluginSelection {
  <#
  .SYNOPSIS
    Include the selected tasks' trusted owner modules in the worker import plan without activating their instances.
  #>
  param ([Parameter(Mandatory)]$Plan, [AllowEmptyCollection()][object[]]$TaskPreset)
  $Owners = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  foreach ($Preset in $TaskPreset) {
    foreach ($Spec in $Preset.Instances.get_Values()) { $null = $Owners.Add($Spec.Owner) }
  }
  if (!$Owners.Count) { return $Plan }
  $RootOwners = @($Plan.Entries | ForEach-Object Id)
  $TaskOwners = @($Owners | Where-Object { $Plan.Catalog[$_].Metadata.Contains('TaskType') })
  $RuntimeOwners = @($Plan.Instances.get_Values() | ForEach-Object Owner) + @($Owners | Where-Object { $_ -cnotin $TaskOwners })
  $DefaultsCache = if ($Plan.PSObject.Properties['DefaultsCache'] -and $null -ne $Plan.DefaultsCache) {
    $Plan.DefaultsCache
  } else {
    [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::OrdinalIgnoreCase)
  }
  $Entries = @(Resolve-PluginLoadEntry -Catalog $Plan.Catalog -Selection ($RootOwners + @($Owners)) -RuntimeOwner $RuntimeOwners -TaskOwner ($TaskOwners + @($Plan.TaskDefaults.get_Values() | ForEach-Object Name)) -DefaultsCache $DefaultsCache)
  # Worker imports are shared. Root lifecycle hooks remain restricted to root owners.
  [pscustomobject]@{
    PresetPath    = $Plan.PresetPath
    IncludedFiles = if ($Plan.PSObject.Properties['IncludedFiles']) { $Plan.IncludedFiles } else { @() }
    PatchPaths    = $Plan.PatchPaths
    Entries       = $Entries
    Directories   = @($Entries | ForEach-Object Directory)
    Rows          = $Plan.Rows
    Groups        = $Plan.Groups
    Instances     = $Plan.Instances
    Catalog       = $Plan.Catalog
    RowIndex      = $Plan.RowIndex
    TaskDefaults  = $Plan.TaskDefaults
    DefaultsCache = $DefaultsCache
  }
}

$Script:ActivePluginLoaderState = $null

function Set-DumplingsActivePluginLoader {
  <#
  .SYNOPSIS
    Bind or restore the runspace-local plugin demand loader used by Import-DumplingsPlugin.
  .PARAMETER Loader
    Demand loader closure returned by Import-DumplingsPluginLoadPlan.ps1. Pass $null to clear.
  .PARAMETER SelectedIds
    Optional set of plugin IDs eligible in the active activation filter, used to validate multi-ID
    requests up front before loading any plugin.
  .OUTPUTS
    The previous active loader state object (or $null) for restoration in a finally block.
  #>
  [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Internal runspace-local plugin loader registration.')]
  param (
    [AllowNull()][scriptblock]$Loader,
    [AllowNull()][object]$SelectedIds
  )

  $Previous = $Script:ActivePluginLoaderState
  if ($null -eq $Loader) {
    $Script:ActivePluginLoaderState = $null
  } else {
    $CopiedSelectedIds = $null
    if ($null -ne $SelectedIds) {
      $CopiedSelectedIds = [Collections.Generic.HashSet[string]]::new([string[]]@($SelectedIds), [StringComparer]::Ordinal)
    }
    $Script:ActivePluginLoaderState = [pscustomobject]@{
      Loader      = $Loader
      SelectedIds = $CopiedSelectedIds
    }
  }
  return $Previous
}

function Test-DumplingsPluginLoaderActive {
  <#
  .SYNOPSIS
    Return true when an active Dumplings plugin demand loader is bound in the current runspace.
  #>
  [OutputType([bool])]
  param ()

  return ($null -ne $Script:ActivePluginLoaderState -and $null -ne $Script:ActivePluginLoaderState.Loader)
}

function Test-DumplingsPluginSelected {
  <#
  .SYNOPSIS
    Return true when the given plugin ID is eligible in the active Dumplings plugin selection.
  .PARAMETER Id
    Case-sensitive plugin ID to test against the active selection.
  #>
  [OutputType([bool])]
  param (
    [Parameter(Mandatory, Position = 0)][string]$Id
  )

  if ([string]::IsNullOrWhiteSpace($Id)) { return $false }
  $State = $Script:ActivePluginLoaderState
  if ($null -eq $State -or $null -eq $State.Loader) { return $false }
  if ($null -eq $State.SelectedIds) { return $true }
  return $State.SelectedIds.Contains($Id)
}

function Import-DumplingsPlugin {
  <#
  .SYNOPSIS
    Explicitly load one or more selected Dumplings plugins and their dependencies into the current runspace.
  .PARAMETER Id
    Case-sensitive plugin ID(s) present in the active preset and activation filter.
  .PARAMETER PassThru
    Return the loaded plugin ID(s).
  #>
  [CmdletBinding()]
  [OutputType([string])]
  param (
    [Parameter(Mandatory, Position = 0, ValueFromPipeline)][string[]]$Id,
    [switch]$PassThru
  )

  begin {
    $PendingIds = [Collections.Generic.List[string]]::new()
  }

  process {
    foreach ($PluginId in $Id) {
      if ([string]::IsNullOrWhiteSpace($PluginId)) {
        throw 'Plugin ID must be a nonempty string.'
      }
      $PendingIds.Add($PluginId)
    }
  }

  end {
    $State = $Script:ActivePluginLoaderState
    if ($null -eq $State -or $null -eq $State.Loader) {
      throw 'Import-DumplingsPlugin requires an active Dumplings plugin load plan in this runspace.'
    }
    if ($null -ne $State.SelectedIds) {
      foreach ($PluginId in $PendingIds) {
        if (-not $State.SelectedIds.Contains($PluginId)) {
          throw "Cannot load plugin '$PluginId' outside the active selection."
        }
      }
    }
    foreach ($PluginId in $PendingIds) {
      & $State.Loader $PluginId
      if ($PassThru) { $PluginId }
    }
  }
}

Set-Alias -Name Import-DumplingsPluginLoadPlan -Value (Join-Path $PSScriptRoot 'Import-DumplingsPluginLoadPlan.ps1')
Export-ModuleMember -Function Get-DumplingsPluginLoadPlan, Export-DumplingsPluginStore, Resolve-DumplingsTaskConfiguration, Read-DumplingsTaskConfiguration, Add-DumplingsTaskPluginSelection, Import-DumplingsPlugin, Set-DumplingsActivePluginLoader, Test-DumplingsPluginLoaderActive, Test-DumplingsPluginSelected -Alias Import-DumplingsPluginLoadPlan
