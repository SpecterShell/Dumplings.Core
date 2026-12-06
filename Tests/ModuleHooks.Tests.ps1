BeforeAll {
  $Script:ModulePath = Join-Path $PSScriptRoot '..' 'Libraries' 'ModuleHooks.psm1'
  Import-Module $Script:ModulePath -Force

  function New-TestModuleHook {
    param (
      [Parameter(Mandatory)][string]$Root,
      [Parameter(Mandatory)][string]$ModuleName,
      [Parameter(Mandatory)][string]$HookName,
      [Parameter(Mandatory)][string]$Content,
      [switch]$Undeclared
    )

    $HookDirectory = Join-Path $Root $ModuleName 'Hooks'
    $null = New-Item -Path $HookDirectory -ItemType Directory -Force
    Set-Content -LiteralPath (Join-Path $HookDirectory "${HookName}.ps1") -Value $Content
    if (!$Undeclared) {
      Set-Content -LiteralPath (Join-Path $Root $ModuleName 'Plugin.psd1') @"
@{
  Id = '$(Split-Path $ModuleName -Leaf)'
  Version = '1.0.0'
  Description = 'Offline lifecycle fixture'
  License = 'Apache-2.0'
  PowerShellVersion = '7.4'
  Dependencies = @()
  Modules = @()
  Hooks = @('$HookName')
}
"@
    }
  }
}

Describe 'Dumplings module lifecycle hooks' {
  BeforeEach {
    $Script:HookRoot = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    $null = New-Item -Path $Script:HookRoot -ItemType Directory
  }

  It 'plans only declared hooks in the supplied plugin order' {
    New-TestModuleHook -Root $Script:HookRoot -ModuleName Zeta -HookName BeforeTask -Content 'param($Context)'
    New-TestModuleHook -Root $Script:HookRoot -ModuleName Alpha -HookName BeforeTask -Content 'param($Context)'
    New-TestModuleHook -Root $Script:HookRoot -ModuleName Alpha -HookName Helper -Content 'throw "must not run"' -Undeclared
    New-TestModuleHook -Root $Script:HookRoot -ModuleName Alpha -HookName AfterTask -Content 'throw "must not run"' -Undeclared

    $Plan = Get-DumplingsModuleHookPlan -ModuleDirectory (Join-Path $Script:HookRoot 'Alpha'), (Join-Path $Script:HookRoot 'Zeta')

    @($Plan.Hooks.BeforeTask | ForEach-Object { Split-Path (Split-Path $_ -Parent) -Parent | Split-Path -Leaf }) |
      Should -Be @('Alpha', 'Zeta')
    @($Plan.Hooks.Values | ForEach-Object { $_ } | Where-Object { $_ -like '*Helper.ps1' }) | Should -BeNullOrEmpty
    $Plan.Hooks.AfterTask | Should -BeNullOrEmpty
  }

  It 'runs before hooks forward against one mutable context' {
    $Content = 'param($Context); $Context.Items.Order.Add((Split-Path (Split-Path $PSScriptRoot -Parent) -Leaf)); $Context.Count++'
    New-TestModuleHook -Root $Script:HookRoot -ModuleName Zeta -HookName BeforeTask -Content $Content
    New-TestModuleHook -Root $Script:HookRoot -ModuleName Alpha -HookName BeforeTask -Content $Content
    $Plan = Get-DumplingsModuleHookPlan -ModuleDirectory (Join-Path $Script:HookRoot 'Alpha'), (Join-Path $Script:HookRoot 'Zeta')
    $Context = [ordered]@{ Items = @{ Order = [Collections.Generic.List[string]]::new() }; Count = 0; HookName = $null; HookPath = $null }

    Invoke-DumplingsModuleHook -Plan $Plan -Name BeforeTask -Context $Context

    $Context.Items.Order.ToArray() | Should -Be @('Alpha', 'Zeta')
    $Context.Count | Should -Be 2
  }

  It 'ignores declared hooks from neighboring, unselected owners' {
    $body = 'param($Context); $Context.Items.Add((Split-Path (Split-Path $PSScriptRoot -Parent) -Leaf))'
    foreach ($owner in 'Ordinary', 'Bundle', 'Bundle/Plugins/Alpha', 'Bundle/Plugins/Zeta', 'Bundle/Plugins/Disabled') {
      New-TestModuleHook $Script:HookRoot $owner AfterTask $body
    }
    $context = @{ Items = [Collections.Generic.List[string]]::new() }
    $plan = Get-DumplingsModuleHookPlan -ModuleDirectory "$Script:HookRoot/Bundle/Plugins/Zeta"
    Invoke-DumplingsModuleHook -Plan $plan -Name AfterTask -Context $context
    $context.Items.ToArray() | Should -Be @('Zeta')
  }

  It 'requires an explicit selection and permits no lifecycle owners' {
    New-TestModuleHook $Script:HookRoot 'Bundle/Plugins/A' RunnerStarting 'throw "unexpected invocation"'
    { Get-DumplingsModuleHookPlan -ModulePath $Script:HookRoot } | Should -Throw '*explicitly list*'
    (Get-DumplingsModuleHookPlan -ModuleDirectory @()).Hooks.RunnerStarting | Should -BeNullOrEmpty
  }

  It 'fails fast for a before hook' {
    New-TestModuleHook -Root $Script:HookRoot -ModuleName Alpha -HookName BeforeTask -Content 'param($Context); $Context.Items.Order.Add("Alpha"); throw "alpha failed"'
    New-TestModuleHook -Root $Script:HookRoot -ModuleName Zeta -HookName BeforeTask -Content 'param($Context); $Context.Items.Order.Add("Zeta")'
    $Plan = Get-DumplingsModuleHookPlan -ModuleDirectory (Join-Path $Script:HookRoot 'Alpha'), (Join-Path $Script:HookRoot 'Zeta')
    $Context = [ordered]@{ Items = @{ Order = [Collections.Generic.List[string]]::new() }; HookName = $null; HookPath = $null }

    { Invoke-DumplingsModuleHook -Plan $Plan -Name BeforeTask -Context $Context } | Should -Throw '*alpha failed*'
    $Context.Items.Order.ToArray() | Should -Be @('Alpha')
  }

  It 'runs every cleanup hook in reverse order before throwing aggregated failures' {
    New-TestModuleHook -Root $Script:HookRoot -ModuleName Alpha -HookName AfterTask -Content 'param($Context); $Context.Items.Order.Add("Alpha"); throw "alpha failed"'
    New-TestModuleHook -Root $Script:HookRoot -ModuleName Zeta -HookName AfterTask -Content 'param($Context); $Context.Items.Order.Add("Zeta"); throw "zeta failed"'
    $Plan = Get-DumplingsModuleHookPlan -ModuleDirectory (Join-Path $Script:HookRoot 'Alpha'), (Join-Path $Script:HookRoot 'Zeta')
    $Context = [ordered]@{ Items = @{ Order = [Collections.Generic.List[string]]::new() }; HookName = $null; HookPath = $null }

    { Invoke-DumplingsModuleHook -Plan $Plan -Name AfterTask -Context $Context } | Should -Throw '*one or more*AfterTask*'
    $Context.Items.Order.ToArray() | Should -Be @('Zeta', 'Alpha')
  }

  It 'passes a path-only hook plan into a thread-job runspace' {
    New-TestModuleHook -Root $Script:HookRoot -ModuleName Alpha -HookName WorkerStarting -Content 'param($Context); $Context.Items.Value = "worker-hook"'
    $Plan = Get-DumplingsModuleHookPlan -ModuleDirectory (Join-Path $Script:HookRoot 'Alpha')
    $Job = Start-ThreadJob -ArgumentList $Script:ModulePath, $Plan -ScriptBlock {
      param($HookModule, $HookPlan)
      Import-Module $HookModule -Force
      $Context = [ordered]@{ Items = @{}; HookName = $null; HookPath = $null }
      Invoke-DumplingsModuleHook -Plan $HookPlan -Name WorkerStarting -Context $Context
      $Context.Items.Value
    }

    try {
      $Job | Wait-Job -Timeout 10 | Should -HaveCount 1
      $Job | Receive-Job -ErrorAction Stop | Should -BeExactly 'worker-hook'
    } finally {
      $Job | Remove-Job -Force -ErrorAction SilentlyContinue
    }
  }

  It 'keeps the Core runner independent of module-specific WebDriver behavior' {
    $Runner = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..' 'Index.ps1') -Raw
    $HostEntry = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..' 'Host.ps1') -Raw
    $HostLib = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..' 'Libraries' 'Host.psm1') -Raw
    $TaskLoop = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..' 'Libraries' 'TaskLoop.psm1') -Raw

    ($Runner + $HostEntry + $HostLib + $TaskLoop) | Should -Not -Match 'WebDriver|__DumplingsWebDriverLeasePool'
    $Worker = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..' 'Worker.ps1') -Raw
    $Worker | Should -Match 'Invoke-DumplingsModuleHook.+BeforeTask'
    $Worker | Should -Match 'Invoke-DumplingsModuleHook.+AfterTask'
    $BeforeStop = $TaskLoop.IndexOf('ModuleHooks\Invoke-DumplingsModuleHook -Plan $HookPlan -Name BeforeForcedWorkerStop')
    $RemoveJob = $TaskLoop.IndexOf('$Jobs | Remove-Job -Force')
    $BeforeStop | Should -BeGreaterThan -1
    $RemoveJob | Should -BeGreaterThan $BeforeStop
  }
}
