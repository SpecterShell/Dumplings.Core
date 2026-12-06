BeforeAll {
  Import-Module (Join-Path $PSScriptRoot '../Libraries/PluginRuntime.psm1') -ErrorAction Stop
}

Describe 'Command module configuration lifetime' {
  BeforeEach {
    $ModulePath = Join-Path $TestDrive ('Settings' + [guid]::NewGuid().ToString('N') + '.psm1')
    [IO.File]::WriteAllText($ModulePath, '$Script:DumplingsPluginConfiguration = @{ Value = "default" }; Export-ModuleMember -Function @()')
    $Module = Import-Module $ModulePath -PassThru
    $Definition = New-DumplingsModuleConfigurationDefinition -ModulePath $ModulePath
    $Definition.Id = 'Settings'
    $Definition.Config = @{ Value = 'configured'; Nested = @{ Count = 1 } }
  }

  AfterEach {
    Remove-Module -ModuleInfo $Module -Force -ErrorAction SilentlyContinue
  }

  It 'applies a detached copy and restores the original dictionary on disposal' {
    $Original = & $Module { $Script:DumplingsPluginConfiguration }
    $Runtime = Start-DumplingsPluginRuntime -Plugin $Definition
    try {
      (& $Module { $Script:DumplingsPluginConfiguration.Value }) | Should -BeExactly 'configured'
      $Definition.Config.Nested.Count = 99
      (& $Module { $Script:DumplingsPluginConfiguration.Nested.Count }) | Should -Be 1
    } finally { $Runtime.Dispose() }
    [object]::ReferenceEquals($Original, (& $Module { $Script:DumplingsPluginConfiguration })) | Should -BeTrue
    (& $Module { $Script:DumplingsPluginConfiguration.Value }) | Should -BeExactly 'default'
  }

  It 'restores an absent variable and permits another runtime afterward' {
    & $Module { Remove-Variable DumplingsPluginConfiguration -Scope Script }
    $Runtime = Start-DumplingsPluginRuntime -Plugin $Definition
    $Runtime.Dispose()
    (& $Module { Get-Variable DumplingsPluginConfiguration -Scope Script -ErrorAction Ignore }) | Should -BeNullOrEmpty
    $Next = Start-DumplingsPluginRuntime -Plugin $Definition
    $Next.Dispose()
  }

  It 'rejects a second active runtime without changing the first configuration' {
    $Runtime = Start-DumplingsPluginRuntime -Plugin $Definition
    try {
      { Start-DumplingsPluginRuntime -Plugin $Definition } | Should -Throw '*already has an active configuration*'
      (& $Module { $Script:DumplingsPluginConfiguration.Value }) | Should -BeExactly 'configured'
    } finally { $Runtime.Dispose() }
  }

  It 'rolls back settings when two selected instances target the same command module' {
    $Other = New-DumplingsModuleConfigurationDefinition -ModulePath $ModulePath
    $Other.Id = 'Other'
    $Other.Config = @{ Value = 'other' }
    { Start-DumplingsPluginRuntime -Plugin $Definition, $Other } | Should -Throw '*already has an active configuration*'
    (& $Module { $Script:DumplingsPluginConfiguration.Value }) | Should -BeExactly 'default'
    (& $Module { Get-Variable DumplingsPluginConfigurationOwner -Scope Script -ErrorAction Ignore }) | Should -BeNullOrEmpty
  }

  It 'rolls back configuration if a dependent plugin fails during startup' {
    $Definition.Provides = @('settings')
    $BaseApply = $Definition.Apply
    $Definition.Apply = {
      param ($Context, $Config)
      & $BaseApply $Context $Config
      $Context.Provide('settings', 'ready')
    }.GetNewClosure()
    $Failure = @{ Id = 'Failing'; Requires = @{ settings = 'Settings' }; Apply = { throw 'fixture startup failure' } }
    { Start-DumplingsPluginRuntime -Plugin $Definition, $Failure } | Should -Throw '*fixture startup failure*'
    (& $Module { $Script:DumplingsPluginConfiguration.Value }) | Should -BeExactly 'default'
  }

  It 'does not import a missing or relative module' {
    { New-DumplingsModuleConfigurationDefinition -ModulePath 'Settings.psm1' } | Should -Throw '*absolute module path*'
    { New-DumplingsModuleConfigurationDefinition -ModulePath (Join-Path $TestDrive 'Missing.psm1') } | Should -Throw '*already imported module*'
  }
}
