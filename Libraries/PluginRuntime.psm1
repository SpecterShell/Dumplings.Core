# SPDX-License-Identifier: Apache-2.0
#Requires -Version 7.6

Import-Module (Join-Path $PSScriptRoot 'Framework.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'Completion.psm1') -Scope Local -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'Execution.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'PluginLayout.psm1') -ErrorAction Stop

[NoRunspaceAffinity()]
class DumplingsPluginContext {
  [string]$Id
  [string]$OwnerId
  [Collections.ObjectModel.ReadOnlyDictionary[string, object]]$Services
  [string]$ConfigDirectory
  [Collections.IDictionary]$ConfigOrigins
  [bool]$IsTaskScope
  [IDisposable]$Scope
  [Collections.IDictionary]$Items
  [object]$Fiber
  [object]$Realm
  hidden [guid]$Owner = [runspace]::DefaultRunspace.InstanceId

  DumplingsPluginContext([object]$Fiber, [object]$Realm) {
    $this.Fiber = $Fiber
    $this.Realm = $Realm
    $this.Id = $Fiber.Id
    $this.OwnerId = $Fiber.OwnerId
    $this.Services = $Fiber.Services
    $this.Scope = $Fiber.Scope
    $this.Items = $Fiber.Items
    $Fiber.WrapperContext = $this
  }

  hidden [void] AssertApplying() {
    if ([runspace]::DefaultRunspace.InstanceId -ne $this.Owner -or -not $this.Fiber.IsApplying) {
      throw "Plugin '$($this.Id)' can only register services, hooks and effects inside its Apply callback."
    }
  }

  hidden static [Collections.ObjectModel.Collection[psobject]] InvokeCallback([scriptblock]$Callback, [object[]]$Arguments) {
    # Module-bound scriptblocks do not necessarily inherit the invoker's preferences.
    $Variables = [Collections.Generic.List[psvariable]]::new()
    $Variables.Add([psvariable]::new('ErrorActionPreference', [System.Management.Automation.ActionPreference]::Stop))
    return $Callback.InvokeWithContext($null, $Variables, $Arguments)
  }

  hidden static [object] GetResult([Collections.ObjectModel.Collection[psobject]]$Output) {
    if ($Output.Count -gt 1) { throw 'A result-bearing hook or terminal must emit at most one result.' }
    if ($Output.Count) { return $Output[0] }
    return $null
  }

  hidden [object] InvokeHook([string]$Name, [scriptblock]$Callback, [object[]]$Arguments, [bool]$Notify) {
    try {
      $Output = [DumplingsPluginContext]::InvokeCallback($Callback, $Arguments)
      if ($Notify) { return $null }
      return [DumplingsPluginContext]::GetResult($Output)
    } catch {
      throw [InvalidOperationException]::new("Plugin '$($this.Id)' hook '$Name' failed: $($_.Exception.Message)", $_.Exception)
    }
  }

  [void] Provide([string]$Capability, [object]$Implementation) {
    $this.AssertApplying()
    $this.Fiber.Provide($Capability, $Implementation)
  }

  [string] GetConfigDirectory([string]$Pointer) {
    return $this.Fiber.GetConfigDirectory($Pointer)
  }

  [void] On([string]$Name, [scriptblock]$Handler) {
    $this.AssertApplying()
    $this.Fiber.RegisterHook($Name, $Handler)
  }

  [void] OnAsync([string]$Name, [object]$Handler) {
    $this.AssertApplying()
    # Resolve after the managed assembly loads, and check without argument conversion.
    $HandlerType = 'Dumplings.Core.IAsyncPluginHookHandler' -as [type]
    if ([string]::IsNullOrWhiteSpace($Name) -or $Handler -isnot $HandlerType -or
      $Handler.GetType().Assembly.IsDefined([System.Management.Automation.DynamicClassImplementationAssemblyAttribute], $false)) {
      throw 'An async hook requires a name and a managed IAsyncPluginHookHandler.'
    }
    $this.Fiber.RegisterAsyncHook($Name, $Handler)
  }

  [void] Effect([scriptblock]$Setup) {
    $this.AssertApplying()
    $Result = [DumplingsPluginContext]::InvokeCallback($Setup, (, $this))
    if ($Result.Count -ne 1 -or $Result[0] -isnot [scriptblock]) {
      throw "Plugin '$($this.Id)' effect must return one undo scriptblock."
    }
    $this.Fiber.AddEffectUndo($Result[0])
  }

  [void] Emit([string]$Name, [object]$Payload) {
    if ($null -eq $this.Realm) { throw [ObjectDisposedException]::new('Plugin runtime') }
    Invoke-DumplingsPluginHook -Runtime $this.Realm -Name $Name -Context $Payload -Mode Notify
  }

  [object] Bail([string]$Name, [object]$Payload) {
    if ($null -eq $this.Realm) { throw [ObjectDisposedException]::new('Plugin runtime') }
    return (Invoke-DumplingsPluginHook -Runtime $this.Realm -Name $Name -Context $Payload -Mode Bail)
  }

  [object] Waterfall([string]$Name, [object]$Payload, [scriptblock]$Terminal) {
    if ($null -eq $this.Realm) { throw [ObjectDisposedException]::new('Plugin runtime') }
    return (Invoke-DumplingsPluginHook -Runtime $this.Realm -Name $Name -Context $Payload -Mode Waterfall -Terminal $Terminal)
  }

  [object] Resolve([string]$Capability) {
    return $this.Resolve($Capability, '')
  }

  [object] Resolve([string]$Capability, [string]$ProviderId) {
    if ($null -eq $this.Realm) { throw [ObjectDisposedException]::new('Plugin runtime') }
    return $this.Realm.Resolve($Capability, $ProviderId)
  }

  [void] LoadModules() {
    if ($null -eq $this.Realm) { throw [ObjectDisposedException]::new('Plugin runtime') }
    $TargetOwner = if ($this.OwnerId) { $this.OwnerId } else { $this.Id }
    $this.Realm.LoadPlugin($TargetOwner)
  }

  hidden [void] DetachRuntime() {
    $this.Realm = $null
    $this.ConfigOrigins = $null
  }
}

[NoRunspaceAffinity()]
class DumplingsPluginRuntime : IDisposable {
  [string]$Name
  [IDisposable]$Registry
  [IDisposable]$Scope
  [object]$Realm
  [object]$Parent
  hidden [guid]$Owner = [runspace]::DefaultRunspace.InstanceId
  hidden [bool]$Disposed
  hidden [Collections.Specialized.OrderedDictionary]$Groups
  hidden [Collections.Generic.List[DumplingsPluginContext]]$Contexts = [Collections.Generic.List[DumplingsPluginContext]]::new()
  hidden [scriptblock]$ModuleLoader
  hidden [Collections.Generic.List[scriptblock]]$DisposeCallbacks = [Collections.Generic.List[scriptblock]]::new()

  DumplingsPluginRuntime([object]$Realm, [object]$Parent) {
    $this.Realm = $Realm
    $this.Name = $Realm.Name
    $this.Registry = $Realm.Registry
    $this.Scope = $Realm.Scope
    $this.Parent = $Parent
  }

  hidden [void] AssertOwner() {
    if ([runspace]::DefaultRunspace.InstanceId -ne $this.Owner) { throw 'Use the plugin runtime from its creating runspace.' }
  }

  hidden [void] AssertOpen() {
    $this.AssertOwner()
    if ($this.Disposed -or $this.Realm.IsDisposed) { throw [ObjectDisposedException]::new('Plugin runtime') }
  }

  [DumplingsPluginRuntime] GetGroup([string]$Name) {
    $this.AssertOpen()
    if ($null -eq $this.Groups -or !$this.Groups.Contains($Name)) { throw "Unknown plugin group '$Name'." }
    return $this.Groups[$Name]
  }

  [string[]] GetGroupNames() {
    $this.AssertOpen()
    if ($null -eq $this.Groups) { return @() }
    $Names = [string[]]::new($this.Groups.Count)
    $i = 0
    foreach ($Key in $this.Groups.get_Keys()) { $Names[$i++] = [string]$Key }
    return $Names
  }

  [object] GetServices([string]$Id) {
    $this.AssertOpen()
    $Fiber = $null
    if ($this.Realm.TryGetFiber($Id, [ref]$Fiber)) { return $Fiber.Services }
    throw "Unknown plugin instance '$Id'."
  }

  [DumplingsPluginContext] GetFiber([string]$Id) {
    $this.AssertOpen()
    $Fiber = $null
    if ($this.Realm.TryGetFiber($Id, [ref]$Fiber)) { return $Fiber.WrapperContext }
    throw "Unknown plugin instance '$Id'."
  }

  [object] Resolve([string]$Capability) {
    return $this.Resolve($Capability, '')
  }

  [object] Resolve([string]$Capability, [string]$ProviderId) {
    $this.AssertOpen()
    return $this.Realm.ResolveHierarchical($Capability, $ProviderId)
  }

  [void] LoadPlugin([string]$PluginId) {
    $this.AssertOpen()
    $Current = $this
    while ($null -ne $Current) {
      if ($null -ne $Current.ModuleLoader) {
        $null = & $Current.ModuleLoader $PluginId
        return
      }
      $Current = $Current.Parent
    }
    throw "Plugin runtime '$($this.Name)' has no lazy module loader configured for '$PluginId'."
  }

  [DumplingsPluginRuntime] CreateChild([Collections.IDictionary[]]$Plugin, [string]$Name, [string[]]$Isolate, [string[]]$HideParentId) {
    $this.AssertOpen()
    $Params = @{
      Plugin  = $Plugin
      Parent  = $this
      Scope   = $this.Scope
      Name    = if ([string]::IsNullOrWhiteSpace($Name)) { 'child' } else { $Name }
      Confirm = $false
    }
    if ($null -ne $Isolate) { $Params['Isolate'] = $Isolate }
    if ($HideParentId) { $Params['HideParentId'] = $HideParentId }
    return (Start-DumplingsPluginRuntime @Params)
  }

  hidden [void] DetachAllContexts() {
    if ($null -ne $this.Groups) {
      foreach ($Child in $this.Groups.get_Values()) { $Child.DetachAllContexts() }
      $this.Groups.Clear()
    }
    foreach ($Ctx in $this.Contexts) { $Ctx.DetachRuntime() }
    $this.Contexts.Clear()
  }

  [void] OnDispose([scriptblock]$Callback) {
    $this.AssertOpen()
    if ($null -eq $Callback) { throw [ArgumentNullException]::new('Callback') }
    $this.DisposeCallbacks.Add($Callback)
  }

  [void] Dispose() {
    $this.AssertOwner()
    if ($this.Disposed) { return }
    $this.Disposed = $true
    $ParentRuntime = $this.Parent
    $this.Parent = $null
    if ($null -ne $ParentRuntime -and !$ParentRuntime.Disposed -and $null -ne $ParentRuntime.Groups -and $ParentRuntime.Groups.Contains($this.Name)) {
      if ([object]::ReferenceEquals($ParentRuntime.Groups[$this.Name], $this)) {
        $ParentRuntime.Groups.Remove($this.Name)
      }
    }
    $UndoAction = [Action[object, object]] {
      param($Context, $Undo)
      $null = [DumplingsPluginContext]::InvokeCallback([scriptblock]$Undo, (, $Context))
    }
    try {
      $this.Realm.Close($UndoAction)
    } finally {
      $this.DetachAllContexts()
      $this.ModuleLoader = $null
      for ($i = $this.DisposeCallbacks.Count - 1; $i -ge 0; $i--) {
        try { & $this.DisposeCallbacks[$i] } catch { $null = $_ }
      }
      $this.DisposeCallbacks.Clear()
    }
  }
}

[NoRunspaceAffinity()]
class DumplingsPluginNext {
  hidden [DumplingsPluginRuntime]$Runtime
  hidden [object[]]$Steps
  hidden [string]$Name
  hidden [object]$Payload
  hidden [scriptblock]$Terminal
  hidden [int]$Index
  hidden [bool]$Called

  DumplingsPluginNext([DumplingsPluginRuntime]$Runtime, [object[]]$Steps, [string]$Name, [object]$Payload, [scriptblock]$Terminal, [int]$Index) {
    $this.Runtime = $Runtime
    $this.Steps = $Steps
    $this.Name = $Name
    $this.Payload = $Payload
    $this.Terminal = $Terminal
    $this.Index = $Index
  }

  [object] Invoke() {
    if ($null -eq $this.Runtime) { throw 'next() cannot be called after its hook returns.' }
    $this.Runtime.AssertOwner()
    if ($this.Called) { throw 'next() called multiple times.' }
    $this.Called = $true
    if ($this.Index -eq $this.Steps.Length) {
      try {
        $Output = [DumplingsPluginContext]::InvokeCallback($this.Terminal, (, $this.Payload))
        return [DumplingsPluginContext]::GetResult($Output)
      } catch {
        throw [InvalidOperationException]::new("Plugin hook '$($this.Name)' terminal failed: $($_.Exception.Message)", $_.Exception)
      }
    }
    $Step = $this.Steps[$this.Index]
    $Context = $Step.Fiber.WrapperContext
    $Next = [DumplingsPluginNext]::new($this.Runtime, $this.Steps, $this.Name, $this.Payload, $this.Terminal, $this.Index + 1)
    try { return $Context.InvokeHook($this.Name, [scriptblock]$Step.Handler, @($this.Payload, $Context, $Next), $false) }
    finally { $Next.Close() }
  }

  hidden [void] Close() {
    $this.Runtime = $null
    $this.Steps = $null
    $this.Payload = $null
    $this.Terminal = $null
  }
}

function Get-InheritedCapabilityMap {
  <# Collect visible providers from parent plans and/or live parent realms, respecting isolate and hidden IDs. #>
  [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', 'HiddenIds', Justification = 'Captured by local closure $AddProvider.')]
  param (
    $ParentRealm,
    [Collections.IDictionary]$ParentPlan,
    [Collections.Generic.HashSet[string]]$HiddenIds,
    [bool]$IsolateAll,
    [Collections.Generic.HashSet[string]]$IsolatedSet
  )

  $InheritedById = [Collections.Generic.Dictionary[string, Collections.Generic.HashSet[string]]]::new([StringComparer]::Ordinal)
  $InheritedByCapability = [Collections.Generic.Dictionary[string, Collections.Generic.List[string]]]::new([StringComparer]::Ordinal)
  if ($IsolateAll) {
    return @{ ById = $InheritedById; ByCapability = $InheritedByCapability }
  }

  $AddProvider = {
    param([string]$ProviderId, [Collections.IEnumerable]$Capabilities)
    if ($null -ne $HiddenIds -and $HiddenIds.Contains($ProviderId)) { return }
    if ($InheritedById.ContainsKey($ProviderId)) { return }
    $Visible = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($Cap in $Capabilities) {
      if ($null -ne $IsolatedSet -and $IsolatedSet.Contains($Cap)) { continue }
      $null = $Visible.Add($Cap)
      if (!$InheritedByCapability.ContainsKey($Cap)) {
        $InheritedByCapability.Add($Cap, [Collections.Generic.List[string]]::new())
      }
      $InheritedByCapability[$Cap].Add($ProviderId)
    }
    if ($Visible.Count -gt 0) { $InheritedById.Add($ProviderId, $Visible) }
  }

  # Parent plan (within the same batch activation, e.g. root -> selective child group -> nested group).
  $CursorPlan = $ParentPlan
  while ($null -ne $CursorPlan) {
    foreach ($Pair in $CursorPlan.Definition.GetEnumerator()) {
      & $AddProvider $Pair.Key $Pair.Value.Provides
    }
    if ($CursorPlan.IsolateAll) { break }
    if ($null -ne $CursorPlan.IsolatedSet) {
      if ($null -eq $IsolatedSet) { $IsolatedSet = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal) }
      else { $IsolatedSet = [Collections.Generic.HashSet[string]]::new($IsolatedSet, [StringComparer]::Ordinal) }
      foreach ($Cap in $CursorPlan.IsolatedSet) { $null = $IsolatedSet.Add($Cap) }
    }
    $CursorPlan = $CursorPlan.ParentPlan
  }

  # Live parent runtime chain (e.g. task scope inheriting from root runtime).
  $CursorRealm = $ParentRealm
  while ($null -ne $CursorRealm) {
    foreach ($Fiber in $CursorRealm.Fibers) {
      & $AddProvider $Fiber.Id $Fiber.Published.Keys
    }
    if ($CursorRealm.IsolateAll) { break }
    if ($CursorRealm.IsolatedCapabilities.Count -gt 0) {
      if ($null -eq $IsolatedSet) { $IsolatedSet = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal) }
      else { $IsolatedSet = [Collections.Generic.HashSet[string]]::new($IsolatedSet, [StringComparer]::Ordinal) }
      foreach ($Cap in $CursorRealm.IsolatedCapabilities) { $null = $IsolatedSet.Add($Cap) }
    }
    $CursorRealm = $CursorRealm.Parent
  }

  @{ ById = $InheritedById; ByCapability = $InheritedByCapability }
}

function Resolve-PluginRealmPlan {
  <# Validate one realm's capability graph and compute its topological activation order. #>
  param (
    [Collections.Generic.List[Collections.IDictionary]]$Plugin,
    $ParentRealm,
    $ParentPlan,
    [string[]]$HideParentId,
    [bool]$IsolateAll,
    [string[]]$Isolate,
    [bool]$InheritParentImplicit
  )

  $Definition = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
  $Providers = [Collections.Generic.Dictionary[string, Collections.Generic.List[string]]]::new([StringComparer]::Ordinal)
  $LocalIds = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  foreach ($Entry in $Plugin) {
    $Id = $Entry['Id']
    if ($Entry['Apply'] -isnot [scriptblock]) { throw "Plugin '$Id' requires an Apply scriptblock." }
    $Config = $Entry['Config']
    if ($null -eq $Config) { $Config = @{} }
    if ($Config -isnot [Collections.IDictionary]) { throw "Config for plugin '$Id' must be a dictionary." }
    $Requires = $Entry['Requires']
    if ($null -eq $Requires) { $Requires = @{} }
    if ($Requires -isnot [Collections.IDictionary]) { throw "Requires for plugin '$Id' must be a dictionary." }

    $null = $LocalIds.Add($Id)
    $Provides = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($Capability in $Entry['Provides']) {
      if ($Capability -isnot [string] -or [string]::IsNullOrWhiteSpace($Capability) -or -not $Provides.Add($Capability)) {
        throw "Plugin '$Id' has an invalid or duplicate provided capability '$Capability'."
      }
      if (-not $Providers.ContainsKey($Capability)) { $Providers.Add($Capability, [Collections.Generic.List[string]]::new()) }
      $Providers[$Capability].Add($Id)
    }
    $Definition.Add($Id, @{
        OwnerId         = ($Entry['OwnerId'] ?? $Id)
        Apply           = $Entry['Apply']
        Config          = Execution\Copy-DumplingsTaskConfiguration $Config
        Requirements    = $Requires
        Provides        = $Provides
        Requires        = [Collections.Generic.List[string]]::new()
        Overrides       = $Entry['Bind'] ?? @{}
        ConfigDirectory = $Entry['ConfigDirectory']
        ConfigOrigins   = $Entry['ConfigOrigins']
        Bindings        = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
      })
  }

  $IsolatedSet = if (!$IsolateAll -and $null -ne $Isolate -and $Isolate.Count -gt 0) {
    [Collections.Generic.HashSet[string]]::new([string[]]$Isolate, [StringComparer]::Ordinal)
  } else { $null }

  $HiddenSet = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  foreach ($Id in $LocalIds) { $null = $HiddenSet.Add($Id) }
  foreach ($Id in $HideParentId) { if ($Id) { $null = $HiddenSet.Add($Id) } }

  $InheritedInfo = Get-InheritedCapabilityMap -ParentRealm $ParentRealm -ParentPlan $ParentPlan `
    -HiddenIds $HiddenSet -IsolateAll $IsolateAll -IsolatedSet $IsolatedSet
  $InheritedById = $InheritedInfo.ById
  $InheritedByCap = $InheritedInfo.ByCapability

  foreach ($Id in $Definition.get_Keys()) {
    $Instance = $Definition[$Id]
    if ($Instance.Overrides -isnot [Collections.IDictionary]) { throw "Bind for plugin '$Id' must be a dictionary." }
    foreach ($Role in $Instance.Overrides.get_Keys()) {
      if ($Role -cnotin $Instance.Requirements.get_Keys()) { throw "Undeclared requirement '$Role' on '$Id'." }
    }
    foreach ($Role in $Instance.Requirements.get_Keys()) {
      if ($Role -isnot [string] -or [string]::IsNullOrWhiteSpace($Role)) { throw "Plugin '$Id' has an invalid required capability or role." }
      $Spec = $Instance.Requirements[$Role]
      $Capability = $Role
      $Multiple = $Optional = $false
      $Selection = $Spec
      if ($Spec -is [Collections.IDictionary]) {
        foreach ($Key in $Spec.get_Keys()) {
          if ($Key -cnotin 'Capability', 'Multiple', 'Optional' -or ($Key -cne 'Capability' -and $Spec[$Key] -isnot [bool])) {
            throw "Invalid requirement field '$Key' for '$Role' on '$Id'."
          }
        }
        $Capability = $Spec['Capability']
        if ($Capability -isnot [string] -or [string]::IsNullOrWhiteSpace($Capability)) { throw "Invalid capability for '$Role' on '$Id'." }
        $Multiple = [bool]$Spec['Multiple']
        $Optional = [bool]$Spec['Optional']
        $Selection = $null
      }
      if ($Role -cin $Instance.Overrides.get_Keys()) { $Selection = $Instance.Overrides[$Role] }
      # An unbound optional role is absent. An explicit empty list is a configured value.
      if ($Optional -and $null -eq $Selection) { continue }
      $Candidates = $Providers[$Capability]
      if (!$Candidates -and $InheritParentImplicit -and !$IsolateAll -and
        ($null -eq $IsolatedSet -or !$IsolatedSet.Contains($Capability)) -and
        $InheritedByCap.ContainsKey($Capability)) {
        $Candidates = $InheritedByCap[$Capability]
      }
      if ($Multiple) {
        if ($null -ne $Selection -and $Selection -isnot [Collections.IList]) { throw "Plugin '$Id' requires an array binding for '$Role'." }
        if (!$Optional -and ($null -eq $Selection -or !$Selection.Count)) { throw "Plugin '$Id' requires at least one provider for '$Role'." }
      } else {
        if ($null -ne $Selection -and $Selection -isnot [string]) { throw "Plugin '$Id' has an invalid provider ID for '$Role'." }
        if (!$Selection -and !$Optional) {
          if (!$Candidates) { throw "Plugin '$Id' requires '$Capability', but no instance provides it." }
          if ($Candidates.Count -ne 1) { throw "Plugin '$Id' has an ambiguous requirement for '$Capability': $($Candidates -join ', ')." }
          $Selection = $Candidates[0]
        }
      }
      $Seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
      $Selected = [Collections.Generic.List[string]]::new()
      foreach ($ProviderId in $Selection) {
        if ($ProviderId -isnot [string] -or ![Dumplings.Core.PluginGraphPlanner]::IsValidIdentifier($ProviderId) -or !$Seen.Add($ProviderId)) {
          throw "Plugin '$Id' has an invalid or duplicate provider ID for '$Role'."
        }
        if ($Definition.ContainsKey($ProviderId)) {
          if (!$Definition[$ProviderId].Provides.Contains($Capability)) {
            throw "Plugin '$Id' requires '$Capability' from '$ProviderId', which does not provide it."
          }
          $Instance.Requires.Add($ProviderId)
        } elseif (!$InheritedById.ContainsKey($ProviderId) -or !$InheritedById[$ProviderId].Contains($Capability)) {
          throw "Plugin '$Id' requires '$Capability' from '$ProviderId', which does not provide it in scope."
        }
        $Selected.Add($ProviderId)
      }
      $Instance.Bindings.Add($Role, @{ Capability = $Capability; Multiple = $Multiple; Ids = $Selected })
    }
  }

  @{
    Definition            = $Definition
    ParentPlan            = $ParentPlan
    IsolateAll            = $IsolateAll
    IsolatedSet           = $IsolatedSet
    Isolate               = $Isolate
    InheritParentImplicit = $InheritParentImplicit
    Order                 = @(if ($Definition.Count) { PluginLayout\Get-DumplingsPluginOrder -Definition $Definition -Plugin @($Definition.get_Keys()) })
  }
}

function Start-PluginRealm {
  <# Apply an already validated realm graph. The caller owns rollback of the runtime. #>
  [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Internal helper called after Start-DumplingsPluginRuntime confirms ShouldProcess.')]
  param ([DumplingsPluginRuntime]$Runtime, [hashtable]$Plan, [bool]$IsTaskScope)

  $Realm = $Runtime.Realm
  try {
    foreach ($Id in $Plan.Order) {
      $Instance = $Plan.Definition[$Id]
      $Services = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
      foreach ($Binding in $Instance.Bindings.GetEnumerator()) {
        $Values = [Collections.Generic.List[object]]::new()
        foreach ($ProviderId in $Binding.Value.Ids) {
          $Values.Add($Realm.GetPublishedInChain($ProviderId, $Binding.Value.Capability))
        }
        $Services.Add($Binding.Key, $(if ($Binding.Value.Multiple) { , $Values.AsReadOnly() } elseif ($Values.Count) { , $Values[0] }))
      }

      $Items = [ordered]@{}
      $Fiber = $Realm.CreateFiber($Id, $Services, $Instance.Provides, $Items)
      $Fiber.OwnerId = $Instance.OwnerId
      $Fiber.ConfigDirectory = $Instance.ConfigDirectory
      $Fiber.ConfigOrigins = $Instance.ConfigOrigins
      $Fiber.IsTaskScope = $IsTaskScope

      $Context = [DumplingsPluginContext]::new($Fiber, $Runtime)
      $Context.ConfigDirectory = $Instance.ConfigDirectory
      $Context.ConfigOrigins = $Instance.ConfigOrigins
      $Context.IsTaskScope = $IsTaskScope
      $Runtime.Contexts.Add($Context)

      $null = [DumplingsPluginContext]::InvokeCallback($Instance.Apply, @($Context, $Instance.Config))
      $Fiber.IsApplying = $false
      $Fiber.VerifyAndPublish($Realm.Registry)
    }
    $Realm.Registry.Seal()
  } catch {
    throw [InvalidOperationException]::new("Plugin '$Id' activation failed: $($_.Exception.Message)", $_.Exception)
  }
}

function Start-DumplingsPluginRuntime {
  <#
  .SYNOPSIS
    Activate trusted plugin instances in dependency order in a hierarchical Cordis realm tree.
  .PARAMETER Plugin
    Instance dictionaries with globally unique Ids, Apply, and optional Config, Requires,
    Provides, Group, and GroupSpec (Isolate / ParentGroup). Null Group selects the root realm.
    Named groups create owned child realms with their own ResourceScope and ProviderRegistry.
  .PARAMETER Parent
    Optional parent runtime whose ungrouped services may be inherited according to realm policy.
  .PARAMETER Scope
    Optional managed ResourceScope owner for this runtime's root realm scope.
  .PARAMETER Name
    Optional diagnostic name for the root realm (defaults to 'root').
  .PARAMETER Isolate
    Optional list of capability names isolated from Parent when creating a child runtime.
  .PARAMETER HideParentId
    Explicitly disabled parent instance IDs. Local IDs automatically shadow parent IDs.
  .PARAMETER ModuleLoader
    Optional on-demand loader callback invoked by $Context.LoadModules() / $Runtime.LoadPlugin($Id).
  .OUTPUTS
    A disposable root DumplingsPluginRuntime wrapping a compiled Dumplings.Core.PluginRealm.
  #>
  [CmdletBinding(SupportsShouldProcess)]
  param (
    [Parameter(Mandatory)][AllowEmptyCollection()][Collections.IDictionary[]]$Plugin,
    [DumplingsPluginRuntime]$Parent,
    $Scope,
    [string]$Name = 'root',
    [string[]]$Isolate,
    [string[]]$HideParentId,
    [scriptblock]$ModuleLoader
  )

  $ErrorActionPreference = 'Stop'
  if ($Parent) {
    $Parent.AssertOpen()
  }
  $Members = [Collections.Specialized.OrderedDictionary]::new([StringComparer]::Ordinal)
  $Members.Add('', [Collections.Generic.List[Collections.IDictionary]]::new())
  $GroupSpecs = [Collections.Specialized.OrderedDictionary]::new([StringComparer]::Ordinal)
  $Ids = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  foreach ($Entry in $Plugin) {
    $Id = $Entry['Id']
    if ($Id -isnot [string] -or ![Dumplings.Core.PluginGraphPlanner]::IsValidIdentifier($Id)) {
      throw "Invalid plugin instance ID '$Id'."
    }
    if (!$Ids.Add($Id)) { throw "Duplicate plugin instance '$Id'." }
    $Group = $Entry['Group']
    if ($null -ne $Group -and ($Group -isnot [string] -or ![Dumplings.Core.PluginGraphPlanner]::IsValidIdentifier($Group))) {
      throw "Invalid group '$Group' for plugin '$Id'."
    }
    if ($Entry['GroupCatalog'] -is [Collections.IDictionary]) {
      foreach ($GId in $Entry['GroupCatalog'].get_Keys()) {
        if (!$GroupSpecs.Contains($GId)) { $GroupSpecs.Add($GId, $Entry['GroupCatalog'][$GId]) }
      }
    }
    if ($Group -and $Entry['GroupSpec'] -is [Collections.IDictionary] -and !$GroupSpecs.Contains($Group)) {
      $GroupSpecs.Add($Group, $Entry['GroupSpec'])
    }
    $Group = $Group ?? ''
    if (!$Members.Contains($Group)) { $Members.Add($Group, [Collections.Generic.List[Collections.IDictionary]]::new()) }
    $Members[$Group].Add($Entry)
  }

  # Ensure ancestor groups declared via GroupSpec exist in $Members so parent realms activate before nested children.
  foreach ($GroupName in @($Members.get_Keys())) {
    if (!$GroupName) { continue }
    $Cursor = $GroupName
    $Chain = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    while ($Cursor -and $GroupSpecs.Contains($Cursor)) {
      if (!$Chain.Add($Cursor)) { throw "Plugin group hierarchy cycle detected at '$Cursor'." }
      $ParentGroup = $GroupSpecs[$Cursor].ParentGroup
      if ($ParentGroup -and !$Members.Contains($ParentGroup)) {
        $Members.Add($ParentGroup, [Collections.Generic.List[Collections.IDictionary]]::new())
      }
      $Cursor = $ParentGroup
    }
  }

  # Order groups topologically by ParentGroup (root '' first, then parent groups before child groups).
  $OrderedGroups = [Collections.Generic.List[string]]::new()
  $OrderedGroups.Add('')
  $AddedGroups = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  $null = $AddedGroups.Add('')
  $PendingGroups = [Collections.Generic.List[string]]::new()
  foreach ($G in $Members.get_Keys()) { if ($G) { $PendingGroups.Add($G) } }
  while ($PendingGroups.Count -gt 0) {
    $Progressed = $false
    for ($i = 0; $i -lt $PendingGroups.Count; $i++) {
      $G = $PendingGroups[$i]
      $P = if ($GroupSpecs.Contains($G) -and $GroupSpecs[$G].ParentGroup) { $GroupSpecs[$G].ParentGroup } else { '' }
      if ($AddedGroups.Contains($P)) {
        $OrderedGroups.Add($G)
        $null = $AddedGroups.Add($G)
        $PendingGroups.RemoveAt($i)
        $Progressed = $true
        break
      }
    }
    if (!$Progressed) { throw "Plugin group hierarchy cycle blocks: $($PendingGroups -join ', ')." }
  }

  # Validate all realms before any Apply callback runs.
  $Plans = [Collections.Specialized.OrderedDictionary]::new([StringComparer]::Ordinal)
  $HiddenForRoot = if ($Parent) { @($HideParentId) + @($Ids) } else { @() }
  $RootIsolate = if ($PSBoundParameters.ContainsKey('Isolate')) { $Isolate } else { $null }
  $RootInheritImplicit = $null -ne $Parent -and $PSBoundParameters.ContainsKey('Isolate')

  foreach ($Group in $OrderedGroups) {
    try {
      if (!$Group) {
        $Plans.Add('', (Resolve-PluginRealmPlan -Plugin $Members[''] -ParentRealm $(if ($Parent) { $Parent.Realm }) `
              -ParentPlan $null -HideParentId $HiddenForRoot -IsolateAll $false -Isolate $RootIsolate -InheritParentImplicit $RootInheritImplicit))
      } else {
        $Spec = if ($GroupSpecs.Contains($Group)) { $GroupSpecs[$Group] } else { $null }
        $ParentGroupName = if ($Spec -and $Spec.ParentGroup) { $Spec.ParentGroup } else { '' }
        $IsolateAll = if ($null -ne $Spec) { [bool]$Spec.IsolateAll } else { $true }
        $GroupIsolate = if ($null -ne $Spec -and !$IsolateAll) { [string[]]@($Spec.Isolate) } else { $null }
        $InheritImplicit = !$IsolateAll
        $Plans.Add($Group, (Resolve-PluginRealmPlan -Plugin $Members[$Group] -ParentRealm $(if ($Parent -and !$IsolateAll) { $Parent.Realm }) `
              -ParentPlan $Plans[$ParentGroupName] -HideParentId @() -IsolateAll $IsolateAll -Isolate $GroupIsolate -InheritParentImplicit $InheritImplicit))
      }
    } catch {
      if (!$Group) { throw }
      throw [InvalidOperationException]::new("Plugin group '${Group}': $($_.Exception.Message)", $_.Exception)
    }
  }

  $ActivationOrder = foreach ($Plan in $Plans.get_Values()) { $Plan.Order }
  if (!$PSCmdlet.ShouldProcess(($ActivationOrder -join ', '), 'Activate plugin instances')) { return }

  $ParentRealmObj = if ($Parent) { $Parent.Realm } else { $null }
  $OwnerScope = if ($null -ne $Scope) { $Scope } elseif ($null -ne $Parent) { $Parent.Scope } else { $null }
  $RootRealm = [Dumplings.Core.PluginRealm]::new($Name, $ParentRealmObj, $OwnerScope, $RootIsolate, $false, $RootInheritImplicit)
  $Runtime = [DumplingsPluginRuntime]::new($RootRealm, $Parent)
  $Runtime.ModuleLoader = $ModuleLoader
  $IsTaskScope = $null -ne $Parent -and !$PSBoundParameters.ContainsKey('Isolate')

  $RuntimesByGroup = [Collections.Generic.Dictionary[string, DumplingsPluginRuntime]]::new([StringComparer]::Ordinal)
  $RuntimesByGroup.Add('', $Runtime)

  try {
    Start-PluginRealm -Runtime $Runtime -Plan $Plans[''] -IsTaskScope $IsTaskScope
    foreach ($Group in $OrderedGroups) {
      if (!$Group) { continue }
      $Spec = if ($GroupSpecs.Contains($Group)) { $GroupSpecs[$Group] } else { $null }
      $ParentGroupName = if ($Spec -and $Spec.ParentGroup) { $Spec.ParentGroup } else { '' }
      $ParentRuntime = $RuntimesByGroup[$ParentGroupName]
      $GroupPlan = $Plans[$Group]

      # Each child group owns a dedicated child PluginRealm and child ResourceScope!
      $ChildRealm = $ParentRuntime.Realm.CreateChildRealm($Group, $GroupPlan.Isolate, $GroupPlan.IsolateAll, $GroupPlan.InheritParentImplicit)
      $ChildRuntime = [DumplingsPluginRuntime]::new($ChildRealm, $ParentRuntime)
      if ($null -eq $ParentRuntime.Groups) {
        $ParentRuntime.Groups = [Collections.Specialized.OrderedDictionary]::new([StringComparer]::Ordinal)
      }
      $ParentRuntime.Groups.Add($Group, $ChildRuntime)
      $RuntimesByGroup.Add($Group, $ChildRuntime)
      Start-PluginRealm -Runtime $ChildRuntime -Plan $GroupPlan -IsTaskScope $IsTaskScope
    }
  } catch {
    $ActivationFailure = $_.Exception
    try { $Runtime.Dispose() } catch {
      throw [AggregateException]::new($ActivationFailure.Message + ' Rollback also failed.', [Exception[]]@($ActivationFailure, $_.Exception))
    }
    throw $ActivationFailure
  }
  $Runtime
}

function Invoke-DumplingsPluginHook {
  <#
  .SYNOPSIS
    Dispatch a runspace-local hook using the realm's O(1) hook index.
  .PARAMETER Runtime
    The active runtime returned by Start-DumplingsPluginRuntime.
  .PARAMETER Name
    Case-sensitive hook name. Handlers receive the payload and their instance context.
  .PARAMETER Context
    The payload shared by the handlers in one dispatch.
  .PARAMETER Mode
    Notify discards outputs. Bail returns the first result other than null or Boolean false.
    Waterfall gives handlers a third argument, a synchronous continuation with an Invoke() method.
  .PARAMETER Terminal
    Required in Waterfall mode. The innermost callback receives the payload if reached.
  .PARAMETER Reverse
    In Notify mode only, attempt all handlers in reverse registration order and aggregate failures.
  .OUTPUTS
    The Bail or Waterfall result, if any. Notify returns no output.
  #>
  [CmdletBinding()]
  [OutputType([object], [object[]])]
  param (
    [Parameter(Mandatory)][DumplingsPluginRuntime]$Runtime,
    [Parameter(Mandatory)][ValidateNotNullOrWhiteSpace()]
    [ArgumentCompleter({
        param($c, $p, $w, $a, $b)
        if (-not $b.ContainsKey('Runtime') -or $null -eq $b['Runtime'] -or $null -eq $b['Runtime'].Realm) { return }
        $Realm = $b['Runtime'].Realm
        $Candidates = @(foreach ($HookName in $Realm.GetSyncHookNames()) {
            $Count = $Realm.GetSyncHookSteps($HookName).Length
            [pscustomobject]@{ Value = $HookName; ListItemText = $HookName; ToolTip = "Registered sync hook '$HookName' ($Count handler(s))" }
          })
        Completion\Find-DumplingsCompletionMatch -Candidate $Candidates -WordToComplete $w
      })]
    [string]$Name,
    $Context,
    [ValidateSet('Notify', 'Bail', 'Waterfall')][string]$Mode = 'Notify',
    [ValidateNotNull()][scriptblock]$Terminal,
    [switch]$Reverse
  )

  $Runtime.AssertOpen()
  if ($Reverse -and $Mode -ne 'Notify') { throw '-Reverse is only available in Notify mode.' }
  if (($Mode -eq 'Waterfall') -ne $PSBoundParameters.ContainsKey('Terminal')) { throw '-Terminal is required in Waterfall mode and only valid in that mode.' }
  $ErrorActionPreference = 'Stop'
  $Steps = $Runtime.Realm.GetSyncHookSteps($Name)
  if ($Mode -eq 'Waterfall') {
    $Next = [DumplingsPluginNext]::new($Runtime, $Steps, $Name, $Context, $Terminal, 0)
    $Result = $Next.Invoke()
    if ($null -ne $Result) { return , $Result }
    return
  }
  $Notify = $Mode -eq 'Notify'
  $Failures = [Collections.Generic.List[Exception]]::new()
  if ($Reverse) {
    for ($i = $Steps.Length - 1; $i -ge 0; $i--) {
      $Step = $Steps[$i]
      $Instance = $Step.Fiber.WrapperContext
      try {
        $null = $Instance.InvokeHook($Name, [scriptblock]$Step.Handler, @($Context, $Instance), $true)
      } catch {
        $Failures.Add($_.Exception)
      }
    }
  } else {
    for ($i = 0; $i -lt $Steps.Length; $i++) {
      $Step = $Steps[$i]
      $Instance = $Step.Fiber.WrapperContext
      if ($Name -ceq 'providers:register' -and $null -ne $Runtime.ModuleLoader) {
        $TargetOwner = if ($Instance.OwnerId) { $Instance.OwnerId } else { $Instance.Id }
        if ($TargetOwner -notlike 'host.*' -and $TargetOwner -notlike 'core:*') {
          $Instance.LoadModules()
        }
      }
      $Result = $Instance.InvokeHook($Name, [scriptblock]$Step.Handler, @($Context, $Instance), $Notify)
      if (-not $Notify -and $null -ne $Result -and ($Result -isnot [bool] -or $Result)) { return , $Result }
    }
  }
  if ($Failures.Count) { throw [AggregateException]::new("Plugin hook '$Name' failed: $($Failures.Message -join '; ')", $Failures) }
}

function Invoke-DumplingsPluginHookAsync {
  <#
  .SYNOPSIS
    Dispatch a managed hook from the runtime's creating runspace without waiting.
  .PARAMETER Runtime
    The active runtime returned by Start-DumplingsPluginRuntime.
  .PARAMETER Name
    Case-sensitive name registered through the plugin context's OnAsync method.
  .PARAMETER Context
    A managed payload safe to use off the owning runspace. The dispatcher does not copy it.
  .PARAMETER Mode
    Notify runs handlers in order and discards results. ParallelNotify runs them concurrently,
    waits for all, and aggregates failures. Bail returns the first result other than null or Boolean false.
  .PARAMETER CancellationToken
    Optional caller cancellation, in addition to cancellation on runtime disposal.
  .OUTPUTS
    The original Task<object> from the managed dispatcher. Notify modes return null on success.
  #>
  [CmdletBinding()]
  [OutputType([Threading.Tasks.Task[object]])]
  param (
    [Parameter(Mandatory)][DumplingsPluginRuntime]$Runtime,
    [Parameter(Mandatory)][ValidateNotNullOrWhiteSpace()]
    [ArgumentCompleter({
        param($c, $p, $w, $a, $b)
        if (-not $b.ContainsKey('Runtime') -or $null -eq $b['Runtime'] -or $null -eq $b['Runtime'].Realm) { return }
        $Realm = $b['Runtime'].Realm
        $Candidates = @(foreach ($HookName in $Realm.GetAsyncHookNames()) {
            $Count = $Realm.GetAsyncHookSteps($HookName).Length
            [pscustomobject]@{ Value = $HookName; ListItemText = $HookName; ToolTip = "Registered async hook '$HookName' ($Count handler(s))" }
          })
        Completion\Find-DumplingsCompletionMatch -Candidate $Candidates -WordToComplete $w
      })]
    [string]$Name,
    $Context,
    [ValidateSet('Notify', 'ParallelNotify', 'Bail')][string]$Mode = 'Notify',
    [Threading.CancellationToken]$CancellationToken = [Threading.CancellationToken]::None
  )

  $Runtime.AssertOpen()
  $Steps = $Runtime.Realm.GetAsyncHookSteps($Name)
  $Dispatcher = $Runtime.Realm.GetOrCreateAsyncDispatcher()
  [Threading.Tasks.Task[object]]$Task = $Dispatcher.Dispatch($Name, $Context, $Mode, $Steps, $CancellationToken)
  return $Task
}

$Script:LazyModuleConfigContext = $null

function Set-DumplingsLazyModuleConfigContext {
  <#
  .SYNOPSIS
    Set or restore the runspace-local context used by Import-DumplingsPluginLoadPlan to defer
    command-module configuration for Activation='Lazy' plugins until their module is demand-loaded.
  #>
  [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Internal runspace-local lazy module configuration registration state.')]
  param ([AllowNull()][Collections.IDictionary]$Context)
  $Previous = $Script:LazyModuleConfigContext
  $Script:LazyModuleConfigContext = $Context
  return $Previous
}

function New-DumplingsModuleConfigurationDefinition {
  <#
  .SYNOPSIS
    Apply preset configuration to a command module for one runtime's lifetime.
  .PARAMETER ModulePath
    Absolute path of an already imported module (or a declared module of an Activation='Lazy'
    plugin being evaluated by Import-DumplingsPluginLoadPlan, which defers binding until
    the module is demand-loaded). No code is imported by this factory.
  .OUTPUTS
    Runtime definition without identity or defaults, supplied by the owner's descriptor.
    Commands read their script-scoped DumplingsPluginConfiguration dictionary. Two active
    instances cannot configure the same command module in one runspace. Disposal restores
    its previous settings, including after another plugin fails during startup.
  #>
  [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Returns an in-memory definition without mutating state until activated.')]
  [CmdletBinding()]
  [OutputType([hashtable])]
  param ([Parameter(Mandatory)][string]$ModulePath)

  if (![IO.Path]::IsPathFullyQualified($ModulePath)) { throw 'A configuration target requires an absolute module path.' }
  $ModulePath = [IO.Path]::GetFullPath($ModulePath)
  $Module = @(Get-Module | Where-Object Path -EQ $ModulePath)
  if ($Module.Count -eq 1) {
    $Module = $Module[0]
    return @{
      Apply = {
        param ($Context, $Config)
        if ($Context.IsTaskScope) { throw 'A task scope cannot reconfigure a shared command module.' }
        # Start-DumplingsPluginRuntime already gives each instance a detached map.
        $Context.Items['ModuleConfiguration.Module'] = $Module
        $Context.Items['ModuleConfiguration.Settings'] = $Config
        $Context.Effect({
            param ($Instance)
            $TargetModule = $Instance.Items['ModuleConfiguration.Module']
            $Instance.Items['ModuleConfiguration.Previous'] = & $TargetModule {
              param ($Settings, $Owner)
              # Commands have one runspace-local module state. Reject conflicting instances
              # rather than silently using whichever preset row activated last.
              if (Get-Variable DumplingsPluginConfigurationOwner -Scope Script -ErrorAction Ignore) {
                throw 'This command module already has an active configuration instance.'
              }
              $Previous = Get-Variable DumplingsPluginConfiguration -Scope Script -ErrorAction Ignore
              $State = @{ Exists = $null -ne $Previous; Value = $(if ($Previous) { $Previous.Value }) }
              $Script:DumplingsPluginConfiguration = $Settings
              $Script:DumplingsPluginConfigurationOwner = $Owner
              $State
            } $Instance.Items['ModuleConfiguration.Settings'] $Instance.Id
            {
              param ($Instance)
              $TargetModule = $Instance.Items['ModuleConfiguration.Module']
              & $TargetModule {
                param ($Previous)
                if ($Previous.Exists) { $Script:DumplingsPluginConfiguration = $Previous.Value }
                else { Remove-Variable DumplingsPluginConfiguration -Scope Script -ErrorAction Ignore }
                Remove-Variable DumplingsPluginConfigurationOwner -Scope Script -ErrorAction Ignore
              } $Instance.Items['ModuleConfiguration.Previous']
            }
          })
      }.GetNewClosure()
    }
  }

  if ($Module.Count -eq 0 -and $null -ne $Script:LazyModuleConfigContext -and
    $Script:LazyModuleConfigContext.AllowedModules.Contains($ModulePath) -and
    (Test-Path -LiteralPath $ModulePath -PathType Leaf)) {
    $LazyState = $Script:LazyModuleConfigContext
    $DeferredPath = $ModulePath
    return @{
      Apply = {
        param ($Context, $Config)
        if ($Context.IsTaskScope) { throw 'A task scope cannot reconfigure a shared command module.' }
        $ApplyToModule = {
          param ($TargetModule, $Settings, $Owner)
          & $TargetModule {
            param ($S, $O)
            if (Get-Variable DumplingsPluginConfigurationOwner -Scope Script -ErrorAction Ignore) {
              throw 'This command module already has an active configuration instance.'
            }
            $Previous = Get-Variable DumplingsPluginConfiguration -Scope Script -ErrorAction Ignore
            $State = @{ Exists = $null -ne $Previous; Value = $(if ($Previous) { $Previous.Value }) }
            $Script:DumplingsPluginConfiguration = $S
            $Script:DumplingsPluginConfigurationOwner = $O
            $State
          } $Settings $Owner
        }
        $RestoreModule = {
          param ($TargetModule, $Previous)
          & $TargetModule {
            param ($Prev)
            if ($Prev.Exists) { $Script:DumplingsPluginConfiguration = $Prev.Value }
            else { Remove-Variable DumplingsPluginConfiguration -Scope Script -ErrorAction Ignore }
            Remove-Variable DumplingsPluginConfigurationOwner -Scope Script -ErrorAction Ignore
          } $Previous
        }
        $Context.Items['ModuleConfiguration.Path'] = $DeferredPath
        $Context.Items['ModuleConfiguration.Settings'] = $Config
        $Context.Items['ModuleConfiguration.Module'] = $null
        $Context.Items['ModuleConfiguration.Previous'] = $null
        $Context.Items['ModuleConfiguration.LazyState'] = $LazyState
        $Context.Items['ModuleConfiguration.Apply'] = $ApplyToModule
        $Context.Items['ModuleConfiguration.Restore'] = $RestoreModule
        $Context.Effect({
            param ($Instance)
            $PathKey = $Instance.Items['ModuleConfiguration.Path']
            $StateBag = $Instance.Items['ModuleConfiguration.LazyState']
            $Applier = $Instance.Items['ModuleConfiguration.Apply']
            $AlreadyLoaded = @(Get-Module | Where-Object Path -EQ $PathKey)
            if ($AlreadyLoaded.Count -eq 1) {
              $Instance.Items['ModuleConfiguration.Module'] = $AlreadyLoaded[0]
              $Instance.Items['ModuleConfiguration.Previous'] = & $Applier $AlreadyLoaded[0] $Instance.Items['ModuleConfiguration.Settings'] $Instance.Id
            } else {
              if ($StateBag.ActiveOwners.ContainsKey($PathKey)) {
                throw 'This command module already has an active configuration instance.'
              }
              $StateBag.ActiveOwners[$PathKey] = $Instance.Id
              $BoundInstance = $Instance
              $StateBag.DeferredHandlers[$PathKey] = {
                param ($LoadedModule)
                $BoundInstance.Items['ModuleConfiguration.Module'] = $LoadedModule
                $BoundInstance.Items['ModuleConfiguration.Previous'] = & $Applier $LoadedModule $BoundInstance.Items['ModuleConfiguration.Settings'] $BoundInstance.Id
              }.GetNewClosure()
            }
            {
              param ($Instance)
              $PathKey = $Instance.Items['ModuleConfiguration.Path']
              $StateBag = $Instance.Items['ModuleConfiguration.LazyState']
              $null = $StateBag.DeferredHandlers.Remove($PathKey)
              $null = $StateBag.ActiveOwners.Remove($PathKey)
              $AppliedModule = $Instance.Items['ModuleConfiguration.Module']
              if ($null -ne $AppliedModule) {
                $Restorer = $Instance.Items['ModuleConfiguration.Restore']
                & $Restorer $AppliedModule $Instance.Items['ModuleConfiguration.Previous']
              }
            }
          })
      }.GetNewClosure()
    }
  }

  throw 'The configuration target must be one already imported module.'
}

Export-ModuleMember -Function Start-DumplingsPluginRuntime, Invoke-DumplingsPluginHook, Invoke-DumplingsPluginHookAsync, New-DumplingsModuleConfigurationDefinition, Set-DumplingsLazyModuleConfigContext
