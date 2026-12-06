# SPDX-License-Identifier: Apache-2.0
#Requires -Version 7.4

$Script:AssemblyCacheSchemaVersion = 'v1'
$Script:PosixAssemblyGates = [Collections.Concurrent.ConcurrentDictionary[string, Threading.SemaphoreSlim]]::new([StringComparer]::Ordinal)

function Get-DumplingsAssemblyCacheDirectory {
  <#
  .SYNOPSIS
    Resolve the disk directory used to cache compiled C# assemblies outside Git.
  .DESCRIPTION
    Honors $env:DUMPLINGS_ASSEMBLY_CACHE when set. Setting DUMPLINGS_ASSEMBLY_CACHE to
    '0', 'off', 'none', or 'false' disables disk caching and returns $null.
    Otherwise defaults to a per-user cache directory outside the repository.
  .OUTPUTS
    Absolute cache directory path, or $null when disk caching is disabled.
  #>
  [CmdletBinding()]
  [OutputType([string])]
  param ()

  $Override = $env:DUMPLINGS_ASSEMBLY_CACHE
  if (-not [string]::IsNullOrWhiteSpace($Override)) {
    $Trimmed = $Override.Trim()
    if ($Trimmed -in '0', 'off', 'none', 'false') { return $null }
    return [IO.Path]::GetFullPath($Trimmed)
  }

  if ($IsWindows) {
    if (-not [string]::IsNullOrWhiteSpace($env:LOCALAPPDATA)) {
      return [IO.Path]::GetFullPath((Join-Path $env:LOCALAPPDATA 'Dumplings/AssemblyCache'))
    }
    return [IO.Path]::GetFullPath((Join-Path ([IO.Path]::GetTempPath()) 'Dumplings/AssemblyCache'))
  }

  if (-not [string]::IsNullOrWhiteSpace($env:XDG_CACHE_HOME)) {
    return [IO.Path]::GetFullPath((Join-Path $env:XDG_CACHE_HOME 'dumplings/assemblies'))
  }
  if (-not [string]::IsNullOrWhiteSpace($HOME)) {
    return [IO.Path]::GetFullPath((Join-Path $HOME '.cache/dumplings/assemblies'))
  }
  return [IO.Path]::GetFullPath((Join-Path ([IO.Path]::GetTempPath()) 'dumplings/assemblies'))
}

function Get-DumplingsAssemblyCacheKey {
  <#
  .SYNOPSIS
    Compute a deterministic SHA-256 cache key for one or more C# source files and build inputs.
  .PARAMETER SourcePath
    Ordered list of C# source file paths.
  .PARAMETER CompilerOptions
    Optional compiler switches passed to Add-Type.
  .PARAMETER ReferencedAssemblies
    Optional referenced assembly names or filesystem paths passed to Add-Type.
  .PARAMETER SchemaVersion
    Cache key schema version token. Defaults to v1.
  .OUTPUTS
    Lowercase 64-character hexadecimal SHA-256 digest.
  #>
  [CmdletBinding()]
  [OutputType([string])]
  param (
    [Parameter(Mandatory)][string[]]$SourcePath,
    [string[]]$CompilerOptions = @(),
    [string[]]$ReferencedAssemblies = @(),
    [string]$SchemaVersion = $Script:AssemblyCacheSchemaVersion
  )

  $Platform = if ($IsWindows) { 'Windows' } elseif ($IsLinux) { 'Linux' } elseif ($IsMacOS) { 'macOS' } else { 'Other' }
  $Utf8 = [Text.UTF8Encoding]::new($false)
  $Hasher = [Security.Cryptography.IncrementalHash]::CreateHash([Security.Cryptography.HashAlgorithmName]::SHA256)
  try {
    $AppendField = {
      param ([string]$Tag, [string]$Value)
      $Bytes = $Utf8.GetBytes("${Tag}=${Value}`0")
      $Hasher.AppendData($Bytes)
    }

    & $AppendField 'schema' $SchemaVersion
    & $AppendField 'framework' ([Runtime.InteropServices.RuntimeInformation]::FrameworkDescription)
    & $AppendField 'runtime' ([Environment]::Version.ToString())
    & $AppendField 'platform' $Platform
    & $AppendField 'arch' ([Runtime.InteropServices.RuntimeInformation]::ProcessArchitecture.ToString())
    & $AppendField 'ps' ($PSVersionTable.PSVersion.ToString())

    foreach ($Opt in $CompilerOptions) {
      & $AppendField 'opt' ([string]$Opt)
    }

    foreach ($Ref in $ReferencedAssemblies) {
      $RefText = [string]$Ref
      if (-not [string]::IsNullOrWhiteSpace($RefText) -and [IO.File]::Exists($RefText)) {
        $Info = [IO.FileInfo]::new($RefText)
        & $AppendField 'ref-file' ("$($Info.Name)|$($Info.Length)|$($Info.LastWriteTimeUtc.Ticks)")
      } else {
        & $AppendField 'ref-name' $RefText
      }
    }

    foreach ($File in $SourcePath) {
      $Full = [IO.Path]::GetFullPath($File)
      if (-not [IO.File]::Exists($Full)) {
        throw [IO.FileNotFoundException]::new("Managed source file not found: '$Full'.", $Full)
      }
      # Normalize CRLF -> LF so line-ending differences across checkouts do not churn cache keys.
      $Normalized = [IO.File]::ReadAllText($Full).Replace("`r`n", "`n")
      & $AppendField 'src-name' ([IO.Path]::GetFileName($Full))
      $ContentBytes = $Utf8.GetBytes($Normalized)
      $Hasher.AppendData($ContentBytes)
      $Hasher.AppendData([byte[]]@(0))
    }

    return [Convert]::ToHexString($Hasher.GetHashAndReset()).ToLowerInvariant()
  } finally {
    $Hasher.Dispose()
  }
}

function Test-LoadedManagedTypeSet {
  param ([string[]]$RequiredType)
  foreach ($TypeName in $RequiredType) {
    if (-not ($TypeName -as [type])) { return $false }
  }
  return $true
}

function Import-DumplingsManagedAssembly {
  <#
  .SYNOPSIS
    Load managed C# types using a content-hash disk assembly cache with automatic fallback.
  .DESCRIPTION
    Checks whether all RequiredType entries are already loaded. On cold process startup,
    computes a SHA-256 key over the source files, compiler options, referenced assemblies,
    and runtime identity. On cache hit, loads the precompiled DLL directly via
    [Reflection.Assembly]::LoadFrom to bypass Roslyn startup. On miss, compiles via
    Add-Type -OutputAssembly into a unique temporary file and atomically publishes it.
    Falls back cleanly to in-memory Add-Type if the cache is disabled, unwritable, or corrupt.
  .PARAMETER Name
    Logical assembly name prefix used in cached DLL filenames (<Name>-<Hash16>.dll).
  .PARAMETER Path
    One or more C# source file paths to compile together.
  .PARAMETER RequiredType
    One or more fully qualified type names expected to resolve after loading.
  .PARAMETER CompilerOptions
    Optional compiler switches passed to Add-Type.
  .PARAMETER ReferencedAssemblies
    Optional assembly names or paths passed to Add-Type.
  .PARAMETER CacheDirectory
    Optional override for the disk cache directory. Defaults to Get-DumplingsAssemblyCacheDirectory.
  .PARAMETER DisableCache
    Bypass the disk cache and compile directly in memory via Add-Type.
  .PARAMETER PassThru
    Return a diagnostic record with Loaded, Source, AssemblyPath, and CacheKey.
  #>
  [CmdletBinding()]
  param (
    [Parameter(Mandatory)][ValidateNotNullOrWhiteSpace()][string]$Name,
    [Parameter(Mandatory)][string[]]$Path,
    [Parameter(Mandatory)][string[]]$RequiredType,
    [string[]]$CompilerOptions = @(),
    [string[]]$ReferencedAssemblies = @(),
    [AllowNull()][string]$CacheDirectory,
    [switch]$DisableCache,
    [switch]$PassThru
  )

  if (Test-LoadedManagedTypeSet -RequiredType $RequiredType) {
    if ($PassThru) {
      return [pscustomobject]@{
        Loaded       = $true
        Source       = 'AlreadyLoaded'
        AssemblyPath = $null
        CacheKey     = $null
      }
    }
    return
  }

  $ResolvedPaths = @(foreach ($Item in $Path) { [IO.Path]::GetFullPath($Item) })
  $FullKey = Get-DumplingsAssemblyCacheKey -SourcePath $ResolvedPaths -CompilerOptions $CompilerOptions -ReferencedAssemblies $ReferencedAssemblies
  $Hash16 = $FullKey.Substring(0, 16)
  $SafeName = $Name -replace '[^A-Za-z0-9._-]', '_'
  if ([string]::IsNullOrWhiteSpace($SafeName)) { $SafeName = 'DumplingsAssembly' }

  $EffectiveCacheDir = if ($DisableCache) {
    $null
  } elseif ($PSBoundParameters.ContainsKey('CacheDirectory')) {
    if ([string]::IsNullOrWhiteSpace($CacheDirectory)) { $null } else { [IO.Path]::GetFullPath($CacheDirectory) }
  } else {
    Get-DumplingsAssemblyCacheDirectory
  }

  $AddTypeBase = @{
    LiteralPath = $ResolvedPaths
    ErrorAction = 'Stop'
  }
  if ($CompilerOptions.Count -gt 0) { $AddTypeBase['CompilerOptions'] = $CompilerOptions }
  if ($ReferencedAssemblies.Count -gt 0) { $AddTypeBase['ReferencedAssemblies'] = $ReferencedAssemblies }

  $LoadSource = $null
  $LoadedPath = $null
  $Gate = $null
  $PosixGate = $null
  $PosixLockStream = $null
  $Acquired = $false
  try {
    if ($IsWindows) {
      $MutexName = "Local\Dumplings-Asm-${SafeName}-${Hash16}"
      $Gate = [Threading.Mutex]::new($false, $MutexName)
      try { $Acquired = $Gate.WaitOne(120000) } catch [Threading.AbandonedMutexException] { $Acquired = $true }
      if (-not $Acquired) { throw "Timed out loading managed assembly '$Name'." }
    } else {
      $LockKey = "Dumplings-Asm-${SafeName}-${Hash16}"
      $PosixGate = $Script:PosixAssemblyGates.GetOrAdd($LockKey, [Func[string, Threading.SemaphoreSlim]] { param($k) [Threading.SemaphoreSlim]::new(1, 1) })
      $Acquired = $PosixGate.Wait(120000)
      if (-not $Acquired) { throw "Timed out loading managed assembly '$Name'." }
      $LockDir = if (-not [string]::IsNullOrWhiteSpace($env:XDG_RUNTIME_DIR)) {
        Join-Path $env:XDG_RUNTIME_DIR 'dumplings-locks'
      } else {
        Join-Path ([IO.Path]::GetTempPath()) 'dumplings-locks'
      }
      try {
        $null = [IO.Directory]::CreateDirectory($LockDir)
        $LockFile = Join-Path $LockDir "${LockKey}.lock"
        $Deadline = [Diagnostics.Stopwatch]::GetTimestamp() + [long](120.0 * [Diagnostics.Stopwatch]::Frequency)
        $DelayMs = 10
        while ($true) {
          try {
            $PosixLockStream = [IO.FileStream]::new($LockFile, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
            break
          } catch [IO.IOException] {
            if ([Diagnostics.Stopwatch]::GetTimestamp() -ge $Deadline) { throw "Timed out loading managed assembly '$Name'." }
            [Threading.Thread]::Sleep($DelayMs)
            if ($DelayMs -lt 50) { $DelayMs = [Math]::Min(50, $DelayMs * 2) }
          }
        }
      } catch {
        # If the POSIX lock directory itself is unwritable, in-process gate + atomic publish still keep execution safe.
        $PosixLockStream = $null
      }
    }

    if (Test-LoadedManagedTypeSet -RequiredType $RequiredType) {
      $LoadSource = 'AlreadyLoaded'
    } else {
      if ($null -ne $EffectiveCacheDir) {
        $TargetDll = Join-Path $EffectiveCacheDir "${SafeName}-${Hash16}.dll"

        # 1. Try loading from an existing cached DLL without invoking Roslyn.
        if ([IO.File]::Exists($TargetDll)) {
          try {
            $null = [Reflection.Assembly]::LoadFrom($TargetDll)
            if (Test-LoadedManagedTypeSet -RequiredType $RequiredType) {
              $LoadSource = 'CacheHit'
              $LoadedPath = $TargetDll
            } else {
              try { [IO.File]::Delete($TargetDll) } catch { $null = $_ }
            }
          } catch {
            # Corrupt or incompatible cached DLL: remove best-effort and recompile.
            try { [IO.File]::Delete($TargetDll) } catch { $null = $_ }
          }
        }

        # 2. On miss or corrupt recovery, compile to a unique temp file and publish atomically.
        if ($null -eq $LoadSource) {
          $TempDll = $null
          try {
            $null = [IO.Directory]::CreateDirectory($EffectiveCacheDir)
            $TempDll = Join-Path $EffectiveCacheDir "${SafeName}-${Hash16}.${PID}.$([guid]::NewGuid().ToString('N').Substring(0, 8)).tmp.dll"
            $EmitParams = $AddTypeBase.Clone()
            $EmitParams['OutputAssembly'] = $TempDll
            Add-Type @EmitParams

            $PublishedPath = $TargetDll
            try {
              [IO.File]::Move($TempDll, $TargetDll, $true)
            } catch {
              # Another process may have already published and locked TargetDll.
              if ([IO.File]::Exists($TargetDll)) {
                try { [IO.File]::Delete($TempDll) } catch { $null = $_ }
                $PublishedPath = $TargetDll
              } else {
                $PublishedPath = $TempDll
              }
            }
            $TempDll = $null

            $null = [Reflection.Assembly]::LoadFrom($PublishedPath)
            if (Test-LoadedManagedTypeSet -RequiredType $RequiredType) {
              $LoadSource = 'CompiledToCache'
              $LoadedPath = $PublishedPath
            }
          } catch {
            if ($TempDll -and [IO.File]::Exists($TempDll)) {
              try { [IO.File]::Delete($TempDll) } catch { $null = $_ }
            }
          }
        }
      }

      # 3. Graceful fallback: compile in memory (also surfaces any real C# syntax/compile errors).
      if ($null -eq $LoadSource) {
        Add-Type @AddTypeBase
        if (-not (Test-LoadedManagedTypeSet -RequiredType $RequiredType)) {
          throw "Managed assembly '$Name' compiled without exposing all required types: $($RequiredType -join ', ')."
        }
        $LoadSource = 'CompiledInMemory'
      }
    }
  } finally {
    if ($null -ne $PosixLockStream) { $PosixLockStream.Dispose() }
    if ($null -ne $PosixGate -and $Acquired) { $null = $PosixGate.Release() }
    if ($null -ne $Gate) {
      if ($Acquired) { $Gate.ReleaseMutex() }
      $Gate.Dispose()
    }
  }

  if ($PassThru) {
    return [pscustomobject]@{
      Loaded       = $true
      Source       = $LoadSource
      AssemblyPath = $LoadedPath
      CacheKey     = $FullKey
    }
  }
}

Export-ModuleMember -Function Get-DumplingsAssemblyCacheDirectory, Get-DumplingsAssemblyCacheKey, Import-DumplingsManagedAssembly
