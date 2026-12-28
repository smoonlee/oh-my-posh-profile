#requires -Version 7.2
param([switch] $AllModules)

# Run in a fresh pwsh -NoProfile process. Never use the user's profile store.
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
$profilePath = Join-Path $root 'src\profile\Microsoft.PowerShell_profile.ps1'
$temp = [IO.Directory]::CreateDirectory((Join-Path ([IO.Path]::GetTempPath()) "profile-bench-$([guid]::NewGuid())"))
try {
    $env:TEMP = $env:APPDATA = $temp.FullName
    $store = Join-Path $temp.FullName 'PwshProfile'
    $null = New-Item -ItemType Directory -Path "$store\config" -Force
    Copy-Item "$root\src\themes", "$root\src\modules" $store -Recurse
    $images = 'modules\PwshProfile.AzureImages\PwshProfile.AzureImages.psm1'
    $null = & "$root\scripts\Export-AzureImagesModule.ps1" -SourcePath "$root\src\$images" `
        -CatalogPath "$root\AzureImagesCatalog.json" -Destination "$store\$images"
    $config = @{}
    foreach ($folder in Get-ChildItem "$store\modules" -Directory) {
        $config['enable' + $folder.Name.Split('.')[1]] = [bool]$AllModules
    }
    $config | ConvertTo-Json | Set-Content "$store\config\settings.json"
    @{ channel = 'stable'; checkedAt = [DateTimeOffset]::UtcNow.ToString('o') } |
        ConvertTo-Json | Set-Content "$store\update-state.json"
    function global:PSConsoleHostReadLine {}
    function Start-Process { throw 'Unexpected update worker in a cached session.' }

    $process = [Diagnostics.Process]::GetCurrentProcess()
    $watch = [Diagnostics.Stopwatch]::StartNew()
    . $profilePath
    $firstLoad = $watch.Elapsed.TotalMilliseconds
    $original = (Get-Command prompt).Module
    $samples = [double[]]::new(50)
    for ($i = 0; $i -lt 5; $i++) { . $profilePath }
    [GC]::Collect()
    [GC]::WaitForPendingFinalizers()
    $baseline = [GC]::GetTotalMemory($true)
    $handles = $process.HandleCount
    for ($i = 0; $i -lt $samples.Length; $i++) {
        $watch.Restart()
        . $profilePath
        $samples[$i] = $watch.Elapsed.TotalMilliseconds
    }
    [GC]::Collect()
    [GC]::WaitForPendingFinalizers()
    $retained = [GC]::GetTotalMemory($true) - $baseline
    $process.Refresh()
    [array]::Sort($samples)
    $result = [ordered]@{
        AllModules = [bool]$AllModules
        InitialMs = [math]::Round($firstLoad, 2)
        ReloadMedianMs = [math]::Round(($samples[24] + $samples[25]) / 2, 2)
        ReloadP95Ms = [math]::Round($samples[47], 2)
        HeapDeltaBytes = $retained
        HandleDelta = $process.HandleCount - $handles
        OptionalModules = @(Get-Module PwshProfile.*).Count
        ReusedPrompt = $original -eq (Get-Command prompt).Module
        PromptModules = @(Get-Module oh-my-posh-core -All).Count
        ResizeJobs = @(Get-Job -Name PwshProfile.PoshResize -ErrorAction Ignore).Count
        ResizeSubscriptions = @(Get-EventSubscriber | Where-Object { $_.Action.Name -eq 'PwshProfile.PoshResize' }).Count
    }
    $theme = "$store\themes\quick-term-cloud.omp.json"
    Add-Content -LiteralPath $theme -Value ' '
    . $profilePath
    $result.ThemeReloaded = $original -ne (Get-Command prompt).Module -and
        (Get-Command prompt).Module.Name -eq 'oh-my-posh-core'
    $result.AfterThemeChange = @(Get-Module oh-my-posh-core -All).Count
    # The retired module's OnRemove must not strip the new module's helpers.
    $result.HelpersKept = [bool](Get-Command Get-PoshStackCount -ErrorAction Ignore)

    $script:attempts = 0
    function Import-Module {
        param($Name, [switch]$Global)
        if ($Name -ne 'Terminal-Icons') { throw "Unexpected import: $Name" }
        $script:attempts++
        throw 'Synthetic missing Terminal-Icons'
    }
    $WarningPreference = 'SilentlyContinue'
    1..50 | ForEach-Object { Update-PwshProfilePoshIdleLayout }
    $result.IconAttempts = $script:attempts
    Remove-Item -LiteralPath $theme
    . $profilePath
    $result.AfterMissingTheme = @(Get-EventSubscriber | Where-Object { $_.Action.Name -eq 'PwshProfile.PoshResize' }).Count
    $result | ConvertTo-Json -Compress
} finally {
    if ($process) { $process.Dispose() }
    $temp.Delete($true)
}
