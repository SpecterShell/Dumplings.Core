BeforeAll {
  Import-Module (Join-Path $PSScriptRoot '../Libraries/PluginRuntime.psm1') -ErrorAction Stop
}

Describe 'Plugin instance runtime' {
  It 'applies dependencies first, publishes original service objects and reverses hooks and effects' {
    $Trace = [Collections.Generic.List[string]]::new()
    $Provider = @{
      Id = 'Z.Provider'; Provides = 'parser'
      Apply = {
        param($Context)
        $Trace.Add('provider/apply')
        $Context.Provide('parser', $Trace)
        $Context.On('parse', { param($Payload) $Payload.Add('provider/hook') })
        $Context.Items.Trace = $Trace
        $Context.Effect({ { param($Owner) $Owner.Items.Trace.Add('provider/undo') } })
        'not a runtime output'
      }.GetNewClosure()
    }
    $Settings = @{ Options = @{ Mode = 'offline' } }
    $Consumer = @{
      Id = 'A.Consumer'; Requires = @{ parser = $null }; Config = $Settings
      Apply = {
        param($Context, $Config)
        $Parser = $Context.Services['parser']
        $Parser.Add("consumer/$($Config.Options.Mode)")
        $Config.Options.Mode = 'changed'
        $Context.On('parse', { param($Payload, $Instance) $Payload.Add("$($Instance.Id)/first") })
        $Context.On('parse', { param($Payload, $Instance) $Payload.Add("$($Instance.Id)/second") })
        $Context.Effect({ { param($Owner) $Owner.Services['parser'].Add('consumer/undo') } })
      }
    }

    $Runtime = Start-DumplingsPluginRuntime -Plugin $Consumer, $Provider
    try {
      $Settings.Options.Mode | Should -BeExactly 'offline'
      [object]::ReferenceEquals($Trace, $Runtime.Registry.Resolve('parser', 'Z.Provider')) | Should -BeTrue
      Invoke-DumplingsPluginHook -Runtime $Runtime -Name 'parse' -Context $Trace
      Invoke-DumplingsPluginHook -Runtime $Runtime -Name 'parse' -Context $Trace -Reverse
    } finally { $Runtime.Dispose() }
    $Runtime.Dispose()
    $Trace.ToArray() | Should -Be @(
      'provider/apply', 'consumer/offline', 'provider/hook', 'A.Consumer/first', 'A.Consumer/second',
      'A.Consumer/second', 'A.Consumer/first', 'provider/hook', 'consumer/undo', 'provider/undo'
    )
    { $Runtime.Registry.Resolve('parser', 'Z.Provider') } | Should -Throw '*ProviderRegistry*'
    { Invoke-DumplingsPluginHook -Runtime $Runtime -Name 'parse' } | Should -Throw '*disposed*'
  }

  It 'targets an explicit provider and keeps runtimes and instance configurations independent' {
    $Config = @{ Token = 'original' }
    $Plugins = @(
      @{
        Id = 'Parser.One'; Provides = 'parser'; Config = $Config
        Apply = { param($Context, $Config) $Config.Token = 'changed'; $Context.Provide('parser', $Config) }
      },
      @{
        Id = 'Parser.Two'; Provides = 'parser'; Config = $Config
        Apply = { param($Context, $Config) $Context.Provide('parser', $Config) }
      },
      @{
        Id = 'Consumer'; Requires = @{ parser = 'Parser.Two' }; Provides = 'selected'
        Apply = { param($Context) $Context.Provide('selected', $Context.Services['parser']) }
      }
    )
    $First = Start-DumplingsPluginRuntime -Plugin $Plugins
    $Second = Start-DumplingsPluginRuntime -Plugin $Plugins
    try {
      $Selection = $First.Registry.Resolve('selected', 'Consumer')
      $Selection.Token | Should -BeExactly 'original'
      [object]::ReferenceEquals($Selection, $First.Registry.Resolve('parser', 'Parser.Two')) | Should -BeTrue
      [object]::ReferenceEquals($Selection, $Second.Registry.Resolve('selected', 'Consumer')) | Should -BeFalse
      $First.Registry.Resolve('parser', 'Parser.One').Token | Should -BeExactly 'changed'
      $First.Dispose()
      $Second.Registry.Resolve('selected', 'Consumer').Token | Should -BeExactly 'original'
    } finally {
      $Second.Dispose()
      $First.Dispose()
    }
  }

  It 'rejects <Scenario> before executing any Apply callback' -ForEach @(
    @{ Scenario = 'missing capability'; Diagnostic = '*requires*missing*no instance*' }
    @{ Scenario = 'ambiguous capability'; Diagnostic = '*ambiguous*parser*' }
    @{ Scenario = 'wrong provider'; Diagnostic = '*requires*parser*PROVIDER*does not provide*' }
    @{ Scenario = 'dependency cycle'; Diagnostic = '*dependency cycle*' }
    @{ Scenario = 'duplicate ID'; Diagnostic = '*Duplicate plugin instance*' }
  ) {
    $Apply = { throw 'Unexpected Apply callback' }
    $Provider = @{ Id = 'Provider'; Provides = 'parser'; Apply = $Apply }
    $Consumer = @{ Id = 'Consumer'; Requires = @{ parser = $null }; Apply = $Apply }
    $Plugins = @($Provider, $Consumer)
    switch ($Scenario) {
      'missing capability' { $Consumer.Requires = @{ missing = $null } }
      'ambiguous capability' { $Plugins += @{ Id = 'Alternative'; Provides = 'parser'; Apply = $Apply } }
      'wrong provider' { $Consumer.Requires.parser = 'PROVIDER' }
      'dependency cycle' {
        $Provider.Requires = @{ client = $null }
        $Consumer.Provides = 'client'
      }
      'duplicate ID' { $Plugins += $Provider }
    }
    { Start-DumplingsPluginRuntime -Plugin $Plugins } | Should -Throw $Diagnostic
  }

  It 'rolls back the partially applied instance before dependencies and keeps the original error' {
    $Trace = [Collections.Generic.List[string]]::new()
    $Provider = @{
      Id = 'Z.Provider'; Provides = 'trace'
      Apply = {
        param($Context)
        $Context.Provide('trace', $Trace)
        $Context.Items.Trace = $Trace
        $Context.Effect({ { param($Owner) $Owner.Items.Trace.Add('provider/undo') } })
      }.GetNewClosure()
    }
    $Resource = [IO.MemoryStream]::new()
    $Consumer = @{
      Id = 'A.Consumer'; Requires = @{ trace = 'Z.Provider' }
      Apply = {
        param($Context)
        $Context.Items.Resource = $Resource
        $Context.Scope.Own($Resource)
        $Context.Effect({ { param($Owner) $Owner.Services['trace'].Add("first/$($Owner.Items.Resource.CanRead)") } })
        $Context.Effect({ { param($Owner) $Owner.Services['trace'].Add('second'); throw 'undo failed' } })
        Write-Error 'apply failed'
      }.GetNewClosure()
    }
    try {
      $Failure = { Start-DumplingsPluginRuntime -Plugin $Consumer, $Provider } |
        Should -Throw '*A.Consumer*apply failed*Rollback also failed*' -PassThru
      $Failure.Exception.ToString() | Should -Match 'undo failed'
      $Trace.ToArray() | Should -Be @('second', 'first/True', 'provider/undo')
      $Resource.CanRead | Should -BeFalse
    } finally { $Resource.Dispose() }
  }

  It 'enforces service publications before calling dependents' -ForEach @(
    @{ Scenario = 'undeclared'; Diagnostic = '*did not declare*unexpected*' }
    @{ Scenario = 'missing'; Diagnostic = '*did not provide declared capability*parser*' }
    @{ Scenario = 'duplicate'; Diagnostic = '*already provided*parser*' }
  ) {
    $Mode = $Scenario
    $Plugins = @(
      @{
        Id = 'Provider'; Provides = 'parser'
        Apply = {
          param($Context)
          if ($Mode -eq 'undeclared') { $Context.Provide('unexpected', 'value') }
          if ($Mode -eq 'duplicate') {
            $Context.Provide('parser', 'first')
            $Context.Provide('parser', 'second')
          }
        }.GetNewClosure()
      },
      @{ Id = 'Consumer'; Requires = @{ parser = $null }; Apply = { throw 'Unexpected dependent callback' } }
    )
    { Start-DumplingsPluginRuntime -Plugin $Plugins } | Should -Throw $Diagnostic
  }

  It 'fails fast for forward hooks and runs all reverse hooks after an error' {
    $Trace = [Collections.Generic.List[string]]::new()
    $Plugin = @{
      Id    = 'Hooks'
      Apply = {
        param($Context)
        $Context.On('phase', { param($Events) $Events.Add('first'); Write-Error 'first failed' })
        $Context.On('phase', { param($Events) $Events.Add('second'); throw 'second failed' })
      }
    }
    $Runtime = Start-DumplingsPluginRuntime -Plugin $Plugin
    try {
      { Invoke-DumplingsPluginHook -Runtime $Runtime -Name 'phase' -Context $Trace } | Should -Throw '*Hooks*first failed*'
      $Trace.ToArray() | Should -Be @('first')
      $Trace.Clear()
      { Invoke-DumplingsPluginHook -Runtime $Runtime -Name 'phase' -Context $Trace -Reverse } |
        Should -Throw '*second failed*first failed*'
      $Trace.ToArray() | Should -Be @('second', 'first')
    } finally { $Runtime.Dispose() }
  }

  It 'attempts every cleanup once when normal disposal encounters failures' {
    $Trace = [Collections.Generic.List[string]]::new()
    $Plugin = @{
      Id    = 'ThrowingEffect'
      Apply = {
        param($Context)
        $Context.Items.Trace = $Trace
        $Context.Effect({ { param($Owner) $Owner.Items.Trace.Add('first') } })
        $Context.Effect({ { param($Owner) $Owner.Items.Trace.Add('second'); throw 'second failed' } })
      }.GetNewClosure()
    }
    $Runtime = Start-DumplingsPluginRuntime -Plugin $Plugin
    { $Runtime.Dispose() } | Should -Throw '*runtime cleanup failed*'
    $Runtime.Dispose()
    $Trace.ToArray() | Should -Be @('second', 'first')
    { $Runtime.Registry.Resolve('parser', '') } | Should -Throw '*ProviderRegistry*'
  }

  It 'refuses disposal from another runspace without disabling the owner' {
    $Trace = [Collections.Generic.List[string]]::new()
    $Plugin = @{
      Id    = 'RunspaceOwner'
      Apply = {
        param($Context)
        $Context.Items.Trace = $Trace
        $Context.Effect({ { param($Owner) $Owner.Items.Trace.Add('undo') } })
      }.GetNewClosure()
    }
    $Runtime = Start-DumplingsPluginRuntime -Plugin $Plugin
    $Job = Start-ThreadJob -ScriptBlock {
      $ForeignRuntime = $using:Runtime
      try { $ForeignRuntime.Dispose() } catch { $_.Exception.Message }
    }
    try {
      $Job | Wait-Job -Timeout 10 | Should -HaveCount 1
      $Job | Receive-Job -ErrorAction Stop | Should -Match 'creating runspace'
      $Trace.Count | Should -Be 0
    } finally {
      $Job | Remove-Job -Force
      $Runtime.Dispose()
    }
    $Trace.ToArray() | Should -Be @('undo')
  }
}

Describe 'Synchronous plugin hook dispatch' {
  It 'bails on <Label> without treating it as Boolean false' -ForEach @(
    @{ Label = 'zero'; Check = { param($Actual) $Actual | Should -Be 0 } }
    @{ Label = 'an empty string'; Check = { param($Actual) ($Actual -is [string] -and $Actual.Length -eq 0) | Should -BeTrue } }
    @{ Label = 'an empty array'; Check = { param($Actual) ($Actual -is [array] -and $Actual.Count -eq 0) | Should -BeTrue } }
  ) {
    $Runtime = Start-DumplingsPluginRuntime -Plugin @{
      Id = 'Bail'; Apply = {
        param($Context)
        $Context.On('decision', {})
        $Context.On('decision', { $null })
        $Context.On('decision', { $false })
        $Context.On('decision', {
            param($Payload)
            switch ($Payload) {
              'zero' { 0 }
              'an empty string' { '' }
              'an empty array' { , @() }
            }
          })
        $Context.On('decision', { throw 'Unexpected handler after bail' })
      }
    }
    try {
      $Actual = Invoke-DumplingsPluginHook -Runtime $Runtime -Name 'decision' -Mode Bail -Context $Label
      & $Check $Actual
    } finally { $Runtime.Dispose() }
  }

  It 'returns no Bail result when all listeners decline and rejects multiple outputs' {
    $Runtime = Start-DumplingsPluginRuntime -Plugin @{
      Id = 'Bail'; Apply = {
        param($Context)
        $Context.On('none', { $false })
        $Context.On('none', { $null })
        $Context.On('many', { 1; 2 })
      }
    }
    try {
      @(Invoke-DumplingsPluginHook -Runtime $Runtime -Name 'none' -Mode Bail) | Should -HaveCount 0
      { Invoke-DumplingsPluginHook -Runtime $Runtime -Name 'many' -Mode Bail } | Should -Throw '*Bail*many*at most one result*'
    } finally { $Runtime.Dispose() }
  }

  It 'wraps the inner handler and terminal in dependency order, including short-circuit=<Stop>' -ForEach @(
    @{ Stop = $false; Expected = 'outer(inner(base))'; ExpectedTrace = 'Z.Outer:before,A.Inner:before,terminal,A.Inner:after,Z.Outer:after' }
    @{ Stop = $true; Expected = 'outer(veto)'; ExpectedTrace = 'Z.Outer:before,A.Inner:before,Z.Outer:after' }
  ) {
    $Outer = @{
      Id = 'Z.Outer'; Provides = 'outer'
      Apply = {
        param($Context)
        $Context.Provide('outer', 'installed')
        $Context.On('chain', {
            param($Payload, $Instance, $Next)
            $Payload.Trace.Add("$($Instance.Id):before")
            $Result = $Next.Invoke()
            $Payload.Trace.Add("$($Instance.Id):after")
            "outer($Result)"
          })
      }
    }
    $Inner = @{
      Id = 'A.Inner'; Requires = @{ outer = $null }
      Apply = {
        param($Context)
        $Context.On('chain', {
            param($Payload, $Instance, $Next)
            $Payload.Trace.Add("$($Instance.Id):before")
            if ($Payload.Stop) { return 'veto' }
            $Result = $Next.Invoke()
            $Payload.Trace.Add("$($Instance.Id):after")
            "inner($Result)"
          })
      }
    }
    $Payload = @{ Trace = [Collections.Generic.List[string]]::new(); Stop = $Stop }
    $Runtime = Start-DumplingsPluginRuntime -Plugin $Inner, $Outer
    try {
      $Result = Invoke-DumplingsPluginHook -Runtime $Runtime -Name 'chain' -Mode Waterfall -Context $Payload -Terminal {
        param($Payload)
        $Payload.Trace.Add('terminal')
        'base'
      }
      $Result | Should -BeExactly $Expected
      ($Payload.Trace -join ',') | Should -BeExactly $ExpectedTrace
    } finally { $Runtime.Dispose() }
  }

  It 'rejects repeated or escaped continuation calls without invoking the terminal again' {
    $Runtime = Start-DumplingsPluginRuntime -Plugin @{
      Id = 'Middleware'; Apply = {
        param($Context)
        $Context.On('chain', {
            param($Payload, $Instance, $Next)
            $Payload.Continuation = $Next
            $Payload.PluginId = $Instance.Id
            $null = $Next.Invoke()
            $Next.Invoke()
          })
      }
    }
    $Payload = @{ Count = 0 }
    try {
      {
        Invoke-DumplingsPluginHook -Runtime $Runtime -Name 'chain' -Mode Waterfall -Context $Payload -Terminal {
          param($State)
          $State['Count']++
        }
      } | Should -Throw '*next() called multiple times*'
      { $Payload.Continuation.Invoke() } | Should -Throw '*cannot be called after its hook returns*'
      $Payload['Count'] | Should -Be 1
      $Payload.PluginId | Should -BeExactly 'Middleware'
    } finally { $Runtime.Dispose() }
  }

  It 'runs the terminal directly with no handlers and rejects invalid dispatch options' {
    $Runtime = Start-DumplingsPluginRuntime -Plugin @{ Id = 'Fixture'; Apply = {} }
    try {
      Invoke-DumplingsPluginHook -Runtime $Runtime -Name 'empty' -Mode Waterfall -Context 'base' -Terminal { param($Value) $Value } |
        Should -BeExactly 'base'
      { Invoke-DumplingsPluginHook -Runtime $Runtime -Name 'empty' -Mode Waterfall } | Should -Throw '*Terminal is required*'
      { Invoke-DumplingsPluginHook -Runtime $Runtime -Name 'empty' -Mode Waterfall -Terminal { 1; 2 } } | Should -Throw '*terminal*at most one result*'
      { Invoke-DumplingsPluginHook -Runtime $Runtime -Name 'empty' -Mode Notify -Terminal {} } | Should -Throw '*only valid in that mode*'
      { Invoke-DumplingsPluginHook -Runtime $Runtime -Name 'empty' -Mode Bail -Reverse } | Should -Throw '*Reverse is only available in Notify*'
    } finally { $Runtime.Dispose() }
  }

  It 'constructs and disposes independent runtimes in workers without sharing callback instances' {
    $ModulePath = Join-Path $PSScriptRoot '../Libraries/PluginRuntime.psm1'
    $Jobs = foreach ($Id in 1..2) {
      Start-ThreadJob -ScriptBlock {
        $ErrorActionPreference = 'Stop'
        Import-Module $using:ModulePath
        $Runtime = Start-DumplingsPluginRuntime -Plugin @{
          Id = 'Local'; Config = @{ Worker = $using:Id }
          Apply = {
            param($Context, $Config)
            $Context.Items.Worker = $Config.Worker
            $Context.On('worker', { param($Payload, $Owner) $Owner.Items.Worker + $Payload })
          }
        }
        try { Invoke-DumplingsPluginHook -Runtime $Runtime -Name 'worker' -Mode Bail -Context 10 }
        finally { $Runtime.Dispose() }
      }
    }
    try {
      $Jobs | Wait-Job -Timeout 15 | Should -HaveCount 2
      $Jobs | Receive-Job -ErrorAction Stop | Sort-Object | Should -Be @(11, 12)
    } finally { $Jobs | Remove-Job -Force }
  }
}
