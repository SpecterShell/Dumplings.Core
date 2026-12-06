# SPDX-License-Identifier: Apache-2.0
# Scoped synchronization helpers used by the Dumplings runner and task scripts.

$Script:PosixThreadGates = [System.Collections.Concurrent.ConcurrentDictionary[string, System.Threading.SemaphoreSlim]]::new([StringComparer]::Ordinal)

function ConvertTo-DumplingsPosixLockName {
  <#
  .SYNOPSIS
    Normalize a Windows-style Local\ or Global\ mutex name into a POSIX-safe lock identifier.
  #>
  [CmdletBinding()]
  [OutputType([string])]
  param ([Parameter(Mandatory)][ValidateNotNullOrWhiteSpace()][string]$Name)

  $Prefix = 'n-'
  $Body = $Name
  if ($Body.StartsWith('Local\', [StringComparison]::OrdinalIgnoreCase)) {
    $Prefix = 'l-'
    $Body = $Body.Substring(6)
  } elseif ($Body.StartsWith('Global\', [StringComparison]::OrdinalIgnoreCase)) {
    $Prefix = 'g-'
    $Body = $Body.Substring(7)
  }
  $Sanitized = $Body -replace '[^A-Za-z0-9._-]', '_'
  if ([string]::IsNullOrEmpty($Sanitized)) { $Sanitized = 'lock' }
  $Candidate = "${Prefix}${Sanitized}"
  if ($Candidate.Length -gt 80) {
    $Hash = [Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($Name))).ToLowerInvariant().Substring(0, 16)
    $Candidate = $Candidate.Substring(0, 63) + '-' + $Hash
  }
  return $Candidate
}

function Get-DumplingsPosixLockDirectory {
  if (-not [string]::IsNullOrWhiteSpace($env:XDG_RUNTIME_DIR)) {
    return [IO.Path]::GetFullPath((Join-Path $env:XDG_RUNTIME_DIR 'dumplings-locks'))
  }
  return [IO.Path]::GetFullPath((Join-Path ([IO.Path]::GetTempPath()) 'dumplings-locks'))
}

function Use-DumplingsPosixNamedLock {
  param (
    [Parameter(Mandatory)][string]$Name,
    [Parameter(Mandatory)][scriptblock]$ScriptBlock,
    [int]$TimeoutMilliseconds = [System.Threading.Timeout]::Infinite,
    [string]$LockDirectory
  )

  $SafeName = ConvertTo-DumplingsPosixLockName -Name $Name
  $Dir = if ([string]::IsNullOrWhiteSpace($LockDirectory)) { Get-DumplingsPosixLockDirectory } else { [IO.Path]::GetFullPath($LockDirectory) }
  $null = [IO.Directory]::CreateDirectory($Dir)
  $LockPath = Join-Path $Dir "${SafeName}.lock"

  $Gate = $Script:PosixThreadGates.GetOrAdd($LockPath, [Func[string, System.Threading.SemaphoreSlim]] { param($k) [System.Threading.SemaphoreSlim]::new(1, 1) })
  $Deadline = if ($TimeoutMilliseconds -eq [System.Threading.Timeout]::Infinite) {
    $null
  } else {
    [Diagnostics.Stopwatch]::GetTimestamp() + [long](($TimeoutMilliseconds / 1000.0) * [Diagnostics.Stopwatch]::Frequency)
  }

  $GateAcquired = $false
  $LockStream = $null
  try {
    $GateAcquired = $Gate.Wait($TimeoutMilliseconds)
    if (-not $GateAcquired) {
      throw [System.TimeoutException]::new("Timed out waiting for mutex '${Name}' after ${TimeoutMilliseconds} ms.")
    }

    $DelayMs = 10
    while ($true) {
      try {
        $LockStream = [IO.FileStream]::new($LockPath, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
        break
      } catch [IO.IOException] {
        if ($null -ne $Deadline) {
          $RemainingMs = [int](($Deadline - [Diagnostics.Stopwatch]::GetTimestamp()) * 1000.0 / [Diagnostics.Stopwatch]::Frequency)
          if ($RemainingMs -le 0) {
            throw [System.TimeoutException]::new("Timed out waiting for mutex '${Name}' after ${TimeoutMilliseconds} ms.")
          }
          [Threading.Thread]::Sleep([Math]::Min($DelayMs, $RemainingMs))
        } else {
          [Threading.Thread]::Sleep($DelayMs)
        }
        if ($DelayMs -lt 50) { $DelayMs = [Math]::Min(50, $DelayMs * 2) }
      }
    }

    & $ScriptBlock
  } finally {
    if ($null -ne $LockStream) { $LockStream.Dispose() }
    if ($GateAcquired) { $null = $Gate.Release() }
  }
}

function Use-Mutex {
  <#
  .SYNOPSIS
    Execute a script block while owning a mutex.
  .PARAMETER Name
    The name of a mutex to open or create. Named mutexes can coordinate other processes.
    On Windows uses kernel named Mutexes; on Linux/macOS maps Local\/Global\ names to
    POSIX-safe per-user file locks paired with an in-process thread gate.
  .PARAMETER Mutex
    An existing mutex owned and disposed by the caller.
  .PARAMETER ScriptBlock
    The operation to execute while the mutex is held.
  .PARAMETER TimeoutMilliseconds
    The maximum time to wait for the mutex, or -1 to wait indefinitely.
  .OUTPUTS
    The unchanged pipeline output produced by ScriptBlock.
  #>
  [CmdletBinding(DefaultParameterSetName = 'Name')]
  param (
    [Parameter(Mandatory, ParameterSetName = 'Name')]
    [ValidateNotNullOrWhiteSpace()]
    [string]$Name,

    [Parameter(Mandatory, ParameterSetName = 'Object')]
    [ValidateNotNull()]
    [System.Threading.Mutex]$Mutex,

    [Parameter(Mandatory, Position = 0)]
    [ValidateNotNull()]
    [scriptblock]$ScriptBlock,

    [Parameter()]
    [ValidateRange(-1, [int]::MaxValue)]
    [int]$TimeoutMilliseconds = [System.Threading.Timeout]::Infinite
  )

  $OwnsMutexObject = $PSCmdlet.ParameterSetName -ceq 'Name'
  if ($OwnsMutexObject -and -not $IsWindows) {
    Use-DumplingsPosixNamedLock -Name $Name -ScriptBlock $ScriptBlock -TimeoutMilliseconds $TimeoutMilliseconds
    return
  }

  if ($OwnsMutexObject) { $Mutex = [System.Threading.Mutex]::new($false, $Name) }

  $Acquired = $false
  try {
    try {
      $Acquired = $Mutex.WaitOne($TimeoutMilliseconds)
    } catch [System.Threading.AbandonedMutexException] {
      # An abandoned mutex is granted to this thread despite the exception.
      $Acquired = $true
    }

    if (-not $Acquired) {
      $Description = $OwnsMutexObject ? "mutex '${Name}'" : 'the supplied mutex'
      throw [System.TimeoutException]::new("Timed out waiting for ${Description} after ${TimeoutMilliseconds} ms.")
    }

    & $ScriptBlock
  } finally {
    if ($Acquired) { $Mutex.ReleaseMutex() }
    if ($OwnsMutexObject) { $Mutex.Dispose() }
  }
}

function Use-Semaphore {
  <#
  .SYNOPSIS
    Execute a script block while holding one slot from a semaphore.
  .PARAMETER Semaphore
    An existing Semaphore or SemaphoreSlim owned and disposed by the caller.
  .PARAMETER ScriptBlock
    The operation to execute while the semaphore slot is held.
  .PARAMETER TimeoutMilliseconds
    The maximum time to wait for a slot, or -1 to wait indefinitely.
  .OUTPUTS
    The unchanged pipeline output produced by ScriptBlock.
  #>
  [CmdletBinding()]
  param (
    [Parameter(Mandatory)]
    [ValidateScript({ $_ -is [System.Threading.Semaphore] -or $_ -is [System.Threading.SemaphoreSlim] })]
    [object]$Semaphore,

    [Parameter(Mandatory, Position = 0)]
    [ValidateNotNull()]
    [scriptblock]$ScriptBlock,

    [Parameter()]
    [ValidateRange(-1, [int]::MaxValue)]
    [int]$TimeoutMilliseconds = [System.Threading.Timeout]::Infinite
  )

  $Acquired = $Semaphore -is [System.Threading.SemaphoreSlim] ?
  $Semaphore.Wait($TimeoutMilliseconds) :
  $Semaphore.WaitOne($TimeoutMilliseconds)
  if (-not $Acquired) {
    throw [System.TimeoutException]::new("Timed out waiting for the supplied semaphore after ${TimeoutMilliseconds} ms.")
  }

  try {
    & $ScriptBlock
  } finally {
    $null = $Semaphore.Release()
  }
}

function Use-Monitor {
  <#
  .SYNOPSIS
    Execute a script block while holding the monitor for an object.
  .PARAMETER InputObject
    The reference object whose monitor should be acquired.
  .PARAMETER ScriptBlock
    The operation to execute while the monitor is held.
  .PARAMETER TimeoutMilliseconds
    The maximum time to wait for the monitor, or -1 to wait indefinitely.
  .OUTPUTS
    The unchanged pipeline output produced by ScriptBlock.
  #>
  [CmdletBinding()]
  param (
    [Parameter(Mandatory)]
    [ValidateNotNull()]
    [object]$InputObject,

    [Parameter(Mandatory, Position = 0)]
    [ValidateNotNull()]
    [scriptblock]$ScriptBlock,

    [Parameter()]
    [ValidateRange(-1, [int]::MaxValue)]
    [int]$TimeoutMilliseconds = [System.Threading.Timeout]::Infinite
  )

  $Acquired = [System.Threading.Monitor]::TryEnter($InputObject, $TimeoutMilliseconds)
  if (-not $Acquired) {
    throw [System.TimeoutException]::new("Timed out waiting for the supplied object's monitor after ${TimeoutMilliseconds} ms.")
  }

  try {
    & $ScriptBlock
  } finally {
    [System.Threading.Monitor]::Exit($InputObject)
  }
}

Export-ModuleMember -Function Use-Mutex, Use-Semaphore, Use-Monitor, ConvertTo-DumplingsPosixLockName
