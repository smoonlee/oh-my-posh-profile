Describe 'Clear-PwshProfileBackup' {
  BeforeAll {
    $ast = [Management.Automation.Language.Parser]::ParseFile(
      "$PSScriptRoot\..\src\profile\Microsoft.PowerShell_profile.ps1", [ref]$null, [ref]$null)
    $function = $ast.Find({
        param($node)
        $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'global:Clear-PwshProfileBackup'
      }, $true)
    . ([scriptblock]::Create($function.Extent.Text))
    $originalAppData = $env:APPDATA
  }

  AfterAll {
    $env:APPDATA = $originalAppData
    Remove-Item Function:\Clear-PwshProfileBackup -ErrorAction Ignore
  }

  BeforeEach {
    $env:APPDATA = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    $documents = Join-Path $env:APPDATA 'Documents'
    $theme = New-Item -ItemType Directory -Path "$env:APPDATA\PwshProfile\themes" -Force
    $shell = New-Item -ItemType Directory -Path "$documents\PowerShell" -Force
    foreach ($day in 1..4) {
      $stamp = "2026010$($day)000000"
      Set-Content "$theme\theme.json.$stamp.bak" 'old'
      Set-Content "$theme\theme.json.$stamp.bak.recovery" 'old'
      Set-Content "$shell\Microsoft.PowerShell_profile.ps1.$stamp.bak" 'old'
    }
    $keepers = @(
      "$theme\theme.json", "$theme\notes.bak", "$theme\theme.json.manual.bak",
      "$shell\other.ps1.20260101000000.bak"
    )
    $keepers | ForEach-Object { Set-Content $_ 'keep' }
  }

  It 'keeps the newest generations per file and ignores unrelated files' {
    $removed = @(Clear-PwshProfileBackup -Keep 2 -DocumentsPath $documents)
    $removed | Should -HaveCount 6
    Test-Path "$theme\theme.json.20260102000000.bak.recovery" | Should -BeFalse
    Test-Path "$theme\theme.json.20260103000000.bak" | Should -BeTrue
    Test-Path "$shell\Microsoft.PowerShell_profile.ps1.20260104000000.bak" | Should -BeTrue
    $keepers | ForEach-Object { Test-Path $_ | Should -BeTrue }
  }

  It 'changes nothing with -WhatIf' {
    Clear-PwshProfileBackup -Keep 1 -DocumentsPath $documents -WhatIf | Should -BeNullOrEmpty
    @(Get-ChildItem $theme, $shell -File).Count | Should -Be 16
  }

  It 'refuses while an interrupted update needs its backups' {
    Set-Content "$env:APPDATA\PwshProfile\update-journal.json" '{}'
    { Clear-PwshProfileBackup -DocumentsPath $documents } | Should -Throw '*interrupted update*'
    @(Get-ChildItem $theme, $shell -File).Count | Should -Be 16
  }
}

Describe 'Catalog file updates' {
  BeforeAll {
    $writer = "$PSScriptRoot\..\scripts\Set-FileSetContent.ps1"
  }

  It 'restores earlier files when a later write fails' {
    $first = Join-Path $TestDrive 'first.txt'
    $locked = Join-Path $TestDrive 'locked.txt'
    Set-Content $first 'original' -NoNewline
    Set-Content $locked 'original' -NoNewline
    $handle = [IO.File]::Open($locked, 'Open', 'Read', 'Read')
    try {
      { & $writer -Files ([ordered]@{ $first = 'changed'; $locked = 'changed' }) } | Should -Throw
    } finally { $handle.Dispose() }
    Get-Content $first -Raw | Should -BeExactly 'original'
    Get-Content $locked -Raw | Should -BeExactly 'original'
    Get-ChildItem $TestDrive -Filter '*.tmp' | Should -BeNullOrEmpty
    Get-ChildItem $TestDrive -Filter '*.bak' | Should -BeNullOrEmpty
  }

  It 'leaves the product catalog unchanged when the code markers are missing' {
    $catalog = Join-Path $TestDrive 'products.json'
    $module = Join-Path $TestDrive 'module.psm1'
    Set-Content $catalog 'original' -NoNewline
    Set-Content $module '# no markers'
    Mock Invoke-RestMethod { 1..150 | ForEach-Object { "product$_" } }
    Mock Write-Host { }
    {
      & "$PSScriptRoot\..\scripts\Update-EndOfLifeProducts.ps1" -CatalogPath $catalog -ModuleScriptPath $module
    } | Should -Throw '*markers were not found*'
    Get-Content $catalog -Raw | Should -BeExactly 'original'
  }
}
