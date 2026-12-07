# SPDX-License-Identifier: Apache-2.0

Import-Module (Join-Path $PSScriptRoot 'AssemblyCache.psm1') -Scope Local -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'Execution.psm1') -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'Synchronization.psm1') -ErrorAction Stop

# Load Core framework managed types through the content-hash disk assembly cache.
$FrameworkSourcePath = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '../Assets/Framework.cs'))
AssemblyCache\Import-DumplingsManagedAssembly `
  -Name 'Dumplings.Core.Framework' `
  -Path $FrameworkSourcePath `
  -RequiredType @('Dumplings.Core.ProviderRegistry', 'Dumplings.Core.ResourceScope', 'Dumplings.Core.PluginGraphPlanner', 'Dumplings.Core.PluginRealm', 'Dumplings.Core.PluginFiber')
