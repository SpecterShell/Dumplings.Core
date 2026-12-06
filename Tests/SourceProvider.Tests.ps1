# SPDX-License-Identifier: Apache-2.0

BeforeAll {
  $FrameworkPath = Join-Path -Path $PSScriptRoot -ChildPath '../Libraries/Framework.psm1'
  Import-Module $FrameworkPath -Force

  $ProviderPath = Join-Path $TestDrive 'source[1].ps1'
  @'
param ($Options, $Services, $Scope)
[pscustomobject]@{
  Options    = $Options
  Services   = $Services
  Scope      = $Scope
  RunspaceId = [runspace]::DefaultRunspace.InstanceId
}
, @('one', 'two')
'@ | Set-Content -LiteralPath $ProviderPath

  $OtherProviderPath = Join-Path $TestDrive 'other.ps1'
  'param ($Options, $Services, $Scope); $Options.Value' | Set-Content -LiteralPath $OtherProviderPath

  $ValidatorPath = Join-Path $TestDrive 'validate.ps1'
  @'
param ($Options)
if ($Options.Value -ne 'valid') { throw 'Value must be valid.' }
'Validator output is not a binding.'
'@ | Set-Content -LiteralPath $ValidatorPath
}

Describe 'Dumplings source providers' {
  BeforeEach {
    $Registry = [Dumplings.Core.ProviderRegistry]::new()
  }

  It 'resolves literal relative paths and invokes a standalone binding in the current runspace' {
    Push-Location $TestDrive
    try {
      Register-DumplingsSourceProvider -Registry $Registry -Id primary -ScriptPath './source[1].ps1'
    } finally { Pop-Location }
    $Registry.Seal()
    $Binding = Resolve-DumplingsTaskSource -Registry $Registry -TaskName Test.Task -Source @{ Provider = 'primary' }
    $Binding.ScriptPath | Should -Be $ProviderPath

    $Scope = [Dumplings.Core.ResourceScope]::new('Test.Task')
    try {
      $Result = @(Invoke-DumplingsTaskSource -Binding $Binding -Scope $Scope)
      $Result.Count | Should -Be 2
      $Result[0].Options.Count | Should -Be 0
      $Result[0].Services.Count | Should -Be 0
      [object]::ReferenceEquals($Result[0].Scope, $Scope) | Should -BeTrue
      $Result[0].RunspaceId | Should -Be ([runspace]::DefaultRunspace.InstanceId)
      Should -ActualValue $Result[1] -BeOfType ([object[]])
      $Result[1] | Should -Be @('one', 'two')
    } finally { $Scope.Dispose() }
  }

  It 'isolates nested options even when tasks share the same config and chooses the provider per task' {
    Register-DumplingsSourceProvider -Registry $Registry -Id primary -ScriptPath $ProviderPath
    Register-DumplingsSourceProvider -Registry $Registry -Id other -ScriptPath $OtherProviderPath
    $Registry.Seal()
    $Options = [ordered]@{ Nested = @{ Keys = @(@{ Value = 'original' }); Empty = @() } }
    $Source = [ordered]@{ Provider = 'primary'; Options = $Options }
    $First = Resolve-DumplingsTaskSource -Registry $Registry -TaskName First.Task -Source $Source
    $Second = Resolve-DumplingsTaskSource -Registry $Registry -TaskName Second.Task -Source $Source
    $OtherSource = [Collections.Generic.Dictionary[string, object]]::new()
    $OtherSource.Add('Provider', 'other')
    $OtherSource.Add('Options', @{ Value = 'other result' })
    $Other = Resolve-DumplingsTaskSource -Registry $Registry -TaskName Other.Task -Source $OtherSource
    $Scope = [Dumplings.Core.ResourceScope]::new('test')
    try {
      $Result = @(Invoke-DumplingsTaskSource -Binding $First -Scope $Scope)
      $Result[0].Options.Nested['Keys'][0].Value = 'changed'
      $Options.Nested['Keys'][0].Value | Should -Be original
      $Second.Options.Nested['Keys'][0].Value | Should -Be original
      Should -ActualValue $Second.Options.Nested.Empty -BeOfType ([object[]])
      Invoke-DumplingsTaskSource -Binding $Other -Scope $Scope | Should -Be 'other result'
    } finally { $Scope.Dispose() }
  }

  It 'injects only declared services and preserves their identities' {
    $Client = [object]::new()
    $Cache = [object]::new()
    $Registry.Register('client', 'default', $Client)
    $Registry.Register('cache', 'selected', $Cache)
    $Registry.Register('cache', 'other', [object]::new())
    $Registry.Register('unrelated', 'default', [object]::new())
    $Requires = @{ client = $null; cache = 'selected' }
    Register-DumplingsSourceProvider -Registry $Registry -Id primary -ScriptPath $ProviderPath -Requires $Requires
    $Requires['cache'] = 'other'
    $Registry.Seal()
    $Binding = Resolve-DumplingsTaskSource -Registry $Registry -TaskName Test.Task -Source @{ Provider = 'primary' }
    $Binding.Services.Count | Should -Be 2
    [object]::ReferenceEquals($Binding.Services['client'], $Client) | Should -BeTrue
    [object]::ReferenceEquals($Binding.Services['cache'], $Cache) | Should -BeTrue
  }

  It 'fails resolution with the task name when a dependency is <Reason>' -ForEach @(
    @{ Reason = 'missing'; Id = ''; Registered = @(); Message = "No providers are registered for capability 'client'" }
    @{ Reason = 'missing by ID'; Id = 'missing'; Registered = @('first'); Message = "Provider 'missing' is not registered for capability 'client'" }
    @{ Reason = 'ambiguous'; Id = ''; Registered = @('first', 'second'); Message = "Capability 'client' is ambiguous" }
  ) {
    foreach ($Name in $Registered) { $Registry.Register('client', $Name, [object]::new()) }
    Register-DumplingsSourceProvider -Registry $Registry -Id primary -ScriptPath $ProviderPath -Requires @{ client = $Id }
    $Registry.Seal()
    { Resolve-DumplingsTaskSource -Registry $Registry -TaskName Test.Task -Source @{ Provider = 'primary' } } | Should -Throw "*Test.Task*$Message*"
  }

  It 'rejects malformed or unknown task sources: <Reason>' -ForEach @(
    @{ Reason = 'null source'; Config = $null; Message = 'Source must be a dictionary' }
    @{ Reason = 'missing provider'; Config = @{}; Message = 'Source.Provider' }
    @{ Reason = 'non-string provider'; Config = @{ Provider = 1 }; Message = 'Source.Provider' }
    @{ Reason = 'blank provider'; Config = @{ Provider = ' ' }; Message = 'Source.Provider' }
    @{ Reason = 'null options'; Config = @{ Provider = 'primary'; Options = $null }; Message = 'Source.Options' }
    @{ Reason = 'array options'; Config = @{ Provider = 'primary'; Options = @() }; Message = 'Source.Options' }
    @{ Reason = 'extra field'; Config = @{ Provider = 'primary'; Keys = @(); ScriptPath = 'untrusted.ps1' }; Message = 'Unknown Source field' }
    @{ Reason = 'unknown provider'; Config = @{ Provider = 'missing' }; Message = "Provider 'missing' is not registered" }
  ) {
    Register-DumplingsSourceProvider -Registry $Registry -Id primary -ScriptPath $ProviderPath
    $Registry.Seal()
    { Resolve-DumplingsTaskSource -Registry $Registry -TaskName Test.Task -Source $Config } | Should -Throw "*Test.Task*$Message*"
  }

  It 'rejects invalid service requirements and script paths at registration' {
    { Register-DumplingsSourceProvider -Registry $Registry -Id primary -ScriptPath $ProviderPath -Requires @{ client = 1 } } | Should -Throw '*invalid provider ID*client*'
    { Register-DumplingsSourceProvider -Registry $Registry -Id primary -ScriptPath $ProviderPath -Requires @{ source = '' } } | Should -Throw '*invalid service capability*source*'
    { Register-DumplingsSourceProvider -Registry $Registry -Id primary -ScriptPath $TestDrive } | Should -Throw '*filesystem .ps1 file*'
    { Register-DumplingsSourceProvider -Registry $Registry -Id primary -ScriptPath 'Variable:PSVersionTable' } | Should -Throw '*filesystem .ps1 file*'
    { Register-DumplingsSourceProvider -Registry $Registry -Id primary -ScriptPath $ProviderPath -ValidateOptionsPath (Join-Path $TestDrive 'missing.ps1') } | Should -Throw '*missing.ps1*'
    $Path = Join-Path $TestDrive 'not-a-script.txt'
    '' | Set-Content -LiteralPath $Path
    { Register-DumplingsSourceProvider -Registry $Registry -Id primary -ScriptPath $Path } | Should -Throw '*filesystem .ps1 file*'
  }

  It 'rejects raw service objects under the reserved source capability' {
    $Registry.Register('source', 'raw-service', [object]::new())
    $Registry.Seal()
    { Resolve-DumplingsTaskSource -Registry $Registry -TaskName Test.Task -Source @{ Provider = 'raw-service' } } | Should -Throw '*Test.Task*not registered as a source provider*'
  }

  It 'runs the options validator at resolution, discards its output, and attributes errors to the task' {
    Register-DumplingsSourceProvider -Registry $Registry -Id primary -ScriptPath $ProviderPath -ValidateOptionsPath $ValidatorPath
    $Registry.Seal()
    $Result = @(Resolve-DumplingsTaskSource -Registry $Registry -TaskName Valid.Task -Source @{ Provider = 'primary'; Options = @{ Value = 'valid' } })
    $Result.Count | Should -Be 1
    $Result[0].Options.Value | Should -Be valid
    { Resolve-DumplingsTaskSource -Registry $Registry -TaskName Invalid.Task -Source @{ Provider = 'primary' } } | Should -Throw '*Invalid.Task*Value must be valid*'
  }

  It 'uses only the current task binding and scope when no arguments are provided' {
    Register-DumplingsSourceProvider -Registry $Registry -Id primary -ScriptPath $ProviderPath
    $Registry.Seal()
    $Binding = Resolve-DumplingsTaskSource -Registry $Registry -TaskName Test.Task -Source @{ Provider = 'primary' }
    $Scope = [Dumplings.Core.ResourceScope]::new('Test.Task')
    $Previous = Get-Variable -Name DumplingsSessionStorage -Scope Global -ErrorAction Ignore
    $PreviousValue = if ($null -ne $Previous) { $Previous.Value }
    try {
      Remove-Variable -Name DumplingsSessionStorage -Scope Global -ErrorAction Ignore
      { Invoke-DumplingsTaskSource } | Should -Throw '*current task*supply both -Binding and -Scope*'
      $SessionStorage = [ordered]@{ SourceBinding = $Binding; TaskScope = $Scope }
      Set-Variable -Name DumplingsSessionStorage -Scope Global -Value $SessionStorage
      $Result = @(Invoke-DumplingsTaskSource)
      [object]::ReferenceEquals($Result[0].Options, $Binding.Options) | Should -BeTrue
      [object]::ReferenceEquals($Result[0].Scope, $Scope) | Should -BeTrue
      $SessionStorage.Remove('SourceBinding')
      { Invoke-DumplingsTaskSource } | Should -Throw '*current task*'
    } finally {
      if ($null -ne $Previous) { Set-Variable -Name DumplingsSessionStorage -Scope Global -Value $PreviousValue }
      else { Remove-Variable -Name DumplingsSessionStorage -Scope Global -ErrorAction Ignore }
      $Scope.Dispose()
    }
  }

  It 'requires the binding and scope together for explicit invocation' {
    $Explicit = (Get-Command Invoke-DumplingsTaskSource).ParameterSets | Where-Object Name -EQ Explicit
    $BindingParameter = $Explicit.Parameters | Where-Object Name -EQ Binding
    $ScopeParameter = $Explicit.Parameters | Where-Object Name -EQ Scope
    $BindingParameter.IsMandatory | Should -BeTrue
    $ScopeParameter.IsMandatory | Should -BeTrue
  }
}
