Describe 'Profile lifetime (all optional modules: <Enabled>)' -ForEach @(
    @{ Enabled = $false; Expected = 0 }
    @{ Enabled = $true; Expected = 8 }
) {
    BeforeAll {
        $options = @(if ($Enabled) { '-AllModules' })
        $output = & (Join-Path $PSHOME 'pwsh.exe') -NoProfile -NonInteractive -File "$PSScriptRoot\Measure-Profile.ps1" @options
        if ($LASTEXITCODE) { throw "Profile benchmark failed: $output" }
        $metrics = $output | ConvertFrom-Json -ErrorAction Stop
        Write-Host ($metrics | ConvertTo-Json -Compress)
        if ($env:PWSH_PROFILE_RESULTS) {
            $metrics | ConvertTo-Json | Set-Content (Join-Path $env:PWSH_PROFILE_RESULTS "profile-$Enabled.json")
        }
    }

    It 'loads the selected modules and reuses exactly one prompt across 50 reloads' {
        $metrics.OptionalModules | Should -Be $Expected
        $metrics.ReusedPrompt | Should -BeTrue
        $metrics.PromptModules | Should -Be 1
    }
    It 'replaces the prompt on theme changes without retaining the previous module' {
        $metrics.ThemeReloaded | Should -BeTrue
        $metrics.AfterThemeChange | Should -Be 1
        $metrics.HelpersKept | Should -BeTrue
    }
    It 'maintains one resize job and removes the subscription if the theme disappears' {
        $metrics.ResizeJobs | Should -Be 1
        $metrics.ResizeSubscriptions | Should -Be 1
        $metrics.AfterMissingTheme | Should -Be 0
    }
    It 'attempts a failed idle import only once per load' {
        $metrics.IconAttempts | Should -Be 1
    }
    It 'bounds post-warmup heap and handle growth across 50 reloads' {
        # Allow for JIT and runtime caches; exact deltas are reported separately.
        $metrics.HeapDeltaBytes | Should -BeLessThan 8MB
        $metrics.HandleDelta | Should -BeLessThan 25
    }
}
