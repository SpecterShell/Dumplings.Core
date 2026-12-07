# SPDX-License-Identifier: Apache-2.0
#Requires -Version 7.4

# Shared cold-safe PowerShell tab-completion helpers and Cordis-aware completer registration.
# Never imports plugin code, compiles managed sources, or mutates files during completion.

$Script:CompletionRegistry = [Collections.Generic.Dictionary[string, Collections.Generic.List[object]]]::new([StringComparer]::OrdinalIgnoreCase)
$Script:InstalledDispatchers = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)

$Script:DefaultRunnerParams = @(
  [pscustomobject]@{ Name = '-NoSkip'; ToolTip = 'Ignore Skip flag in task Config.yaml' }
  [pscustomobject]@{ Name = '-Timeout'; ToolTip = 'Per-task execution timeout in seconds' }
  [pscustomobject]@{ Name = '-TaskRetryCount'; ToolTip = 'Number of automatic retries for failed tasks' }
  [pscustomobject]@{ Name = '-ThrottleLimit'; ToolTip = 'Maximum number of concurrent worker threads' }
  [pscustomobject]@{ Name = '-LogLevel'; ToolTip = 'Runner logging verbosity (Verbose, Info, Warning, Error)' }
)

function Resolve-DumplingsCompletionPluginStore {
  <#
  .SYNOPSIS
    Cold-safely locate plugin store directories from Preset.yaml or Modules/*/Plugins without importing YAML or plugin code.
  #>
  [OutputType([string[]])]
  param ([string]$BaseDirectory = $PWD.ProviderPath)

  $Stores = [Collections.Generic.List[string]]::new()
  $Seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
  $PresetPath = Join-Path $BaseDirectory 'Preset.yaml'
  if ([IO.File]::Exists($PresetPath)) {
    try {
      foreach ($Line in [IO.File]::ReadLines($PresetPath)) {
        if ($Line -match '^\s*(?:path|storePath)\s*:\s*[''"]?(?<Val>[^''"#\r\n]+)[''"]?') {
          $Raw = $Matches.Val.Trim()
          if ([string]::IsNullOrWhiteSpace($Raw)) { continue }
          $Candidate = if ([IO.Path]::IsPathRooted($Raw)) { $Raw } else { Join-Path $BaseDirectory $Raw }
          if ([IO.Directory]::Exists($Candidate) -and $Seen.Add($Candidate)) { $Stores.Add($Candidate) }
        }
      }
    } catch { $null = $_ }
  }
  $ModulesDir = Join-Path $BaseDirectory 'Modules'
  if ([IO.Directory]::Exists($ModulesDir)) {
    try {
      foreach ($Sub in [IO.Directory]::EnumerateDirectories($ModulesDir)) {
        if ([IO.Directory]::Exists((Join-Path $Sub 'Plugins')) -and $Seen.Add($Sub)) {
          $Stores.Add($Sub)
        }
      }
    } catch { $null = $_ }
  }
  return $Stores.ToArray()
}

function Format-DumplingsCompletionValue {
  <#
  .SYNOPSIS
    Quote a completion value safely for PowerShell when it starts with '#' or contains special characters.
  .PARAMETER Value
    Raw candidate value to format for shell insertion.
  #>
  [OutputType([string])]
  param ([Parameter(Mandatory)][AllowEmptyString()][string]$Value)

  if ($Value.Length -eq 0) { return "''" }
  if ($Value[0] -eq '#' -or $Value -match '[\s''"`;(){}$,@&|<>]') {
    return "'" + $Value.Replace("'", "''") + "'"
  }
  return $Value
}

function New-DumplingsCompletionResult {
  <#
  .SYNOPSIS
    Construct a PowerShell CompletionResult with safe quoting and a non-empty tooltip.
  .PARAMETER Value
    Raw candidate text to complete.
  .PARAMETER ListItemText
    Optional display text shown in the completion menu; defaults to Value.
  .PARAMETER ToolTip
    Descriptive tooltip shown in interactive shells; defaults to ListItemText.
  .PARAMETER ResultType
    PowerShell CompletionResultType; defaults to ParameterValue.
  #>
  [OutputType([System.Management.Automation.CompletionResult])]
  param (
    [Parameter(Mandatory)][string]$Value,
    [string]$ListItemText,
    [string]$ToolTip,
    [System.Management.Automation.CompletionResultType]$ResultType = [System.Management.Automation.CompletionResultType]::ParameterValue
  )

  $CompletionText = Format-DumplingsCompletionValue -Value $Value
  $Display = if ([string]::IsNullOrWhiteSpace($ListItemText)) { $Value } else { $ListItemText }
  $Tip = if ([string]::IsNullOrWhiteSpace($ToolTip)) { $Display } else { $ToolTip }
  [System.Management.Automation.CompletionResult]::new($CompletionText, $Display, $ResultType, $Tip)
}

function Find-DumplingsCompletionMatch {
  <#
  .SYNOPSIS
    Filter completion candidates with prefix matches first, followed by wildcard or substring matches.
  .PARAMETER Candidate
    Objects with Value (or Name), optional ListItemText, and optional ToolTip properties.
  .PARAMETER WordToComplete
    Raw partial token supplied by PowerShell's tab-completion engine.
  .PARAMETER StripLeadingDash
    Match against candidates regardless of an optional leading '-'.
  #>
  [OutputType([System.Management.Automation.CompletionResult[]])]
  param (
    [AllowEmptyCollection()][object[]]$Candidate = @(),
    [AllowNull()][AllowEmptyString()][string]$WordToComplete = '',
    [switch]$StripLeadingDash
  )

  $Needle = ([string]$WordToComplete).Trim("'", '"')
  if ($StripLeadingDash) { $Needle = $Needle.TrimStart('-') }
  $HasWildcard = [System.Management.Automation.WildcardPattern]::ContainsWildcardCharacters($Needle)
  $PrefixMatches = [Collections.Generic.List[object]]::new()
  $OtherMatches = [Collections.Generic.List[object]]::new()
  $Seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)

  foreach ($Item in $Candidate) {
    if ($null -eq $Item) { continue }
    $RawValue = if ($Item -is [string]) {
      $Item
    } elseif ($Item.PSObject.Properties['Value']) {
      [string]$Item.Value
    } elseif ($Item.PSObject.Properties['Name']) {
      [string]$Item.Name
    } else {
      [string]$Item
    }
    if ([string]::IsNullOrEmpty($RawValue) -or -not $Seen.Add($RawValue)) { continue }

    $CompareTarget = $StripLeadingDash ? $RawValue.TrimStart('-') : $RawValue
    $ListText = if ($Item -isnot [string] -and $Item.PSObject.Properties['ListItemText']) { [string]$Item.ListItemText } else { $RawValue }
    $ToolTip = if ($Item -isnot [string] -and $Item.PSObject.Properties['ToolTip']) { [string]$Item.ToolTip } else { $ListText }

    if ($Needle.Length -eq 0) {
      $PrefixMatches.Add([pscustomobject]@{ Value = $RawValue; ListItemText = $ListText; ToolTip = $ToolTip })
    } elseif ($HasWildcard) {
      if ($CompareTarget -like $Needle) {
        $PrefixMatches.Add([pscustomobject]@{ Value = $RawValue; ListItemText = $ListText; ToolTip = $ToolTip })
      }
    } elseif ($CompareTarget.StartsWith($Needle, [StringComparison]::OrdinalIgnoreCase)) {
      $PrefixMatches.Add([pscustomobject]@{ Value = $RawValue; ListItemText = $ListText; ToolTip = $ToolTip })
    } elseif ($CompareTarget.IndexOf($Needle, [StringComparison]::OrdinalIgnoreCase) -ge 0) {
      $OtherMatches.Add([pscustomobject]@{ Value = $RawValue; ListItemText = $ListText; ToolTip = $ToolTip })
    }
  }

  $Results = [Collections.Generic.List[System.Management.Automation.CompletionResult]]::new($PrefixMatches.Count + $OtherMatches.Count)
  foreach ($Match in ($PrefixMatches | Sort-Object Value)) {
    $Results.Add((New-DumplingsCompletionResult -Value $Match.Value -ListItemText $Match.ListItemText -ToolTip $Match.ToolTip))
  }
  foreach ($Match in ($OtherMatches | Sort-Object Value)) {
    $Results.Add((New-DumplingsCompletionResult -Value $Match.Value -ListItemText $Match.ListItemText -ToolTip $Match.ToolTip))
  }
  return $Results.ToArray()
}

function Complete-DumplingsYamlPath {
  <#
  .SYNOPSIS
    Complete local .yaml and .yml file paths without executing or parsing full YAML documents.
  #>
  [OutputType([System.Management.Automation.CompletionResult[]])]
  param (
    [AllowNull()][AllowEmptyString()][string]$WordToComplete = '',
    [string]$BaseDirectory = $PWD.ProviderPath,
    [string]$RoleDescription = 'YAML preset or configuration file'
  )

  $Needle = ([string]$WordToComplete).Trim("'", '"')
  $SearchDir = $BaseDirectory
  $Prefix = ''
  $FilePrefix = $Needle

  if ($Needle.Length -gt 0) {
    $LastSep = $Needle.LastIndexOfAny([char[]]@('\', '/'))
    if ($LastSep -ge 0) {
      $DirPart = $Needle.Substring(0, $LastSep + 1)
      $FilePrefix = $Needle.Substring($LastSep + 1)
      $CandidateDir = if ([IO.Path]::IsPathRooted($DirPart)) { $DirPart } else { Join-Path $BaseDirectory $DirPart }
      if ([IO.Directory]::Exists($CandidateDir)) {
        $SearchDir = $CandidateDir
        $Prefix = $DirPart
      } else {
        return @()
      }
    }
  }

  if (-not [IO.Directory]::Exists($SearchDir)) { return @() }
  $Candidates = [Collections.Generic.List[object]]::new()
  try {
    foreach ($File in [IO.Directory]::EnumerateFiles($SearchDir)) {
      $Ext = [IO.Path]::GetExtension($File)
      if ($Ext -ine '.yaml' -and $Ext -ine '.yml') { continue }
      $Leaf = [IO.Path]::GetFileName($File)
      $Rel = $Prefix + $Leaf
      $Info = [IO.FileInfo]::new($File)
      $Candidates.Add([pscustomobject]@{
          Value        = $Rel
          ListItemText = $Leaf
          ToolTip      = "$Rel ($RoleDescription, $($Info.Length) B)"
        })
    }
  } catch {
    return @()
  }

  $FilterWord = if ($Prefix.Length -gt 0) { $Prefix + $FilePrefix } else { $Needle }
  return Find-DumplingsCompletionMatch -Candidate $Candidates.ToArray() -WordToComplete $FilterWord
}

function Complete-DumplingsTaskName {
  <#
  .SYNOPSIS
    Complete Dumplings task directory names under a Tasks root (defaulting to Tasks/*/Config.yaml).
  #>
  [OutputType([System.Management.Automation.CompletionResult[]])]
  param (
    [AllowNull()][AllowEmptyString()][string]$WordToComplete = '',
    [string]$TasksRoot
  )

  if ([string]::IsNullOrWhiteSpace($TasksRoot)) {
    $TasksRoot = Join-Path $PWD.ProviderPath 'Tasks'
  }
  if (-not [IO.Directory]::Exists($TasksRoot)) { return @() }

  $Candidates = [Collections.Generic.List[object]]::new()
  try {
    foreach ($Dir in [IO.Directory]::EnumerateDirectories($TasksRoot)) {
      $ConfigPath = Join-Path $Dir 'Config.yaml'
      if (-not [IO.File]::Exists($ConfigPath)) { continue }
      $TaskName = [IO.Path]::GetFileName($Dir)
      $ToolTip = "Task '$TaskName'"
      try {
        $Reader = [IO.StreamReader]::new($ConfigPath)
        try {
          $Buffer = [char[]]::new(1024)
          $Count = $Reader.Read($Buffer, 0, $Buffer.Length)
          if ($Count -gt 0) {
            $Head = [string]::new($Buffer, 0, $Count)
            $TypeMatch = [regex]::Match($Head, '(?m)^Type\s*:\s*[''"]?([^\r\n#''"]+)')
            if ($TypeMatch.Success) { $ToolTip += " ($($TypeMatch.Groups[1].Value.Trim()))" }
          }
        } finally {
          $Reader.Dispose()
        }
      } catch {
        $null = $_
      }
      $Candidates.Add([pscustomobject]@{ Value = $TaskName; ListItemText = $TaskName; ToolTip = $ToolTip })
    }
  } catch {
    return @()
  }

  return Find-DumplingsCompletionMatch -Candidate $Candidates.ToArray() -WordToComplete $WordToComplete
}

function Complete-DumplingsRunnerParam {
  <#
  .SYNOPSIS
    Complete common Dumplings runner preference overrides plus keys from local Preference.yaml.
  #>
  [OutputType([System.Management.Automation.CompletionResult[]])]
  param (
    [AllowNull()][AllowEmptyString()][string]$WordToComplete = '',
    [string]$BaseDirectory = $PWD.ProviderPath
  )

  $Candidates = [Collections.Generic.List[object]]::new()
  foreach ($Entry in $Script:DefaultRunnerParams) {
    $Candidates.Add([pscustomobject]@{ Value = $Entry.Name; ListItemText = $Entry.Name; ToolTip = $Entry.ToolTip })
  }

  $PreferencePath = Join-Path $BaseDirectory 'Preference.yaml'
  if ([IO.File]::Exists($PreferencePath)) {
    try {
      foreach ($Line in [IO.File]::ReadLines($PreferencePath)) {
        if ($Line -cmatch '^(?<Key>[A-Za-z][A-Za-z0-9_-]*)\s*:') {
          $Flag = '-' + $Matches.Key
          $Candidates.Add([pscustomobject]@{ Value = $Flag; ListItemText = $Flag; ToolTip = "Preference override from Preference.yaml ($($Matches.Key))" })
        }
      }
    } catch {
      $null = $_
    }
  }

  return Find-DumplingsCompletionMatch -Candidate $Candidates.ToArray() -WordToComplete $WordToComplete -StripLeadingDash
}

function Complete-DumplingsPluginId {
  <#
  .SYNOPSIS
    Complete plugin IDs by reading Plugin.psd1 descriptors from store directories without importing plugin code.
  #>
  [OutputType([System.Management.Automation.CompletionResult[]])]
  param (
    [AllowNull()][AllowEmptyString()][string]$WordToComplete = '',
    [string[]]$StorePath = @(),
    [string]$BaseDirectory = $PWD.ProviderPath
  )

  $Stores = [Collections.Generic.List[string]]::new()
  foreach ($Path in $StorePath) {
    if ([string]::IsNullOrWhiteSpace($Path)) { continue }
    $Resolved = if ([IO.Path]::IsPathRooted($Path)) { $Path } else { Join-Path $BaseDirectory $Path }
    if ([IO.Directory]::Exists($Resolved)) { $Stores.Add($Resolved) }
  }
  if ($Stores.Count -eq 0) {
    foreach ($Discovered in (Resolve-DumplingsCompletionPluginStore -BaseDirectory $BaseDirectory)) {
      $Stores.Add($Discovered)
    }
  }

  $Candidates = [Collections.Generic.List[object]]::new()
  foreach ($Store in $Stores) {
    $PluginsDir = Join-Path $Store 'Plugins'
    $SearchRoot = if ([IO.Directory]::Exists($PluginsDir)) { $PluginsDir } else { $Store }
    try {
      foreach ($Dir in [IO.Directory]::EnumerateDirectories($SearchRoot)) {
        $DescriptorPath = Join-Path $Dir 'Plugin.psd1'
        if (-not [IO.File]::Exists($DescriptorPath)) { continue }
        $Id = [IO.Path]::GetFileName($Dir)
        $ToolTip = "Plugin '$Id'"
        try {
          $Text = [IO.File]::ReadAllText($DescriptorPath)
          $IdMatch = [regex]::Match($Text, "(?i)\bId\s*=\s*'([^']+)'")
          if ($IdMatch.Success) { $Id = $IdMatch.Groups[1].Value }
          $ActMatch = [regex]::Match($Text, "(?i)\bActivation\s*=\s*'([^']+)'")
          $VerMatch = [regex]::Match($Text, "(?i)\bVersion\s*=\s*'([^']+)'")
          $Parts = [Collections.Generic.List[string]]::new()
          if ($VerMatch.Success) { $Parts.Add("v$($VerMatch.Groups[1].Value)") }
          if ($ActMatch.Success) { $Parts.Add($ActMatch.Groups[1].Value) }
          if ($Parts.Count -gt 0) { $ToolTip = "Plugin '$Id' ($($Parts -join ', '))" }
        } catch {
          $null = $_
        }
        $Candidates.Add([pscustomobject]@{ Value = $Id; ListItemText = $Id; ToolTip = $ToolTip })
      }
    } catch {
      continue
    }
  }

  return Find-DumplingsCompletionMatch -Candidate $Candidates.ToArray() -WordToComplete $WordToComplete
}

function Complete-DumplingsEntrypoint {
  <#
  .SYNOPSIS
    Complete Cordis host entrypoint capability IDs from defaults and local Host-activation plugin descriptors.
  #>
  [OutputType([System.Management.Automation.CompletionResult[]])]
  param (
    [AllowNull()][AllowEmptyString()][string]$WordToComplete = '',
    [string]$BaseDirectory = $PWD.ProviderPath
  )

  $Candidates = [Collections.Generic.List[object]]::new()
  $Candidates.Add([pscustomobject]@{ Value = 'host.entrypoint'; ListItemText = 'host.entrypoint'; ToolTip = 'Default primary Cordis host entrypoint capability' })

  foreach ($Store in (Resolve-DumplingsCompletionPluginStore -BaseDirectory $BaseDirectory)) {
    $PluginsDir = Join-Path $Store 'Plugins'
    $SearchRoot = if ([IO.Directory]::Exists($PluginsDir)) { $PluginsDir } else { $Store }
    if (-not [IO.Directory]::Exists($SearchRoot)) { continue }
    try {
      foreach ($Dir in [IO.Directory]::EnumerateDirectories($SearchRoot)) {
        $DescriptorPath = Join-Path $Dir 'Plugin.psd1'
        if (-not [IO.File]::Exists($DescriptorPath)) { continue }
        $Text = [IO.File]::ReadAllText($DescriptorPath)
        if ($Text -notmatch "Activation\s*=\s*'Host'") { continue }
        $PluginId = [IO.Path]::GetFileName($Dir)
        $Sources = [Collections.Generic.List[string]]::new()
        $Sources.Add($Text)
        $RuntimePath = Join-Path $Dir 'Runtime.ps1'
        if ([IO.File]::Exists($RuntimePath)) { $Sources.Add([IO.File]::ReadAllText($RuntimePath)) }
        foreach ($SrcText in $Sources) {
          $ProvidesMatch = [regex]::Match($SrcText, "(?s)Provides\s*=\s*@\(([^)]*)\)")
          if ($ProvidesMatch.Success) {
            foreach ($ItemMatch in [regex]::Matches($ProvidesMatch.Groups[1].Value, "'([^']+)'")) {
              $Cap = $ItemMatch.Groups[1].Value
              $Candidates.Add([pscustomobject]@{ Value = $Cap; ListItemText = $Cap; ToolTip = "Host entrypoint capability provided by $PluginId" })
            }
          }
        }
      }
    } catch {
      $null = $_
    }
  }

  return Find-DumplingsCompletionMatch -Candidate $Candidates.ToArray() -WordToComplete $WordToComplete
}

function Register-DumplingsArgumentCompleter {
  <#
  .SYNOPSIS
    Register a dynamic PowerShell argument completer with optional Cordis Context.Effect auto-cleanup.
  .DESCRIPTION
    PowerShell's Register-ArgumentCompleter overwrites previous completers for the same
    CommandName/ParameterName pair and offers no built-in unregister API. This helper installs one
    dispatcher per pair and maintains a composable list of provider scriptblocks so Cordis plugins
    can contribute completions and automatically unregister them when disposed.
  .PARAMETER CommandName
    Target command or script name(s).
  .PARAMETER ParameterName
    Target parameter name.
  .PARAMETER ScriptBlock
    Standard PowerShell completer scriptblock receiving ($CommandName, $ParameterName, $WordToComplete, $CommandAst, $FakeBoundParameters).
  .PARAMETER Context
    Optional Cordis plugin context exposing an Effect([scriptblock]) method. When provided,
    unregistration is automatically bound to the plugin fiber's lifetime.
  .OUTPUTS
    An undo scriptblock that removes the registration when called (or no output when bound to Context).
  #>
  [CmdletBinding()]
  param (
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string[]]$CommandName,
    [Parameter(Mandatory)][ValidateNotNullOrWhiteSpace()][string]$ParameterName,
    [Parameter(Mandatory)][scriptblock]$ScriptBlock,
    $Context
  )

  $RegistrationEntries = [Collections.Generic.List[object]]::new()
  foreach ($Cmd in $CommandName) {
    $Key = "$Cmd`0$ParameterName"
    $List = $null
    if (-not $Script:CompletionRegistry.TryGetValue($Key, [ref]$List)) {
      $List = [Collections.Generic.List[object]]::new()
      $Script:CompletionRegistry[$Key] = $List
    }
    $Entry = [pscustomobject]@{ ScriptBlock = $ScriptBlock }
    $List.Add($Entry)
    $RegistrationEntries.Add([pscustomobject]@{ Key = $Key; Entry = $Entry })

    if ($Script:InstalledDispatchers.Add($Key)) {
      $RegistryRef = $Script:CompletionRegistry
      $KeyCopy = $Key
      $Dispatcher = {
        param($CName, $PName, $Word, $Ast, $Bound)
        $Providers = $null
        if (-not $RegistryRef.TryGetValue($KeyCopy, [ref]$Providers) -or $Providers.Count -eq 0) { return }
        $Snapshot = $Providers.ToArray()
        $Seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        foreach ($Provider in $Snapshot) {
          foreach ($Result in @(& $Provider.ScriptBlock $CName $PName $Word $Ast $Bound)) {
            if ($null -eq $Result) { continue }
            $DedupKey = if ($Result -is [System.Management.Automation.CompletionResult]) { $Result.CompletionText } else { [string]$Result }
            if ($Seen.Add($DedupKey)) { $Result }
          }
        }
      }.GetNewClosure()
      Register-ArgumentCompleter -CommandName $Cmd -ParameterName $ParameterName -ScriptBlock $Dispatcher
    }
  }

  $RegistryForUndo = $Script:CompletionRegistry
  $Undo = {
    foreach ($Item in $RegistrationEntries) {
      $List = $null
      if ($RegistryForUndo.TryGetValue($Item.Key, [ref]$List)) {
        $null = $List.Remove($Item.Entry)
      }
    }
  }.GetNewClosure()

  if ($null -ne $Context -and $null -ne $Context.PSObject.Methods['Effect']) {
    $null = $Context.Effect({
        $Undo
      }.GetNewClosure())
    return
  }

  return $Undo
}

Export-ModuleMember -Function Format-DumplingsCompletionValue, New-DumplingsCompletionResult, Find-DumplingsCompletionMatch, Complete-DumplingsYamlPath, Complete-DumplingsTaskName, Complete-DumplingsRunnerParam, Complete-DumplingsPluginId, Complete-DumplingsEntrypoint, Register-DumplingsArgumentCompleter
