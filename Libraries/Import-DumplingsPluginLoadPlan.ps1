# SPDX-License-Identifier: Apache-2.0
#Requires -Version 7.6
<#
.SYNOPSIS
  Load the selected entries from Get-DumplingsPluginLoadPlan in order.
.DESCRIPTION
  Dot-source this script to keep initializer-defined classes and functions in
  the caller's scope. Modules are imported globally in the current runspace.
  A started runtime is always returned so the caller can close it in this runspace.
  When Scope is provided, the runtime's root realm ResourceScope is created as a
  child of Scope so forced shutdown also cleans up managed resources.
.PARAMETER Plan
  The entrypoint and instance-data plan returned by Get-DumplingsPluginLoadPlan.
.PARAMETER PassThru
  Return a result with Runtime, Catalog, Owners, and LoadedPlugins even without an active runtime.
.PARAMETER Scope
  Optional parent ResourceScope that owns the activated runtime's managed resources.
.PARAMETER HostServices
  Optional built-in host service definitions (dictionaries with Id, Provides, Apply) to include in the runtime.
.PARAMETER ActivationFilter
  Select which activation class to load: All (default), Worker (Eager and Lazy), or Host (Host closure only).
.PARAMETER AllowLazy
  When true (default), defer module import for Activation='Lazy' plugins until $Context.LoadModules() or $Runtime.LoadPlugin($Id) is called.
#>
[CmdletBinding()]
param(
  [Parameter(Mandatory)][Alias('Plan')]$DumplingsImportPlan,
  [Alias('PassThru')][switch]$DumplingsImportPassThru,
  [Alias('Scope')]$DumplingsImportScope,
  [Alias('HostServices')][Collections.IDictionary[]]$DumplingsImportHostServices = @(),
  [Alias('ActivationFilter')][ValidateSet('All', 'Worker', 'Host')][string]$DumplingsImportActivation = 'All',
  [Alias('AllowLazy')][bool]$DumplingsImportAllowLazy = $true,
  [Alias('SkipRuntimeIds')][string[]]$DumplingsImportSkipRuntimeIds = @()
)

try {
  $DumplingsImportCatalog = [Collections.Generic.List[Collections.IDictionary]]::new()
  $DumplingsImportRuntime = $null
  $DumplingsImportCommandOwners = [Collections.Generic.Dictionary[string, string]]::new([StringComparer]::OrdinalIgnoreCase)
  $DumplingsImportEntryById = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
  $DumplingsImportLoadedSet = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  $DumplingsImportLoadedModules = [Collections.Generic.List[Management.Automation.PSModuleInfo]]::new()
  $DumplingsImportPathComparer = if ($IsWindows) { [StringComparer]::OrdinalIgnoreCase } else { [StringComparer]::Ordinal }
  $DumplingsImportDeferredConfigs = [Collections.Generic.Dictionary[string, scriptblock]]::new($DumplingsImportPathComparer)
  $DumplingsImportDeferredOwners = [Collections.Generic.Dictionary[string, string]]::new($DumplingsImportPathComparer)
  foreach ($DumplingsImportEntry in $DumplingsImportPlan.Entries) {
    $DumplingsImportEntryById[$DumplingsImportEntry.Id] = $DumplingsImportEntry
  }

  # Compute the filtered subset of entries for the requested activation mode.
  # Standalone All imports without HostServices skip coordinator-only Activation='Host' plugins.
  $DumplingsImportEffectiveActivation = if ($DumplingsImportActivation -ceq 'All' -and $DumplingsImportHostServices.Count -eq 0) {
    'Worker'
  } else {
    $DumplingsImportActivation
  }
  $DumplingsImportSelectedIds = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  if ($DumplingsImportEffectiveActivation -ceq 'All') {
    foreach ($DumplingsImportEntry in $DumplingsImportPlan.Entries) { $null = $DumplingsImportSelectedIds.Add($DumplingsImportEntry.Id) }
  } else {
    $DumplingsImportQueue = [Collections.Generic.Queue[string]]::new()
    foreach ($DumplingsImportEntry in $DumplingsImportPlan.Entries) {
      $DumplingsImportAct = $DumplingsImportEntry.Activation ?? 'Eager'
      $DumplingsImportInclude = if ($DumplingsImportEffectiveActivation -ceq 'Host') { $DumplingsImportAct -ceq 'Host' } else { $DumplingsImportAct -cne 'Host' }
      if ($DumplingsImportInclude -and $DumplingsImportSelectedIds.Add($DumplingsImportEntry.Id)) {
        $DumplingsImportQueue.Enqueue($DumplingsImportEntry.Id)
      }
    }
    while ($DumplingsImportQueue.Count -gt 0) {
      $DumplingsImportCurr = $DumplingsImportEntryById[$DumplingsImportQueue.Dequeue()]
      foreach ($DumplingsImportDep in $DumplingsImportCurr.Requires) {
        if ($DumplingsImportEntryById.ContainsKey($DumplingsImportDep) -and $DumplingsImportSelectedIds.Add($DumplingsImportDep)) {
          $DumplingsImportQueue.Enqueue($DumplingsImportDep)
        }
      }
    }
  }

  $DumplingsImportFilteredEntries = @(foreach ($DumplingsImportEntry in $DumplingsImportPlan.Entries) {
      if ($DumplingsImportSelectedIds.Contains($DumplingsImportEntry.Id)) { $DumplingsImportEntry }
    })

  # Helper closure for importing one plugin's modules (and any unloaded dependencies) on demand or eagerly.
  $DumplingsImportCoreLibraries = $PSScriptRoot
  $DumplingsImportLoadOne = {
    param([string]$TargetId)
    if ($DumplingsImportLoadedSet.Contains($TargetId)) { return }
    if (!$DumplingsImportEntryById.ContainsKey($TargetId)) { throw "Cannot lazy-load unknown plugin '$TargetId'." }
    $Stack = [Collections.Generic.List[string]]::new()
    $Visiting = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $Collect = {
      param([string]$Id)
      if ($DumplingsImportLoadedSet.Contains($Id) -or !$Visiting.Add($Id)) { return }
      $Item = $DumplingsImportEntryById[$Id]
      foreach ($Dep in $Item.Requires) {
        if ($DumplingsImportEntryById.ContainsKey($Dep)) { & $Collect $Dep }
      }
      $Stack.Add($Id)
    }
    & $Collect $TargetId
    foreach ($Id in $Stack) {
      if (!$DumplingsImportLoadedSet.Add($Id)) { continue }
      $Item = $DumplingsImportEntryById[$Id]
      foreach ($ModulePath in $Item.Modules) {
        $LoadedMods = @(Import-Module -Name $ModulePath -Global -PassThru -ErrorAction Stop)
        foreach ($LoadedMod in $LoadedMods) {
          $DumplingsImportLoadedModules.Add($LoadedMod)
          if ($LoadedMod.Path) {
            $DeferredApplier = $null
            if ($DumplingsImportDeferredConfigs.TryGetValue($LoadedMod.Path, [ref]$DeferredApplier)) {
              $null = $DumplingsImportDeferredConfigs.Remove($LoadedMod.Path)
              & $DeferredApplier $LoadedMod
            }
          }
          if ($Item.Metadata) {
            foreach ($CmdName in $LoadedMod.ExportedCommands.Keys) {
              if (!$DumplingsImportCommandOwners.TryAdd($CmdName, $Item.Id)) {
                throw "Command '$CmdName' is exported by more than one selected implementation module."
              }
            }
          }
        }
      }
      if ($Item.Initialize) {
        $TaskProvPath = [IO.Path]::GetFullPath((Join-Path $DumplingsImportCoreLibraries 'TaskProviders.psm1'))
        if (Get-Module -All | Where-Object Path -EQ $TaskProvPath) {
          Import-Module -Name $TaskProvPath -Scope Local -ErrorAction SilentlyContinue
        }
        $null = . $Item.Initialize
      }
    }
  }.GetNewClosure()

  $DumplingsImportLazyCommands = [Collections.Generic.Dictionary[string, string]]::new([StringComparer]::OrdinalIgnoreCase)
  foreach ($DumplingsImportEntry in $DumplingsImportFilteredEntries) {
    $DumplingsImportAct = $DumplingsImportEntry.Activation ?? 'Eager'
    if ($DumplingsImportAllowLazy -and $DumplingsImportAct -ceq 'Lazy') {
      foreach ($DumplingsImportLazyMod in $DumplingsImportEntry.Modules) {
        if (-not [IO.File]::Exists($DumplingsImportLazyMod)) { continue }
        if ($DumplingsImportLazyMod.EndsWith('.psd1', [StringComparison]::OrdinalIgnoreCase)) {
          $DumplingsImportLazyMf = Import-PowerShellDataFile -LiteralPath $DumplingsImportLazyMod -ErrorAction Stop
          foreach ($DumplingsImportExportKey in 'FunctionsToExport', 'AliasesToExport') {
            if ($DumplingsImportLazyMf.ContainsKey($DumplingsImportExportKey)) {
              foreach ($DumplingsImportExportName in @($DumplingsImportLazyMf[$DumplingsImportExportKey])) {
                if ($DumplingsImportExportName -is [string] -and $DumplingsImportExportName -cmatch '^[A-Za-z][A-Za-z0-9_-]*$') {
                  $null = $DumplingsImportLazyCommands.TryAdd($DumplingsImportExportName, $DumplingsImportEntry.Id)
                }
              }
            }
          }
          continue
        }
        $DumplingsImportLazyText = [IO.File]::ReadAllText($DumplingsImportLazyMod)
        $DumplingsImportExportIdx = $DumplingsImportLazyText.IndexOf('Export-ModuleMember', [StringComparison]::OrdinalIgnoreCase)
        if ($DumplingsImportExportIdx -ge 0) {
          $DumplingsImportExportSlice = $DumplingsImportLazyText.Substring($DumplingsImportExportIdx)
          foreach ($DumplingsImportMatch in [regex]::Matches($DumplingsImportExportSlice, '(?ms)^\s*Export-ModuleMember\b(?:[^;\r\n(]|\([^)]*\)|`\r?\n)*')) {
            $DumplingsImportStmt = $DumplingsImportMatch.Value
            foreach ($DumplingsImportFlag in 'Function', 'Alias') {
              $DumplingsImportFm = [regex]::Match($DumplingsImportStmt, "(?ms)-$DumplingsImportFlag\s+(?<Val>@?\([^)]*\)|.+?)(?=\s+-(?:Function|Alias|Variable|Cmdlet)\b|$)")
              if ($DumplingsImportFm.Success) {
                $DumplingsImportRaw = $DumplingsImportFm.Groups['Val'].Value -replace '`', ''
                foreach ($DumplingsImportTok in ($DumplingsImportRaw -split '[,\s@()\r\n]+')) {
                  $DumplingsImportClean = $DumplingsImportTok.Trim("'", '"')
                  if ($DumplingsImportClean -cmatch '^[A-Za-z][A-Za-z0-9_-]*$') {
                    $null = $DumplingsImportLazyCommands.TryAdd($DumplingsImportClean, $DumplingsImportEntry.Id)
                  }
                }
              }
            }
          }
        } else {
          foreach ($DumplingsImportFnMatch in [regex]::Matches($DumplingsImportLazyText, '(?m)^function\s+([A-Za-z][A-Za-z0-9_-]*)\b')) {
            $null = $DumplingsImportLazyCommands.TryAdd($DumplingsImportFnMatch.Groups[1].Value, $DumplingsImportEntry.Id)
          }
        }
      }
      continue
    }
    # Load in caller scope so initializer-defined classes and functions remain visible to callers.
    if (!$DumplingsImportLoadedSet.Add($DumplingsImportEntry.Id)) { continue }
    foreach ($DumplingsImportModule in $DumplingsImportEntry.Modules) {
      $DumplingsImportLoadedBatch = @(Import-Module -Name $DumplingsImportModule -Global -PassThru -ErrorAction Stop)
      foreach ($DumplingsImportLoadedModule in $DumplingsImportLoadedBatch) {
        $DumplingsImportLoadedModules.Add($DumplingsImportLoadedModule)
        if ($DumplingsImportEntry.Metadata) {
          foreach ($DumplingsImportCommand in $DumplingsImportLoadedModule.ExportedCommands.Keys) {
            if (!$DumplingsImportCommandOwners.TryAdd($DumplingsImportCommand, $DumplingsImportEntry.Id)) {
              throw "Command '$DumplingsImportCommand' is exported by more than one selected implementation module."
            }
          }
        }
      }
    }
    if ($DumplingsImportEntry.Initialize) { $null = . $DumplingsImportEntry.Initialize }
  }

  $DumplingsImportSkipSet = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  foreach ($DumplingsImportSkipId in $DumplingsImportSkipRuntimeIds) {
    if (-not [string]::IsNullOrWhiteSpace($DumplingsImportSkipId)) { $null = $DumplingsImportSkipSet.Add($DumplingsImportSkipId) }
  }
  $DumplingsImportOwners = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
  $DumplingsImportHasRuntime = $DumplingsImportHostServices.Count -gt 0 -or
  $DumplingsImportFilteredEntries.Where({ ($_.Runtime -or $_.TaskType) -and -not $DumplingsImportSkipSet.Contains($_.Id) }, 'First').Count -gt 0

  if ($DumplingsImportHasRuntime) {
    if (-not (Get-Command 'PluginPreset\Read-DumplingsPluginPreset' -ErrorAction SilentlyContinue)) {
      Import-Module -Name (Join-Path $PSScriptRoot 'PluginPreset.psm1') -Global -ErrorAction Stop
    }
    if (-not (Get-Command 'PluginRuntime\Start-DumplingsPluginRuntime' -ErrorAction SilentlyContinue)) {
      Import-Module -Name (Join-Path $PSScriptRoot 'PluginRuntime.psm1') -Global -ErrorAction Stop
    }
    foreach ($DumplingsImportEntry in $DumplingsImportFilteredEntries) {
      if ((!$DumplingsImportEntry.Runtime -and !$DumplingsImportEntry.TaskType) -or $DumplingsImportSkipSet.Contains($DumplingsImportEntry.Id)) { continue }
      $DumplingsImportIsDeferredLazy = $DumplingsImportAllowLazy -and
      ($DumplingsImportEntry.Activation ?? 'Eager') -ceq 'Lazy' -and
      -not $DumplingsImportLoadedSet.Contains($DumplingsImportEntry.Id)
      $DumplingsImportPrevLazyCtx = $null
      if ($DumplingsImportIsDeferredLazy -and $DumplingsImportEntry.Modules.Count -gt 0) {
        $DumplingsImportAllowedMods = [Collections.Generic.HashSet[string]]::new($DumplingsImportPathComparer)
        foreach ($DumplingsImportModPath in $DumplingsImportEntry.Modules) {
          $null = $DumplingsImportAllowedMods.Add([IO.Path]::GetFullPath($DumplingsImportModPath))
        }
        $DumplingsImportPrevLazyCtx = PluginRuntime\Set-DumplingsLazyModuleConfigContext @{
          AllowedModules   = $DumplingsImportAllowedMods
          DeferredHandlers = $DumplingsImportDeferredConfigs
          ActiveOwners     = $DumplingsImportDeferredOwners
        }
      }
      try {
        $DumplingsImportDefinitions = @(if ($DumplingsImportEntry.Runtime) { & $DumplingsImportEntry.Runtime } else { @{} })
      } finally {
        if ($DumplingsImportIsDeferredLazy -and $DumplingsImportEntry.Modules.Count -gt 0) {
          $null = PluginRuntime\Set-DumplingsLazyModuleConfigContext $DumplingsImportPrevLazyCtx
        }
      }
      if ($DumplingsImportDefinitions.Count -ne 1 -or $DumplingsImportDefinitions[0] -isnot [Collections.IDictionary]) {
        throw "Plugin '$($DumplingsImportEntry.Id)' must return exactly one runtime definition."
      }
      $DumplingsImportDefinition = $DumplingsImportDefinitions[0]
      if ($DumplingsImportEntry.TaskType -and @($DumplingsImportDefinition.get_Keys() | Where-Object { $_ -cnotin 'Requires', 'Apply' }).Count) {
        throw "Task-provider runtime '$($DumplingsImportEntry.Id)' may declare only Requires and Apply."
      }
      if ($DumplingsImportEntry.Metadata) {
        # The descriptor owns identity and defaults; factories only define service behavior.
        foreach ($DumplingsImportKey in $DumplingsImportDefinition.get_Keys()) {
          if ($DumplingsImportKey -cnotin 'Provides', 'Requires', 'Apply') {
            throw "Unknown runtime definition member '$DumplingsImportKey' for plugin '$($DumplingsImportEntry.Id)'."
          }
        }
        $DumplingsImportDefaults = if ($DumplingsImportEntry.Defaults) {
          if ($null -ne $DumplingsImportEntry.DefaultsData) {
            [Dumplings.Core.CoreDataHelper]::CopyConfiguration($DumplingsImportEntry.DefaultsData)
          } else {
            Import-PowerShellDataFile -LiteralPath $DumplingsImportEntry.Defaults -ErrorAction Stop
          }
        } else { @{} }
        $DumplingsImportDefinition = @{
          Id       = $DumplingsImportEntry.Id
          Config   = $DumplingsImportDefaults
          Provides = ($DumplingsImportDefinition['Provides'] ?? @())
          Requires = ($DumplingsImportDefinition['Requires'] ?? @{})
          Apply    = if ($DumplingsImportEntry.TaskType) { $DumplingsImportDefinition['Apply'] ?? {} } else { $DumplingsImportDefinition['Apply'] }
        }
      }
      $DumplingsImportCatalog.Add($DumplingsImportDefinition)
      $DumplingsImportOwners.Add($DumplingsImportEntry.Id, $DumplingsImportEntry)
    }

    # Filter instances to those whose owner is in the active filtered entry set.
    $DumplingsImportActiveInstances = [Collections.Specialized.OrderedDictionary]::new([StringComparer]::Ordinal)
    foreach ($DumplingsImportInstId in $DumplingsImportPlan.Instances.get_Keys()) {
      $DumplingsImportInstSpec = $DumplingsImportPlan.Instances[$DumplingsImportInstId]
      if ($DumplingsImportOwners.ContainsKey($DumplingsImportInstSpec.Owner)) {
        $DumplingsImportActiveInstances.Add($DumplingsImportInstId, $DumplingsImportInstSpec)
      }
    }

    $DumplingsImportGroups = $DumplingsImportPlan.Groups
    $DumplingsImportRows = PluginPreset\ConvertTo-DumplingsPresetRows -Instances $DumplingsImportActiveInstances `
      -Owners $DumplingsImportOwners -Groups $DumplingsImportGroups
    $DumplingsImportDefinitions = @(PluginPreset\Read-DumplingsPluginPreset -Document $DumplingsImportRows -Catalog $DumplingsImportCatalog.ToArray())

    # Validate fully resolved instance configuration before any Apply callback can acquire resources.
    foreach ($DumplingsImportDefinition in $DumplingsImportDefinitions) {
      $DumplingsImportOwner = $DumplingsImportActiveInstances[$DumplingsImportDefinition.Id].Owner
      $DumplingsImportSchema = $DumplingsImportOwners[$DumplingsImportOwner].ConfigSchema
      if ($DumplingsImportSchema) {
        PluginPreset\Test-DumplingsPluginInstanceConfiguration -Id $DumplingsImportDefinition.Id -Config $DumplingsImportDefinition.Config -Schema $DumplingsImportSchema
      }
    }

    $DumplingsImportAllDefinitions = @($DumplingsImportHostServices) + @($DumplingsImportDefinitions)
    if ($DumplingsImportAllDefinitions.Count) {
      $DumplingsImportStartParams = @{
        Plugin       = $DumplingsImportAllDefinitions
        ModuleLoader = $DumplingsImportLoadOne
        Confirm      = $false
      }
      if ($null -ne $DumplingsImportScope) { $DumplingsImportStartParams['Scope'] = $DumplingsImportScope }
      $DumplingsImportRuntime = PluginRuntime\Start-DumplingsPluginRuntime @DumplingsImportStartParams
    }
  }

  if ($DumplingsImportPassThru -or $DumplingsImportRuntime) {
    [pscustomobject]@{
      Runtime       = $DumplingsImportRuntime
      Catalog       = $DumplingsImportCatalog.ToArray()
      Owners        = $DumplingsImportOwners
      LoadedPlugins = $DumplingsImportLoadedSet
      LoadedModules = $DumplingsImportLoadedModules
      LoadPlugin    = $DumplingsImportLoadOne
      LazyCommands  = $DumplingsImportLazyCommands
    }
  }
} finally {
  # The loader itself must not leave temporary variables in the caller's scope.
  Remove-Variable -Name DumplingsImportPlan, DumplingsImportPassThru, DumplingsImportScope,
  DumplingsImportHostServices, DumplingsImportActivation, DumplingsImportAllowLazy, DumplingsImportSkipRuntimeIds, DumplingsImportSkipSet,
  DumplingsImportEntry, DumplingsImportEntryById, DumplingsImportLoadedSet, DumplingsImportLoadedModules,
  DumplingsImportPathComparer, DumplingsImportDeferredConfigs, DumplingsImportDeferredOwners,
  DumplingsImportLazyCommands, DumplingsImportLazyMod, DumplingsImportLazyMf, DumplingsImportExportKey,
  DumplingsImportExportName, DumplingsImportLazyText, DumplingsImportExportIdx, DumplingsImportExportSlice,
  DumplingsImportMatch, DumplingsImportStmt, DumplingsImportFlag, DumplingsImportFm, DumplingsImportRaw,
  DumplingsImportTok, DumplingsImportClean, DumplingsImportFnMatch,
  DumplingsImportEffectiveActivation, DumplingsImportIsDeferredLazy, DumplingsImportPrevLazyCtx,
  DumplingsImportAllowedMods, DumplingsImportModPath,
  DumplingsImportSelectedIds, DumplingsImportQueue, DumplingsImportAct, DumplingsImportInclude,
  DumplingsImportCurr, DumplingsImportDep, DumplingsImportFilteredEntries, DumplingsImportCoreLibraries, DumplingsImportLoadOne,
  DumplingsImportModule, DumplingsImportDefinitions, DumplingsImportCatalog, DumplingsImportOwners,
  DumplingsImportHasRuntime, DumplingsImportActiveInstances, DumplingsImportInstId, DumplingsImportInstSpec,
  DumplingsImportGroups, DumplingsImportRows, DumplingsImportAllDefinitions, DumplingsImportStartParams,
  DumplingsImportDefinition, DumplingsImportKey, DumplingsImportDefaults, DumplingsImportOwner,
  DumplingsImportCommandOwners, DumplingsImportLoadedBatch, DumplingsImportLoadedModule, DumplingsImportCommand,
  DumplingsImportSchema, DumplingsImportRuntime -Scope Local -ErrorAction SilentlyContinue
}
