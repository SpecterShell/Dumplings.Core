# SPDX-License-Identifier: Apache-2.0
Describe 'Task provider registration during standalone imports' -Tag Offline {
  BeforeAll { Import-Module (Join-Path $PSScriptRoot '../Libraries/TaskProviders.psm1') -Force }
  AfterEach { Clear-DumplingsTaskProviders }

  It 'keeps explicit inactive registration an error' {
    Clear-DumplingsTaskProviders
    { Register-DumplingsTaskProvider -Name Example -Create {} } | Should -Throw '*initialized worker*'
  }

  It 'allows standalone initializers to skip an inactive registry' {
    Clear-DumplingsTaskProviders
    @(Register-DumplingsTaskProvider -Name Example -Create {} -IfActive).Count | Should -Be 0
  }

  It 'still detects duplicate registration in an active registry' {
    Initialize-DumplingsTaskProviders
    Register-DumplingsTaskProvider -Name Example -Create {} -IfActive
    { Register-DumplingsTaskProvider -Name Example -Create {} -IfActive } | Should -Throw '*already registered*'
  }
}
