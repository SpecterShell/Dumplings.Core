# SPDX-License-Identifier: Apache-2.0
#Requires -Version 7.4

BeforeAll {
  $CoreRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
  Import-Module powershell-yaml -ErrorAction Stop
  foreach ($Name in 'Synchronization', 'Execution', 'Framework', 'PluginPreset', 'PluginStore', 'PluginRuntime', 'Host', 'TaskLoop') {
    Import-Module (Join-Path $CoreRoot "Libraries/$Name.psm1") -ErrorAction Stop
  }

  function New-LifecyclePlugin {
    param (
      [string]$Store,
      [string]$Id,
      [hashtable]$Fields = @{},
      [hashtable]$Files = @{}
    )
    $Dir = (New-Item -ItemType Directory -Path (Join-Path $Store $Id) -Force).FullName
    $Meta = [ordered]@{
      Id                = "'$Id'"
      Version           = "'1.0.0'"
      Description       = "'Cordis lifecycle hook fixture'"
      License           = "'Apache-2.0'"
      PowerShellVersion = "'7.4'"
      Dependencies      = '@()'
      Modules           = '@()'
    }
    foreach ($K in $Fields.Keys) { $Meta[$K] = $Fields[$K] }
    $Lines = foreach ($K in $Meta.Keys) { "  $K = $($Meta[$K])" }
    Set-Content -LiteralPath (Join-Path $Dir 'Plugin.psd1') -Value (@('@{') + $Lines + '}')
    $AllFiles = @{ 'README.md' = '# Fixture'; LICENSE = 'Apache-2.0' }
    foreach ($F in $Files.Keys) { $AllFiles[$F] = $Files[$F] }
    foreach ($F in $AllFiles.Keys) {
      $Target = Join-Path $Dir $F
      $null = New-Item -ItemType Directory -Path (Split-Path -Parent $Target) -Force
      Set-Content -LiteralPath $Target -Value $AllFiles[$F]
    }
    $Dir
  }
}

Describe 'Cordis Runtime.ps1 lifecycle hook events' {
  BeforeEach {
    $Root = (New-Item -ItemType Directory -Path (Join-Path $TestDrive ([guid]::NewGuid().ToString('N')))).FullName
    $Store = Join-Path $Root 'Store'
  }

  It 'dispatches runner:*, worker:*, and task:* events via Runtime.ps1 without legacy Hooks/*.ps1 and without double-execution' {
    $Trace = [Collections.Generic.List[string]]::new()

    $null = New-LifecyclePlugin -Store $Store -Id 'Host.CoordinatorHooks' -Fields @{
      Activation = "'Host'"
      Runtime    = "'Runtime.ps1'"
    } -Files @{
      'Runtime.ps1' = @'
@{
  Provides = @('fixture.coord-hooks')
  Requires = @{ 'core.host' = $null }
  Apply = {
    param($Context)
    $HostSvc = $Context.Services['core.host']
    $TraceList = $HostSvc.Arguments.Trace
    $Context.On('runner:starting', {
      param($Payload)
      $TraceList.Add("runner:starting:hasReg=$($null -ne $Payload.Registry)")
      $Payload.Storage['RunnerStarted'] = $true
      $Payload.Registry.Register('demo-service', 'CordisService', 'from-cordis-service')
    }.GetNewClosure())
    $Context.On('task-loop:planned', {
      param($Payload)
      $SvcVal = $Payload.Registry.Resolve('demo-service', 'CordisService')
      $Payload.Storage['ResolvedService'] = "${SvcVal}:$($Payload.Plan.Tasks['Demo'].Config.Tag)"
      $TraceList.Add("task-loop:planned:$($Payload.Storage['ResolvedService'])")
    }.GetNewClosure())
    $Context.On('runner:stopping', {
      param($Payload)
      $TraceList.Add("runner:stopping:$($Payload.StopReason)")
    }.GetNewClosure())
    $Context.Provide('fixture.coord-hooks', @{ Active = $true })
  }
}
'@
    }

    $null = New-LifecyclePlugin -Store $Store -Id 'Worker.LifecycleHooks' -Fields @{
      Runtime    = "'Runtime.ps1'"
      Initialize = "'Initialize.ps1'"
    } -Files @{
      'Initialize.ps1' = @'
Register-DumplingsTaskProvider -Name SimpleTask -Create {
  param($Properties)
  [pscustomobject]@{
    Name                = $Properties.Name
    Path                = $Properties.Path
    Config              = $Properties.Config
    ScriptPath          = Join-Path $Properties.Path 'Script.ps1'
    InvocationSucceeded = $false
    InvocationSkipped   = $false
    CurrentState        = [ordered]@{}
  }
}
'@
      'Runtime.ps1'    = @'
@{
  Provides = @('fixture.worker-hooks')
  Apply = {
    param($Context)
    $Context.On('worker:starting', {
      param($Payload)
      $Payload.Storage['Trace'].Add("worker:starting:$($Payload.WorkerName)")
    })
    $Context.On('task:before', {
      param($Payload)
      $Payload.Storage['Trace'].Add("task:before:$($Payload.TaskName)")
    })
    $Context.On('task:after', {
      param($Payload)
      $HasErr = $null -ne $Payload.InvocationError
      $Payload.Storage['Trace'].Add("task:after:$($Payload.TaskName):err=$HasErr")
    })
    $Context.On('task:completed', {
      param($Payload)
      $Payload.Storage['Trace'].Add("task:completed:$($Payload.TaskName):$($Payload.Outcome)")
    })
    $Context.On('worker:stopping', {
      param($Payload)
      $Payload.Storage['Trace'].Add("worker:stopping:$($Payload.WorkerName)")
    })
    $Context.Provide('fixture.worker-hooks', @{ Active = $true })
  }
}
'@
    }

    $null = New-LifecyclePlugin -Store $Store -Id 'Legacy.HookOnly' -Fields @{
      Hooks = "@('BeforeTask')"
    } -Files @{
      'Hooks/BeforeTask.ps1' = @'
param($Context)
$Context.Storage['Trace'].Add("legacy:BeforeTask:$($Context.TaskName)")
'@
    }

    $TaskDir = (New-Item -ItemType Directory -Path (Join-Path $Root 'Tasks/Demo')).FullName
    Set-Content -LiteralPath (Join-Path $TaskDir 'Config.yaml') @'
Type: SimpleTask
Tag: v1
'@
    Set-Content -LiteralPath (Join-Path $TaskDir 'Script.ps1') @'
param($Context)
$Val = $Global:DumplingsStorage['ResolvedService']
$Global:DumplingsStorage['Trace'].Add("script:$Val")
$Context.CurrentState.SourceValue = $Val
'@

    $Preset = Join-Path $Root 'Preset.yaml'
    Set-Content -LiteralPath $Preset @'
- { id: store, name: 'core:plugin-store', config: { path: Store } }
- { id: coord, name: Host.CoordinatorHooks }
- { id: worker, name: Worker.LifecycleHooks }
- { id: legacy, name: Legacy.HookOnly }
'@

    Push-Location -LiteralPath $Root
    try {
      $Snapshots = @(Start-DumplingsHost -PresetPath $Preset -Arguments @{ Trace = $Trace } -PassThru -FallbackEntrypoint {
          param($HostContext, $ArgsMap)
          $HostContext.Storage['Trace'] = $ArgsMap.Trace
          TaskLoop\Invoke-DumplingsTaskLoop -HostContext $HostContext -Path (Join-Path $HostContext.RootPath 'Tasks') -ThrottleLimit 1 -PassThru
        })

      $Snapshots.Count | Should -Be 1
      $Snapshots[0].InvocationSucceeded | Should -BeTrue
      $Snapshots[0].CurrentState.SourceValue | Should -BeExactly 'from-cordis-service:v1'

      # Each Cordis event and legacy hook executed exactly once in deterministic lifecycle order.
      $Trace.ToArray() | Should -BeExactly @(
        'runner:starting:hasReg=True'
        'task-loop:planned:from-cordis-service:v1'
        'worker:starting:DumplingsWok0'
        'task:before:Demo'
        'legacy:BeforeTask:Demo'
        'script:from-cordis-service:v1'
        'task:after:Demo:err=False'
        'task:completed:Demo:Succeeded'
        'worker:stopping:DumplingsWok0'
        'runner:stopping:Completed'
      )
    } finally {
      Pop-Location
    }
  }

  It 'fires worker:before-forced-stop and runner:stopping when a process worker times out' {
    $Trace = [Collections.Generic.List[string]]::new()

    $null = New-LifecyclePlugin -Store $Store -Id 'Host.TimeoutHooks' -Fields @{
      Activation = "'Host'"
      Runtime    = "'Runtime.ps1'"
    } -Files @{
      'Runtime.ps1' = @'
@{
  Provides = @('fixture.timeout-hooks')
  Requires = @{ 'core.host' = $null }
  Apply = {
    param($Context)
    $TraceList = $Context.Services['core.host'].Arguments.Trace
    $Context.On('worker:before-forced-stop', {
      param($Payload)
      $TraceList.Add("before-forced-stop:$($Payload.StopReason)")
    }.GetNewClosure())
    $Context.On('runner:stopping', {
      param($Payload)
      $TraceList.Add("runner:stopping:$($Payload.StopReason)")
    }.GetNewClosure())
    $Context.Provide('fixture.timeout-hooks', @{ Active = $true })
  }
}
'@
    }

    $null = New-LifecyclePlugin -Store $Store -Id 'Worker.SimpleProvider' -Fields @{
      Initialize = "'Initialize.ps1'"
    } -Files @{
      'Initialize.ps1' = @'
Register-DumplingsTaskProvider -Name SimpleTask -Create {
  param($Properties)
  [pscustomobject]@{
    Name = $Properties.Name; Path = $Properties.Path; Config = $Properties.Config
    ScriptPath = Join-Path $Properties.Path 'Script.ps1'
    InvocationSucceeded = $false; InvocationSkipped = $false
  }
}
'@
    }

    $TaskDir = (New-Item -ItemType Directory -Path (Join-Path $Root 'Tasks/Slow')).FullName
    Set-Content -LiteralPath (Join-Path $TaskDir 'Config.yaml') 'Type: SimpleTask'
    Set-Content -LiteralPath (Join-Path $TaskDir 'Script.ps1') 'param($Context); Start-Sleep -Seconds 20'

    $Preset = Join-Path $Root 'Preset.yaml'
    Set-Content -LiteralPath $Preset @'
- { id: store, name: 'core:plugin-store', config: { path: Store } }
- { id: hooks, name: Host.TimeoutHooks }
- { id: tasks, name: Worker.SimpleProvider }
'@

    Push-Location -LiteralPath $Root
    try {
      $null = Start-DumplingsHost -PresetPath $Preset -Arguments @{ Trace = $Trace } -FallbackEntrypoint {
        param($HostContext)
        TaskLoop\Invoke-DumplingsTaskLoop -HostContext $HostContext -Path (Join-Path $HostContext.RootPath 'Tasks') -ThrottleLimit 1 -Timeout 2 -WorkerIsolation Process
      }
      $Trace.ToArray() | Should -BeExactly @(
        'before-forced-stop:Timeout'
        'runner:stopping:Timeout'
      )
    } finally {
      Pop-Location
    }
  }

  It 'populates worker ProviderRegistry via providers:register (eager and lazy helper) while keeping runner:starting once per run in <Mode>' -ForEach @(
    @{ Mode = 'ThreadJob' }
    @{ Mode = 'Process' }
  ) {
    $Root = (New-Item -ItemType Directory -Path (Join-Path $TestDrive "prov-reg-$Mode") -Force).FullName
    $Store = Join-Path $Root 'Store'
    $CounterFile = Join-Path $Root 'runner-hooks.log'

    $null = New-LifecyclePlugin -Store $Store -Id 'Worker.EagerProv' -Fields @{
      Runtime = "'Runtime.ps1'"
    } -Files @{
      'Runtime.ps1' = @"
@{
  Apply = {
    param(`$Context)
    `$Context.On('providers:register', {
      param(`$Payload)
      `$Payload.Registry.Register('probe-eager', 'one', @{ Kind = 'eager' })
    })
    `$Context.On('runner:starting', {
      param(`$Payload)
      Add-Content -LiteralPath '$($CounterFile.Replace("'", "''"))' -Value 'runner:starting'
    })
    `$Context.On('runner:stopping', {
      param(`$Payload)
      Add-Content -LiteralPath '$($CounterFile.Replace("'", "''"))' -Value 'runner:stopping'
    })
  }
}
"@
    }

    # Lazy plugin registering via a helper script and non-standard context variable name ($Ctx)
    $null = New-LifecyclePlugin -Store $Store -Id 'Worker.LazyHelperProv' -Fields @{
      Activation = "'Lazy'"
      Modules    = "@('LazyMod.psm1')"
      Runtime    = "'Runtime.ps1'"
    } -Files @{
      'LazyMod.psm1' = @'
function Get-LazyProvValue { 'from-lazy-module' }
Export-ModuleMember -Function Get-LazyProvValue
'@
      'RegisterHelper.ps1' = @'
function Register-LazyHelperHook {
  param($Ctx)
  $Ctx.On('providers:register', {
    param($Payload)
    $Val = Get-LazyProvValue
    $Payload.Registry.Register('probe-lazy', 'two', @{ Kind = $Val })
  })
}
'@
      'Runtime.ps1' = @'
$HelperPath = Join-Path $PSScriptRoot 'RegisterHelper.ps1'
@{
  Apply = {
    param($Ctx)
    . $HelperPath
    Register-LazyHelperHook -Ctx $Ctx
  }.GetNewClosure()
}
'@
    }

    $null = New-LifecyclePlugin -Store $Store -Id 'Worker.TaskConsumer' -Fields @{
      Initialize = "'Initialize.ps1'"
      Runtime    = "'Runtime.ps1'"
    } -Files @{
      'Initialize.ps1' = @'
Register-DumplingsTaskProvider -Name ProbeProvTask -Create {
  param($Properties)
  [pscustomobject]@{
    Name = $Properties.Name; Path = $Properties.Path; Config = $Properties.Config
    ScriptPath = Join-Path $Properties.Path 'Script.ps1'
    InvocationSucceeded = $false; InvocationSkipped = $false; CurrentState = [ordered]@{}
  }
}
'@
      'Runtime.ps1' = @'
@{
  Apply = {
    param($Context)
    $Context.On('task:before', {
      param($Payload)
      $Eager = $Payload.Registry.Resolve('probe-eager', 'one')
      $Lazy = $Payload.Registry.Resolve('probe-lazy', 'two')
      $Payload.Task.CurrentState['Resolved'] = "$($Eager.Kind)+$($Lazy.Kind)"
    })
  }
}
'@
    }

    foreach ($TName in 'TaskA', 'TaskB') {
      $TDir = (New-Item -ItemType Directory -Path (Join-Path $Root "Tasks/$TName") -Force).FullName
      Set-Content -LiteralPath (Join-Path $TDir 'Config.yaml') 'Type: ProbeProvTask'
      Set-Content -LiteralPath (Join-Path $TDir 'Script.ps1') 'param($Context)'
    }

    $Preset = Join-Path $Root 'Preset.yaml'
    Set-Content -LiteralPath $Preset @'
- { id: store, name: 'core:plugin-store', config: { path: Store } }
- { id: eager, name: Worker.EagerProv }
- { id: lazy, name: Worker.LazyHelperProv }
- { id: tasks, name: Worker.TaskConsumer }
'@

    Push-Location -LiteralPath $Root
    try {
      $Snapshots = @(Start-DumplingsHost -PresetPath $Preset -PassThru -FallbackEntrypoint {
          param($HostContext)
          TaskLoop\Invoke-DumplingsTaskLoop -HostContext $HostContext -Path (Join-Path $HostContext.RootPath 'Tasks') -ThrottleLimit 2 -WorkerIsolation $Mode -PassThru
        })
      $Snapshots.Count | Should -Be 2
      foreach ($Snap in $Snapshots) {
        $Snap.InvocationSucceeded | Should -BeTrue
        $Snap.CurrentState.Resolved | Should -BeExactly 'eager+from-lazy-module'
      }
      # runner:starting and runner:stopping fire exactly ONCE per run on coordinator, never per child process
      $HookLog = @(Get-Content -LiteralPath $CounterFile)
      @($HookLog | Where-Object { $_ -eq 'runner:starting' }).Count | Should -Be 1
      @($HookLog | Where-Object { $_ -eq 'runner:stopping' }).Count | Should -Be 1
    } finally {
      Pop-Location
    }
  }

  It 'surfaces providers:register startup failure diagnostics cleanly in Process mode without masking in finally' {
    $Root = (New-Item -ItemType Directory -Path (Join-Path $TestDrive 'prov-reg-fail') -Force).FullName
    $Store = Join-Path $Root 'Store'
    $DisposedMarker = Join-Path $Root 'disposed.txt'

    $null = New-LifecyclePlugin -Store $Store -Id 'Worker.BrokenProv' -Fields @{
      Runtime = "'Runtime.ps1'"
    } -Files @{
      'Runtime.ps1' = @"
@{
  Apply = {
    param(`$Context)
    `$Context.On('providers:register', {
      param(`$Payload)
      if (`$Payload.Scope -and `$Payload.Scope.Name -like 'proc-*') {
        `$Stream = [IO.FileStream]::new('$($DisposedMarker.Replace("'", "''"))', [IO.FileMode]::Create, [IO.FileAccess]::Write, [IO.FileShare]::None)
        `$Payload.Scope.Own(`$Stream)
        throw 'BROKEN_PROVIDER_REG_DIAGNOSTIC'
      }
    })
  }
}
"@
    }
    $null = New-LifecyclePlugin -Store $Store -Id 'Worker.SimpleProvider' -Fields @{
      Initialize = "'Initialize.ps1'"
    } -Files @{
      'Initialize.ps1' = @'
Register-DumplingsTaskProvider -Name SimpleTask -Create {
  param($Properties)
  [pscustomobject]@{
    Name = $Properties.Name; Path = $Properties.Path; Config = $Properties.Config
    ScriptPath = Join-Path $Properties.Path 'Script.ps1'
    InvocationSucceeded = $false; InvocationSkipped = $false
  }
}
'@
    }
    $TDir = (New-Item -ItemType Directory -Path (Join-Path $Root 'Tasks/One') -Force).FullName
    Set-Content -LiteralPath (Join-Path $TDir 'Config.yaml') 'Type: SimpleTask'
    Set-Content -LiteralPath (Join-Path $TDir 'Script.ps1') 'param($Context)'

    $Preset = Join-Path $Root 'Preset.yaml'
    Set-Content -LiteralPath $Preset @'
- { id: store, name: 'core:plugin-store', config: { path: Store } }
- { id: broken, name: Worker.BrokenProv }
- { id: tasks, name: Worker.SimpleProvider }
'@

    $Observed = [Collections.Concurrent.ConcurrentBag[string]]::new()
    $CapturedLogs = [Collections.Generic.List[string]]::new()
    Import-Module (Join-Path $CoreRoot 'Libraries/Logging.psm1') -ErrorAction Stop
    $PrevSink = Set-DumplingsLogSink -Sink { param($Object, $Level, $Identifier) $CapturedLogs.Add([string]$Object) }
    Push-Location -LiteralPath $Root
    try {
      $null = Start-DumplingsHost -PresetPath $Preset -FallbackEntrypoint {
        param($HostContext)
        $Sub = $HostContext.TaskObservers.Register(
          [Action[string, string, long]] { param($t, $w, $s) },
          [Action[string, string, string, long]] { param($t, $w, $o, $s) $Observed.Add("${t}:${o}") }
        )
        try {
          TaskLoop\Invoke-DumplingsTaskLoop -HostContext $HostContext -Path (Join-Path $HostContext.RootPath 'Tasks') -ThrottleLimit 1 -WorkerIsolation Process
        } finally {
          $Sub.Dispose()
        }
      }
      @($Observed.ToArray()) | Should -Contain 'One:Failed'
      ($CapturedLogs -join "`n") | Should -Match 'BROKEN_PROVIDER_REG_DIAGNOSTIC'
      # Verify the scope-owned FileStream created before throw was cleanly disposed (unlocked for exclusive open/delete)
      Test-Path -LiteralPath $DisposedMarker | Should -BeTrue
      { [IO.File]::Delete($DisposedMarker) } | Should -Not -Throw
    } finally {
      $null = Set-DumplingsLogSink -Sink $PrevSink
      Pop-Location
    }
  }
}
