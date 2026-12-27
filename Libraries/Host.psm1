# SPDX-License-Identifier: Apache-2.0
#Requires -Version 7.6

$Script:CoreRootPath = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
foreach ($Library in 'AssemblyCache', 'Synchronization', 'Completion', 'TaskDependency', 'WorkerState', 'Execution', 'Logging', 'Framework', 'PluginStore', 'PluginPreset', 'PluginRuntime', 'TaskLoop') {
  Import-Module (Join-Path $PSScriptRoot "$Library.psm1") -Global -ErrorAction Stop
}

function Import-DotEnvFile {
  param ([string]$Path)
  if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return }
  foreach ($DotEnvLine in (Get-Content -LiteralPath $Path)) {
    if ($DotEnvLine -cnotmatch '^\s*(?:export\s+)?(?<Name>[A-Za-z_][A-Za-z0-9_]*)\s*=\s*(?<Value>.*)$') { continue }
    $DotEnvName = $Matches.Name
    if (Test-Path -LiteralPath "Env:${DotEnvName}") { continue }
    $DotEnvValue = $Matches.Value.Trim()
    if ($DotEnvValue.Length -ge 2 -and (($DotEnvValue.StartsWith("'") -and $DotEnvValue.EndsWith("'")) -or ($DotEnvValue.StartsWith('"') -and $DotEnvValue.EndsWith('"')))) {
      $DotEnvValue = $DotEnvValue.Substring(1, $DotEnvValue.Length - 2)
    } else {
      $DotEnvValue = ($DotEnvValue -split '\s+#', 2)[0].TrimEnd()
    }
    Set-Item -LiteralPath "Env:${DotEnvName}" -Value $DotEnvValue
  }
}

function Invoke-HostEntrypointService {
  param ($Service, [Collections.IDictionary]$Invocation)
  if ($Service -is [scriptblock]) {
    return (& $Service $Invocation)
  }
  if ($Service -is [Collections.IDictionary]) {
    if ($Service.Contains('Run') -and $Service['Run'] -is [scriptblock]) { return (& $Service['Run'] $Invocation) }
    if ($Service.Contains('Invoke') -and $Service['Invoke'] -is [scriptblock]) { return (& $Service['Invoke'] $Invocation) }
  }
  $RunProp = $Service.PSObject.Properties['Run']
  if ($null -ne $RunProp -and $RunProp.Value -is [scriptblock]) { return (& $RunProp.Value $Invocation) }
  $InvokeProp = $Service.PSObject.Properties['Invoke']
  if ($null -ne $InvokeProp -and $InvokeProp.Value -is [scriptblock]) { return (& $InvokeProp.Value $Invocation) }
  throw 'Host entrypoint service must be a scriptblock or expose a Run or Invoke scriptblock.'
}

function Test-HostCapability {
  param ($Runtime, [string]$Capability)
  if ($null -eq $Runtime) { return $false }
  return $Runtime.Registry.GetProviderIds($Capability).Length -gt 0
}

function Clear-HostLoadedPluginModule {
  [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Internal teardown helper removing host-loaded modules.')]
  param ([Collections.Generic.HashSet[string]]$PreloadedPaths, [string[]]$PluginDirectories)
  if (!$PluginDirectories.Count) { return }
  $Comparison = if ($IsWindows) { [StringComparison]::OrdinalIgnoreCase } else { [StringComparison]::Ordinal }
  $NormalizedDirs = @($PluginDirectories | ForEach-Object { [IO.Path]::TrimEndingDirectorySeparator($_) + [IO.Path]::DirectorySeparatorChar })
  $Remaining = @(foreach ($Module in (Get-Module)) {
      if (!$Module.Path -or ($null -ne $PreloadedPaths -and $PreloadedPaths.Contains($Module.Path))) { continue }
      foreach ($Directory in $NormalizedDirs) {
        if ($Module.Path.StartsWith($Directory, $Comparison)) { $Module; break }
      }
    })
  $PathComparer = if ($IsWindows) { [StringComparer]::OrdinalIgnoreCase } else { [StringComparer]::Ordinal }
  while ($Remaining.Count) {
    $Required = [Collections.Generic.HashSet[string]]::new($PathComparer)
    foreach ($Module in $Remaining) {
      foreach ($Dep in $Module.RequiredModules) { $null = $Required.Add($Dep.Path) }
    }
    $Consumers = @($Remaining.Where({ !$Required.Contains($_.Path) }))
    if (!$Consumers.Count) { throw "Cannot resolve the host module unload order for: $($Remaining.Name -join ', ')." }
    $Consumers | Remove-Module -ErrorAction Stop
    $Remaining = @($Remaining.Where({ $Required.Contains($_.Path) }))
  }
}

function Start-DumplingsHost {
  <#
  .SYNOPSIS
    Boot the primary Cordis plugin host from a layered preset and run its selected entrypoint.
  .PARAMETER PresetPath
    Base YAML preset file. Defaults to Preset.yaml in the current working directory.
  .PARAMETER PatchPath
    Optional YAML row-sequence patch files layered in order over PresetPath.
  .PARAMETER DumpConfig
    Output a secret-redacted composition audit without importing plugins or creating Outputs.
  .PARAMETER DumpFormat
    Audit output format when -DumpConfig is set: Yaml (default), Json, or Object.
  .PARAMETER Entrypoint
    Capability name resolved from the booted host runtime and invoked as the application entrypoint.
    Defaults to 'host.entrypoint'.
  .PARAMETER Arguments
    Structured invocation arguments forwarded to the entrypoint plugin or fallback handler.
  .PARAMETER FallbackEntrypoint
    Optional scriptblock invoked when no plugin in the preset provides the requested Entrypoint
    (used by Core/Index.ps1 for backward-compatible task-loop runs without Runner.TaskLoop).
  .PARAMETER PassThru
    Forward entrypoint outputs (or, with -KeepOpen, return the live disposable host handle).
  .PARAMETER MeasurePerformance
    Collect sanitized aggregate timings and peak memory.
  .PARAMETER KeepOpen
    Keep the booted Cordis host runtime open and return a disposable host handle instead of shutting down.
  .PARAMETER Params
    Remaining command-line preference overrides.
  .PARAMETER RemoveJobCommand
    Optional caller-scoped Remove-Job command reference preserved for coordinator shutdown hooks.
  #>
  [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Primary Cordis host entrypoint invoked explicitly by caller.')]
  [CmdletBinding()]
  param (
    [ValidateNotNullOrWhiteSpace()]
    [ArgumentCompleter({ param($c, $p, $w, $a, $b) Completion\Complete-DumplingsYamlPath -WordToComplete $w -RoleDescription 'YAML preset file' })]
    [string]$PresetPath = (Join-Path $PWD 'Preset.yaml'),

    [ArgumentCompleter({ param($c, $p, $w, $a, $b) Completion\Complete-DumplingsYamlPath -WordToComplete $w -RoleDescription 'YAML patch overlay' })]
    [string[]]$PatchPath = @(),

    [switch]$DumpConfig,

    [ValidateSet('Yaml', 'Json', 'Object')]
    [string]$DumpFormat = 'Yaml',

    [ValidateNotNullOrWhiteSpace()]
    [ArgumentCompleter({ param($c, $p, $w, $a, $b) Completion\Complete-DumplingsEntrypoint -WordToComplete $w })]
    [string]$Entrypoint = 'host.entrypoint',

    [Collections.IDictionary]$Arguments = @{},
    [scriptblock]$FallbackEntrypoint,
    [switch]$PassThru,
    [switch]$MeasurePerformance,
    [switch]$KeepOpen,

    [ArgumentCompleter({ param($c, $p, $w, $a, $b) Completion\Complete-DumplingsRunnerParam -WordToComplete $w })]
    [Collections.IEnumerable]$Params = @(),

    $RemoveJobCommand
  )

  $StartedAt = [Diagnostics.Stopwatch]::GetTimestamp()
  Set-StrictMode -Version 3
  $ErrorActionPreference = 'Stop'
  $PSNativeCommandUseErrorActionPreference = $true
  if (Test-Path Env:CI) { $ProgressPreference = 'SilentlyContinue' }
  $Global:DumplingsLogIdentifier = @('Dumplings')
  $OldOutputEncoding = $null
  $OldInputEncoding = $null
  $AppliedFallbackEncoding = $false
  $PathComparer = if ($IsWindows) { [StringComparer]::OrdinalIgnoreCase } else { [StringComparer]::Ordinal }
  $PreloadedPaths = [Collections.Generic.HashSet[string]]::new($PathComparer)
  foreach ($LoadedModule in (Get-Module)) {
    if ($LoadedModule.Path) { $null = $PreloadedPaths.Add($LoadedModule.Path) }
  }
  $HostScope = $null
  $HostState = $null
  $HostLoad = $null
  $HostRuntime = $null
  $HasPluginLoaderBinding = $false
  $PreviousPluginLoaderState = $null
  $PluginPlan = $null
  $CachePath = $null
  $ReturnedLiveHandle = $false
  $Failure = $null

  try {
    if (-not (Get-Module -Name 'powershell-yaml' -ListAvailable)) {
      Write-Log -Object 'Installing PowerShell module: powershell-yaml'
      $null = Install-Module -Name 'powershell-yaml' -Force -ErrorAction Stop
      Write-Log -Object 'The PowerShell module powershell-yaml has been installed'
    }

    $Global:DumplingsRoot = $PWD.Path
    $PluginPlan = PluginStore\Get-DumplingsPluginLoadPlan -Path $PresetPath -PatchPath $PatchPath

    if ($DumpConfig) {
      return (PluginPreset\Format-DumplingsPresetAudit -Plan $PluginPlan -Format $DumpFormat)
    }

    $ModulePath = Join-Path $Global:DumplingsRoot 'Modules'
    $Global:DumplingsStorage = [hashtable]::Synchronized(@{})
    $Global:DumplingsStorage['__DumplingsCoordinatorClaims'] = [Collections.Concurrent.ConcurrentDictionary[string, Collections.Concurrent.ConcurrentDictionary[string, string]]]::new([StringComparer]::Ordinal)

    $HostScope = [Dumplings.Core.ResourceScope]::new('host')
    $Registry = [Dumplings.Core.ProviderRegistry]::new()
    $HostScope.Own($Registry)

    $HostState = @{ DirectoriesReady = $false; CachePath = $null; OutputPath = $null }
    $HostContext = [ordered]@{
      RootPath               = $Global:DumplingsRoot
      CorePath               = $Script:CoreRootPath
      ModulePath             = $ModulePath
      PluginPlan             = $PluginPlan
      Preference             = $null
      Secret                 = $null
      DefaultParameterValues = $null
      Storage                = $Global:DumplingsStorage
      CachePath              = $null
      OutputPath             = $null
      Performance            = $null
      TaskObservers          = (New-DumplingsTaskObserverRegistry)
      Scope                  = $HostScope
      Registry               = $Registry
      Runtime                = $null
      Params                 = @($Params)
      Arguments              = $Arguments
      PassThru               = [bool]$PassThru
      MeasurePerformance     = [bool]$MeasurePerformance
      StartedAt              = $StartedAt
      RemoveJobCommand       = $RemoveJobCommand
      InvokeTaskLoop         = {
        param([Collections.IDictionary]$TaskArgs)
        TaskLoop\Invoke-DumplingsTaskLoop -HostContext $HostContext -Runtime $HostContext.Runtime @TaskArgs
      }.GetNewClosure()
    }
    $HostContext.InitializeRunDirectories = {
      if ($HostState.DirectoriesReady) { return }
      $HostState.CachePath = [IO.Directory]::CreateTempSubdirectory('Dumplings-').FullName
      $HostState.OutputPath = (New-Item -Path $HostContext.RootPath -Name Outputs -ItemType Directory -Force).FullName
      # Only clear the explicitly resolved output directory belonging to this run.
      Get-ChildItem -LiteralPath $HostState.OutputPath | Remove-Item -Recurse -Force -ProgressAction SilentlyContinue
      $Global:DumplingsCache = $HostContext.CachePath = $HostState.CachePath
      $Global:DumplingsOutput = $HostContext.OutputPath = $HostState.OutputPath
      $HostState.DirectoriesReady = $true
    }.GetNewClosure()

    $HasHostPlugins = $PluginPlan.Entries.Where({ ($_.Activation ?? 'Eager') -ceq 'Host' }, 'First').Count -gt 0
    $CoreHostServiceDef = @{
      Id       = 'Core.Host'
      Provides = @('core.host')
      Apply    = { param($Ctx) $Ctx.Provide('core.host', $HostContext) }.GetNewClosure()
    }

    if ($HasHostPlugins) {
      # Coordinator-host mode: load only the Activation='Host' plugin closure into the coordinator runspace.
      $HostLoad = . (Join-Path $PSScriptRoot 'Import-DumplingsPluginLoadPlan.ps1') `
        -Plan $PluginPlan -Scope $HostScope -HostServices @($CoreHostServiceDef) -ActivationFilter Host -PassThru
      $HostRuntime = $HostContext.Runtime = $HostLoad.Runtime
      $HostContext.LoadedActivation = 'Host'
    } elseif ($null -eq $FallbackEntrypoint) {
      # Direct Cordis host mode: load and activate the full selected plugin composition in this runspace.
      $HostLoad = . (Join-Path $PSScriptRoot 'Import-DumplingsPluginLoadPlan.ps1') `
        -Plan $PluginPlan -Scope $HostScope -HostServices @($CoreHostServiceDef) -ActivationFilter All -PassThru
      $HostRuntime = $HostContext.Runtime = $HostLoad.Runtime
      $HostContext.LoadedActivation = 'All'
    } else {
      $HostContext.LoadedActivation = 'None'
    }
    if ($HostLoad -and $HostLoad.LoadPlugin) {
      $PreviousPluginLoaderState = PluginStore\Set-DumplingsActivePluginLoader -Loader $HostLoad.LoadPlugin -SelectedIds $HostLoad.SelectedIds
      $HasPluginLoaderBinding = $true
    }

    if ($HostRuntime) {
      PluginRuntime\Invoke-DumplingsPluginHook -Runtime $HostRuntime -Name 'host:bootstrap' -Context $HostContext
    }

    # Apply minimal built-in fallbacks only for host capabilities not provided by preset plugins.
    if (-not (Test-HostCapability -Runtime $HostRuntime -Capability 'host.environment')) {
      Import-DotEnvFile -Path (Join-Path $Global:DumplingsRoot '.env')
      $OldOutputEncoding = [Console]::OutputEncoding
      $OldInputEncoding = [Console]::InputEncoding
      [Console]::OutputEncoding = [Text.Encoding]::GetEncoding(65001)
      [Console]::InputEncoding = [Text.Encoding]::GetEncoding(65001)
      $AppliedFallbackEncoding = $true
    }

    if (-not (Test-HostCapability -Runtime $HostRuntime -Capability 'host.preferences')) {
      $LoadedPreference = $null
      $PreferencePath = Join-Path $Global:DumplingsRoot 'Preference.yaml'
      if (Test-Path -LiteralPath $PreferencePath) {
        try {
          $LoadedPreference = Get-Content -LiteralPath $PreferencePath -Raw | ConvertFrom-Yaml -Ordered
        } catch {
          Write-Log -Object "Failed to load preferences. Assigning an empty hashtable: ${_}" -Level Warning
        }
      }
      if (-not $LoadedPreference) { $LoadedPreference = [ordered]@{} }
      if ($Params -and $Params -is [Collections.IEnumerable]) {
        $LastKey = $null
        foreach ($Item in $Params) {
          if ($Item -cmatch '^-') {
            $LastKey = $Item -creplace '^-'
            $LoadedPreference[$LastKey] = $true
          } elseif ($null -ne $LastKey) {
            $LoadedPreference[$LastKey] = $Item
          }
        }
      }
      $HostContext.Preference = $LoadedPreference

      $LoadedDefaults = $null
      if ($LoadedPreference.Contains('DefaultParameterValues')) {
        try {
          $LoadedDefaults = [Management.Automation.DefaultParameterDictionary]$LoadedPreference.DefaultParameterValues
        } catch {
          Write-Log -Object "Failed to load default parameter values: ${_}" -Level Warning
        }
      }
      $HostContext.DefaultParameterValues = $LoadedDefaults

      if ($LoadedPreference.Contains('PowerShellModules') -and $LoadedPreference.PowerShellModules -is [Collections.IEnumerable]) {
        $LoadedPreference.PowerShellModules | ForEach-Object -Process {
          if (-not (Get-Module -Name $_ -ListAvailable)) {
            Write-Log -Object "Installing PowerShell module: ${_}"
            $null = Install-Module -Name $_ -Force -ErrorAction Stop
            Write-Log -Object "The PowerShell module ${_} has been installed"
          }
        }
      }
    } elseif ($null -eq $HostContext.Preference) {
      $HostContext.Preference = [ordered]@{}
    }
    $Global:DumplingsPreference = $HostContext.Preference
    $Global:DumplingsDefaultParameterValues = $HostContext.DefaultParameterValues
    if ($Global:DumplingsDefaultParameterValues) { $PSDefaultParameterValues = $Global:DumplingsDefaultParameterValues }

    if (-not (Test-HostCapability -Runtime $HostRuntime -Capability 'host.secrets')) {
      $ParseFallbackSecretYaml = {
        param([string]$YamlText, [string]$SourceLabel)
        $ParsedOut = $null
        $AuthorErr = $null
        $PriorErrCount = if ($null -ne $global:Error) { $global:Error.Count } else { 0 }
        $PriorErrTop = if ($PriorErrCount -gt 0) { $global:Error[0] } else { $null }
        try {
          $YamlStreamType = 'YamlDotNet.RepresentationModel.YamlStream' -as [type]
          if ($null -ne $YamlStreamType) {
            $Stream = $YamlStreamType::new()
            $Reader = [IO.StringReader]::new($YamlText)
            try { $Stream.Load($Reader) } finally { $Reader.Dispose() }
            if ($Stream.Documents.Count -gt 0 -and $Stream.Documents[0].RootNode -is [YamlDotNet.RepresentationModel.YamlMappingNode]) {
              $RootNode = [YamlDotNet.RepresentationModel.YamlMappingNode]$Stream.Documents[0].RootNode
              $AuthorTopMatches = [Collections.Generic.List[object]]::new()
              foreach ($Entry in $RootNode.Children.GetEnumerator()) {
                if ($Entry.Key -is [YamlDotNet.RepresentationModel.YamlScalarNode] -and
                  [string]::Equals([string]$Entry.Key.Value, 'GitHubPullRequestAuthorTokens', [StringComparison]::OrdinalIgnoreCase)) {
                  $AuthorTopMatches.Add($Entry.Value)
                }
              }
              if ($AuthorTopMatches.Count -gt 1) {
                $AuthorErr = "Secret 'GitHubPullRequestAuthorTokens' is defined ambiguously."
              } elseif ($AuthorTopMatches.Count -eq 1 -and $AuthorTopMatches[0] -is [YamlDotNet.RepresentationModel.YamlMappingNode]) {
                $MapNode = [YamlDotNet.RepresentationModel.YamlMappingNode]$AuthorTopMatches[0]
                $SeenAuthors = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
                foreach ($Sub in $MapNode.Children.GetEnumerator()) {
                  if ($Sub.Key -isnot [YamlDotNet.RepresentationModel.YamlScalarNode]) {
                    $AuthorErr = "Secret 'GitHubPullRequestAuthorTokens' contains a malformed author key."
                    break
                  }
                  $SubKey = [string]$Sub.Key.Value
                  if ([string]::IsNullOrWhiteSpace($SubKey) -or $SubKey -cnotmatch '\A[A-Za-z0-9]+(?:-[A-Za-z0-9]+)*(?:\[bot\])?\z') {
                    $AuthorErr = "Secret 'GitHubPullRequestAuthorTokens' contains a malformed author key."
                    break
                  }
                  if (-not $SeenAuthors.Add($SubKey)) {
                    $AuthorErr = "Secret 'GitHubPullRequestAuthorTokens' contains ambiguous entries for pull request author '$SubKey'."
                    break
                  }
                }
              }
            }
          }
          $Parsed = $YamlText | ConvertFrom-Yaml -Ordered
          if ($Parsed -is [Collections.IDictionary]) {
            $ParsedOut = $Parsed
            if ($null -ne $AuthorErr) {
              $ParsedOut['GitHubPullRequestAuthorTokens'] = [pscustomobject]@{ __DumplingsAuthorTokenConfigError = $AuthorErr }
            }
          }
        } catch {
          Write-Log -Object "Failed to parse secrets from $SourceLabel (invalid YAML syntax or duplicate keys). Assigning an empty hashtable." -Level Warning
          if (-not [string]::IsNullOrWhiteSpace($YamlText)) {
            $ParsedOut = [ordered]@{
              __DumplingsSecretParseError   = [pscustomobject]@{
                __DumplingsAuthorTokenConfigError = "Secret source $SourceLabel could not be parsed cleanly."
              }
              GitHubPullRequestAuthorTokens = [pscustomobject]@{
                __DumplingsAuthorTokenConfigError = "Secret source $SourceLabel could not be parsed cleanly."
              }
            }
          }
        } finally {
          if ($null -ne $global:Error) {
            while ($global:Error.Count -gt 0) {
              if ($null -ne $PriorErrTop -and [object]::ReferenceEquals($global:Error[0], $PriorErrTop)) { break }
              if ($null -eq $PriorErrTop -and $PriorErrCount -gt 0 -and $global:Error.Count -le $PriorErrCount) { break }
              $global:Error.RemoveAt(0)
            }
          }
        }
        return $ParsedOut
      }

      $LoadedSecret = [ordered]@{}
      if (Test-Path -Path Env:\DUMPLINGS_SECRET) {
        $EnvParsed = & $ParseFallbackSecretYaml ([string]$Env:DUMPLINGS_SECRET) "environment variable 'DUMPLINGS_SECRET'"
        if ($EnvParsed -is [Collections.IDictionary]) {
          $EnvParsed.GetEnumerator() | ForEach-Object -Process { $LoadedSecret[$_.Key] = $_.Value }
        }
      }
      $SecretPath = Join-Path $Global:DumplingsRoot 'Secret.yaml'
      if (Test-Path -LiteralPath $SecretPath) {
        $FileText = $null
        try {
          $FileText = Get-Content -LiteralPath $SecretPath -Raw
        } catch {
          Write-Log -Object "Failed to load secrets. Assigning an empty hashtable: ${_}" -Level Warning
        }
        if ($null -ne $FileText) {
          $Secret = & $ParseFallbackSecretYaml $FileText "'$SecretPath'"
          if ($Secret -is [Collections.IDictionary]) {
            $Secret.GetEnumerator() | ForEach-Object -Process { $LoadedSecret[$_.Key] = $_.Value }
          }
        }
      }
      $HostContext.Secret = $LoadedSecret
    } elseif ($null -eq $HostContext.Secret) {
      $HostContext.Secret = [ordered]@{}
    }
    $Global:DumplingsSecret = $HostContext.Secret

    if (-not (Test-HostCapability -Runtime $HostRuntime -Capability 'host.telemetry')) {
      if ($MeasurePerformance -and $null -eq $HostContext.Performance) {
        $HostContext.Performance = New-DumplingsPerformanceRecorder
      }
    }
    if ($null -ne $HostContext.Performance) {
      $HostContext.Storage['__DumplingsPerformance'] = $HostContext.Performance
    }

    if ($HostRuntime) {
      PluginRuntime\Invoke-DumplingsPluginHook -Runtime $HostRuntime -Name 'host:starting' -Context $HostContext
      $EntryService = $null
      if ($HostRuntime.Registry.TryResolve($Entrypoint, '', [ref]$EntryService)) {
        $Invocation = [ordered]@{ HostContext = $HostContext; Arguments = $Arguments; Runtime = $HostRuntime }
        Invoke-HostEntrypointService -Service $EntryService -Invocation $Invocation
      } elseif ($null -ne $FallbackEntrypoint) {
        & $FallbackEntrypoint $HostContext $Arguments
      } elseif ($KeepOpen) {
        $ReturnedLiveHandle = $true
      } else {
        PluginRuntime\Invoke-DumplingsPluginHook -Runtime $HostRuntime -Name 'host:run' -Context $HostContext -Mode Bail
      }
    } elseif ($null -ne $FallbackEntrypoint) {
      # Backward-compatible shim mode (e.g. Core/Index.ps1 with a preset that does not select Host plugins).
      & $FallbackEntrypoint $HostContext $Arguments
    }

    if ($ReturnedLiveHandle) {
      $ClearHostModules = Get-Command Clear-HostLoadedPluginModule -ErrorAction Stop
      $SetActivePluginLoader = Get-Command PluginStore\Set-DumplingsActivePluginLoader -ErrorAction Stop
      $DisposeState = @{ Disposed = $false; RestorePending = $HasPluginLoaderBinding }
      $DisposeClosure = {
        if ($DisposeState.Disposed) { return }
        $DisposeState.Disposed = $true
        try {
          if ($HostRuntime) {
            try { PluginRuntime\Invoke-DumplingsPluginHook -Runtime $HostRuntime -Name 'host:stopping' -Context $HostContext -Reverse }
            catch { Write-Log "Host stopping hook failed: $_" -Level Warning }
            $HostRuntime.Dispose()
          }
        } finally {
          if ($DisposeState.RestorePending) {
            $DisposeState.RestorePending = $false
            $null = & $SetActivePluginLoader `
              -Loader ($PreviousPluginLoaderState ? $PreviousPluginLoaderState.Loader : $null) `
              -SelectedIds ($PreviousPluginLoaderState ? $PreviousPluginLoaderState.SelectedIds : $null)
          }
          if ($HostScope) { $HostScope.Dispose() }
          if ($HostState.CachePath -and (Test-Path -LiteralPath $HostState.CachePath)) {
            Remove-Item -LiteralPath $HostState.CachePath -Recurse -Force -ErrorAction Continue -ProgressAction SilentlyContinue
          }
          if ($PluginPlan) { & $ClearHostModules -PreloadedPaths $PreloadedPaths -PluginDirectories $PluginPlan.Directories }
          if ($AppliedFallbackEncoding) {
            [Console]::OutputEncoding = $OldOutputEncoding
            [Console]::InputEncoding = $OldInputEncoding
          }
        }
      }.GetNewClosure()
      $Handle = [pscustomobject]@{
        PSTypeName  = 'Dumplings.Core.HostHandle'
        Runtime     = $HostRuntime
        Scope       = $HostScope
        HostContext = $HostContext
        PluginPlan  = $PluginPlan
      }
      $Handle | Add-Member -MemberType ScriptMethod -Name Dispose -Value $DisposeClosure
      return $Handle
    }
  } catch {
    $Failure = $_
  } finally {
    if (-not $ReturnedLiveHandle) {
      if ($HostRuntime) {
        try { PluginRuntime\Invoke-DumplingsPluginHook -Runtime $HostRuntime -Name 'host:stopping' -Context $HostContext -Reverse }
        catch { Write-Log "Host stopping hook failed: $_" -Level Warning }
        try { $HostRuntime.Dispose() }
        catch { Write-Log "Host runtime cleanup failed: $_" -Level Warning }
      }
      if ($HasPluginLoaderBinding) {
        try {
          $null = PluginStore\Set-DumplingsActivePluginLoader `
            -Loader ($PreviousPluginLoaderState ? $PreviousPluginLoaderState.Loader : $null) `
            -SelectedIds ($PreviousPluginLoaderState ? $PreviousPluginLoaderState.SelectedIds : $null)
        } catch { Write-Log "Host plugin loader cleanup failed: $_" -Level Warning }
      }
      if ($HostScope) {
        try { $HostScope.Dispose() }
        catch { Write-Log "Run resource cleanup failed: $_" -Level Warning }
      }
      $CachePath = if ($HostState) { $HostState.CachePath } else { $null }
      if ($CachePath -and (Test-Path -LiteralPath $CachePath)) {
        Remove-Item -LiteralPath $CachePath -Recurse -Force -ErrorAction Continue -ProgressAction SilentlyContinue
      }
      if ($PluginPlan -and $HostLoad) {
        try { Clear-HostLoadedPluginModule -PreloadedPaths $PreloadedPaths -PluginDirectories $PluginPlan.Directories }
        catch { Write-Log "Host module cleanup failed: $_" -Level Warning }
      }
      if ($AppliedFallbackEncoding) {
        [Console]::OutputEncoding = $OldOutputEncoding
        [Console]::InputEncoding = $OldInputEncoding
      }
    }
  }
  if ($Failure) { throw $Failure }
}

Export-ModuleMember -Function Start-DumplingsHost
