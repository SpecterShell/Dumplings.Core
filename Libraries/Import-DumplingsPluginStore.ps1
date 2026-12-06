#Requires -Version 7.4
# SPDX-License-Identifier: Apache-2.0
<#
.SYNOPSIS
  Import selected command modules from a standalone store, without activating runtime instances.
.PARAMETER Plugin
  Plugin IDs to import with their dependencies. Omit to import every included owner.
.PARAMETER ImportTiming
  Optional caller-owned collection for per-owner import measurements.
.PARAMETER Runtime
  Load the bundled Core service and source-provider commands, without activating instances.
#>
[CmdletBinding()]
param([string[]]$Plugin, [AllowEmptyCollection()][Collections.Generic.List[object]]$ImportTiming, [switch]$Runtime)

if ($Runtime) {
  foreach ($Name in 'Framework', 'PluginPreset', 'PluginRuntime', 'PluginStore', 'Synchronization', 'Logging') {
    Import-Module (Join-Path $PSScriptRoot "Core/Libraries/$Name.psm1") -Global -ErrorAction Stop
  }
}

Import-Module (Join-Path $PSScriptRoot 'PluginLayout.psm1') -Scope Local -ErrorAction Stop
$Catalog = [Collections.Specialized.OrderedDictionary]::new([StringComparer]::Ordinal)
$Owners = Join-Path $PSScriptRoot 'Plugins'
foreach ($Directory in Get-ChildItem -LiteralPath $Owners -Directory) {
  $Declaration = Read-DumplingsPluginDescriptor -Path (Join-Path $Directory.FullName 'Plugin.psd1') -AsLoadDeclaration
  $Catalog.Add($Declaration.Id, $Declaration)
}
$Selection = $PSBoundParameters.ContainsKey('Plugin') ? $Plugin : @($Catalog.Keys)
foreach ($Id in Get-DumplingsPluginOrder -Definition $Catalog -Plugin $Selection) {
  $Started = [Diagnostics.Stopwatch]::GetTimestamp()
  $Directory = Join-Path $Owners $Id
  foreach ($Module in $Catalog[$Id]['Modules']) {
    Import-Module (Resolve-DumplingsPluginRelativePath -Root $Directory -RelativePath $Module) -Global -ErrorAction Stop
  }
  if ($Catalog[$Id]['Initialize']) { $null = . (Join-Path $Directory $Catalog[$Id].Initialize) }
  if ($null -ne $ImportTiming) {
    $ImportTiming.Add([pscustomobject]@{ Plugin = $Id; Milliseconds = [Diagnostics.Stopwatch]::GetElapsedTime($Started).TotalMilliseconds })
  }
}
