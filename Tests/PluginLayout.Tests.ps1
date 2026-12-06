BeforeAll {
  Import-Module (Join-Path $PSScriptRoot '../Libraries/PluginLayout.psm1') -ErrorAction Stop
}

Describe 'Plugin dependency ordering' {
  It 'orders only the selected closure, with a stable tie break' {
    $Specs = @{
      C = @{ Requires = @('B', 'A') }; D = @{}; B = @{}; A = @{}; E = @{ Requires = @('C') }
    }
    @(Get-DumplingsPluginOrder -Definition $Specs -Plugin E, A) | Should -Be @('A', 'B', 'C', 'E')
  }

  It 'rejects missing, cyclic or wrong-case dependencies before initialization' {
    { Get-DumplingsPluginOrder @{ A = @{ Requires = 'B' } } A } | Should -Throw "*'A' requires missing plugin 'B'*"
    { Get-DumplingsPluginOrder @{ A = @{ Requires = 'B' }; B = @{ Requires = 'A' } } A } | Should -Throw '*cycle*'
    { Get-DumplingsPluginOrder @{ A = @{} } a } | Should -Throw "*Unknown plugin 'a'*"
  }

  It 'rejects traversal, rooted paths and alternate data streams' {
    foreach ($Bad in '../other.ps1', 'dir\..\other.ps1', '/tmp/module.ps1', 'C:\module.ps1', 'module.ps1:other') {
      { Resolve-DumplingsPluginRelativePath $TestDrive $Bad } | Should -Throw '*Invalid plugin-relative path*'
    }
  }
}
