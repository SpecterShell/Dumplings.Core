# SPDX-License-Identifier: Apache-2.0

$Script:DumplingsLogSink = $null

function Get-DumplingsLogSink {
  <#
  .SYNOPSIS
    Return the active runspace-local log sink scriptblock, or $null when using built-in console output.
  #>
  [OutputType([scriptblock])]
  param ()
  return $Script:DumplingsLogSink
}

function Set-DumplingsLogSink {
  <#
  .SYNOPSIS
    Register or clear the runspace-local log sink used by Write-Log (for host.logger plugins).
  .PARAMETER Sink
    Scriptblock invoked as (& $Sink $Object $Level $Identifier). Pass $null to restore default console logging.
  .OUTPUTS
    The previously registered log sink scriptblock, or $null, for clean Effect-based restoration.
  #>
  [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Registers an in-memory log sink callback for the current runspace.')]
  [OutputType([scriptblock])]
  param ([AllowNull()][scriptblock]$Sink)
  $Previous = $Script:DumplingsLogSink
  $Script:DumplingsLogSink = $Sink
  return $Previous
}

function Write-Log {
  <#
  .SYNOPSIS
    Write a colored runner or task message without changing pipeline output.
  .PARAMETER Object
    Message content, including pipeline input.
  .PARAMETER Identifier
    Optional prefix components. Defaults to the current worker/task context.
  .PARAMETER Level
    Existing runner log level; parser diagnostics retain their separate policy.
  #>
  param (
    [Parameter(Position = 0, ValueFromPipeline, Mandatory)]$Object,
    [string[]]$Identifier = (Get-Variable DumplingsLogIdentifier -Scope Global -ValueOnly -ErrorAction SilentlyContinue),
    [ValidateSet('Verbose', 'Log', 'Info', 'Warning', 'Error')][string]$Level = 'Log'
  )
  process {
    if ($null -ne $Script:DumplingsLogSink) {
      $null = & $Script:DumplingsLogSink $Object $Level $Identifier
      return
    }
    $Color = switch ($Level) {
      Verbose { "`e[32m" }
      Info { "`e[34m" }
      Warning { "`e[33m" }
      Error { "`e[31m" }
      default { "`e[39m" }
    }
    $Prefix = (@($Identifier).Where({ -not [string]::IsNullOrEmpty($_) }).ForEach({ "[${_}]" })) -join ''
    if ($Prefix) { Write-Host "${Color}`e[1m${Prefix}`e[22m ${Object}`e[0m" }
    else { Write-Host "${Color}${Object}`e[0m" }
  }
}

Export-ModuleMember -Function Write-Log, Set-DumplingsLogSink, Get-DumplingsLogSink
