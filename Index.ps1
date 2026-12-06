<#
.SYNOPSIS
  Backward-compatible task-runner shim booting the Cordis plugin host with the task loop.
.PARAMETER Name
  The names of the tasks to run. Tasks declared through DependsOn in Config.yaml are included automatically. Leave blank to run all tasks
.PARAMETER Path
  The path to the folder containing the task files
.PARAMETER PassThru
  Pass the task objects to output
.PARAMETER ThrottleLimit
  The number of sub-threads used to run the tasks concurrently in multi-threads mode. Set it to 1 to run in single-thread mode
.PARAMETER MeasurePerformance
  Write sanitized aggregate timings and peak memory to Outputs/performance.json
.PARAMETER PresetPath
  Use this runner preset instead of Preset.yaml in the project root. Relative paths use the project root.
.PARAMETER PatchPath
  Optional YAML row-sequence patch files layered in order over PresetPath.
.PARAMETER DumpConfig
  Print the composed, secret-redacted configuration audit and exit without running tasks.
.PARAMETER Params
  Additional parameters to be used by model constructors and instances. See the source code of the models for more parameters
#>

# SPDX-License-Identifier: Apache-2.0
#Requires -Version 7.4

[CmdletBinding()]
param (
  [Parameter(Position = 0, ValueFromPipeline, HelpMessage = 'The names of the tasks to run. Leave blank to run all tasks')]
  [ArgumentCompleter({
      param($CommandName, $ParameterName, $WordToComplete, $CommandAst, $FakeBoundParameters)
      $TasksRoot = if ($FakeBoundParameters.ContainsKey('Path') -and -not [string]::IsNullOrWhiteSpace([string]$FakeBoundParameters['Path'])) {
        [string]$FakeBoundParameters['Path']
      } else {
        Join-Path $PWD.ProviderPath 'Tasks'
      }
      if (-not [IO.Path]::IsPathRooted($TasksRoot)) { $TasksRoot = Join-Path $PWD.ProviderPath $TasksRoot }
      if (-not [IO.Directory]::Exists($TasksRoot)) { return }
      $Needle = ([string]$WordToComplete).Trim("'", '"')
      $HasWild = [System.Management.Automation.WildcardPattern]::ContainsWildcardCharacters($Needle)
      $PrefixHits = [Collections.Generic.List[object]]::new(); $SubHits = [Collections.Generic.List[object]]::new()
      foreach ($Dir in [IO.Directory]::EnumerateDirectories($TasksRoot)) {
        $CfgPath = Join-Path $Dir 'Config.yaml'
        if (-not [IO.File]::Exists($CfgPath)) { continue }
        $TaskName = [IO.Path]::GetFileName($Dir)
        $Match = if ($Needle.Length -eq 0) { 1 } elseif ($HasWild) { if ($TaskName -like $Needle) { 1 } else { 0 } } elseif ($TaskName.StartsWith($Needle, [StringComparison]::OrdinalIgnoreCase)) { 1 } elseif ($TaskName.IndexOf($Needle, [StringComparison]::OrdinalIgnoreCase) -ge 0) { 2 } else { 0 }
        if ($Match -eq 0) { continue }
        $Tip = "Task '$TaskName'"
        try {
          $Reader = [IO.StreamReader]::new($CfgPath)
          try {
            $Buf = [char[]]::new(1024)
            $N = $Reader.Read($Buf, 0, $Buf.Length)
            if ($N -gt 0) {
              $Head = [string]::new($Buf, 0, $N)
              $TM = [regex]::Match($Head, '(?m)^Type\s*:\s*[''"]?([^\r\n#''"]+)')
              if ($TM.Success) { $Tip += " ($($TM.Groups[1].Value.Trim()))" }
            }
          } finally { $Reader.Dispose() }
        } catch { $null = $_ }
        $Quoted = ($TaskName[0] -eq '#' -or $TaskName -match '[\s''"`;(){}$,@&|<>]') ? ("'" + $TaskName.Replace("'", "''") + "'") : $TaskName
        $Res = [System.Management.Automation.CompletionResult]::new($Quoted, $TaskName, 'ParameterValue', $Tip)
        if ($Match -eq 1) { $PrefixHits.Add($Res) } else { $SubHits.Add($Res) }
      }
      ($PrefixHits | Sort-Object ListItemText)
      ($SubHits | Sort-Object ListItemText)
    })]
  [string[]]$Name,

  [Parameter(Position = 1, HelpMessage = 'The path to the folder containing the task files')]
  [ValidateNotNullOrWhiteSpace()]
  [string]$Path = (Join-Path $PWD 'Tasks'),

  [Parameter(Position = 2, HelpMessage = 'Pass the task objects to output')]
  [switch]$PassThru = $false,

  [Parameter(Position = 3, HelpMessage = 'The number of sub-threads used to run the tasks concurrently in multi-threads mode. Set it to 1 to run in single-thread mode')]
  [ValidateScript({ $_ -gt 0 }, ErrorMessage = 'The number should be positive.')]
  [ushort]$ThrottleLimit = 1,

  [ValidateSet('ThreadJob', 'Process')]
  [string]$WorkerIsolation = 'ThreadJob',

  [Parameter(HelpMessage = 'Write sanitized aggregate performance measurements')]
  [switch]$MeasurePerformance,

  [ValidateNotNullOrWhiteSpace()]
  [ArgumentCompleter({
      param($CommandName, $ParameterName, $WordToComplete, $CommandAst, $FakeBoundParameters)
      $Needle = ([string]$WordToComplete).Trim("'", '"')
      $BaseDir = $PWD.ProviderPath
      $SearchDir = $BaseDir; $Prefix = ''; $FileNeedle = $Needle
      $LastSep = $Needle.LastIndexOfAny([char[]]@('\', '/'))
      if ($LastSep -ge 0) {
        $DirPart = $Needle.Substring(0, $LastSep + 1)
        $FileNeedle = $Needle.Substring($LastSep + 1)
        $CandidateDir = if ([IO.Path]::IsPathRooted($DirPart)) { $DirPart } else { Join-Path $BaseDir $DirPart }
        if (-not [IO.Directory]::Exists($CandidateDir)) { return }
        $SearchDir = $CandidateDir; $Prefix = $DirPart
      }
      if (-not [IO.Directory]::Exists($SearchDir)) { return }
      $HasWild = [System.Management.Automation.WildcardPattern]::ContainsWildcardCharacters($FileNeedle)
      $PrefixHits = [Collections.Generic.List[object]]::new(); $SubHits = [Collections.Generic.List[object]]::new()
      foreach ($File in [IO.Directory]::EnumerateFiles($SearchDir)) {
        $Ext = [IO.Path]::GetExtension($File)
        if ($Ext -ine '.yaml' -and $Ext -ine '.yml') { continue }
        $Leaf = [IO.Path]::GetFileName($File)
        $Rel = $Prefix + $Leaf
        $Match = if ($FileNeedle.Length -eq 0) { 1 } elseif ($HasWild) { if ($Leaf -like $FileNeedle) { 1 } else { 0 } } elseif ($Leaf.StartsWith($FileNeedle, [StringComparison]::OrdinalIgnoreCase)) { 1 } elseif ($Leaf.IndexOf($FileNeedle, [StringComparison]::OrdinalIgnoreCase) -ge 0) { 2 } else { 0 }
        if ($Match -eq 0) { continue }
        $Quoted = ($Rel[0] -eq '#' -or $Rel -match '[\s''"`;(){}$,@&|<>]') ? ("'" + $Rel.Replace("'", "''") + "'") : $Rel
        $Res = [System.Management.Automation.CompletionResult]::new($Quoted, $Leaf, 'ParameterValue', "$Rel (YAML preset file)")
        if ($Match -eq 1) { $PrefixHits.Add($Res) } else { $SubHits.Add($Res) }
      }
      ($PrefixHits | Sort-Object ListItemText)
      ($SubHits | Sort-Object ListItemText)
    })]
  [string]$PresetPath = (Join-Path $PWD 'Preset.yaml'),

  [ArgumentCompleter({
      param($CommandName, $ParameterName, $WordToComplete, $CommandAst, $FakeBoundParameters)
      $Needle = ([string]$WordToComplete).Trim("'", '"')
      $BaseDir = $PWD.ProviderPath
      $SearchDir = $BaseDir; $Prefix = ''; $FileNeedle = $Needle
      $LastSep = $Needle.LastIndexOfAny([char[]]@('\', '/'))
      if ($LastSep -ge 0) {
        $DirPart = $Needle.Substring(0, $LastSep + 1)
        $FileNeedle = $Needle.Substring($LastSep + 1)
        $CandidateDir = if ([IO.Path]::IsPathRooted($DirPart)) { $DirPart } else { Join-Path $BaseDir $DirPart }
        if (-not [IO.Directory]::Exists($CandidateDir)) { return }
        $SearchDir = $CandidateDir; $Prefix = $DirPart
      }
      if (-not [IO.Directory]::Exists($SearchDir)) { return }
      $HasWild = [System.Management.Automation.WildcardPattern]::ContainsWildcardCharacters($FileNeedle)
      $PrefixHits = [Collections.Generic.List[object]]::new(); $SubHits = [Collections.Generic.List[object]]::new()
      foreach ($File in [IO.Directory]::EnumerateFiles($SearchDir)) {
        $Ext = [IO.Path]::GetExtension($File)
        if ($Ext -ine '.yaml' -and $Ext -ine '.yml') { continue }
        $Leaf = [IO.Path]::GetFileName($File)
        $Rel = $Prefix + $Leaf
        $Match = if ($FileNeedle.Length -eq 0) { 1 } elseif ($HasWild) { if ($Leaf -like $FileNeedle) { 1 } else { 0 } } elseif ($Leaf.StartsWith($FileNeedle, [StringComparison]::OrdinalIgnoreCase)) { 1 } elseif ($Leaf.IndexOf($FileNeedle, [StringComparison]::OrdinalIgnoreCase) -ge 0) { 2 } else { 0 }
        if ($Match -eq 0) { continue }
        $Quoted = ($Rel[0] -eq '#' -or $Rel -match '[\s''"`;(){}$,@&|<>]') ? ("'" + $Rel.Replace("'", "''") + "'") : $Rel
        $Res = [System.Management.Automation.CompletionResult]::new($Quoted, $Leaf, 'ParameterValue', "$Rel (YAML patch overlay)")
        if ($Match -eq 1) { $PrefixHits.Add($Res) } else { $SubHits.Add($Res) }
      }
      ($PrefixHits | Sort-Object ListItemText)
      ($SubHits | Sort-Object ListItemText)
    })]
  [string[]]$PatchPath = @(),

  [switch]$DumpConfig,

  [Parameter(Position = 4, ValueFromRemainingArguments, HelpMessage = 'Additional parameters to be passed to the model instances')]
  [ArgumentCompleter({
      param($CommandName, $ParameterName, $WordToComplete, $CommandAst, $FakeBoundParameters)
      $Needle = ([string]$WordToComplete).Trim("'", '"').TrimStart('-')
      $HasWild = [System.Management.Automation.WildcardPattern]::ContainsWildcardCharacters($Needle)
      $Seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
      $Raw = [Collections.Generic.List[object]]::new()
      foreach ($Pair in @(
          @{ Name = '-Dry'; Tip = 'Dry run mode (also consider -EnableWrite $false -EnableMessage $false)' }
          @{ Name = '-Force'; Tip = 'Force task execution even when upstream version matches local state' }
          @{ Name = '-NoSkip'; Tip = 'Ignore Skip flag in task Config.yaml' }
          @{ Name = '-EnableWrite'; Tip = 'Enable or disable state/file writes (Boolean)' }
          @{ Name = '-EnableMessage'; Tip = 'Enable or disable messaging notifications (Boolean)' }
          @{ Name = '-EnableSubmit'; Tip = 'Enable or disable WinGet PR submission (Boolean)' }
          @{ Name = '-Timeout'; Tip = 'Per-task execution timeout in seconds' }
          @{ Name = '-TaskRetryCount'; Tip = 'Number of automatic retries for failed tasks' }
          @{ Name = '-ThrottleLimit'; Tip = 'Maximum number of concurrent worker threads' }
          @{ Name = '-LogLevel'; Tip = 'Runner logging verbosity (Verbose, Info, Warning, Error)' }
        )) {
        if ($Seen.Add($Pair.Name)) { $Raw.Add($Pair) }
      }
      $PrefPath = Join-Path $PWD.ProviderPath 'Preference.yaml'
      if ([IO.File]::Exists($PrefPath)) {
        try {
          foreach ($Line in [IO.File]::ReadLines($PrefPath)) {
            if ($Line -cmatch '^(?<Key>[A-Za-z][A-Za-z0-9_-]*)\s*:') {
              $Flag = '-' + $Matches.Key
              if ($Seen.Add($Flag)) { $Raw.Add(@{ Name = $Flag; Tip = "Preference override from Preference.yaml ($($Matches.Key))" }) }
            }
          }
        } catch { $null = $_ }
      }
      $PrefixHits = [Collections.Generic.List[object]]::new(); $SubHits = [Collections.Generic.List[object]]::new()
      foreach ($Item in $Raw) {
        $Target = $Item.Name.TrimStart('-')
        $Match = if ($Needle.Length -eq 0) { 1 } elseif ($HasWild) { if ($Target -like $Needle) { 1 } else { 0 } } elseif ($Target.StartsWith($Needle, [StringComparison]::OrdinalIgnoreCase)) { 1 } elseif ($Target.IndexOf($Needle, [StringComparison]::OrdinalIgnoreCase) -ge 0) { 2 } else { 0 }
        if ($Match -eq 0) { continue }
        $Res = [System.Management.Automation.CompletionResult]::new($Item.Name, $Item.Name, 'ParameterValue', $Item.Tip)
        if ($Match -eq 1) { $PrefixHits.Add($Res) } else { $SubHits.Add($Res) }
      }
      ($PrefixHits | Sort-Object ListItemText)
      ($SubHits | Sort-Object ListItemText)
    })]
  [System.Collections.IEnumerable]$Params = @()
)

Import-Module (Join-Path $PSScriptRoot 'Libraries/Host.psm1') -Global -ErrorAction Stop
$RemoveJobCommand = Get-Command Remove-Job -ErrorAction SilentlyContinue

$TaskArguments = [ordered]@{
  Name               = $Name
  Path               = $Path
  PassThru           = [bool]$PassThru
  ThrottleLimit      = $ThrottleLimit
  MeasurePerformance = [bool]$MeasurePerformance
  WorkerIsolation    = $WorkerIsolation
}

Start-DumplingsHost `
  -PresetPath $PresetPath `
  -PatchPath $PatchPath `
  -DumpConfig:$DumpConfig `
  -Entrypoint 'host.entrypoint' `
  -Arguments $TaskArguments `
  -PassThru:$PassThru `
  -MeasurePerformance:$MeasurePerformance `
  -Params $Params `
  -RemoveJobCommand $RemoveJobCommand `
  -FallbackEntrypoint {
  param($HostContext, $ArgsMap)
  TaskLoop\Invoke-DumplingsTaskLoop `
    -HostContext $HostContext `
    -Name $ArgsMap.Name `
    -Path $ArgsMap.Path `
    -PassThru:([bool]$ArgsMap.PassThru) `
    -ThrottleLimit $ArgsMap.ThrottleLimit `
    -WorkerIsolation $ArgsMap.WorkerIsolation
}
