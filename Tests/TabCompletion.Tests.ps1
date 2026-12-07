# SPDX-License-Identifier: Apache-2.0
#Requires -Version 7.4

BeforeAll {
  $Script:CoreRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))
  $Script:RepoRoot = [IO.Path]::GetFullPath((Join-Path $Script:CoreRoot '..'))
  Import-Module (Join-Path $Script:CoreRoot 'Libraries/Completion.psm1') -Force -ErrorAction Stop
  Import-Module (Join-Path $Script:CoreRoot 'Libraries/Framework.psm1') -Force -ErrorAction Stop
  Import-Module (Join-Path $Script:CoreRoot 'Libraries/PluginRuntime.psm1') -Force -ErrorAction Stop
  Import-Module (Join-Path $Script:CoreRoot 'Libraries/PluginStore.psm1') -Force -ErrorAction Stop
  Import-Module (Join-Path $Script:CoreRoot 'Libraries/ModuleHooks.psm1') -Force -ErrorAction Stop
  Import-Module (Join-Path $Script:CoreRoot 'Libraries/TaskProviders.psm1') -Force -ErrorAction Stop
}

Describe 'Completion helpers and Cordis effect registration' {
  It 'quotes values starting with # or containing spaces and escapes embedded single quotes' {
    Format-DumplingsCompletionValue -Value 'SimpleTask' | Should -Be 'SimpleTask'
    Format-DumplingsCompletionValue -Value '#Provider' | Should -Be "'#Provider'"
    Format-DumplingsCompletionValue -Value 'My Task' | Should -Be "'My Task'"
    Format-DumplingsCompletionValue -Value "Bob's Task" | Should -Be "'Bob''s Task'"
  }

  It 'orders prefix matches ahead of substring matches and supports wildcards' {
    $Candidates = @(
      [pscustomobject]@{ Value = 'Alpha.Code'; ToolTip = 'Substring match' }
      [pscustomobject]@{ Value = 'Code.Editor'; ToolTip = 'Prefix match' }
      [pscustomobject]@{ Value = 'Zeta.Other'; ToolTip = 'No match' }
    )
    $Sub = @(Find-DumplingsCompletionMatch -Candidate $Candidates -WordToComplete 'code')
    $Sub.Count | Should -Be 2
    $Sub[0].CompletionText | Should -Be 'Code.Editor'
    $Sub[1].CompletionText | Should -Be 'Alpha.Code'

    $Wild = @(Find-DumplingsCompletionMatch -Candidate $Candidates -WordToComplete '*Other')
    $Wild.Count | Should -Be 1
    $Wild[0].CompletionText | Should -Be 'Zeta.Other'
  }

  It 'registers and auto-unregisters dynamic completers through Cordis Context.Effect' {
    function Global:Test-DumplingsCompletionDummy { param ([string]$Mode) $Mode }
    try {
      $Scope = [Dumplings.Core.ResourceScope]::new('test-completion-effect')
      $Plugin = @{
        Id    = 'completion-demo'
        Apply = {
          param($Context, $Config)
          Register-DumplingsArgumentCompleter -CommandName 'Test-DumplingsCompletionDummy' -ParameterName 'Mode' -Context $Context -ScriptBlock {
            param($c, $p, $w, $a, $b)
            New-DumplingsCompletionResult -Value 'cordis-dynamic' -ToolTip 'Registered via Cordis Effect'
          }
        }
      }
      $Runtime = Start-DumplingsPluginRuntime -Plugin @($Plugin) -Scope $Scope -Confirm:$false
      try {
        $Live = (TabExpansion2 -inputScript 'Test-DumplingsCompletionDummy -Mode ' -cursorColumn 36).CompletionMatches
        @($Live.CompletionText) | Should -Contain 'cordis-dynamic'
        @($Live | Where-Object CompletionText -EQ 'cordis-dynamic')[0].ToolTip | Should -Be 'Registered via Cordis Effect'
      } finally {
        $Runtime.Dispose()
        $Scope.Dispose()
      }

      $After = (TabExpansion2 -inputScript 'Test-DumplingsCompletionDummy -Mode ' -cursorColumn 36).CompletionMatches
      @($After.CompletionText) | Should -Not -Contain 'cordis-dynamic'
    } finally {
      Remove-Item Function:\Test-DumplingsCompletionDummy -ErrorAction Ignore
    }
  }
}

Describe 'Core/Index.ps1 and Core/Host.ps1 cold TabExpansion2 completion' {
  BeforeAll {
    $Script:SyntheticRoot = Join-Path $TestDrive 'completion-workspace'
    $null = New-Item -Path (Join-Path $Script:SyntheticRoot 'Tasks/#Provider') -ItemType Directory -Force
    $null = New-Item -Path (Join-Path $Script:SyntheticRoot 'Tasks/My Special Task') -ItemType Directory -Force
    $null = New-Item -Path (Join-Path $Script:SyntheticRoot 'Tasks/Microsoft.VisualStudioCode') -ItemType Directory -Force
    $null = New-Item -Path (Join-Path $Script:SyntheticRoot 'Tasks/NoConfigDir') -ItemType Directory -Force
    Set-Content -LiteralPath (Join-Path $Script:SyntheticRoot 'Tasks/#Provider/Config.yaml') -Value "Type: SimpleTask`n"
    Set-Content -LiteralPath (Join-Path $Script:SyntheticRoot 'Tasks/My Special Task/Config.yaml') -Value "Type: PackageTask`n"
    Set-Content -LiteralPath (Join-Path $Script:SyntheticRoot 'Tasks/Microsoft.VisualStudioCode/Config.yaml') -Value "Type: PackageTask`n"
    Set-Content -LiteralPath (Join-Path $Script:SyntheticRoot 'Preset.yaml') -Value "- id: store`n  name: core:plugin-store`n"
    Set-Content -LiteralPath (Join-Path $Script:SyntheticRoot 'local.patch.yml') -Value "- id: patch`n"
    Set-Content -LiteralPath (Join-Path $Script:SyntheticRoot 'Preference.yaml') -Value "CustomPrefFlag: true`nTimeout: 60`n"
    $null = New-Item -Path (Join-Path $Script:SyntheticRoot 'Modules/Demo.Store/Plugins/Demo.Runner') -ItemType Directory -Force
    Set-Content -LiteralPath (Join-Path $Script:SyntheticRoot 'Modules/Demo.Store/Plugins/Demo.Runner/Plugin.psd1') -Value "@{ Id = 'Demo.Runner'; Version = '1.0.0'; Activation = 'Host' }"
    Set-Content -LiteralPath (Join-Path $Script:SyntheticRoot 'Modules/Demo.Store/Plugins/Demo.Runner/Runtime.ps1') -Value "@{ Provides = @('host.entrypoint', 'demo.entrypoint') }"
  }

  It 'completes Core/Index.ps1 -Name with quoting, tooltips, and substring/wildcard matching' {
    Push-Location -LiteralPath $Script:SyntheticRoot
    try {
      $IndexPath = Join-Path $Script:CoreRoot 'Index.ps1'
      $InputAll = "& '$IndexPath' -Name "
      $MatchesAll = (TabExpansion2 -inputScript $InputAll -cursorColumn $InputAll.Length).CompletionMatches
      $Texts = @($MatchesAll.CompletionText)
      $Texts | Should -Contain "'#Provider'"
      $Texts | Should -Contain "'My Special Task'"
      $Texts | Should -Contain 'Microsoft.VisualStudioCode'
      $Texts | Should -Not -Contain 'NoConfigDir'
      (@($MatchesAll | Where-Object ListItemText -EQ '#Provider')[0].ToolTip) | Should -Match 'SimpleTask'

      $InputSub = "& '$IndexPath' -Name Studio"
      $MatchesSub = (TabExpansion2 -inputScript $InputSub -cursorColumn $InputSub.Length).CompletionMatches
      @($MatchesSub.CompletionText) | Should -Contain 'Microsoft.VisualStudioCode'

      $InputWild = "& '$IndexPath' -Name *Special*"
      $MatchesWild = (TabExpansion2 -inputScript $InputWild -cursorColumn $InputWild.Length).CompletionMatches
      @($MatchesWild.CompletionText) | Should -Contain "'My Special Task'"
    } finally {
      Pop-Location
    }
  }

  It 'completes Core/Host.ps1 -PresetPath, -PatchPath, -Entrypoint, and -Params (including Preference.yaml)' {
    Push-Location -LiteralPath $Script:SyntheticRoot
    try {
      $HostPath = Join-Path $Script:CoreRoot 'Host.ps1'

      $PresetIn = "& '$HostPath' -PresetPath "
      $PresetMatches = (TabExpansion2 -inputScript $PresetIn -cursorColumn $PresetIn.Length).CompletionMatches
      @($PresetMatches.ListItemText) | Should -Contain 'Preset.yaml'
      @($PresetMatches.ListItemText) | Should -Contain 'local.patch.yml'

      $PatchIn = "& '$HostPath' -PatchPath local"
      $PatchMatches = (TabExpansion2 -inputScript $PatchIn -cursorColumn $PatchIn.Length).CompletionMatches
      @($PatchMatches.ListItemText) | Should -Contain 'local.patch.yml'

      $EntryIn = "& '$HostPath' -Entrypoint "
      $EntryMatches = (TabExpansion2 -inputScript $EntryIn -cursorColumn $EntryIn.Length).CompletionMatches
      @($EntryMatches.CompletionText) | Should -Contain 'host.entrypoint'
      @($EntryMatches.CompletionText) | Should -Contain 'demo.entrypoint'

      $ParamIn = "& '$HostPath' -Params Time"
      $ParamMatches = (TabExpansion2 -inputScript $ParamIn -cursorColumn $ParamIn.Length).CompletionMatches
      @($ParamMatches.CompletionText) | Should -Contain '-Timeout'

      $QuotedParamIn = "& '$HostPath' -Params '-Time"
      $QuotedParamMatches = (TabExpansion2 -inputScript $QuotedParamIn -cursorColumn $QuotedParamIn.Length).CompletionMatches
      @($QuotedParamMatches.CompletionText) | Should -Contain '-Timeout'

      $CustomPrefIn = "& '$HostPath' -Params CustomPref"
      $CustomPrefMatches = (TabExpansion2 -inputScript $CustomPrefIn -cursorColumn $CustomPrefIn.Length).CompletionMatches
      @($CustomPrefMatches.CompletionText) | Should -Contain '-CustomPrefFlag'
    } finally {
      Pop-Location
    }
  }
}

Describe 'Core library command TabExpansion2 completion' {
  It 'completes Export-DumplingsPluginStore -Plugin from -StorePath without importing plugin code' {
    $StoreRoot = Join-Path $TestDrive 'fake-store'
    $null = New-Item -Path (Join-Path $StoreRoot 'Plugins/Demo.Alpha') -ItemType Directory -Force
    $null = New-Item -Path (Join-Path $StoreRoot 'Plugins/Demo.Beta') -ItemType Directory -Force
    Set-Content -LiteralPath (Join-Path $StoreRoot 'Plugins/Demo.Alpha/Plugin.psd1') -Value "@{ Id = 'Demo.Alpha'; Version = '1.0.0'; Activation = 'Lazy' }"
    Set-Content -LiteralPath (Join-Path $StoreRoot 'Plugins/Demo.Beta/Plugin.psd1') -Value "@{ Id = 'Demo.Beta'; Version = '2.0.0'; Activation = 'Eager' }"

    $Cmd = "Export-DumplingsPluginStore -StorePath '$StoreRoot' -Plugin Demo."
    $PluginMatches = (TabExpansion2 -inputScript $Cmd -cursorColumn $Cmd.Length).CompletionMatches
    @($PluginMatches.CompletionText) | Should -Contain 'Demo.Alpha'
    @($PluginMatches.CompletionText) | Should -Contain 'Demo.Beta'
    (@($PluginMatches | Where-Object CompletionText -EQ 'Demo.Alpha')[0].ToolTip) | Should -Match 'Lazy'
  }

  It 'completes Invoke-DumplingsPluginHook and Invoke-DumplingsPluginHookAsync -Name from bound -Runtime' {
    if (-not ('Dumplings.Core.Tests.TabCompletionAsyncProxy' -as [type])) {
      Add-Type -TypeDefinition @'
using System.Reflection;
using System.Threading.Tasks;

namespace Dumplings.Core.Tests
{
    public class TabCompletionAsyncProxy : DispatchProxy
    {
        protected override object Invoke(MethodInfo targetMethod, object[] args)
        {
            return new ValueTask<object>(args != null && args.Length > 0 ? args[0] : null);
        }
    }
}
'@
    }
    $AsyncHandler = [Reflection.DispatchProxy]::Create([Dumplings.Core.IAsyncPluginHookHandler], [Dumplings.Core.Tests.TabCompletionAsyncProxy])
    $Scope = [Dumplings.Core.ResourceScope]::new('test-hook-completion')
    $Plugin = @{
      Id    = 'hook-demo'
      Apply = {
        param($Context, $Config)
        $Context.On('alpha.sync', { param($p, $i) $p })
        $Context.On('beta.sync', { param($p, $i) $p })
        $Context.OnAsync('gamma.async', $AsyncHandler)
      }.GetNewClosure()
    }
    $RuntimeVar = Start-DumplingsPluginRuntime -Plugin @($Plugin) -Scope $Scope -Confirm:$false
    Set-Variable -Name __DumplingsCompletionTestRuntime -Scope Global -Value $RuntimeVar
    try {
      $SyncCmd = 'Invoke-DumplingsPluginHook -Runtime $Global:__DumplingsCompletionTestRuntime -Name '
      $SyncMatches = (TabExpansion2 -inputScript $SyncCmd -cursorColumn $SyncCmd.Length).CompletionMatches
      @($SyncMatches.CompletionText) | Should -Contain 'alpha.sync'
      @($SyncMatches.CompletionText) | Should -Contain 'beta.sync'

      $AsyncCmd = 'Invoke-DumplingsPluginHookAsync -Runtime $Global:__DumplingsCompletionTestRuntime -Name '
      $AsyncMatches = (TabExpansion2 -inputScript $AsyncCmd -cursorColumn $AsyncCmd.Length).CompletionMatches
      @($AsyncMatches.CompletionText) | Should -Contain 'gamma.async'
    } finally {
      $RuntimeVar.Dispose()
      Remove-Variable -Name __DumplingsCompletionTestRuntime -Scope Global -ErrorAction Ignore
      $Scope.Dispose()
    }
  }

  It 'completes New-DumplingsProviderTask -Name from active task providers and Invoke-DumplingsModuleHook -Name with tooltips' {
    Initialize-DumplingsTaskProviders
    try {
      Register-DumplingsTaskProvider -Name 'CustomDemoTask' -Create { param($p) $p }
      $TaskCmd = 'New-DumplingsProviderTask -Name Custom'
      $TaskMatches = (TabExpansion2 -inputScript $TaskCmd -cursorColumn $TaskCmd.Length).CompletionMatches
      @($TaskMatches.CompletionText) | Should -Contain 'CustomDemoTask'
    } finally {
      Clear-DumplingsTaskProviders
    }

    $HookCmd = 'Invoke-DumplingsModuleHook -Name Runner'
    $HookMatches = (TabExpansion2 -inputScript $HookCmd -cursorColumn $HookCmd.Length).CompletionMatches
    @($HookMatches.CompletionText) | Should -Contain 'RunnerStarting'
    @($HookMatches.CompletionText) | Should -Contain 'RunnerStopping'
    (@($HookMatches | Where-Object CompletionText -EQ 'RunnerStopping')[0].ToolTip) | Should -Match 'reverse order'
  }
}

Describe 'Utilities/Testing TabExpansion2 completion' {
  It 'completes Invoke-Regression.ps1 -Component and -Container' {
    $RegPath = Join-Path $Script:RepoRoot 'Utilities/Testing/Invoke-Regression.ps1'
    if (-not (Test-Path -LiteralPath $RegPath -PathType Leaf)) {
      Set-ItResult -Skipped -Because 'Standalone Dumplings.Core checkout does not include parent Utilities/Testing scripts.'
      return
    }
    Push-Location -LiteralPath $Script:RepoRoot
    try {
      $CompCmd = "& '$RegPath' -Component "
      $CompMatches = (TabExpansion2 -inputScript $CompCmd -cursorColumn $CompCmd.Length).CompletionMatches
      @($CompMatches.CompletionText) | Should -Contain 'Core'
      @($CompMatches.CompletionText) | Should -Contain 'Plugins'

      $ContCmd = "& '$RegPath' -Component Core -Container Tab"
      $ContMatches = (TabExpansion2 -inputScript $ContCmd -cursorColumn $ContCmd.Length).CompletionMatches
      @($ContMatches.CompletionText) | Should -Contain 'TabCompletion.Tests.ps1'
    } finally {
      Pop-Location
    }
  }

  It 'completes Measure-Dumplings.ps1 -Scenario and -ParserCommand' {
    $MeasurePath = Join-Path $Script:RepoRoot 'Utilities/Testing/Measure-Dumplings.ps1'
    if (-not (Test-Path -LiteralPath $MeasurePath -PathType Leaf)) {
      Set-ItResult -Skipped -Because 'Standalone Dumplings.Core checkout does not include parent Utilities/Testing scripts.'
      return
    }
    Push-Location -LiteralPath $Script:RepoRoot
    try {
      $ScenCmd = "& '$MeasurePath' -Scenario Par"
      $ScenMatches = (TabExpansion2 -inputScript $ScenCmd -cursorColumn $ScenCmd.Length).CompletionMatches
      @($ScenMatches.CompletionText) | Should -Contain 'Parser'

      $ParserCmd = "& '$MeasurePath' -ParserCommand Get-Squirrel"
      $ParserMatches = (TabExpansion2 -inputScript $ParserCmd -cursorColumn $ParserCmd.Length).CompletionMatches
      @($ParserMatches.CompletionText) | Should -Contain 'Get-SquirrelInfo'
    } finally {
      Pop-Location
    }
  }
}
