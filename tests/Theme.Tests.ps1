Describe 'Copilot gauge layout' {
  BeforeAll {
    # Copilot needs a signed-in account, so render its real template in a text
    # segment with a fixed quota of 52%.
    $theme = Get-Content "$PSScriptRoot\..\src\themes\quick-term-cloud.omp.json" -Raw -Encoding UTF8 | ConvertFrom-Json
    $copilot = $theme.blocks.segments | Where-Object alias -eq 'copilot'
    $copilot.type = 'text'
    $copilot.template = $copilot.template.Replace('.Premium.Percent.GaugeUsed', '"GAUGE"').Replace('.Premium.Percent', '52')
    $copilot.background_templates = @()
    $copilot.PSObject.Properties.Remove('cache')
    $testTheme = Join-Path $TestDrive 'layout.omp.json'
    $theme | ConvertTo-Json -Depth 20 | Set-Content $testTheme -Encoding UTF8

    # Several folders deep, so the path carries separator colour markup.
    $deep = New-Item -ItemType Directory -Path (Join-Path $TestDrive 'alpha-folder\bravo-folder\charlie-folder') -Force
    $previousWidth = $env:POSH_TERMINAL_WIDTH
    Push-Location -LiteralPath $deep.FullName

    function Get-PromptRow([int] $Width) {
      $env:POSH_TERMINAL_WIDTH = "$Width"
      $output = (oh-my-posh print primary --config $testTheme --terminal-width $Width --plain) -join "`n"
      $rows = @($output -split "`n" | Where-Object { $_.Trim() })
      [pscustomobject]@{
        Text  = $output
        First = $rows[0]
      }
    }
  }

  AfterAll {
    Pop-Location
    $env:POSH_TERMINAL_WIDTH = $previousWidth
  }

  It 'shows the full gauge on a wide terminal' {
    (Get-PromptRow 200).First | Should -Match 'GAUGE Used: 52%'
  }

  It 'does not count colour markup as width' {
    # Counting the markup added over 30 columns and hid the gauge here.
    (Get-PromptRow 130).First | Should -Match 'GAUGE Used: 52%'
  }

  It 'falls back to the icon and percentage at <Width> columns' -ForEach @(
    @{ Width = 105 }
    @{ Width = 80 }
    @{ Width = 50 }
  ) {
    $row = Get-PromptRow $Width
    $row.Text | Should -Match "$([char]0xEC1E)\s+52%"
    $row.Text | Should -Not -Match 'Used:'
  }
}

Describe 'Input prompt' {
  It 'shows exit code <Code> after a failed command' -ForEach @(
    @{ Code = 1 }
    @{ Code = -1073741510 }
  ) {
    $theme = "$PSScriptRoot\..\src\themes\quick-term-cloud.omp.json"
    $row = ((oh-my-posh print primary --config $theme --status $Code --plain) -split "`n")[-1]
    $row | Should -Match "^$([char]0x2717) $Code (?:#|\$)\s*$"
  }

  It 'shows only the prompt character after a successful command' {
    $theme = "$PSScriptRoot\..\src\themes\quick-term-cloud.omp.json"
    $row = ((oh-my-posh print primary --config $theme --status 0 --plain) -split "`n")[-1]
    $row | Should -Not -Match ([char]0x2717)
  }
}
