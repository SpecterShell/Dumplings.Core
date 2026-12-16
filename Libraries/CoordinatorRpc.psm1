# SPDX-License-Identifier: Apache-2.0
#Requires -Version 7.6

Import-Module (Join-Path $PSScriptRoot 'AssemblyCache.psm1') -Scope Local -ErrorAction Stop

$IpcBrokerSourcePath = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..' 'Assets' 'IpcBroker.cs'))
AssemblyCache\Import-DumplingsManagedAssembly `
  -Name 'Dumplings.Core.IpcBroker' `
  -Path $IpcBrokerSourcePath `
  -RequiredType @('Dumplings.Core.CoordinatorIpcServer', 'Dumplings.Core.CoordinatorIpcClient', 'Dumplings.Core.CoordinatorRpcRequest')

function New-DumplingsCoordinatorRpcBroker {
  <#
  .SYNOPSIS
    Create a coordinator-owned IPC RPC broker for Process-isolated child workers.
  #>
  [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Creates a run-scoped IPC broker object.')]
  [CmdletBinding()]
  param (
    [Collections.Concurrent.ConcurrentDictionary[string, Collections.Concurrent.ConcurrentDictionary[string, string]]]$ClaimNamespaces
  )

  $Handlers = [Collections.Generic.Dictionary[string, scriptblock]]::new([StringComparer]::Ordinal)
  if ($null -eq $ClaimNamespaces) {
    $ClaimNamespaces = [Collections.Concurrent.ConcurrentDictionary[string, Collections.Concurrent.ConcurrentDictionary[string, string]]]::new([StringComparer]::Ordinal)
  }
  $Handlers['core.claim.acquire'] = {
    param($Params)
    $Namespace = [string]$Params['Namespace']
    $Key = [string]$Params['Key']
    $Owner = [string]$Params['Owner']
    $AllowOwner = @($Params['AllowOwner'] | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) })
    if ([string]::IsNullOrWhiteSpace($Namespace) -or [string]::IsNullOrWhiteSpace($Key) -or [string]::IsNullOrWhiteSpace($Owner)) {
      throw 'core.claim.acquire requires Namespace, Key, and Owner.'
    }
    $Table = $ClaimNamespaces.GetOrAdd(
      $Namespace,
      [Func[string, Collections.Concurrent.ConcurrentDictionary[string, string]]] {
        param($ns)
        [Collections.Concurrent.ConcurrentDictionary[string, string]]::new([StringComparer]::OrdinalIgnoreCase)
      }
    )
    [string]$ExistingOwner = $null
    if ($Table.TryAdd($Key, $Owner)) {
      return @{ Acquired = $true; Owner = $Owner }
    }
    $null = $Table.TryGetValue($Key, [ref]$ExistingOwner)
    $Allowed = ($ExistingOwner -ceq $Owner) -or (@($AllowOwner | Where-Object { $ExistingOwner -ceq [string]$_ }).Count -gt 0)
    return @{ Acquired = $Allowed; Owner = $ExistingOwner }
  }.GetNewClosure()
  $Server = [Dumplings.Core.CoordinatorIpcServer]::new()
  [pscustomobject]@{
    PSTypeName      = 'Dumplings.Core.CoordinatorRpcBroker'
    Server          = $Server
    PipeName        = $Server.PipeName
    AuthToken       = $Server.AuthToken
    Handlers        = $Handlers
    ClaimNamespaces = $ClaimNamespaces
  }
}

function Register-DumplingsCoordinatorRpcHandler {
  <#
  .SYNOPSIS
    Register a named RPC handler on the coordinator IPC broker during run startup.
  .PARAMETER Broker
    The coordinator RPC broker (supplied on $EventContext.CoordinatorRpc in runner:starting).
  .PARAMETER Method
    Case-sensitive RPC method name (e.g., 'plugin.operation').
  .PARAMETER Handler
    ScriptBlock receiving a single hashtable parameter ($Params) and returning a JSON-serializable result.
  #>
  [CmdletBinding()]
  param (
    [Parameter(Mandatory)]$Broker,
    [Parameter(Mandatory)][ValidateNotNullOrWhiteSpace()][string]$Method,
    [Parameter(Mandatory)][scriptblock]$Handler
  )

  if ($null -eq $Broker -or -not $Broker.PSObject.Properties['Handlers']) {
    throw 'A valid coordinator RPC broker is required.'
  }
  $Broker.Handlers[$Method] = $Handler
}

function Invoke-DumplingsCoordinatorRpcDrain {
  <#
  .SYNOPSIS
    Drain all queued child-worker RPC requests on the coordinator runspace.
  #>
  [CmdletBinding()]
  param (
    [Parameter(Mandatory)]$Broker
  )

  $Processed = 0
  $Request = $null
  while ($Broker.Server.TryDequeueRequest([ref]$Request)) {
    if (-not $Request.TryBeginExecution()) {
      continue
    }
    $Processed++
    try {
      $Handler = $null
      if (-not $Broker.Handlers.TryGetValue($Request.Method, [ref]$Handler)) {
        $Request.CompleteError("Unknown coordinator RPC method '$($Request.Method)'.")
        continue
      }
      $Params = if (-not [string]::IsNullOrWhiteSpace($Request.ParamsJson)) {
        $Request.ParamsJson | ConvertFrom-Json -AsHashtable -Depth 32 -DateKind String
      } else {
        @{}
      }
      $Result = & $Handler $Params
      $ResultJson = if ($null -eq $Result) {
        $null
      } else {
        $Result | ConvertTo-Json -Depth 32 -Compress
      }
      $Request.CompleteSuccess($ResultJson)
    } catch {
      $ErrMsg = if ($_.Exception -and -not [string]::IsNullOrWhiteSpace($_.Exception.Message)) {
        $_.Exception.Message
      } else {
        [string]$_
      }
      $Request.CompleteError($ErrMsg)
    }
  }
  return $Processed
}

function Set-DumplingsCoordinatorRpcClient {
  <#
  .SYNOPSIS
    Bind the current worker runspace to a coordinator IPC broker endpoint.
  #>
  [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Sets runspace-local worker IPC connection settings.')]
  [CmdletBinding()]
  param (
    [Parameter(Mandatory)][ValidateNotNullOrWhiteSpace()][string]$PipeName,
    [Parameter(Mandatory)][ValidateNotNullOrWhiteSpace()][string]$AuthToken
  )

  $Session = Get-Variable -Name DumplingsSessionStorage -Scope Global -ValueOnly -ErrorAction Ignore
  if ($null -eq $Session) {
    $Global:DumplingsSessionStorage = [ordered]@{}
    $Session = $Global:DumplingsSessionStorage
  }
  $Session['CoordinatorRpcClient'] = @{
    PipeName  = $PipeName
    AuthToken = $AuthToken
  }
}

function Clear-DumplingsCoordinatorRpcClient {
  <#
  .SYNOPSIS
    Detach the current worker runspace from its coordinator IPC broker endpoint.
  #>
  [CmdletBinding()]
  param ()

  $Session = Get-Variable -Name DumplingsSessionStorage -Scope Global -ValueOnly -ErrorAction Ignore
  if ($Session -is [Collections.IDictionary] -and $Session.Contains('CoordinatorRpcClient')) {
    $Session.Remove('CoordinatorRpcClient')
  }
}

function Test-DumplingsCoordinatorRpc {
  <#
  .SYNOPSIS
    Return $true when executing inside a worker connected to a coordinator IPC broker.
  #>
  [CmdletBinding()]
  [OutputType([bool])]
  param ()

  $Session = Get-Variable -Name DumplingsSessionStorage -Scope Global -ValueOnly -ErrorAction Ignore
  return [bool]($Session -is [Collections.IDictionary] -and $Session.Contains('CoordinatorRpcClient') -and $null -ne $Session['CoordinatorRpcClient'])
}

function Invoke-DumplingsCoordinatorRpc {
  <#
  .SYNOPSIS
    Invoke a registered RPC method on the coordinator process over the authenticated local IPC pipe.
  .PARAMETER Method
    Case-sensitive coordinator RPC method name.
  .PARAMETER Params
    Optional JSON-serializable parameter dictionary.
  .PARAMETER TimeoutMilliseconds
    Maximum wait time in milliseconds (default 15000).
  #>
  [CmdletBinding()]
  param (
    [Parameter(Mandatory)][ValidateNotNullOrWhiteSpace()][string]$Method,
    [Collections.IDictionary]$Params,
    [ValidateRange(100, 300000)][int]$TimeoutMilliseconds = 15000
  )

  $Session = Get-Variable -Name DumplingsSessionStorage -Scope Global -ValueOnly -ErrorAction Ignore
  $Client = if ($Session -is [Collections.IDictionary] -and $Session.Contains('CoordinatorRpcClient')) {
    $Session['CoordinatorRpcClient']
  } else {
    $null
  }
  if ($null -eq $Client) {
    throw "Cannot invoke coordinator RPC method '$Method' outside a brokered child process worker."
  }

  $ParamsJson = if ($null -ne $Params) { $Params | ConvertTo-Json -Depth 32 -Compress } else { $null }
  $ResultJson = [Dumplings.Core.CoordinatorIpcClient]::SendRequest(
    [string]$Client.PipeName,
    [string]$Client.AuthToken,
    $Method,
    $ParamsJson,
    $TimeoutMilliseconds
  )
  if ([string]::IsNullOrWhiteSpace($ResultJson)) { return $null }
  return ($ResultJson | ConvertFrom-Json -AsHashtable -Depth 32 -DateKind String)
}

Export-ModuleMember -Function New-DumplingsCoordinatorRpcBroker, Register-DumplingsCoordinatorRpcHandler, Invoke-DumplingsCoordinatorRpcDrain, Set-DumplingsCoordinatorRpcClient, Clear-DumplingsCoordinatorRpcClient, Test-DumplingsCoordinatorRpc, Invoke-DumplingsCoordinatorRpc
