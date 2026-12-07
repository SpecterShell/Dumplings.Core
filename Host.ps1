<#
.SYNOPSIS
  Primary Cordis plugin host entrypoint for Dumplings.
.PARAMETER PresetPath
  Base YAML preset file. Defaults to Preset.yaml in the current working directory.
.PARAMETER PatchPath
  Optional YAML row-sequence overlay files applied in order after PresetPath.
.PARAMETER DumpConfig
  Print the composed, secret-redacted configuration audit and exit without importing plugins.
.PARAMETER DumpFormat
  Audit format for -DumpConfig: Yaml (default), Json, or Object.
.PARAMETER Entrypoint
  Host capability invoked once the Cordis runtime starts. Defaults to host.entrypoint.
.PARAMETER Arguments
  Structured invocation arguments passed to the host entrypoint plugin.
.PARAMETER PassThru
  Pass through output from the host entrypoint.
.PARAMETER MeasurePerformance
  Collect sanitized aggregate performance measurements.
.PARAMETER Params
  Additional preference overrides.
#>

# SPDX-License-Identifier: Apache-2.0
#Requires -Version 7.4

[CmdletBinding()]
param (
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
        $Item = [System.Management.Automation.CompletionResult]::new($Quoted, $Leaf, 'ParameterValue', "$Rel (YAML preset file)")
        if ($Match -eq 1) { $PrefixHits.Add($Item) } else { $SubHits.Add($Item) }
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
        $Item = [System.Management.Automation.CompletionResult]::new($Quoted, $Leaf, 'ParameterValue', "$Rel (YAML patch overlay)")
        if ($Match -eq 1) { $PrefixHits.Add($Item) } else { $SubHits.Add($Item) }
      }
      ($PrefixHits | Sort-Object ListItemText)
      ($SubHits | Sort-Object ListItemText)
    })]
  [string[]]$PatchPath = @(),

  [switch]$DumpConfig,

  [ValidateSet('Yaml', 'Json', 'Object')]
  [string]$DumpFormat = 'Yaml',

  [ValidateNotNullOrWhiteSpace()]
  [ArgumentCompleter({
      param($CommandName, $ParameterName, $WordToComplete, $CommandAst, $FakeBoundParameters)
      $Needle = ([string]$WordToComplete).Trim("'", '"')
      $HasWild = [System.Management.Automation.WildcardPattern]::ContainsWildcardCharacters($Needle)
      $Seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
      $Raw = [Collections.Generic.List[object]]::new()
      foreach ($Pair in @(
          @{ Name = 'host.entrypoint'; Tip = 'Default primary Cordis host entrypoint capability' }
        )) {
        if ($Seen.Add($Pair.Name)) { $Raw.Add($Pair) }
      }
      $PluginDirs = [Collections.Generic.List[string]]::new()
      $SeenDirs = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
      $PresetFile = Join-Path $PWD.ProviderPath 'Preset.yaml'
      if ([IO.File]::Exists($PresetFile)) {
        try {
          foreach ($Line in [IO.File]::ReadLines($PresetFile)) {
            if ($Line -match '^\s*(?:path|storePath)\s*:\s*[''"]?(?<Val>[^''"#\r\n]+)[''"]?') {
              $P = $Matches.Val.Trim()
              if ([string]::IsNullOrWhiteSpace($P)) { continue }
              $Base = if ([IO.Path]::IsPathRooted($P)) { $P } else { Join-Path $PWD.ProviderPath $P }
              $Sub = Join-Path $Base 'Plugins'
              $TargetDir = if ([IO.Directory]::Exists($Sub)) { $Sub } else { $Base }
              if ([IO.Directory]::Exists($TargetDir) -and $SeenDirs.Add($TargetDir)) { $PluginDirs.Add($TargetDir) }
            }
          }
        } catch { $null = $_ }
      }
      $ModulesRoot = Join-Path $PWD.ProviderPath 'Modules'
      if ([IO.Directory]::Exists($ModulesRoot)) {
        try {
          foreach ($ModSub in [IO.Directory]::EnumerateDirectories($ModulesRoot)) {
            $Sub = Join-Path $ModSub 'Plugins'
            if ([IO.Directory]::Exists($Sub) -and $SeenDirs.Add($Sub)) { $PluginDirs.Add($Sub) }
          }
        } catch { $null = $_ }
      }
      foreach ($PluginsDir in $PluginDirs) {
        foreach ($Dir in [IO.Directory]::EnumerateDirectories($PluginsDir)) {
          $Desc = Join-Path $Dir 'Plugin.psd1'
          if (-not [IO.File]::Exists($Desc)) { continue }
          try {
            $Text = [IO.File]::ReadAllText($Desc)
            if ($Text -notmatch "Activation\s*=\s*'Host'") { continue }
            $Id = [IO.Path]::GetFileName($Dir)
            $ScanTexts = [Collections.Generic.List[string]]::new()
            $ScanTexts.Add($Text)
            $RtFile = Join-Path $Dir 'Runtime.ps1'
            if ([IO.File]::Exists($RtFile)) { $ScanTexts.Add([IO.File]::ReadAllText($RtFile)) }
            foreach ($SrcText in $ScanTexts) {
              $Prov = [regex]::Match($SrcText, "(?s)Provides\s*=\s*@\(([^)]*)\)")
              if ($Prov.Success) {
                foreach ($M in [regex]::Matches($Prov.Groups[1].Value, "'([^']+)'")) {
                  $Cap = $M.Groups[1].Value
                  if ($Seen.Add($Cap)) { $Raw.Add(@{ Name = $Cap; Tip = "Host entrypoint capability provided by $Id" }) }
                }
              }
            }
          } catch { $null = $_ }
        }
      }
      $PrefixHits = [Collections.Generic.List[object]]::new(); $SubHits = [Collections.Generic.List[object]]::new()
      foreach ($Item in $Raw) {
        $N = $Item.Name
        $Match = if ($Needle.Length -eq 0) { 1 } elseif ($HasWild) { if ($N -like $Needle) { 1 } else { 0 } } elseif ($N.StartsWith($Needle, [StringComparison]::OrdinalIgnoreCase)) { 1 } elseif ($N.IndexOf($Needle, [StringComparison]::OrdinalIgnoreCase) -ge 0) { 2 } else { 0 }
        if ($Match -eq 0) { continue }
        $Res = [System.Management.Automation.CompletionResult]::new($N, $N, 'ParameterValue', $Item.Tip)
        if ($Match -eq 1) { $PrefixHits.Add($Res) } else { $SubHits.Add($Res) }
      }
      ($PrefixHits | Sort-Object ListItemText)
      ($SubHits | Sort-Object ListItemText)
    })]
  [string]$Entrypoint = 'host.entrypoint',

  [Collections.IDictionary]$Arguments = @{},

  [switch]$PassThru,

  [switch]$MeasurePerformance,

  [Parameter(ValueFromRemainingArguments)]
  [ArgumentCompleter({
      param($CommandName, $ParameterName, $WordToComplete, $CommandAst, $FakeBoundParameters)
      $Needle = ([string]$WordToComplete).Trim("'", '"').TrimStart('-')
      $HasWild = [System.Management.Automation.WildcardPattern]::ContainsWildcardCharacters($Needle)
      $Seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
      $Raw = [Collections.Generic.List[object]]::new()
      foreach ($Pair in @(
          @{ Name = '-NoSkip'; Tip = 'Ignore Skip flag in task Config.yaml' }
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
  [Collections.IEnumerable]$Params = @()
)

Import-Module (Join-Path $PSScriptRoot 'Libraries/Host.psm1') -Global -ErrorAction Stop
$RemoveJobCommand = Get-Command Remove-Job -ErrorAction SilentlyContinue

Start-DumplingsHost `
  -PresetPath $PresetPath `
  -PatchPath $PatchPath `
  -DumpConfig:$DumpConfig `
  -DumpFormat $DumpFormat `
  -Entrypoint $Entrypoint `
  -Arguments $Arguments `
  -PassThru:$PassThru `
  -MeasurePerformance:$MeasurePerformance `
  -Params $Params `
  -RemoveJobCommand $RemoveJobCommand
