$ErrorActionPreference = 'Stop'
$tokens = $null
$parseErrors = $null
$setupAst = [System.Management.Automation.Language.Parser]::ParseFile(
    (Join-Path $PSScriptRoot '../src/Invoke-PwshProfileSetup.ps1'), [ref]$tokens, [ref]$parseErrors)
if ($parseErrors.Count) { throw ($parseErrors | Out-String) }
foreach ($functionName in @('Get-PwshProfileBundleLayout', 'Test-PwshProfileBundleFiles', 'Invoke-PwshProfileUpdateCore', 'Install-PwshProfileLocalSource', 'Test-PwshProfileScriptFile', 'Install-PwshProfileAtomicFile', 'Compare-PwshProfileSemanticVersion', 'Protect-PwshProfileNewerModules')) {
    $definition = $setupAst.Find({
            param($node)
            $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq $functionName
        }, $true)
    . ([scriptblock]::Create($definition.Extent.Text))
}
$sourceFiles = Get-ChildItem (Join-Path $PSScriptRoot '../src') -File -Recurse
$testRoot = Join-Path ([System.IO.Path]::GetTempPath()) ('bundle-install-' + [guid]::NewGuid().ToString('N'))
function Get-PwshProfileLocalStorePaths {
    @{
        Root        = $script:StoreRoot
        Modules     = Join-Path $script:StoreRoot 'modules'
        Themes      = Join-Path $script:StoreRoot 'themes'
        Functions   = Join-Path $script:StoreRoot 'functions'
        Config      = Join-Path $script:StoreRoot 'config'
        VersionFile = Join-Path $script:StoreRoot 'version.json'
    }
}
function Get-CrossPlatformSupportPaths { @{ SourceRoot = $script:StoreRoot } }
function Get-PwshProfileGitHubRelease { param($Repository, [switch]$Prerelease) $script:Release }
function Save-PwshProfileReleaseAsset {
    param($Uri, $Destination)
    $script:Downloads.Add([string]$Uri)
    Copy-Item -LiteralPath $Uri -Destination $Destination
}
function Write-PwshProfileHeader { param($Title, $Subtitle) }
function Write-PwshProfileStatus { param($Stage, $Type, $Message) $script:Messages.Add($Message) }
try {
    $script:StoreRoot = $testRoot
    $artifactNames = (Get-PwshProfileBundleLayout -Paths (Get-PwshProfileLocalStorePaths)).Names
    $releaseRoot = New-Item -ItemType Directory -Path (Join-Path $testRoot 'release') -Force
    $manifest = [ordered]@{
        schemaVersion = 1
        version       = '4.0.0'
        tag           = 'v4.0.0'
        channel       = 'stable'
        repository    = 'smoonlee/oh-my-posh-profile'
        artifacts     = [ordered]@{}
    }
    foreach ($name in $artifactNames.Keys) {
        $assetName = $artifactNames[$name]
        $source = @($sourceFiles | Where-Object Name -EQ $assetName)
        if ($source.Count -ne 1) { throw "Expected one source file for $assetName." }
        $destination = Join-Path $releaseRoot $assetName
        Copy-Item -LiteralPath $source[0].FullName -Destination $destination
        if ($name -eq 'profile') {
            $content = Get-Content -LiteralPath $destination -Raw
            $content = $content -replace "(?m)^(\s*\`$script:PwshProfileVersion\s*=\s*)'[^']+'", "`${1}'4.0.0'"
            Set-Content -LiteralPath $destination -Value $content
        }
        $manifest.artifacts[$name] = [ordered]@{
            asset  = $assetName
            sha256 = (Get-FileHash -LiteralPath $destination -Algorithm SHA256).Hash.ToLowerInvariant()
        }
    }
    $allArtifacts = $manifest.artifacts
    foreach ($scenario in @('legacy', 'complete', 'images-only', 'compute-only', 'partial', 'partial-compute', 'bad-hash', 'missing-asset', 'missing-required')) {
        $script:StoreRoot = Join-Path $testRoot $scenario
        $script:Messages = [System.Collections.Generic.List[string]]::new()
        $script:Downloads = [System.Collections.Generic.List[string]]::new()
        $manifest.artifacts = [ordered]@{}
        foreach ($name in $allArtifacts.Keys) {
            if ($scenario -eq 'legacy' -and $name -match '^azure(Images|Compute)') { continue }
            if ($scenario -eq 'images-only' -and $name -like 'azureCompute*') { continue }
            if ($scenario -eq 'compute-only' -and $name -like 'azureImages*') { continue }
            if ($scenario -eq 'partial' -and $name -eq 'azureImagesScript') { continue }
            if ($scenario -eq 'partial-compute' -and $name -eq 'azureComputeScript') { continue }
            if ($scenario -eq 'missing-required' -and $name -eq 'publicIPManifest') { continue }
            $manifest.artifacts[$name] = [ordered]@{
                asset  = $allArtifacts[$name].asset
                sha256 = $allArtifacts[$name].sha256
            }
        }
        if ($scenario -eq 'bad-hash') { $manifest.artifacts.azureImagesScript.sha256 = '0' * 64 }
        $manifestPath = Join-Path $releaseRoot 'PwshProfile.release.json'
        $manifest | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $manifestPath
        $script:Release = [pscustomobject]@{
            tag_name   = 'v4.0.0'
            draft      = $false
            prerelease = $false
            assets     = @(
                [pscustomobject]@{ name = 'PwshProfile.release.json'; browser_download_url = $manifestPath }
                foreach ($name in $manifest.artifacts.Keys) {
                    if ($scenario -eq 'missing-asset' -and $name -eq 'azureImagesScript') { continue }
                    $assetName = $artifactNames[$name]
                    [pscustomobject]@{ name = $assetName; browser_download_url = Join-Path $releaseRoot $assetName }
                }
            )
        }
        $result = Invoke-PwshProfileUpdateCore -Bootstrap
        if ($scenario -in @('legacy', 'complete', 'images-only', 'compute-only')) {
            if ($result -ne $true) { throw "Fresh $scenario installation failed: $($script:Messages -join '; ')" }
            $baseline = Get-Content (Join-Path $script:StoreRoot 'version.json') -Raw | ConvertFrom-Json
            if ($baseline.artifacts.PSObject.Properties.Name.Count -ne $manifest.artifacts.Count) {
                throw "The $scenario baseline must track only published artifacts."
            }
            foreach ($name in $manifest.artifacts.Keys) {
                $installedFile = @(Get-ChildItem $script:StoreRoot -File -Recurse | Where-Object Name -EQ $artifactNames[$name])
                if ($installedFile.Count -ne 1 -or
                    (Get-FileHash $installedFile[0].FullName -Algorithm SHA256).Hash -ine $manifest.artifacts[$name].sha256) {
                    throw "Installed artifact mismatch: $scenario/$name"
                }
            }
            "PASS: fresh $scenario bundle installation verifies and tracks all published assets."
            $script:Downloads.Clear()
            if ((Invoke-PwshProfileUpdateCore) -ne $true -or $script:Downloads.Count -ne 1 -or
                $script:Messages[-1] -ne 'Already up to date.') {
                throw "The $scenario installation must not repeatedly repair unpublished modules."
            }
            "PASS: unchanged $scenario bundle does not download installed assets again."
            if ($scenario -eq 'legacy') {
                $manifest.artifacts = $allArtifacts
                $manifest | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $manifestPath
                $script:Release.assets = @(
                    [pscustomobject]@{ name = 'PwshProfile.release.json'; browser_download_url = $manifestPath }
                    foreach ($name in $allArtifacts.Keys) {
                        $assetName = $artifactNames[$name]
                        [pscustomobject]@{ name = $assetName; browser_download_url = Join-Path $releaseRoot $assetName }
                    }
                )
                if ((Invoke-PwshProfileUpdateCore) -ne $true) {
                    throw "Adding newly published modules failed: $($script:Messages -join '; ')"
                }
                $baseline = Get-Content (Join-Path $script:StoreRoot 'version.json') -Raw | ConvertFrom-Json
                if ($baseline.artifacts.PSObject.Properties.Name.Count -ne $allArtifacts.Count) {
                    throw 'Newly published modules must be added to the installation baseline.'
                }
                'PASS: existing legacy installation accepts newly published module assets.'
            }
        } else {
            if ($result -ne $false -or @(Get-ChildItem $script:StoreRoot -File -Recurse).Count -ne 0) {
                throw "Invalid $scenario bundle must fail without installing files."
            }
            "PASS: $scenario bundle rejected without installing files."
        }
    }
    $script:StoreRoot = Join-Path $testRoot 'repair\PwshProfile'
    $script:Messages.Clear()
    $sourceRoot = Join-Path $PSScriptRoot '../src'
    if ((Install-PwshProfileLocalSource -SourceRoot $sourceRoot -Bootstrap) -ne $true) {
        throw "Fresh local installation failed: $($script:Messages -join '; ')"
    }
    $script:ProfileDestination = Join-Path $script:StoreRoot 'Microsoft.PowerShell_profile.ps1'
    function Get-FileHash {
        [CmdletBinding(DefaultParameterSetName = 'Path')]
        param(
            [Parameter(ParameterSetName = 'Path')][string]$LiteralPath,
            [Parameter(ParameterSetName = 'Stream')][System.IO.Stream]$InputStream,
            [string]$Algorithm = 'SHA256'
        )
        if ($PSCmdlet.ParameterSetName -eq 'Path') {
            if ($LiteralPath -eq $script:ProfileDestination) {
                throw 'The name of the file cannot be resolved by the system.'
            }
            Microsoft.PowerShell.Utility\Get-FileHash -LiteralPath $LiteralPath -Algorithm $Algorithm
        } else {
            Microsoft.PowerShell.Utility\Get-FileHash -InputStream $InputStream -Algorithm $Algorithm
        }
    }
    try {
        foreach ($scenario in @('unchanged', 'changed')) {
            if ($scenario -eq 'changed') {
                [IO.File]::AppendAllText($script:ProfileDestination, "`n# Local test change`n")
            }
            $script:Messages.Clear()
            if ((Install-PwshProfileLocalSource -SourceRoot $sourceRoot -Bootstrap) -ne $true) {
                throw "Local $scenario installation must tolerate provider path-resolution failures: $($script:Messages -join '; ')"
            }
            $expected = Microsoft.PowerShell.Utility\Get-FileHash -LiteralPath (Join-Path $sourceRoot 'profile/Microsoft.PowerShell_profile.ps1')
            $actual = Microsoft.PowerShell.Utility\Get-FileHash -LiteralPath $script:ProfileDestination
            if ($actual.Hash -ne $expected.Hash) { throw 'Installed local profile hash mismatch.' }
            if ($scenario -eq 'unchanged' -and $script:Messages -notcontains "Already verified: $script:ProfileDestination") {
                throw 'An unchanged local profile must not be replaced.'
            }
            "PASS: local $scenario installation hashes readable files without provider path resolution."
        }
        $versionPath = Join-Path $script:StoreRoot 'version.json'
        $previousVersion = [IO.File]::ReadAllText($versionPath)
        $previousProfile = [IO.File]::ReadAllText($script:ProfileDestination)
        $profileLock = [IO.File]::Open($script:ProfileDestination, 'Open', 'ReadWrite', 'None')
        try {
            $script:Messages.Clear()
            if ((Install-PwshProfileLocalSource -SourceRoot $sourceRoot -Bootstrap) -ne $false) {
                throw 'An unreadable existing profile must stop local installation.'
            }
            if ($script:Messages[-1] -notlike '*Local installation failed*' -or
                $script:Messages[-1] -like '*null-valued expression*') {
                throw 'An unreadable profile must report the original file read error.'
            }
        } finally {
            $profileLock.Dispose()
        }
        if ([IO.File]::ReadAllText($versionPath) -ne $previousVersion -or
            [IO.File]::ReadAllText($script:ProfileDestination) -ne $previousProfile) {
            throw 'An unreadable profile must not change installed profile content or version metadata.'
        }
        'PASS: unreadable existing profile retains the original error and leaves installed files unchanged.'
    } finally {
        Remove-Item Function:/Get-FileHash
    }
    $oldAppData = $env:APPDATA
    try {
        $env:APPDATA = Split-Path $script:StoreRoot -Parent
        $PROFILE = @{ CurrentUserCurrentHost = $script:ProfileDestination }
        $profileAst = [Management.Automation.Language.Parser]::ParseFile($script:ProfileDestination, [ref]$tokens, [ref]$parseErrors)
        foreach ($name in 'global:Get-PwshProfile','global:Test-PwshProfile','global:Repair-PwshProfile') {
            $node = $profileAst.Find({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $name }, $true)
            . ([scriptblock]::Create($node.Extent.Text))
        }
        $health = @(Test-PwshProfile)
        if ($health.Count -ne $artifactNames.Count -or @($health | Where-Object Status -NE 'OK').Count) {
            throw "Installed files do not match diagnostic checks: $($health | Where-Object Status -NE 'OK' | Out-String)"
        }
        $backup = New-Item -ItemType Directory -Path (Join-Path $testRoot 'recovery')
        $theme = ($health | Where-Object Artifact -EQ theme).Path
        $moduleScript = ($health | Where-Object Artifact -EQ dnsScript).Path
        Copy-Item -LiteralPath $theme,$moduleScript -Destination $backup.FullName
        Remove-Item -LiteralPath $theme
        [IO.File]::WriteAllText($moduleScript, '# custom')
        function Read-Host { throw 'Preview requested confirmation.' }
        function Invoke-WebRequest { throw 'Unexpected network request.' }
        $plan = @(Repair-PwshProfile)
        if ($plan.Count -ne 2 -or $plan.Status -notcontains 'Missing' -or $plan.Status -notcontains 'Modified') {
            throw 'Preview must report only missing and modified files.'
        }
        function Read-Host { 'no' }
        Repair-PwshProfile -Apply -SourcePath $backup.FullName -WarningAction SilentlyContinue
        if ((Test-Path $theme) -or [IO.File]::ReadAllText($moduleScript) -ne '# custom') { throw 'Cancellation changed files.' }
        function Read-Host { 'REPAIR' }
        $badSource = Join-Path $backup.FullName ([IO.Path]::GetFileName($moduleScript))
        $validBytes = [IO.File]::ReadAllBytes($badSource)
        [IO.File]::WriteAllText($badSource, 'wrong version')
        $rejected = $false
        try { Repair-PwshProfile -Apply -SourcePath $backup.FullName } catch {
            if ($_.Exception.Message -notlike '*does not match the installed baseline*') { throw }
            $rejected = $true
        }
        if (-not $rejected -or (Test-Path $theme)) { throw 'Repair applied an unverified set.' }
        [IO.File]::WriteAllBytes($badSource, $validBytes)
        $repaired = @(Repair-PwshProfile -Apply -SourcePath $backup.FullName)
        $copies = @(Get-ChildItem -LiteralPath (Split-Path $moduleScript -Parent) -Filter '*.psm1.*.bak')
        if ($repaired.Count -ne 2 -or @(Repair-PwshProfile).Count -or $copies.Count -ne 1 -or
            [IO.File]::ReadAllText($copies[0].FullName) -ne '# custom' -or [IO.File]::ReadAllText($versionPath) -ne $previousVersion) {
            throw 'Repair must preserve edits, restore original hashes and leave the baseline unchanged.'
        }
        'PASS: offline diagnostics, preview, cancellation, staging, verified repair and backup.'
        $metadata = $previousVersion | ConvertFrom-Json
        $metadata.tag = "v$($metadata.version)"
        $metadata.artifacts.dnsScript | Add-Member -NotePropertyName sourceTag -NotePropertyValue 'PwshProfile.Dns-v1.2.3'
        $metadata | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $versionPath
        function Invoke-WebRequest {
            [CmdletBinding()]
            param($Uri, $OutFile, [switch] $UseBasicParsing)
            $file = [IO.Path]::GetFileName($Uri)
            $tag = if ($file -eq 'PwshProfile.Dns.psm1') { 'PwshProfile.Dns-v1.2.3' } else { $metadata.tag }
            if ($Uri -ne "https://github.com/smoonlee/oh-my-posh-profile/releases/download/$tag/$file") {
                throw "Wrong repair source: $Uri"
            }
            Copy-Item -LiteralPath (Join-Path $backup.FullName $file) -Destination $OutFile
        }
        [IO.File]::WriteAllText($theme, 'edited theme')
        [IO.File]::WriteAllText($moduleScript, 'edited module')
        $readLock = [IO.File]::Open($moduleScript, 'Open', 'Read', 'Read')
        try {
            $failed = $false
            try { Repair-PwshProfile -Apply } catch {
                if ($_.Exception.Message -like '*Rollback incomplete*') { throw }
                $failed = $true
            }
            if (-not $failed -or [IO.File]::ReadAllText($theme) -ne 'edited theme') {
                throw 'A failed later replacement must roll back the edited theme.'
            }
        } finally { $readLock.Dispose() }
        $repaired = @(Repair-PwshProfile -Apply)
        if ($repaired.Count -ne 2 -or @(Repair-PwshProfile).Count) { throw 'Release-based recovery failed.' }
        'PASS: repair rollback and pinned bundle and independent module sources.'
    } finally {
        $env:APPDATA = $oldAppData
    }
} finally {
    Remove-Item -LiteralPath $testRoot -Recurse -Force -ErrorAction SilentlyContinue
}
