# SPDX-License-Identifier: Apache-2.0

Import-Module (Join-Path $PSScriptRoot 'AssemblyCache.psm1') -Scope Local -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'Execution.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'Synchronization.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'Completion.psm1') -Scope Local -ErrorAction Stop

# Load Core framework managed types through the content-hash disk assembly cache.
$FrameworkSourcePath = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../Assets/Framework.cs'))
AssemblyCache\Import-DumplingsManagedAssembly `
  -Name 'Dumplings.Core.Framework' `
  -Path $FrameworkSourcePath `
  -RequiredType @('Dumplings.Core.ProviderRegistry', 'Dumplings.Core.ResourceScope', 'Dumplings.Core.PluginGraphPlanner', 'Dumplings.Core.PluginRealm', 'Dumplings.Core.PluginFiber')

function Resolve-DumplingsSourceScriptPath {
  param ([string]$Path)

  $Item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
  if ($Item -isnot [IO.FileInfo] -or $Item.Extension -ne '.ps1') {
    throw "Expected a filesystem .ps1 file at '$Path'."
  }
  $Item.FullName
}

function Register-DumplingsSourceProvider {
  <#
  .SYNOPSIS
    Register a source provider from trusted coordinator code before the registry is sealed.
  .PARAMETER Registry
    The run-owned provider registry. Register services directly outside the reserved 'source' capability.
  .PARAMETER Id
    The provider ID referenced by a task's Source.Provider field.
  .PARAMETER ScriptPath
    A trusted filesystem .ps1 file accepting -Options, -Services, and -Scope.
  .PARAMETER ValidateOptionsPath
    An optional trusted filesystem .ps1 file accepting -Options and throwing on invalid options.
  .PARAMETER Requires
    A dictionary of service capabilities to provider IDs. Null or empty IDs select the unique provider.
  #>
  [CmdletBinding()]
  param (
    [Parameter(Mandatory)][Dumplings.Core.ProviderRegistry]$Registry,
    [Parameter(Mandatory)]
    [ArgumentCompleter({
        param($c, $p, $w, $a, $b)
        $Candidates = [Collections.Generic.List[object]]::new()
        if ($b.ContainsKey('Registry') -and $b['Registry'] -is [Dumplings.Core.ProviderRegistry]) {
          try {
            foreach ($ProviderId in $b['Registry'].GetProviderIds('source')) {
              $Candidates.Add([pscustomobject]@{ Value = $ProviderId; ToolTip = "Registered source provider '$ProviderId'" })
            }
          } catch { $null = $_ }
        }
        $PluginsDir = Join-Path $PWD.ProviderPath 'Modules/Dumplings.Plugins/Plugins'
        if ([IO.Directory]::Exists($PluginsDir)) {
          try {
            foreach ($Dir in [IO.Directory]::EnumerateDirectories($PluginsDir, 'Source.*')) {
              $SrcDef = Join-Path $Dir 'Assets/Data/Source.psd1'
              if (-not [IO.File]::Exists($SrcDef)) { continue }
              $Text = [IO.File]::ReadAllText($SrcDef)
              $M = [regex]::Match($Text, "(?m)^\s*Provider\s*=\s*'([^']+)'")
              if ($M.Success) {
                $Prov = $M.Groups[1].Value
                $Candidates.Add([pscustomobject]@{ Value = $Prov; ToolTip = "Source provider '$Prov' ($([IO.Path]::GetFileName($Dir)))" })
              }
            }
          } catch { $null = $_ }
        }
        Completion\Find-DumplingsCompletionMatch -Candidate $Candidates.ToArray() -WordToComplete $w
      })]
    [string]$Id,
    [Parameter(Mandatory)][string]$ScriptPath,
    [ValidateNotNullOrEmpty()][string]$ValidateOptionsPath,
    [ValidateNotNull()][Collections.IDictionary]$Requires = @{}
  )

  $Requirements = [Collections.Generic.Dictionary[string, string]]::new([StringComparer]::Ordinal)
  foreach ($Capability in $Requires.get_Keys()) {
    if ($Capability -isnot [string] -or [string]::IsNullOrWhiteSpace($Capability) -or $Capability -ceq 'source') {
      throw "Source provider '$Id' has an invalid service capability '$Capability'."
    }
    $ServiceId = $Requires[$Capability]
    if ($null -ne $ServiceId -and ($ServiceId -isnot [string] -or ($ServiceId.Length -gt 0 -and [string]::IsNullOrWhiteSpace($ServiceId)))) {
      throw "Source provider '$Id' has an invalid provider ID for service capability '$Capability'."
    }
    $Requirements.Add($Capability, $ServiceId)
  }

  $Registry.Register('source', $Id, [pscustomobject]@{
      PSTypeName          = 'Dumplings.Core.SourceProviderDescriptor'
      ScriptPath          = Resolve-DumplingsSourceScriptPath $ScriptPath
      ValidateOptionsPath = if ($PSBoundParameters.ContainsKey('ValidateOptionsPath')) { Resolve-DumplingsSourceScriptPath $ValidateOptionsPath }
      Requires            = $Requirements
    })
}

function Resolve-DumplingsTaskSource {
  <#
  .SYNOPSIS
    Validate a task's source configuration in the coordinator and bind its declared services.
  .PARAMETER Registry
    The sealed run-owned provider registry.
  .PARAMETER TaskName
    The name used to identify configuration errors.
  .PARAMETER Source
    A dictionary containing Provider and optionally an Options dictionary.
  .OUTPUTS
    A binding with the provider script path, task-owned options, and borrowed service instances.
  #>
  [CmdletBinding()]
  param (
    [Parameter(Mandatory)][Dumplings.Core.ProviderRegistry]$Registry,
    [Parameter(Mandatory)]
    [ArgumentCompleter({ param($c, $p, $w, $a, $b) Completion\Complete-DumplingsTaskName -WordToComplete $w })]
    [string]$TaskName,
    [Parameter(Mandatory)][AllowNull()][AllowEmptyString()][AllowEmptyCollection()]$Source
  )

  try {
    if ($Source -isnot [Collections.IDictionary]) { throw 'Source must be a dictionary.' }
    $Keys = $Source.get_Keys()
    foreach ($Key in $Keys) {
      if ($Key -isnot [string] -or $Key -cnotin 'Provider', 'Options') { throw "Unknown Source field '$Key'." }
    }
    $ProviderId = $Source['Provider']
    if ($ProviderId -isnot [string] -or [string]::IsNullOrWhiteSpace($ProviderId)) {
      throw 'Source.Provider must be a non-empty provider ID string.'
    }
    $Options = [ordered]@{}
    if ($Keys -ccontains 'Options') {
      if ($Source['Options'] -isnot [Collections.IDictionary]) { throw 'Source.Options must be a dictionary.' }
      $Options = Copy-DumplingsTaskConfiguration $Source['Options']
    }

    $Descriptor = $Registry.Resolve('source', $ProviderId)
    if ($Descriptor.PSObject.TypeNames -notcontains 'Dumplings.Core.SourceProviderDescriptor') {
      throw "Provider '$ProviderId' was not registered as a source provider."
    }
    $Services = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
    foreach ($Capability in $Descriptor.Requires.get_Keys()) {
      $Services.Add($Capability, $Registry.Resolve($Capability, $Descriptor.Requires[$Capability]))
    }
    if ($Descriptor.ValidateOptionsPath) {
      $null = & $Descriptor.ValidateOptionsPath -Options $Options
    }
  } catch {
    throw [InvalidOperationException]::new("Task '$TaskName' has an invalid source: $($_.Exception.Message)", $_.Exception)
  }

  [pscustomobject]@{
    ScriptPath = $Descriptor.ScriptPath
    Options    = $Options
    Services   = $Services
  }
}

function Invoke-DumplingsTaskSource {
  <#
  .SYNOPSIS
    Invoke a bound source provider in the current runspace and pass through its output.
  .DESCRIPTION
    With no arguments, use the binding and scope installed by the worker for the current task.
    Standalone callers must supply both explicitly.
  .PARAMETER Binding
    The task source binding from Resolve-DumplingsTaskSource.
  .PARAMETER Scope
    The caller-owned task resource scope. This function does not dispose it.
  #>
  [CmdletBinding(DefaultParameterSetName = 'CurrentTask')]
  param (
    [Parameter(Mandatory, ParameterSetName = 'Explicit')][pscustomobject]$Binding,
    [Parameter(Mandatory, ParameterSetName = 'Explicit')][Dumplings.Core.ResourceScope]$Scope
  )

  if ($PSCmdlet.ParameterSetName -eq 'CurrentTask') {
    $Storage = Get-Variable -Name DumplingsSessionStorage -Scope Global -ValueOnly -ErrorAction Ignore
    if ($null -eq $Storage -or $null -eq $Storage['SourceBinding'] -or $Storage['TaskScope'] -isnot [Dumplings.Core.ResourceScope]) {
      throw 'No source binding and resource scope are set for the current task. Invoke inside a configured task or supply both -Binding and -Scope.'
    }
    $Binding = $Storage['SourceBinding']
    $Scope = $Storage['TaskScope']
  }

  & $Binding.ScriptPath -Options $Binding.Options -Services $Binding.Services -Scope $Scope
}

Export-ModuleMember -Function Register-DumplingsSourceProvider, Resolve-DumplingsTaskSource, Invoke-DumplingsTaskSource
