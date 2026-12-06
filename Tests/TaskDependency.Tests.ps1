BeforeAll {
  Import-Module (Join-Path $PSScriptRoot '..' 'Libraries' 'TaskDependency.psm1') -Force

  function New-TestTask {
    param (
      [Parameter(Mandatory)][string]$Root,
      [Parameter(Mandatory)][string]$Name,
      [Parameter(Mandatory)][string]$Script,
      [AllowNull()][object]$DependsOn
    )

    $TaskPath = New-Item -Path $Root -Name $Name -ItemType Directory -Force
    $Config = [System.Collections.Generic.List[string]]@('Type: SimpleTask')
    if ($PSBoundParameters.ContainsKey('DependsOn')) {
      if ($DependsOn -is [string]) {
        $Config.Add("DependsOn: `"${DependsOn}`"")
      } else {
        $Config.Add('DependsOn:')
        foreach ($Dependency in $DependsOn) {
          $Config.Add("- `"${Dependency}`"")
        }
      }
    }
    Set-Content -LiteralPath (Join-Path $TaskPath 'Config.yaml') -Value $Config
    Set-Content -LiteralPath (Join-Path $TaskPath 'Script.ps1') -Value $Script
  }
}

Describe 'Resolve-DumplingsTaskDependency' {
  BeforeEach {
    $TaskRoot = New-Item -Path $TestDrive -Name ([guid]::NewGuid().ToString()) -ItemType Directory
  }

  It 'includes an explicitly declared scalar dependency' {
    New-TestTask -Root $TaskRoot -Name '#Shared' -Script '$Global:DumplingsStorage.Shared = 1'
    New-TestTask -Root $TaskRoot -Name '#Unrelated' -Script '$Global:DumplingsStorage.Unrelated = 1'
    New-TestTask -Root $TaskRoot -Name 'Vendor.Package' -Script '$Value = $Global:DumplingsStorage.Shared' -DependsOn '#Shared'

    $Plan = Resolve-DumplingsTaskDependency -TaskDirectory $TaskRoot -TaskName 'Vendor.Package'

    $Plan.TaskNames | Should -Be @('#Shared', 'Vendor.Package')
    $Plan.Dependencies['Vendor.Package'] | Should -Be @('#Shared')
  }

  It 'supports arrays of ordinary task dependencies' {
    New-TestTask -Root $TaskRoot -Name 'Prepare.First' -Script '$Value = 1'
    New-TestTask -Root $TaskRoot -Name 'Prepare.Second' -Script '$Value = 2'
    New-TestTask -Root $TaskRoot -Name 'Vendor.Package' -Script '$Value = 3' -DependsOn @('Prepare.First', 'Prepare.Second')

    $Plan = Resolve-DumplingsTaskDependency -TaskDirectory $TaskRoot -TaskName 'Vendor.Package'

    $Plan.TaskNames | Should -Be @('Prepare.First', 'Prepare.Second', 'Vendor.Package')
    $Plan.Dependencies['Vendor.Package'] | Should -Be @('Prepare.First', 'Prepare.Second')
  }

  It 'orders transitive dependency tasks before their consumers' {
    New-TestTask -Root $TaskRoot -Name '#Source' -Script '$Global:DumplingsStorage.Source = 1'
    New-TestTask -Root $TaskRoot -Name '#Transform' -Script @'
$Global:DumplingsStorage.Result = $Global:DumplingsStorage.Source + 1
'@ -DependsOn '#Source'
    New-TestTask -Root $TaskRoot -Name 'Vendor.Package' -Script '$Value = $Global:DumplingsStorage.Result' -DependsOn '#Transform'

    $Plan = Resolve-DumplingsTaskDependency -TaskDirectory $TaskRoot -TaskName 'Vendor.Package'

    $Plan.TaskNames | Should -Be @('#Source', '#Transform', 'Vendor.Package')
    $Plan.Dependencies['#Transform'] | Should -Be @('#Source')
  }

  It 'does not warn or add an edge when a task uses the same storage key as another task' {
    New-TestTask -Root $TaskRoot -Name '#Shared' -Script '$Global:DumplingsStorage.Shared = 1'
    New-TestTask -Root $TaskRoot -Name 'Vendor.Package' -Script '$Value = $Global:DumplingsStorage[''Shared'']'

    $Plan = Resolve-DumplingsTaskDependency -TaskDirectory $TaskRoot -TaskName 'Vendor.Package' -WarningAction Stop

    $Plan.TaskNames | Should -Be @('Vendor.Package')
    $Plan.Dependencies['Vendor.Package'] | Should -BeNullOrEmpty
  }

  It 'plans explicitly ordered tasks that both write the same shared key' {
    New-TestTask -Root $TaskRoot -Name '#First' -Script '$Global:DumplingsStorage.Shared = 1'
    New-TestTask -Root $TaskRoot -Name '#Second' -Script '$Global:DumplingsStorage.Shared = 2' -DependsOn '#First'

    $Plan = Resolve-DumplingsTaskDependency -TaskDirectory $TaskRoot -TaskName '#Second' -WarningAction Stop

    $Plan.TaskNames | Should -Be @('#First', '#Second')
    $Plan.Dependencies['#Second'] | Should -Be @('#First')
  }

  It 'plans from configuration without parsing selected or unselected scripts' {
    New-TestTask -Root $TaskRoot -Name '#Unrelated' -Script 'if ('
    New-TestTask -Root $TaskRoot -Name 'Vendor.Package' -Script 'if ('

    $Plan = Resolve-DumplingsTaskDependency -TaskDirectory $TaskRoot -TaskName 'Vendor.Package'

    $Plan.TaskNames | Should -Be @('Vendor.Package')
    $Plan.Tasks['Vendor.Package'].ScriptPath | Should -Be (Join-Path $TaskRoot 'Vendor.Package/Script.ps1')
  }

  It 'rejects dependency cycles' {
    New-TestTask -Root $TaskRoot -Name '#First' -Script '$Global:DumplingsStorage.First = 1' -DependsOn '#Second'
    New-TestTask -Root $TaskRoot -Name '#Second' -Script '$Global:DumplingsStorage.Second = 1' -DependsOn '#First'
    New-TestTask -Root $TaskRoot -Name 'Vendor.Package' -Script '$Value = 1' -DependsOn '#First'

    { Resolve-DumplingsTaskDependency -TaskDirectory $TaskRoot -TaskName 'Vendor.Package' } |
      Should -Throw '*dependency cycle*'
  }

  It 'rejects a missing explicit dependency' {
    New-TestTask -Root $TaskRoot -Name 'Vendor.Package' -Script '$Value = 1' -DependsOn '#Missing'

    { Resolve-DumplingsTaskDependency -TaskDirectory $TaskRoot -TaskName 'Vendor.Package' } |
      Should -Throw "*depends on missing task '#Missing'*"
  }

  It 'rejects a missing explicitly selected task' {
    { Resolve-DumplingsTaskDependency -TaskDirectory $TaskRoot -TaskName 'Vendor.Missing' } |
      Should -Throw "*selected task 'Vendor.Missing' does not exist*"
  }

  It 'rejects a non-string DependsOn entry' {
    New-TestTask -Root $TaskRoot -Name 'Vendor.Package' -Script '$Value = 1'
    Add-Content -LiteralPath (Join-Path $TaskRoot 'Vendor.Package/Config.yaml') -Value 'DependsOn: [42]'

    { Resolve-DumplingsTaskDependency -TaskDirectory $TaskRoot -TaskName 'Vendor.Package' } |
      Should -Throw "*DependsOn for task 'Vendor.Package' contains an invalid task name*"
  }
}
