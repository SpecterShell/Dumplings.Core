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
}
