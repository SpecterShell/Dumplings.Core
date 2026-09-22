# SPDX-License-Identifier: Apache-2.0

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

Export-ModuleMember -Function Write-Log
