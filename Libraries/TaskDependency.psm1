<#
.SYNOPSIS
  Resolves explicitly declared dependencies between Dumplings tasks.
.DESCRIPTION
  Dependencies are declared through DependsOn in each task's Config.yaml.
#>

Import-Module (Join-Path $PSScriptRoot 'Execution.psm1') -Scope Local -ErrorAction Stop
Import-Module (Join-Path $PSScriptRoot 'PluginStore.psm1') -Scope Local -ErrorAction Stop

function Resolve-DumplingsTaskDependency {
  <#
  .SYNOPSIS
    Builds an ordered execution plan from explicit task dependencies.
  .PARAMETER TaskDirectory
    The directory containing task folders.
  .PARAMETER TaskName
    The task names explicitly selected for execution.
  .PARAMETER PluginPlan
    Trusted root preset plan used to resolve scoped task configuration.
  .OUTPUTS
    An object containing ordered TaskNames, the dependency graph, and task records.
  #>
  [CmdletBinding()]
  param (
    [Parameter(Mandatory)]
    [ValidateScript({ Test-Path -LiteralPath $_ -PathType Container })]
    [string]$TaskDirectory,

    [Parameter(Mandatory)]
    [AllowEmptyCollection()]
    [string[]]$TaskName,
    $PluginPlan
  )

  $ConfigPaths = [Dumplings.Core.TaskDependencyPlanner]::ScanTaskConfigPaths($TaskDirectory)

  $SelectedTasks = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
  $PendingTasks = [System.Collections.Generic.Queue[string]]::new()
  foreach ($RequestedName in $TaskName) {
    if (-not $ConfigPaths.ContainsKey($RequestedName)) {
      throw "The selected task '${RequestedName}' does not exist"
    }
    if ($SelectedTasks.Add($RequestedName)) {
      $PendingTasks.Enqueue($RequestedName)
    }
  }

  $Dependencies = [System.Collections.Generic.Dictionary[string, string[]]]::new([System.StringComparer]::Ordinal)
  $Tasks = [System.Collections.Concurrent.ConcurrentDictionary[string, object]]::new([System.StringComparer]::Ordinal)
  while ($PendingTasks.Count -gt 0) {
    $CurrentTask = $PendingTasks.Dequeue()

    try {
      $Description = PluginStore\Read-DumplingsTaskConfiguration -Path $ConfigPaths[$CurrentTask] -Plan $PluginPlan
    } catch {
      throw "Failed to read task config '$($ConfigPaths[$CurrentTask])': ${_}"
    }
    $TaskConfig = $Description.Config
    $TaskPath = [IO.Path]::GetDirectoryName($ConfigPaths[$CurrentTask])
    $Tasks[$CurrentTask] = [pscustomobject]@{
      Name       = $CurrentTask
      Path       = $TaskPath
      ScriptPath = Join-Path $TaskPath 'Script.ps1'
      Config     = $TaskConfig
      TaskPreset = $Description.TaskPreset
    }

    $CurrentDependencies = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    if ($TaskConfig.Contains('DependsOn') -and $null -ne $TaskConfig.DependsOn) {
      $DependencyValues = if ($TaskConfig.DependsOn -is [string]) {
        @($TaskConfig.DependsOn)
      } elseif ($TaskConfig.DependsOn -is [System.Collections.IEnumerable] -and $TaskConfig.DependsOn -isnot [System.Collections.IDictionary]) {
        @($TaskConfig.DependsOn)
      } else {
        throw "DependsOn for task '${CurrentTask}' must be a task name or an array of task names"
      }

      foreach ($DependencyValue in $DependencyValues) {
        if ($DependencyValue -isnot [string] -or [string]::IsNullOrWhiteSpace($DependencyValue)) {
          throw "DependsOn for task '${CurrentTask}' contains an invalid task name"
        }
        if (-not $ConfigPaths.ContainsKey($DependencyValue)) {
          throw "Task '${CurrentTask}' depends on missing task '${DependencyValue}'"
        }
        $null = $CurrentDependencies.Add($DependencyValue)
      }
    }

    $Dependencies[$CurrentTask] = [string[]]@($CurrentDependencies | Sort-Object)
    foreach ($DependencyName in $Dependencies[$CurrentTask]) {
      if ($SelectedTasks.Add($DependencyName)) {
        $PendingTasks.Enqueue($DependencyName)
      }
    }
  }

  # Kahn's algorithm provides a deterministic plan and detects dependency cycles.
  $Sorted = [Dumplings.Core.TaskDependencyPlanner]::SortPlan($SelectedTasks, $Dependencies)

  return [pscustomobject]@{
    TaskNames    = $Sorted.TaskNames
    Dependencies = $Dependencies
    Dependents   = $Sorted.Dependents
    Tasks        = $Tasks
  }
}

Export-ModuleMember -Function Resolve-DumplingsTaskDependency
