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
      if ($DumplingsImportLoadedSet.Contains($Id)) { continue }
      $Item = $DumplingsImportEntryById[$Id]
      $AddedModules = [Collections.Generic.List[Management.Automation.PSModuleInfo]]::new()
      $AddedCommandOwners = [Collections.Generic.List[string]]::new()
      $PoppedDeferredConfigs = [Collections.Generic.List[object]]::new()
      try {
        foreach ($ModulePath in $Item.Modules) {
          $PreExistingMods = [Collections.Generic.HashSet[object]]::new([Collections.Generic.ReferenceEqualityComparer]::Instance)
          foreach ($ExistingMod in (Get-Module)) { $null = $PreExistingMods.Add($ExistingMod) }
          $LoadedMods = @(Import-Module -Name $ModulePath -Global -PassThru -ErrorAction Stop)
          foreach ($LoadedMod in $LoadedMods) {
            if (-not $PreExistingMods.Contains($LoadedMod)) {
              $AddedModules.Add($LoadedMod)
              $DumplingsImportLoadedModules.Add($LoadedMod)
            }
            if ($LoadedMod.Path) {
              $DeferredApplier = $null
              if ($DumplingsImportDeferredConfigs.TryGetValue($LoadedMod.Path, [ref]$DeferredApplier)) {
                $null = $DumplingsImportDeferredConfigs.Remove($LoadedMod.Path)
                $PoppedDeferredConfigs.Add([pscustomobject]@{ Path = $LoadedMod.Path; Applier = $DeferredApplier })
                & $DeferredApplier $LoadedMod
              }
            }
            if ($Item.Metadata) {
              foreach ($CmdName in $LoadedMod.ExportedCommands.Keys) {
                if (!$DumplingsImportCommandOwners.TryAdd($CmdName, $Item.Id)) {
                  throw "Command '$CmdName' is exported by more than one selected implementation module."
                }
                $AddedCommandOwners.Add($CmdName)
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
        $null = $DumplingsImportLoadedSet.Add($Id)
      } catch {
        # Roll back loader bookkeeping for this failed plugin load so retries do not
        # hit duplicate-owner collisions or miss deferred module configuration.
        foreach ($OwnedCmd in $AddedCommandOwners) {
          $null = $DumplingsImportCommandOwners.Remove($OwnedCmd)
        }
        foreach ($DeferredEntry in $PoppedDeferredConfigs) {
          $DumplingsImportDeferredConfigs[$DeferredEntry.Path] = $DeferredEntry.Applier
        }
        for ($ModIdx = $AddedModules.Count - 1; $ModIdx -ge 0; $ModIdx--) {
          $ModToRemove = $AddedModules[$ModIdx]
          $null = $DumplingsImportLoadedModules.Remove($ModToRemove)
          try { Remove-Module -ModuleInfo $ModToRemove -Force -ErrorAction SilentlyContinue } catch { $null = $_ }
        }
        throw
      }
    }
  }.GetNewClosure()

  $DumplingsImportLazyExportCache = if ($DumplingsImportPlan -is [Collections.IDictionary]) {
    if ($DumplingsImportPlan.Contains('LazyExportCache') -and $null -ne $DumplingsImportPlan['LazyExportCache']) {
      $DumplingsImportPlan['LazyExportCache']
    } else { $null }
  } else {
    try { $DumplingsImportPlan.LazyExportCache } catch [Management.Automation.PropertyNotFoundException] { $null }
  }
  if ($null -eq $DumplingsImportLazyExportCache) {
    $DumplingsImportLazyExportCache = [Collections.Concurrent.ConcurrentDictionary[string, object]]::new($DumplingsImportPathComparer)
  }
  $DumplingsImportExtractStaticExports = {
    param([string]$ModuleFilePath)
    $CachedExport = $null
    if ($DumplingsImportLazyExportCache.TryGetValue($ModuleFilePath, [ref]$CachedExport)) {
      return $CachedExport
    }
    $Names = [Collections.Generic.List[string]]::new()
    if (-not [IO.File]::Exists($ModuleFilePath)) {
      $EmptyRes = [pscustomobject]@{ Resolved = $true; Names = $Names.ToArray() }
      $DumplingsImportLazyExportCache[$ModuleFilePath] = $EmptyRes
      return $EmptyRes
    }
    if ($ModuleFilePath.EndsWith('.psd1', [StringComparison]::OrdinalIgnoreCase)) {
      $Mf = Import-PowerShellDataFile -LiteralPath $ModuleFilePath -ErrorAction Stop
      if ((-not $Mf.ContainsKey('FunctionsToExport') -or -not $Mf.ContainsKey('AliasesToExport')) -and ($Mf.ContainsKey('RootModule') -or $Mf.ContainsKey('NestedModules'))) {
        $OmittedRes = [pscustomobject]@{ Resolved = $false; Names = @() }
        $DumplingsImportLazyExportCache[$ModuleFilePath] = $OmittedRes
        return $OmittedRes
      }
      foreach ($ExportKey in 'FunctionsToExport', 'AliasesToExport') {
        if (-not $Mf.ContainsKey($ExportKey)) { continue }
        $Val = $Mf[$ExportKey]
        if ($null -eq $Val) { continue }
        foreach ($ExportName in @($Val)) {
          if ($ExportName -isnot [string] -or $ExportName.IndexOfAny([char[]]@('*', '?', '[', ']')) -ge 0) {
            $DynRes = [pscustomobject]@{ Resolved = $false; Names = @() }
            $DumplingsImportLazyExportCache[$ModuleFilePath] = $DynRes
            return $DynRes
          }
          if ($ExportName -cmatch '^[A-Za-z][A-Za-z0-9_-]*$') {
            $Names.Add($ExportName)
          }
        }
      }
      $PsdRes = [pscustomobject]@{ Resolved = $true; Names = $Names.ToArray() }
      $DumplingsImportLazyExportCache[$ModuleFilePath] = $PsdRes
      return $PsdRes
    }

    $ParseTokens = $null
    $ParseErrors = $null
    $Ast = [Management.Automation.Language.Parser]::ParseFile($ModuleFilePath, [ref]$ParseTokens, [ref]$ParseErrors)
    if ($null -eq $Ast -or ($ParseErrors -and $ParseErrors.Count -gt 0)) {
      $ErrRes = [pscustomobject]@{ Resolved = $false; Names = @() }
      $DumplingsImportLazyExportCache[$ModuleFilePath] = $ErrRes
      return $ErrRes
    }

    $ExtractStaticStrings = {
      param($ExprAst, [Collections.Generic.List[string]]$Target, [bool]$AllowFunctionWildcard)
      if ($null -eq $ExprAst) { return $false }
      if ($ExprAst -is [Management.Automation.Language.StringConstantExpressionAst]) {
        $Text = $ExprAst.Value
        if ([string]::IsNullOrWhiteSpace($Text)) { return $false }
        if ($Text.IndexOfAny([char[]]@('*', '?', '[', ']')) -ge 0) {
          if (-not $AllowFunctionWildcard) { return $false }
          $Wild = [Management.Automation.WildcardPattern]::new($Text, [Management.Automation.WildcardOptions]::IgnoreCase)
          foreach ($Stmt in @($Ast.EndBlock.Statements)) {
            if ($Stmt -is [Management.Automation.Language.FunctionDefinitionAst] -and
              $Stmt.Name -cmatch '^[A-Za-z][A-Za-z0-9_-]*$' -and
              $Wild.IsMatch($Stmt.Name)) {
              $Target.Add($Stmt.Name)
            }
          }
          return $true
        }
        if ($Text -cmatch '^[A-Za-z][A-Za-z0-9_-]*$') { $Target.Add($Text) }
        return $true
      }
      if ($ExprAst -is [Management.Automation.Language.ArrayLiteralAst]) {
        foreach ($Elem in $ExprAst.Elements) {
          if (-not (& $ExtractStaticStrings $Elem $Target $AllowFunctionWildcard)) { return $false }
        }
        return $true
      }
      if ($ExprAst -is [Management.Automation.Language.ParenExpressionAst]) {
        $Inner = $ExprAst.Pipeline.GetPureExpression()
        if ($null -eq $Inner) { return $false }
        return (& $ExtractStaticStrings $Inner $Target $AllowFunctionWildcard)
      }
      if ($ExprAst -is [Management.Automation.Language.ArrayExpressionAst]) {
        $Stmts = @($ExprAst.SubExpression.Statements)
        if ($Stmts.Count -eq 0) { return $true }
        foreach ($Stmt in $Stmts) {
          if ($Stmt -isnot [Management.Automation.Language.PipelineAst]) { return $false }
          $Inner = $Stmt.GetPureExpression()
          if ($null -eq $Inner -or -not (& $ExtractStaticStrings $Inner $Target $AllowFunctionWildcard)) { return $false }
        }
        return $true
      }
      return $false
    }

    $ExportCalls = @($Ast.FindAll({
          param($Node)
          $Node -is [Management.Automation.Language.CommandAst] -and
          $Node.GetCommandName() -ieq 'Export-ModuleMember'
        }, $true))
    if ($ExportCalls.Count -gt 0) {
      foreach ($Call in $ExportCalls) {
        $Elems = $Call.CommandElements
        $ActiveParam = 'Function'
        for ($Idx = 1; $Idx -lt $Elems.Count; $Idx++) {
          $El = $Elems[$Idx]
          if ($El -is [Management.Automation.Language.CommandParameterAst]) {
            $PName = $El.ParameterName
            $NormalizedParam = if ('Function'.StartsWith($PName, [StringComparison]::OrdinalIgnoreCase)) { 'Function' }
            elseif ('Alias'.StartsWith($PName, [StringComparison]::OrdinalIgnoreCase)) { 'Alias' }
            elseif ('Variable'.StartsWith($PName, [StringComparison]::OrdinalIgnoreCase)) { 'Variable' }
            elseif ('Cmdlet'.StartsWith($PName, [StringComparison]::OrdinalIgnoreCase)) { 'Cmdlet' }
            else {
              $UnkRes = [pscustomobject]@{ Resolved = $false; Names = @() }
              $DumplingsImportLazyExportCache[$ModuleFilePath] = $UnkRes
              return $UnkRes
            }

            if ($null -ne $El.Argument) {
              if ($NormalizedParam -ceq 'Function' -or $NormalizedParam -ceq 'Alias') {
                if (-not (& $ExtractStaticStrings $El.Argument $Names ($NormalizedParam -ceq 'Function'))) {
                  $DynArgRes = [pscustomobject]@{ Resolved = $false; Names = @() }
                  $DumplingsImportLazyExportCache[$ModuleFilePath] = $DynArgRes
                  return $DynArgRes
                }
              }
              $ActiveParam = $null
            } else {
              $ActiveParam = $NormalizedParam
            }
            continue
          }
          if ($ActiveParam -ceq 'Function' -or $ActiveParam -ceq 'Alias') {
            if (-not (& $ExtractStaticStrings $El $Names ($ActiveParam -ceq 'Function'))) {
              $DynPosRes = [pscustomobject]@{ Resolved = $false; Names = @() }
              $DumplingsImportLazyExportCache[$ModuleFilePath] = $DynPosRes
              return $DynPosRes
            }
          }
        }
      }
      $CallRes = [pscustomobject]@{ Resolved = $true; Names = $Names.ToArray() }
      $DumplingsImportLazyExportCache[$ModuleFilePath] = $CallRes
      return $CallRes
    }

    # No Export-ModuleMember call: PowerShell exports all top-level functions in the module.
    foreach ($Stmt in @($Ast.EndBlock.Statements)) {
      if ($Stmt -is [Management.Automation.Language.FunctionDefinitionAst] -and $Stmt.Name -cmatch '^[A-Za-z][A-Za-z0-9_-]*$') {
        $Names.Add($Stmt.Name)
      }
    }
    $FnRes = [pscustomobject]@{ Resolved = $true; Names = $Names.ToArray() }
    $DumplingsImportLazyExportCache[$ModuleFilePath] = $FnRes
    return $FnRes
  }.GetNewClosure()

  $DumplingsImportLazyCommands = [Collections.Generic.Dictionary[string, string]]::new([StringComparer]::OrdinalIgnoreCase)
  foreach ($DumplingsImportEntry in $DumplingsImportFilteredEntries) {
    $DumplingsImportAct = $DumplingsImportEntry.Activation ?? 'Eager'
    if ($DumplingsImportAllowLazy -and $DumplingsImportAct -ceq 'Lazy') {
      $DumplingsImportEntryExports = [Collections.Generic.List[string]]::new()
      $DumplingsImportExportsResolved = $true
      foreach ($DumplingsImportLazyMod in $DumplingsImportEntry.Modules) {
        $DumplingsImportScan = & $DumplingsImportExtractStaticExports $DumplingsImportLazyMod
        if (-not $DumplingsImportScan.Resolved) {
          $DumplingsImportExportsResolved = $false
          break
        }
        foreach ($DumplingsImportExportName in $DumplingsImportScan.Names) {
          $DumplingsImportEntryExports.Add($DumplingsImportExportName)
        }
      }
      if ($DumplingsImportExportsResolved) {
        foreach ($DumplingsImportExportName in $DumplingsImportEntryExports) {
          $null = $DumplingsImportLazyCommands.TryAdd($DumplingsImportExportName, $DumplingsImportEntry.Id)
        }
        continue
      }
      # Dynamic or wildcard exports cannot be determined statically; load dependencies and module eagerly.
      foreach ($DumplingsImportDepId in $DumplingsImportEntry.Requires) {
        if ($DumplingsImportEntryById.ContainsKey($DumplingsImportDepId)) {
          & $DumplingsImportLoadOne $DumplingsImportDepId
        }
      }
    }
    # Load in caller scope so initializer-defined classes and functions remain visible to callers.
    if ($DumplingsImportLoadedSet.Contains($DumplingsImportEntry.Id)) { continue }
    $DumplingsImportAddedMods = [Collections.Generic.List[Management.Automation.PSModuleInfo]]::new()
    $DumplingsImportAddedOwners = [Collections.Generic.List[string]]::new()
    try {
      foreach ($DumplingsImportModule in $DumplingsImportEntry.Modules) {
        $DumplingsImportPreExistingMods = [Collections.Generic.HashSet[object]]::new([Collections.Generic.ReferenceEqualityComparer]::Instance)
        foreach ($DumplingsImportExisting in (Get-Module)) { $null = $DumplingsImportPreExistingMods.Add($DumplingsImportExisting) }
        $DumplingsImportLoadedBatch = @(Import-Module -Name $DumplingsImportModule -Global -PassThru -ErrorAction Stop)
        foreach ($DumplingsImportLoadedModule in $DumplingsImportLoadedBatch) {
          if (-not $DumplingsImportPreExistingMods.Contains($DumplingsImportLoadedModule)) {
            $DumplingsImportAddedMods.Add($DumplingsImportLoadedModule)
            $DumplingsImportLoadedModules.Add($DumplingsImportLoadedModule)
          }
          if ($DumplingsImportEntry.Metadata) {
            foreach ($DumplingsImportCommand in $DumplingsImportLoadedModule.ExportedCommands.Keys) {
              if (!$DumplingsImportCommandOwners.TryAdd($DumplingsImportCommand, $DumplingsImportEntry.Id)) {
                throw "Command '$DumplingsImportCommand' is exported by more than one selected implementation module."
              }
              $DumplingsImportAddedOwners.Add($DumplingsImportCommand)
            }
          }
        }
      }
      if ($DumplingsImportEntry.Initialize) { $null = . $DumplingsImportEntry.Initialize }
      $null = $DumplingsImportLoadedSet.Add($DumplingsImportEntry.Id)
    } catch {
      foreach ($DumplingsImportOwnedCmd in $DumplingsImportAddedOwners) {
        $null = $DumplingsImportCommandOwners.Remove($DumplingsImportOwnedCmd)
      }
      for ($DumplingsImportModIdx = $DumplingsImportAddedMods.Count - 1; $DumplingsImportModIdx -ge 0; $DumplingsImportModIdx--) {
        $DumplingsImportModToRemove = $DumplingsImportAddedMods[$DumplingsImportModIdx]
        $null = $DumplingsImportLoadedModules.Remove($DumplingsImportModToRemove)
        try { Remove-Module -ModuleInfo $DumplingsImportModToRemove -Force -ErrorAction SilentlyContinue } catch { $null = $_ }
      }
      throw
    }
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
  DumplingsImportLazyCommands, DumplingsImportLazyMod, DumplingsImportLazyExportCache, DumplingsImportExtractStaticExports,
  DumplingsImportEntryExports, DumplingsImportExportsResolved, DumplingsImportScan, DumplingsImportExportName,
  DumplingsImportDepId, DumplingsImportAddedMods, DumplingsImportAddedOwners, DumplingsImportPreExistingMods,
  DumplingsImportExisting, DumplingsImportOwnedCmd, DumplingsImportModIdx, DumplingsImportModToRemove,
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
