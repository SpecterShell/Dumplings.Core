#Requires -Version 7.4
# SPDX-License-Identifier: Apache-2.0

BeforeAll {
  Import-Module (Join-Path $PSScriptRoot '../Libraries/PluginStore.psm1') -ErrorAction Stop
  function New-ExportFixture([string]$Store, [string]$Id, [string]$Dependencies = '@()') {
    $Owner = [IO.Directory]::CreateDirectory((Join-Path $Store "Plugins/$Id")).FullName
    Set-Content -LiteralPath (Join-Path $Owner 'Plugin.psd1') @"
@{
  Id = '$Id'; Version = '0.1.0'; Description = 'Export fixture'; License = 'MIT'
  PowerShellVersion = '7.4'; Dependencies = $Dependencies; Modules = @('$Id.psm1')
}
"@
    Set-Content -LiteralPath (Join-Path $Owner "$Id.psm1") "function Get-$Id { '$Id' }; Export-ModuleMember -Function Get-$Id"
    Set-Content -LiteralPath (Join-Path $Owner README.md) '# Export fixture'
    Set-Content -LiteralPath (Join-Path $Owner LICENSE) 'MIT'
    $null = [IO.Directory]::CreateDirectory((Join-Path $Owner 'Tests'))
    Set-Content -LiteralPath (Join-Path $Owner 'Tests/Fixture.Tests.ps1') 'throw "Development tests must not run during export"'
    $Owner
  }
}

Describe 'Standalone plugin store exports' {
  BeforeEach {
    $Root = [IO.Directory]::CreateDirectory((Join-Path $TestDrive ([guid]::NewGuid()))).FullName
    $Store = Join-Path $Root 'source'
    $Destination = Join-Path $Root 'output'
    $Base = New-ExportFixture $Store ExportBase
    $App = New-ExportFixture $Store ExportApp "@('ExportBase')"
    $null = New-ExportFixture $Store ExportUnused
  }

  It 'copies only the selected closure without changing owner files' {
    $Export = Export-DumplingsPluginStore -StorePath $Store -Plugin ExportApp -DestinationPath $Destination
    (Get-ChildItem (Join-Path $Export.FullName Plugins) -Directory).Name | Sort-Object | Should -Be @('ExportApp', 'ExportBase')
    foreach ($Owner in $Base, $App) {
      $Id = Split-Path -Leaf $Owner
      foreach ($File in Get-ChildItem $Owner -File) {
        (Get-FileHash (Join-Path $Destination "Plugins/$Id/$($File.Name)")).Hash | Should -BeExactly (Get-FileHash $File.FullName).Hash
      }
      Test-Path (Join-Path $Destination "Plugins/$Id/Tests") | Should -BeFalse
    }
    Test-Path (Join-Path $Destination Plugins.psd1) | Should -BeFalse
    Test-Path (Join-Path $Destination Import-Plugins.ps1) | Should -BeTrue
  }

  It 'imports the relocated store in a fresh process without the source or Core runtime' {
    $Export = Export-DumplingsPluginStore -StorePath $Store -Plugin ExportApp -DestinationPath $Destination
    $Moved = Join-Path $Root 'relocated'
    Move-Item -LiteralPath $Export.FullName -Destination $Moved
    $Output = & (Join-Path $PSHOME ($IsWindows ? 'pwsh.exe' : 'pwsh')) -NoProfile -NonInteractive -Command {
      param($Stage)
      $ErrorActionPreference = 'Stop'
      Set-Location ([IO.Path]::GetTempPath())
      $null = . (Join-Path $Stage Import-Plugins.ps1) -Plugin ExportApp
      if (Get-Module PluginRuntime, Framework, ExportUnused -All) { throw 'Unrequested code was loaded.' }
      Get-ExportBase
      Get-ExportApp
    } -args $Moved 2>&1
    $LASTEXITCODE | Should -Be 0 -Because ($Output -join "`n")
    $Output | Should -Be @('ExportBase', 'ExportApp')
  }

  It 'can include development files explicitly' {
    $null = Export-DumplingsPluginStore -StorePath $Store -Plugin ExportApp -DestinationPath $Destination -IncludeDevelopment
    Test-Path (Join-Path $Destination 'Plugins/ExportApp/Tests/Fixture.Tests.ps1') | Should -BeTrue
  }

  It 'refuses an existing destination and a destination inside the source store' {
    $null = [IO.Directory]::CreateDirectory($Destination)
    { Export-DumplingsPluginStore -StorePath $Store -Plugin ExportApp -DestinationPath $Destination } | Should -Throw '*already exists*'
    { Export-DumplingsPluginStore -StorePath $Store -Plugin ExportApp -DestinationPath (Join-Path $Store output) } | Should -Throw '*outside*source*'
  }

  It 'rejects a missing entry before creating output' {
    Remove-Item -LiteralPath (Join-Path $Base ExportBase.psm1)
    { Export-DumplingsPluginStore -StorePath $Store -Plugin ExportApp -DestinationPath $Destination } | Should -Throw '*missing*ExportBase.psm1*'
    Test-Path -LiteralPath $Destination | Should -BeFalse
  }
}
