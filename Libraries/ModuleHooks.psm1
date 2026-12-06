# Discover and invoke lifecycle hooks supplied by Dumplings submodules.

Import-Module (Join-Path $PSScriptRoot 'PluginLayout.psm1') -Scope Local -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'Completion.psm1') -Scope Local -ErrorAction Stop

$Script:DumplingsModuleHookNames = @(
  'RunnerStarting'
  'WorkerStarting'
  'BeforeTask'
  'AfterTask'
  'TaskCompleted'
  'WorkerStopping'
  'BeforeForcedWorkerStop'
  'RunnerStopping'
)
$Script:DumplingsCleanupHookNames = [System.Collections.Generic.HashSet[string]]::new(
  [string[]]@('AfterTask', 'TaskCompleted', 'WorkerStopping', 'BeforeForcedWorkerStop', 'RunnerStopping'),
  [System.StringComparer]::Ordinal
)

function Get-DumplingsModuleHookPlan {
  <#
  .SYNOPSIS
    Build a lifecycle hook plan from explicitly selected plugin directories.
  .PARAMETER ModulePath
    Optional project module path recorded for callers. Not a discovery input.
  .PARAMETER ModuleDirectory
    The selected plugin directories in initialization order. An empty list has no hooks.
  .OUTPUTS
    A path-only hook plan that can be shared with thread-job runspaces.
  #>
  [CmdletBinding()]
  param (
    [string]$ModulePath,

    [AllowEmptyCollection()]
    [string[]]$ModuleDirectory
  )

  if (-not $PSBoundParameters.ContainsKey('ModuleDirectory')) {
    throw 'ModuleDirectory must explicitly list the selected lifecycle owners.'
  }
  $Hooks = [System.Collections.Generic.Dictionary[string, string[]]]::new([System.StringComparer]::Ordinal)
  $Declared = @{}
  foreach ($Directory in $ModuleDirectory) {
    $DescriptorPath = Join-Path $Directory 'Plugin.psd1'
    $Descriptor = Read-DumplingsPluginDescriptor -Path $DescriptorPath
    $Declared[$Directory] = @($Descriptor['Hooks'] ?? @())
    foreach ($Name in $Declared[$Directory]) {
      if (!(Test-Path -LiteralPath (Join-Path $Directory "Hooks/$Name.ps1") -PathType Leaf)) {
        throw "Plugin '$($Descriptor.Id)' is missing declared lifecycle hook '$Name'."
      }
    }
  }
  foreach ($HookName in $Script:DumplingsModuleHookNames) {
    $HookPaths = [System.Collections.Generic.List[string]]::new()
    foreach ($Directory in $ModuleDirectory) {
      if ($Declared.ContainsKey($Directory) -and $HookName -cnotin $Declared[$Directory]) { continue }
      $HookPath = Join-Path -Path $Directory -ChildPath "Hooks/${HookName}.ps1"
      if (Test-Path -LiteralPath $HookPath -PathType Leaf) {
        $HookPaths.Add((Convert-Path -LiteralPath $HookPath))
      }
    }
    $Hooks[$HookName] = $HookPaths.ToArray()
  }

  return [pscustomobject]@{
    ModulePath = $ModulePath
    Hooks      = $Hooks
  }
}

function Invoke-DumplingsModuleHook {
  <#
  .SYNOPSIS
    Invoke one lifecycle phase from a discovered module hook plan.
  .PARAMETER Plan
    The plan returned by Get-DumplingsModuleHookPlan.
  .PARAMETER Name
    The lifecycle phase to invoke.
  .PARAMETER Context
    Mutable context shared by every hook in this lifecycle phase.
  .DESCRIPTION
    Startup and before hooks run in plan order and stop on the first
    failure. Cleanup and after hooks run in reverse order, attempt every hook,
    and throw an aggregate exception after cleanup completes.
  #>
  [CmdletBinding()]
  param (
    [Parameter(Mandatory)]
    [ValidateNotNull()]
    $Plan,

    [Parameter(Mandatory)]
    [ValidateScript({ $_ -in @('RunnerStarting', 'WorkerStarting', 'BeforeTask', 'AfterTask', 'TaskCompleted', 'WorkerStopping', 'BeforeForcedWorkerStop', 'RunnerStopping') })]
    [ArgumentCompleter({
        param($c, $p, $w, $a, $b)
        $Phases = @(
          [pscustomobject]@{ Value = 'RunnerStarting'; ToolTip = 'Coordinator startup phase (forward order, fail-fast)' }
          [pscustomobject]@{ Value = 'WorkerStarting'; ToolTip = 'Worker runspace startup phase (forward order, fail-fast)' }
          [pscustomobject]@{ Value = 'BeforeTask'; ToolTip = 'Per-task worker pre-execution phase (forward order)' }
          [pscustomobject]@{ Value = 'AfterTask'; ToolTip = 'Per-task worker post-execution cleanup phase (reverse order)' }
          [pscustomobject]@{ Value = 'TaskCompleted'; ToolTip = 'Per-task worker completion cleanup phase (reverse order)' }
          [pscustomobject]@{ Value = 'WorkerStopping'; ToolTip = 'Worker runspace shutdown cleanup phase (reverse order)' }
          [pscustomobject]@{ Value = 'BeforeForcedWorkerStop'; ToolTip = 'Coordinator pre-forced-stop cleanup phase (reverse order)' }
          [pscustomobject]@{ Value = 'RunnerStopping'; ToolTip = 'Coordinator shutdown cleanup phase (reverse order)' }
        )
        Completion\Find-DumplingsCompletionMatch -Candidate $Phases -WordToComplete $w
      })]
    [string]$Name,

    [Parameter(Mandatory)]
    [System.Collections.IDictionary]$Context
  )

  if (-not $Plan.Hooks.ContainsKey($Name)) { return }

  [string[]]$HookPaths = @($Plan.Hooks[$Name])
  $IsCleanup = $Script:DumplingsCleanupHookNames.Contains($Name)
  if ($IsCleanup) { [array]::Reverse($HookPaths) }

  $Failures = [System.Collections.Generic.List[System.Exception]]::new()
  foreach ($HookPath in $HookPaths) {
    try {
      $Context.HookName = $Name
      $Context.HookPath = $HookPath
      $null = & $HookPath -Context $Context
    } catch {
      $Failure = [System.InvalidOperationException]::new(
        "Dumplings module hook '${Name}' failed at '${HookPath}': $($_.Exception.Message)",
        $_.Exception
      )
      if (-not $IsCleanup) { throw $Failure }
      $Failures.Add($Failure)
    }
  }

  if ($Failures.Count -gt 0) {
    throw [System.AggregateException]::new(
      "One or more Dumplings module hooks failed during '${Name}'.",
      [System.Collections.Generic.IEnumerable[System.Exception]]$Failures
    )
  }
}

Export-ModuleMember -Function Get-DumplingsModuleHookPlan, Invoke-DumplingsModuleHook
