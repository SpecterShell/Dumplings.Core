# SPDX-License-Identifier: Apache-2.0
#Requires -Version 7.4

BeforeAll {
  $CoreRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
  $PwshExe = (Get-Process -Id $PID).Path
  Import-Module powershell-yaml -ErrorAction Stop
  Import-Module (Join-Path $CoreRoot 'Libraries/AssemblyCache.psm1') -ErrorAction Stop
  Import-Module (Join-Path $CoreRoot 'Libraries/Execution.psm1') -ErrorAction Stop

  function Invoke-ChildPwshJson {
    param (
      [string]$Code,
      [hashtable]$Environment = @{}
    )
    $Saved = @{}
    foreach ($K in $Environment.Keys) {
      $Saved[$K] = [Environment]::GetEnvironmentVariable($K)
      [Environment]::SetEnvironmentVariable($K, $Environment[$K])
    }
    try {
      $Encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($Code))
      $Out = & $PwshExe -NoProfile -NonInteractive -EncodedCommand $Encoded 2>&1
      if ($LASTEXITCODE -ne 0) {
        throw "Child pwsh failed (exit $LASTEXITCODE): $($Out -join [Environment]::NewLine)"
      }
      $JsonLine = @($Out | ForEach-Object { [string]$_ } | Where-Object { $_.TrimStart().StartsWith('{') })[-1]
      $JsonLine | ConvertFrom-Json
    } finally {
      foreach ($K in $Saved.Keys) {
        [Environment]::SetEnvironmentVariable($K, $Saved[$K])
      }
    }
  }
}

Describe 'Content-hash C# assembly disk cache' {
  BeforeEach {
    $WorkDir = (New-Item -ItemType Directory -Path (Join-Path $TestDrive ([guid]::NewGuid().ToString('N')))).FullName
    $CacheDir = Join-Path $WorkDir 'AsmCache'
  }

  It 'honors DUMPLINGS_ASSEMBLY_CACHE override, disable flags, and defaults outside the repo' {
    $OldEnv = $env:DUMPLINGS_ASSEMBLY_CACHE
    try {
      $env:DUMPLINGS_ASSEMBLY_CACHE = $CacheDir
      Get-DumplingsAssemblyCacheDirectory | Should -BeExactly ([IO.Path]::GetFullPath($CacheDir))

      foreach ($Disabled in '0', 'off', 'none', 'FALSE') {
        $env:DUMPLINGS_ASSEMBLY_CACHE = $Disabled
        Get-DumplingsAssemblyCacheDirectory | Should -BeNullOrEmpty
      }

      Remove-Item Env:DUMPLINGS_ASSEMBLY_CACHE -ErrorAction SilentlyContinue
      $DefaultDir = Get-DumplingsAssemblyCacheDirectory
      $DefaultDir | Should -Not -BeNullOrEmpty
      $RepoRoot = (Resolve-Path (Join-Path $CoreRoot '..')).Path
      $DefaultDir.StartsWith($RepoRoot, [StringComparison]::OrdinalIgnoreCase) | Should -BeFalse
    } finally {
      if ($null -eq $OldEnv) { Remove-Item Env:DUMPLINGS_ASSEMBLY_CACHE -ErrorAction SilentlyContinue }
      else { $env:DUMPLINGS_ASSEMBLY_CACHE = $OldEnv }
    }
  }

  It 'computes deterministic content hashes invariant to CRLF vs LF and sensitive to code changes' {
    $SrcA = Join-Path $WorkDir 'Sample.cs'
    $SrcB = Join-Path $WorkDir 'Sample2.cs'
    [IO.File]::WriteAllText($SrcA, "namespace Demo { public static class A { public const int V = 1; } }`r`n")
    [IO.File]::WriteAllText($SrcB, "namespace Demo { public static class A { public const int V = 1; } }`n")
    $KeyA = Get-DumplingsAssemblyCacheKey -SourcePath $SrcA
    $KeyB = Get-DumplingsAssemblyCacheKey -SourcePath $SrcA -CompilerOptions @('/optimize+')
    $KeyA.Length | Should -Be 64
    $KeyA | Should -Not -BeExactly $KeyB

    # Rewrite SrcA with LF only -> identical key.
    [IO.File]::WriteAllText($SrcA, "namespace Demo { public static class A { public const int V = 1; } }`n")
    (Get-DumplingsAssemblyCacheKey -SourcePath $SrcA) | Should -BeExactly $KeyA

    # Change source content -> new key.
    [IO.File]::WriteAllText($SrcA, "namespace Demo { public static class A { public const int V = 2; } }`n")
    (Get-DumplingsAssemblyCacheKey -SourcePath $SrcA) | Should -Not -BeExactly $KeyA
  }

  It 'compiles on cache miss and loads directly from disk on fresh-process cache hit without Roslyn' {
    $SrcPath = Join-Path $WorkDir 'ProbeFixture.cs'
    [IO.File]::WriteAllText($SrcPath, @'
namespace Dumplings.CacheTest
{
    public static class ProbeFixture
    {
        public static string Stamp() => "cached-v1";
    }
}
'@)
    $AsmCacheModule = (Join-Path $CoreRoot 'Libraries/AssemblyCache.psm1').Replace("'", "''")
    $EscSrc = $SrcPath.Replace("'", "''")
    $Code = @"
Import-Module '$AsmCacheModule' -ErrorAction Stop
`$r = Import-DumplingsManagedAssembly -Name 'Probe.Fixture' -Path '$EscSrc' -RequiredType 'Dumplings.CacheTest.ProbeFixture' -PassThru
[ordered]@{
  Source   = `$r.Source
  Path     = `$r.AssemblyPath
  Stamp    = [Dumplings.CacheTest.ProbeFixture]::Stamp()
  Location = [Dumplings.CacheTest.ProbeFixture].Assembly.Location
} | ConvertTo-Json -Compress
"@

    $First = Invoke-ChildPwshJson -Code $Code -Environment @{ DUMPLINGS_ASSEMBLY_CACHE = $CacheDir }
    $First.Source | Should -BeExactly 'CompiledToCache'
    $First.Stamp | Should -BeExactly 'cached-v1'
    Test-Path -LiteralPath $First.Path -PathType Leaf | Should -BeTrue
    $First.Location | Should -BeExactly $First.Path

    $Second = Invoke-ChildPwshJson -Code $Code -Environment @{ DUMPLINGS_ASSEMBLY_CACHE = $CacheDir }
    $Second.Source | Should -BeExactly 'CacheHit'
    $Second.Path | Should -BeExactly $First.Path
    $Second.Location | Should -BeExactly $First.Path
    $Second.Stamp | Should -BeExactly 'cached-v1'
  }

  It 'caches Core Execution.cs and Framework.cs across fresh processes via DUMPLINGS_ASSEMBLY_CACHE' {
    $ExecModule = (Join-Path $CoreRoot 'Libraries/Execution.psm1').Replace("'", "''")
    $FwModule = (Join-Path $CoreRoot 'Libraries/Framework.psm1').Replace("'", "''")
    $Code = @"
Import-Module '$ExecModule' -ErrorAction Stop
Import-Module '$FwModule' -ErrorAction Stop
[ordered]@{
  ExecLoc = [Dumplings.Core.ReadyTaskScheduler].Assembly.Location
  FwLoc   = [Dumplings.Core.ProviderRegistry].Assembly.Location
} | ConvertTo-Json -Compress
"@

    $First = Invoke-ChildPwshJson -Code $Code -Environment @{ DUMPLINGS_ASSEMBLY_CACHE = $CacheDir }
    $First.ExecLoc.StartsWith($CacheDir, [StringComparison]::OrdinalIgnoreCase) | Should -BeTrue
    $First.FwLoc.StartsWith($CacheDir, [StringComparison]::OrdinalIgnoreCase) | Should -BeTrue
    Test-Path -LiteralPath $First.ExecLoc -PathType Leaf | Should -BeTrue
    Test-Path -LiteralPath $First.FwLoc -PathType Leaf | Should -BeTrue

    $Second = Invoke-ChildPwshJson -Code $Code -Environment @{ DUMPLINGS_ASSEMBLY_CACHE = $CacheDir }
    $Second.ExecLoc | Should -BeExactly $First.ExecLoc
    $Second.FwLoc | Should -BeExactly $First.FwLoc
  }

  It 'recovers cleanly from a corrupt cached DLL and falls back in-memory when cache path is unwritable' {
    $SrcPath = Join-Path $WorkDir 'RecoverFixture.cs'
    [IO.File]::WriteAllText($SrcPath, @'
namespace Dumplings.CacheTest
{
    public static class RecoverFixture
    {
        public static int Answer() => 42;
    }
}
'@)
    $Key = Get-DumplingsAssemblyCacheKey -SourcePath $SrcPath
    $Hash16 = $Key.Substring(0, 16)
    $null = [IO.Directory]::CreateDirectory($CacheDir)
    $CorruptDll = Join-Path $CacheDir "Probe.Recover-${Hash16}.dll"
    [IO.File]::WriteAllBytes($CorruptDll, [Text.Encoding]::ASCII.GetBytes('CORRUPT_DLL_PAYLOAD'))

    $AsmCacheModule = (Join-Path $CoreRoot 'Libraries/AssemblyCache.psm1').Replace("'", "''")
    $EscSrc = $SrcPath.Replace("'", "''")
    $Code = @"
Import-Module '$AsmCacheModule' -ErrorAction Stop
`$r = Import-DumplingsManagedAssembly -Name 'Probe.Recover' -Path '$EscSrc' -RequiredType 'Dumplings.CacheTest.RecoverFixture' -PassThru
[ordered]@{ Source = `$r.Source; Answer = [Dumplings.CacheTest.RecoverFixture]::Answer(); Path = `$r.AssemblyPath } | ConvertTo-Json -Compress
"@

    $Recovered = Invoke-ChildPwshJson -Code $Code -Environment @{ DUMPLINGS_ASSEMBLY_CACHE = $CacheDir }
    $Recovered.Source | Should -BeExactly 'CompiledToCache'
    $Recovered.Answer | Should -Be 42

    $HitAfterRecover = Invoke-ChildPwshJson -Code $Code -Environment @{ DUMPLINGS_ASSEMBLY_CACHE = $CacheDir }
    $HitAfterRecover.Source | Should -BeExactly 'CacheHit'
    $HitAfterRecover.Answer | Should -Be 42

    # File-blocking cache directory forces graceful in-memory fallback.
    $BlockingFile = Join-Path $WorkDir 'not-a-directory'
    [IO.File]::WriteAllText($BlockingFile, 'block')
    $Fallback = Invoke-ChildPwshJson -Code $Code -Environment @{ DUMPLINGS_ASSEMBLY_CACHE = $BlockingFile }
    $Fallback.Source | Should -BeExactly 'CompiledInMemory'
    $Fallback.Answer | Should -Be 42
  }
}

Describe 'Compiled C# YamlDotNet task document reader parity' {
  BeforeEach {
    $WorkDir = (New-Item -ItemType Directory -Path (Join-Path $TestDrive ([guid]::NewGuid().ToString('N')))).FullName
  }

  It 'initializes YamlDotNet fast parser and matches ConvertFrom-Yaml -Ordered -AllDocuments on legacy maps' {
    Execution\Initialize-DumplingsYamlFast | Should -BeTrue
    [Dumplings.Core.TaskDependencyPlanner]::IsYamlFastInitialized | Should -BeTrue

    $YamlPath = Join-Path $WorkDir 'Config.yaml'
    $YamlText = @'
Type: PackageTask
WinGetIdentifier: Contoso.App
Skip: false
Priority: 10
LargeNumber: 3000000000
Ratio: 1.25
VersionString: '1.0'
NullField: ~
EmptyField:
DependsOn:
  - '#Shared'
  - 'Vendor.Base'
Source:
  Provider: GitHub
  Options:
    Repository: contoso/app
    Prerelease: true
    TagStr: !!str 123
'@
    [IO.File]::WriteAllText($YamlPath, $YamlText)

    $FastDoc = Execution\Read-DumplingsYamlDocument -Path $YamlPath
    $RefDoc = powershell-yaml\ConvertFrom-Yaml -Yaml $YamlText -Ordered -AllDocuments

    $FastDoc | Should -BeOfType ([Collections.Specialized.OrderedDictionary])
    @($FastDoc.get_Keys()) | Should -BeExactly @($RefDoc.get_Keys())
    $FastDoc['Type'] | Should -BeExactly $RefDoc['Type']
    $FastDoc['Skip'] | Should -BeFalse
    $FastDoc['Priority'] | Should -Be 10
    $FastDoc['LargeNumber'] | Should -Be 3000000000L
    $FastDoc['Ratio'] | Should -Be 1.25
    $FastDoc['VersionString'] | Should -BeOfType ([string])
    $FastDoc['VersionString'] | Should -BeExactly '1.0'
    $FastDoc['NullField'] | Should -BeNullOrEmpty
    $FastDoc['EmptyField'] | Should -BeNullOrEmpty
    $FastDoc['DependsOn'] | Should -BeExactly @('#Shared', 'Vendor.Base')
    $FastDoc['Source']['Provider'] | Should -BeExactly 'GitHub'
    $FastDoc['Source']['Options']['Prerelease'] | Should -BeTrue
    $FastDoc['Source']['Options']['TagStr'] | Should -BeOfType ([string])
    $FastDoc['Source']['Options']['TagStr'] | Should -BeExactly '123'
  }

  It 'matches ConvertFrom-Yaml -AllDocuments shapes for sequences, multi-document files, and empty files' {
    $SeqPath = Join-Path $WorkDir 'Rows.yaml'
    [IO.File]::WriteAllText($SeqPath, "- id: task`n  name: Task.Package`n  config:`n    Skip: true`n")
    $SeqDoc = Execution\Read-DumplingsYamlDocument -Path $SeqPath
    ($SeqDoc -is [Collections.IList]) | Should -BeTrue
    ($SeqDoc -is [array]) | Should -BeFalse
    $SeqDoc.Count | Should -Be 1
    $SeqDoc[0]['id'] | Should -BeExactly 'task'
    $SeqDoc[0]['config']['Skip'] | Should -BeTrue

    $MultiPath = Join-Path $WorkDir 'Multi.yaml'
    [IO.File]::WriteAllText($MultiPath, "a: 1`n---`nb: 2`n")
    $MultiDoc = Execution\Read-DumplingsYamlDocument -Path $MultiPath
    ($MultiDoc -is [array]) | Should -BeTrue
    $MultiDoc.Count | Should -Be 2

    $EmptyPath = Join-Path $WorkDir 'Empty.yaml'
    [IO.File]::WriteAllText($EmptyPath, "# comment only`n")
    $EmptyDoc = Execution\Read-DumplingsYamlDocument -Path $EmptyPath
    $EmptyDoc | Should -BeNullOrEmpty
  }

  It 'bulk-reads task Config.yaml files directly in C# via ReadTaskConfigDocuments' {
    Execution\Initialize-DumplingsYamlFast | Should -BeTrue
    foreach ($Name in 'Alpha', 'Beta') {
      $Dir = (New-Item -ItemType Directory -Path (Join-Path $WorkDir $Name)).FullName
      [IO.File]::WriteAllText((Join-Path $Dir 'Config.yaml'), "Type: SimpleTask`nLabel: $Name`n")
    }
    $ConfigPaths = [Dumplings.Core.TaskDependencyPlanner]::ScanTaskConfigPaths($WorkDir)
    $Docs = [Dumplings.Core.TaskDependencyPlanner]::ReadTaskConfigDocuments($ConfigPaths, [string[]]@('Alpha', 'Beta'))
    $Docs.Count | Should -Be 2
    $Docs['Alpha']['Label'] | Should -BeExactly 'Alpha'
    $Docs['Beta']['Label'] | Should -BeExactly 'Beta'
    { [Dumplings.Core.TaskDependencyPlanner]::ReadTaskConfigDocuments($ConfigPaths, [string[]]@('Missing')) } | Should -Throw '*does not exist*'
  }
}
