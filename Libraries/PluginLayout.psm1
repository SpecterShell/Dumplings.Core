# SPDX-License-Identifier: Apache-2.0

$Script:CoreFrameworkModule = Join-Path $PSScriptRoot 'Framework.psm1'
if ((Test-Path -LiteralPath $Script:CoreFrameworkModule -PathType Leaf) -and -not ('Dumplings.Core.PluginGraphPlanner' -as [type])) {
  Import-Module $Script:CoreFrameworkModule -ErrorAction Stop
}

function Resolve-DumplingsPluginRelativePath {
  <#
  .SYNOPSIS
    Resolve a literal descriptor path within an absolute filesystem root.
  #>
  param ([Parameter(Mandatory)][string]$Root, [Parameter(Mandatory)][string]$RelativePath)

  if ([IO.Path]::IsPathRooted($RelativePath) -or $RelativePath -match '[\x00-\x1f:*?"<>|]|(^|[\\/])\.\.?([\\/]|$)') {
    throw "Invalid plugin-relative path '$RelativePath'."
  }
  [IO.Path]::GetFullPath((Join-Path $Root $RelativePath))
}

function Read-DumplingsPluginDescriptor {
  <#
  .SYNOPSIS
    Read and validate an owner's data-only plugin descriptor without importing code.
  .PARAMETER Path
    Plugin.psd1 inside the directory named by its Id. Paths in the result remain owner-relative.
    Executable files are checked for existence when the selected load plan is resolved.
  .PARAMETER AsLoadDeclaration
    Return the normalized import declaration used by checkout and installed-store loaders.
  .OUTPUTS
    A dictionary containing plugin metadata, dependencies and literal load declarations.
  #>
  [CmdletBinding()]
  [OutputType([hashtable])]
  param ([Parameter(Mandatory)][string]$Path, [switch]$AsLoadDeclaration)

  $File = Get-Item -LiteralPath $Path -ErrorAction Stop
  if ($File -isnot [IO.FileInfo] -or $File.Name -cne 'Plugin.psd1') { throw "Expected Plugin.psd1, not '$Path'." }
  $Descriptor = Import-PowerShellDataFile -LiteralPath $File.FullName -ErrorAction Stop
  $Required = @('Id', 'Version', 'Description', 'License', 'PowerShellVersion', 'Dependencies', 'Modules')
  $Optional = @('Initialize', 'Runtime', 'Defaults', 'ConfigSchema', 'TaskType', 'Activation', 'Exports')
  foreach ($Key in $Descriptor.get_Keys()) {
    if ($Key -cnotin ($Required + $Optional)) { throw "Unknown plugin descriptor field '$Key' in '$Path'." }
  }
  foreach ($Key in $Required) {
    if ($Descriptor.get_Keys() -cnotcontains $Key) { throw "Missing plugin descriptor field '$Key' in '$Path'." }
  }
  foreach ($Key in 'Id', 'Version', 'Description', 'License', 'PowerShellVersion') {
    if ($Descriptor[$Key] -isnot [string] -or [string]::IsNullOrWhiteSpace($Descriptor[$Key])) {
      throw "Plugin descriptor '$Key' must be a nonempty string in '$Path'."
    }
  }
  if ($Descriptor.Id -cnotmatch '\A[A-Za-z][A-Za-z0-9.-]*\z' -or $Descriptor.Id -cne $File.Directory.Name) {
    throw "Plugin ID does not match its directory in '$Path'."
  }
  $PackageVersion = $null
  if (![Management.Automation.SemanticVersion]::TryParse($Descriptor.Version, [ref]$PackageVersion)) {
    throw "Invalid plugin package Version in '$Path'."
  }
  $MinimumVersion = $null
  if (![version]::TryParse($Descriptor.PowerShellVersion, [ref]$MinimumVersion) -or $MinimumVersion -lt [version]'7.6') {
    throw "PowerShellVersion must be at least 7.6 in '$Path'."
  }
  foreach ($Key in 'Dependencies', 'Modules') {
    if (!$Descriptor.Contains($Key)) { continue }
    if ($Descriptor[$Key] -isnot [array]) { throw "Plugin descriptor '$Key' must be an array in '$Path'." }
    $Comparer = if ($Key -ceq 'Dependencies') { [StringComparer]::Ordinal } else { [StringComparer]::OrdinalIgnoreCase }
    $Seen = [Collections.Generic.HashSet[string]]::new($Comparer)
    foreach ($Value in $Descriptor[$Key]) {
      if ($Value -isnot [string] -or [string]::IsNullOrWhiteSpace($Value) -or !$Seen.Add($Value)) {
        throw "Plugin descriptor '$Key' requires distinct nonempty strings in '$Path'."
      }
      if ($Key -ceq 'Dependencies' -and $Value -cnotmatch '\A[A-Za-z][A-Za-z0-9.-]*\z') {
        throw "Invalid plugin dependency '$Value' in '$Path'."
      }
      if ($Key -ceq 'Modules') {
        $null = Resolve-DumplingsPluginRelativePath -Root $File.DirectoryName -RelativePath $Value
        if ([IO.Path]::GetExtension($Value) -cnotin '.psm1', '.psd1') { throw "Invalid module entry '$Value' in '$Path'." }
      }
    }
  }
  foreach ($Pair in @{ Initialize = 'Initialize.ps1'; Runtime = 'Runtime.ps1'; Defaults = 'Defaults.psd1'; ConfigSchema = 'Config.schema.json' }.GetEnumerator()) {
    if ($Descriptor.Contains($Pair.Key) -and ($Descriptor[$Pair.Key] -isnot [string] -or $Descriptor[$Pair.Key] -cne $Pair.Value)) {
      throw "Plugin descriptor '$($Pair.Key)' must name '$($Pair.Value)' in '$Path'."
    }
  }
  if ($Descriptor.Contains('Activation') -and ($Descriptor.Activation -isnot [string] -or
      $Descriptor.Activation -cnotin 'Eager', 'Lazy', 'Host')) {
    throw "Plugin descriptor 'Activation' must be Eager, Lazy, or Host in '$Path'."
  }
  if ($Descriptor.Contains('Exports')) {
    if ($Descriptor.Exports -isnot [array]) {
      throw "Plugin descriptor 'Exports' must be an array in '$Path'."
    }
    if ($Descriptor.Modules.Count -eq 0 -and $Descriptor.Exports.Count -gt 0) {
      throw "Plugin descriptor 'Exports' must be omitted or empty when 'Modules' is empty in '$Path'."
    }
    $SeenExports = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($ExportName in $Descriptor.Exports) {
      if ($ExportName -isnot [string] -or [string]::IsNullOrWhiteSpace($ExportName) -or
        $ExportName -cnotmatch '\A[A-Za-z][A-Za-z0-9_-]*\z' -or !$SeenExports.Add($ExportName)) {
        throw "Plugin descriptor 'Exports' requires distinct valid command names in '$Path'."
      }
    }
  }
  if ($Descriptor.Contains('TaskType') -and ($Descriptor.TaskType -isnot [string] -or
      $Descriptor.TaskType -cnotmatch '\A[A-Za-z][A-Za-z0-9.-]*\z' -or !$Descriptor.Contains('Initialize'))) {
    throw "TaskType requires a valid task type and an Initialize entry in '$Path'."
  }
  if (($Descriptor.Contains('Defaults') -or $Descriptor.Contains('ConfigSchema')) -and
    !$Descriptor.Contains('Runtime') -and !$Descriptor.Contains('TaskType')) {
    throw "Plugin configuration requires a Runtime or TaskType entry in '$Path'."
  }
  if ($AsLoadDeclaration) {
    $Declaration = @{
      Id = $Descriptor.Id; Requires = $Descriptor.Dependencies; Modules = $Descriptor.Modules
      Metadata = $Descriptor
      Activation = ($Descriptor['Activation'] ?? 'Eager')
    }
    foreach ($Key in 'Initialize', 'Runtime', 'Defaults', 'ConfigSchema') {
      if ($Descriptor.Contains($Key)) { $Declaration[$Key] = $Descriptor[$Key] }
    }
    return $Declaration
  }
  $Descriptor
}

function Get-DumplingsPluginOrder {
  <#
  .SYNOPSIS
    Return the dependency closure of the selected plugins in deterministic startup order.
  .DESCRIPTION
    IDs are case-sensitive. Reject missing dependencies, cycles and duplicate module names before loading code.
  #>
  param (
    [Parameter(Mandatory)][Collections.IDictionary]$Definition,
    [Parameter(Mandatory)][string[]]$Plugin
  )

  $PlannerType = 'Dumplings.Core.PluginGraphPlanner' -as [type]
  if ($null -ne $PlannerType) {
    return [Dumplings.Core.PluginGraphPlanner]::ResolveOrder($Definition, $Plugin)
  }

  # Standalone fallback when PluginLayout.psm1 is exported without Core Framework.cs.
  $Lookup = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
  foreach ($Key in $Definition.get_Keys()) { $Lookup[[string]$Key] = $Definition[$Key] }
  $Pending = [Collections.Generic.Stack[string]]::new()
  foreach ($Id in $Plugin) { $Pending.Push($Id) }
  $Closure = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  $Modules = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
  $RequiredBy = [Collections.Generic.Dictionary[string, Collections.Generic.List[string]]]::new([StringComparer]::Ordinal)
  while ($Pending.Count) {
    $Id = $Pending.Pop()
    if ($Id -cnotmatch '\A[A-Za-z][A-Za-z0-9.-]*\z' -or !$Lookup.ContainsKey($Id)) { throw "Unknown plugin '$Id'." }
    if (!$Closure.Add($Id)) { continue }
    $Entry = $Lookup[$Id]
    if ($Entry['Metadata']) {
      foreach ($Module in $Entry['Modules']) {
        $Name = [IO.Path]::GetFileNameWithoutExtension($Module)
        if (!$Modules.Add($Name)) { throw "Module name '$Name' is not unique in the selected plugin composition." }
      }
    }
    $Deps = [Collections.Generic.List[string]]::new()
    $SeenDeps = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($Required in $Entry['Requires']) {
      if (!$Lookup.ContainsKey($Required)) { throw "Plugin '$Id' requires missing plugin '$Required'." }
      if ($SeenDeps.Add($Required)) {
        $Deps.Add($Required)
        $Pending.Push($Required)
      }
    }
    $RequiredBy[$Id] = $Deps
  }

  $Dependents = [Collections.Generic.Dictionary[string, Collections.Generic.List[string]]]::new([StringComparer]::Ordinal)
  $InDegree = [Collections.Generic.Dictionary[string, int]]::new([StringComparer]::Ordinal)
  $Ready = [Collections.Generic.SortedSet[string]]::new([StringComparer]::Ordinal)
  foreach ($Id in $Closure) {
    $Dependents[$Id] = [Collections.Generic.List[string]]::new()
    $Degree = $RequiredBy[$Id].Count
    $InDegree[$Id] = $Degree
    if ($Degree -eq 0) { $null = $Ready.Add($Id) }
  }
  foreach ($Pair in $RequiredBy.GetEnumerator()) {
    foreach ($Dep in $Pair.Value) { $Dependents[$Dep].Add($Pair.Key) }
  }
  $Ordered = [Collections.Generic.List[string]]::new($Closure.Count)
  while ($Ready.Count) {
    $Current = $Ready.Min
    $null = $Ready.Remove($Current)
    $Ordered.Add($Current)
    foreach ($Child in $Dependents[$Current]) {
      $Next = $InDegree[$Child] - 1
      $InDegree[$Child] = $Next
      if ($Next -eq 0) { $null = $Ready.Add($Child) }
    }
  }
  if ($Ordered.Count -ne $Closure.Count) {
    $Blocked = [Collections.Generic.SortedSet[string]]::new([StringComparer]::Ordinal)
    foreach ($Pair in $InDegree.GetEnumerator()) {
      if ($Pair.Value -gt 0) { $null = $Blocked.Add($Pair.Key) }
    }
    throw "Plugin dependency cycle blocks: $($Blocked -join ', ')."
  }
  $Ordered.ToArray()
}

function Read-DumplingsPluginStore {
  <#
  .SYNOPSIS
    Read owner descriptors from a directory without executing plugin code.
  .PARAMETER Path
    Store root containing Plugins, or the directory containing plugin owners directly.
  .PARAMETER Plugin
    Validate this selected dependency closure. Omit to validate all included owners.
    Pass an empty array for metadata discovery without selecting implementations.
  .OUTPUTS
    Data-only Root, Plugins and Order properties. The owner descriptor remains authoritative.
  #>
  [OutputType([hashtable])]
  [CmdletBinding()]
  param([Parameter(Mandatory)][string]$Path, [AllowEmptyCollection()][string[]]$Plugin)

  $Store = Get-Item -LiteralPath $Path -ErrorAction Stop
  if ($Store -isnot [IO.DirectoryInfo]) { throw "Expected a plugin store directory: '$Path'." }
  $Root = Join-Path $Store.FullName 'Plugins'
  if (!(Test-Path -LiteralPath $Root -PathType Container)) { $Root = $Store.FullName }
  $Plugins = [Collections.Specialized.OrderedDictionary]::new([StringComparer]::Ordinal)
  foreach ($Directory in Get-ChildItem -LiteralPath $Root -Directory) {
    $Descriptor = Join-Path $Directory.FullName 'Plugin.psd1'
    if (!(Test-Path -LiteralPath $Descriptor -PathType Leaf)) { continue }
    $Definition = Read-DumplingsPluginDescriptor -Path $Descriptor -AsLoadDeclaration
    $Definition.Directory = $Directory.FullName
    $Plugins.Add($Definition.Id, $Definition)
  }
  if (!$Plugins.Count) { throw "Store '$Path' contains no plugin owner descriptors." }
  $Selection = $PSBoundParameters.ContainsKey('Plugin') ? $Plugin : @($Plugins.Keys)
  $Order = @(if ($Selection.Count) { Get-DumplingsPluginOrder -Definition $Plugins -Plugin $Selection })
  @{ Root = $Root; Plugins = $Plugins; Order = $Order }
}

function New-DumplingsPluginServiceDefinition {
  <#
  .SYNOPSIS
    Bind a staged plugin's declared commands for injection into a runspace-local plugin runtime.
  .PARAMETER Path
    Store directory. Import its selected commands first in this runspace.
  .PARAMETER Plugin
    Exact installed plugin ID. Only exports loaded from that plugin directory can be injected.
  .OUTPUTS
    A runtime definition providing a read-only command map under the plugin ID.
    The stage owns the modules and their runner hooks. Disposing the runtime releases its bindings.
  #>
  [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Creates an in-memory definition without applying it.')]
  [OutputType([hashtable])]
  [CmdletBinding()]
  param ([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][string]$Plugin)

  $layout = Read-DumplingsPluginStore -Path $Path -Plugin $Plugin
  if (!$layout.Plugins.Contains($Plugin)) { throw "Unknown staged plugin '$Plugin'." }
  $root = Join-Path $layout.Root $Plugin
  # The visible command table can hide an earlier export from a same-named module.
  $owners = @(foreach ($module in Microsoft.PowerShell.Core\Get-Module -All) {
      if (!$module.Path) { continue }
      $relative = [IO.Path]::GetRelativePath($root, $module.Path)
      if (![IO.Path]::IsPathRooted($relative) -and $relative.Split([IO.Path]::DirectorySeparatorChar)[0] -ne '..') { $module }
    })
  if ($layout.Plugins[$Plugin]['Metadata']) {
    # Discover exports from the selected implementation, not a second authored name list.
    $paths = @(foreach ($pathItem in $layout.Plugins[$Plugin].Modules) {
        $modulePath = Resolve-DumplingsPluginRelativePath -Root $root -RelativePath $pathItem
        if ([IO.Path]::GetExtension($modulePath) -ieq '.psd1') {
          $manifest = Import-PowerShellDataFile -LiteralPath $modulePath -ErrorAction Stop
          if ($manifest.RootModule) { $modulePath = Resolve-DumplingsPluginRelativePath -Root (Split-Path -Parent $modulePath) -RelativePath $manifest.RootModule }
        }
        $modulePath
      })
    $owners = @($owners | Where-Object { $_.Path -in $paths })
    $exports = @($owners | ForEach-Object { $_.ExportedFunctions.Keys } | Sort-Object -Unique)
  }
  if (!$exports) { throw "Stage plugin '$Plugin' has no imported injectable commands." }
  $commands = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::OrdinalIgnoreCase)
  foreach ($name in $exports) {
    $bindings = [Collections.Generic.Dictionary[psmoduleinfo, object]]::new()
    foreach ($owner in $owners) {
      $command = $owner.ExportedFunctions[$name]
      if (!$command) { continue }
      if ($command.Module -in $owners) {
        # Multiple exports of one definition inside this owner are not competing providers.
        $null = $bindings.TryAdd($command.Module, $command)
        continue
      }

      # A re-export can retain an external scriptblock. Resolve only the installed exporter.
      $moduleSpec = @{ ModuleName = $owner.Path; RequiredVersion = $owner.Version }
      $command = Microsoft.PowerShell.Core\Get-Command -Name $name -FullyQualifiedModule $moduleSpec -CommandType Function -ListImported -ErrorAction Ignore
      if ($command -and [object]::ReferenceEquals($command.Module, $owner)) { $null = $bindings.TryAdd($owner, $command) }
    }
    if ($bindings.Count -ne 1) { throw "Expected one imported function '$name' from '$root', found $($bindings.Count)." }
    $commands.Add($name, @($bindings.Values)[0])
  }
  $service = [Collections.ObjectModel.ReadOnlyDictionary[string, object]]::new($commands)
  @{ Id = $Plugin; Provides = @($Plugin); Apply = { param($context) $context.Provide($Plugin, $service) }.GetNewClosure() }
}

Export-ModuleMember -Function Get-DumplingsPluginOrder, Resolve-DumplingsPluginRelativePath, Read-DumplingsPluginDescriptor, Read-DumplingsPluginStore, New-DumplingsPluginServiceDefinition
