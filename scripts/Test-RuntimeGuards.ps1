$ErrorActionPreference = 'Stop'
$tokens = $null; $errors = $null
$root = Split-Path $PSScriptRoot -Parent
$ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $root 'src/Invoke-PwshProfileSetup.ps1'), [ref]$tokens, [ref]$errors)
if ($errors.Count) { throw ($errors | Out-String) }
foreach ($name in @('Get-WingetPackageVersionInfo', 'ConvertFrom-WingetTableRow')) {
  $node = $ast.Find({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $name }, $true)
  . ([scriptblock]::Create($node.Extent.Text))
}
function Test-Winget {
  if ($args[0] -ne 'list') { throw 'Query attempted a mutation.' }
  $global:LASTEXITCODE = $script:QueryExit
  $script:QueryOutput
}
foreach ($scenario in @('installed', 'absent', 'failed', 'localized', 'empty')) {
  $script:QueryExit = 0
  $script:QueryOutput = @('Name       Id           Version Available Source', '------------------------------------------------', 'Example    Test.App     1.0.0   1.1.0     winget')
  switch ($scenario) {
    'absent' { $script:QueryExit = -1978335212; $script:QueryOutput = 'No packages found' }
    'failed' { $script:QueryExit = 1 }
    'localized' { $script:QueryOutput = 'Unrecognized localized table' }
    'empty' { $script:QueryOutput = @() }
  }
  $failed = $false; $result = $null
  try { $result = Get-WingetPackageVersionInfo -PackageId Test.App -WingetPath Test-Winget } catch { $failed = $true }
  if ($scenario -eq 'installed' -and ($failed -or $result.Id -ne 'Test.App')) { throw 'Installed package rejected.' }
  if ($scenario -eq 'absent' -and ($failed -or $null -ne $result)) { throw 'Absent package not recognized.' }
  if ($scenario -in @('failed', 'localized', 'empty') -and -not $failed) { throw "Unsafe absent result: $scenario" }
}
'PASS: Winget installed, absent, failed, localized, and empty query outcomes.'
& {
  $definition = $ast.Find({
      param($node)
      $node -is [Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Import-PwshProfileConfiguration'
    }, $true)
  . ([scriptblock]::Create($definition.Extent.Text))
  $reloadRoot = Join-Path ([System.IO.Path]::GetTempPath()) ('profile reload [' + [guid]::NewGuid().ToString('N') + ']')
  $state = @{ Loads = 0; Messages = [System.Collections.Generic.List[object]]::new() }
  function Get-CrossPlatformSupportPaths { @{ SourceRoot = $reloadRoot } }
  function Write-PwshProfileStatus {
    param($Stage, $Type, $Message)
    $state.Messages.Add([pscustomobject]@{ Type = $Type; Message = $Message })
  }
  try {
    New-Item -ItemType Directory -Path $reloadRoot -Force | Out-Null
    $defaultPath = Join-Path $reloadRoot 'Microsoft.PowerShell_profile.ps1'
    $explicitPath = Join-Path $reloadRoot 'custom profile.ps1'
    $PROFILE = Join-Path $reloadRoot 'stale profile.ps1'
    foreach ($path in @($defaultPath, $explicitPath)) {
      Set-Content -LiteralPath $path -Value '$state.Loads++'
    }
    Set-Content -LiteralPath $PROFILE -Value "throw 'The stale PROFILE path must not be loaded.'"
    foreach ($scenario in @('default', 'explicit')) {
      $state.Messages.Clear()
      $previousLoads = $state.Loads
      $expectedPath = if ($scenario -eq 'default') { $defaultPath } else { $explicitPath }
      if ($scenario -eq 'default') {
        Import-PwshProfileConfiguration
      } else {
        Import-PwshProfileConfiguration -Path $explicitPath
      }
      if ($state.Loads -ne ($previousLoads + 1) -or $state.Messages[-1].Type -ne 'Success' -or
        $state.Messages[0].Message -ne "Reloading into the current session: $expectedPath") {
        throw "The $scenario reload must load and report the validated profile path."
      }
      "PASS: $scenario profile reload ignores a stale PROFILE path."
    }
    $state.Messages.Clear()
    $previousLoads = $state.Loads
    Import-PwshProfileConfiguration -Path (Join-Path $reloadRoot 'missing profile.ps1')
    if ($state.Loads -ne $previousLoads -or $state.Messages.Count -ne 1 -or
      $state.Messages[0].Type -ne 'Warning' -or $state.Messages[0].Message -notlike '*was not found*') {
      throw 'A missing profile must warn without loading another profile.'
    }
    'PASS: missing profile reload warns without falling back to PROFILE.'
    Set-Content -LiteralPath $explicitPath -Value "throw 'Synthetic profile load failure'"
    $state.Messages.Clear()
    Import-PwshProfileConfiguration -Path $explicitPath
    if ($state.Messages[-1].Type -ne 'Warning' -or
      $state.Messages[-1].Message -notlike '*Synthetic profile load failure*') {
      throw 'Profile load errors must retain the original failure details.'
    }
    'PASS: profile load errors are reported without escaping the reload helper.'
  } finally {
    Remove-Item -LiteralPath $reloadRoot -Recurse -Force -ErrorAction Ignore
  }
}
$setupAst = $ast
$ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $root 'src/profile/Microsoft.PowerShell_profile.ps1'), [ref]$tokens, [ref]$errors)
if ($errors.Count) { throw ($errors | Out-String) }
foreach ($source in @($setupAst, $ast)) {
  $comparison = $source.Find({
    param($node)
    $node -is [Management.Automation.Language.FunctionDefinitionAst] -and
      $node.Name -in @('Compare-PwshProfileSemanticVersion', 'global:Compare-PwshProfileSemanticVersion')
  }, $true)
  & {
    . ([scriptblock]::Create($comparison.Extent.Text))
    foreach ($pair in @(@('rc2', 'rc1'), @('10', '2'), @('rc.10', 'rc.2'), @('rc.1', 'rc'))) {
      if ((Compare-PwshProfileSemanticVersion "1.0.0-$($pair[0])" "1.0.0-$($pair[1])") -ne 1) {
        throw "Incorrect prerelease ordering in $($source.Extent.File): $pair"
      }
    }
    if ((Compare-PwshProfileSemanticVersion '1.0.0' '1.0.0-rc') -ne 1) { throw 'Stable must outrank preview.' }
  }
}
'PASS: installer and profile compare complete prerelease identifiers.'
& {
  $originalAppData = $env:APPDATA
  $statusRoot = Join-Path ([IO.Path]::GetTempPath()) ('profile-status-' + [guid]::NewGuid().ToString('N'))
  try {
    $env:APPDATA = $statusRoot
    $global:PwshProfileVersion = '1.0.0'
    foreach ($name in @('global:Get-PwshProfile', 'global:Set-PwshProfile')) {
      $node = $ast.Find({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $name }, $true)
      . ([scriptblock]::Create($node.Extent.Text))
    }
    function global:Get-PwshProfileReleasePages {
      foreach ($tag in @('v1.0.1', 'PwshProfile.Dns-v1.1.0', 'PwshProfile.PublicIP-v1.1.0')) {
        [pscustomobject]@{ tag_name = $tag; draft = $false; prerelease = $false }
      }
    }
    foreach ($module in @('Dns', 'NetworkCidr')) {
      $dir = New-Item -ItemType Directory -Force -Path (Join-Path $statusRoot "PwshProfile\modules\PwshProfile.$module")
      Set-Content -LiteralPath (Join-Path $dir.FullName "PwshProfile.$module.psd1") -Value "@{ModuleVersion='1.0.0'}"
    }
    $status = @(Get-PwshProfile)
    if ($status.Count -ne 1 -or -not $status[0].BundleUpdateAvailable -or
      ($status[0].ModulesAvailableForUpdate -join ',') -ne 'PwshProfile.Dns') {
      throw 'Expected one status object, a bundle update and only the installed, outdated module.'
    }
    $saved = Set-PwshProfile -EnablePreReleaseUpdate -PassThru
    if ($saved.UpdateChannel -ne 'prerelease') { throw 'PassThru must return the saved status.' }
    foreach ($invalid in @('{"enablePreReleaseUpdate":true,"enableDns":"false"}', '{"schemaVersion":99,"enableDns":true}')) {
      Set-Content -LiteralPath $saved.ConfigPath -Value $invalid
      $settings = Get-PwshProfile -SettingsOnly -WarningVariable warnings -WarningAction SilentlyContinue
      if (-not $warnings -or $settings.EnableDns -or $settings.EnablePreReleaseUpdate) {
        throw 'Invalid settings must warn and leave all opt-ins disabled.'
      }
      $rejected = $false
      try { Set-PwshProfile -EnableReleaseUpdate } catch { $rejected = $true }
      if (-not $rejected -or (Get-Content -LiteralPath $saved.ConfigPath) -ne $invalid) {
        throw 'A settings change must not overwrite an invalid configuration.'
      }
    }
    'PASS: status pipeline, independent updates, PassThru and invalid settings protection.'
  } finally {
    $env:APPDATA = $originalAppData
    Remove-Item -LiteralPath $statusRoot -Recurse -Force -ErrorAction Ignore
    Remove-Item Function:global:Get-PwshProfile, Function:global:Set-PwshProfile -ErrorAction Ignore
    Remove-Variable PwshProfileVersion -Scope Global -ErrorAction Ignore
  }
}
$guard = $ast.Find({ param($n) $n -is [Management.Automation.Language.TryStatementAst] -and $n.Body.Extent.Text -match '^\{\s*Start-PwshProfileUpdateCheck' }, $true)
function Start-PwshProfileUpdateCheck { throw 'Synthetic cache write failure' }
$profileSettings = @{ EnablePreReleaseUpdate = $false }
& ([scriptblock]::Create($guard.Extent.Text))
'PASS: update-cache failure does not escape optional startup check.'
$updateCheck = $ast.Find({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Start-PwshProfileUpdateCheck' }, $true)
. ([scriptblock]::Create($updateCheck.Extent.Text))
$pages = $ast.Find({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'global:Get-PwshProfileReleasePages' }, $true)
. ([scriptblock]::Create($pages.Extent.Text))
function Invoke-RestMethod {
  param($Uri, $Headers, $TimeoutSec, $ErrorAction)
  if ($Uri -match '&page=1$') {
    ,@(1..100 | ForEach-Object { [pscustomobject]@{ tag_name = "v1.0.$_"; draft = $false; prerelease = $false } })
  } elseif ($Uri -match '&page=2$') {
    ,@(
      [pscustomobject]@{ tag_name = 'v2.0.0'; draft = $false; prerelease = $false }
      [pscustomobject]@{ tag_name = 'v3.0.0-rc.1'; draft = $false; prerelease = $true }
      [pscustomobject]@{ tag_name = 'v4.0.0'; draft = $true; prerelease = $false }
      [pscustomobject]@{ tag_name = 'v5.0.0'; draft = $false; prerelease = $true }
      [pscustomobject]@{ tag_name = 'PwshProfile.Dns-v1.1.0'; draft = $false; prerelease = $false }
    )
  } else { throw 'Unexpected release page.' }
}
function Start-Process {
  [CmdletBinding()]
  param([string] $FilePath, [string[]] $ArgumentList, [string] $WindowStyle)
  if ($script:FailProcessStart) { throw 'Synthetic process launch failure' }
  $script:ProcessLaunches++
  $script:Worker = [scriptblock]::Create([Text.Encoding]::Unicode.GetString([Convert]::FromBase64String($ArgumentList[-1])))
}
$updateCheckRoot = Join-Path ([System.IO.Path]::GetTempPath()) "PwshProfileLaunchFailure-$([guid]::NewGuid().ToString('n'))"
try {
  New-Item -ItemType Directory -Path $updateCheckRoot -ErrorAction Stop | Out-Null
  $script:FailProcessStart = $true
  Start-PwshProfileUpdateCheck -StorePath $updateCheckRoot -Repository 'owner/repository' -CurrentVersion '1.0.0'
  if (Test-Path -LiteralPath (Join-Path $updateCheckRoot 'update-state.json')) {
    throw 'A failed background-process launch left a throttling state file.'
  }
  $script:FailProcessStart = $false
  $script:ProcessLaunches = 0
  $statePath = Join-Path $updateCheckRoot 'update-state.json'
  [ordered]@{
    schemaVersion = 3
    channel = 'stable'
    checkedAt = [DateTimeOffset]::UtcNow.AddDays(-2).ToString('o')
    latestVersion = '1.0.0'
    latestTag = 'v1.0.0'
    releaseUrl = 'https://example.invalid/release'
    latestModules = [ordered]@{}
  } | ConvertTo-Json -Depth 3 | Set-Content -LiteralPath $statePath
  $before = [IO.File]::ReadAllText($statePath)
  $heldLock = [IO.File]::Open("$statePath.lock", 'OpenOrCreate', 'ReadWrite', 'None')
  try {
    Start-PwshProfileUpdateCheck -StorePath $updateCheckRoot -Repository 'owner/repository' -CurrentVersion '1.0.0'
    if ($script:ProcessLaunches -or [IO.File]::ReadAllText($statePath) -cne $before) {
      throw 'A competing shell must not claim the cache while the launch lock is held.'
    }
  } finally { $heldLock.Dispose() }
  Start-PwshProfileUpdateCheck -StorePath $updateCheckRoot -Repository 'owner/repository' -CurrentVersion '1.0.0'
  if ($script:ProcessLaunches -ne 1) { throw 'A stale completed check must start a background refresh.' }
  $expiredWorker = $script:Worker
  Start-PwshProfileUpdateCheck -StorePath $updateCheckRoot -Repository 'owner/repository' -CurrentVersion '1.0.0'
  if ($script:ProcessLaunches -ne 1) { throw 'A fresh pending check must suppress duplicate workers.' }
  $pendingJson = Get-Content -LiteralPath $statePath -Raw
  $staleTimestamp = [DateTimeOffset]::UtcNow.AddMinutes(-16).ToString('o')
  $staleTimestampJson = '"checkedAt": "' + $staleTimestamp + '"'
  $pendingJson = [regex]::Replace($pendingJson, '"checkedAt"\s*:\s*"[^"]+"', $staleTimestampJson, 1)
  [IO.File]::WriteAllText($statePath, $pendingJson)
  Start-PwshProfileUpdateCheck -StorePath $updateCheckRoot -Repository 'owner/repository' -CurrentVersion '1.0.0'
  if ($script:ProcessLaunches -ne 2) { throw 'An abandoned pending check must be retried after its lease expires.' }
  $replacement = [IO.File]::ReadAllText($statePath)
  & $expiredWorker
  if ([IO.File]::ReadAllText($statePath) -cne $replacement) { throw 'An expired worker replaced a newer claim.' }
  $heldLock = [IO.File]::Open("$statePath.lock", 'OpenOrCreate', 'ReadWrite', 'None')
  try {
    & $script:Worker
    if ([IO.File]::ReadAllText($statePath) -cne $replacement) { throw 'A worker published while another shell held the lock.' }
  } finally { $heldLock.Dispose() }
  & $script:Worker
  $completed = [IO.File]::ReadAllText($statePath) | ConvertFrom-Json
  if ($completed.updateAttemptId -or $completed.latestVersion -ne '2.0.0' -or
    $completed.latestModules.'PwshProfile.Dns'.version -ne '1.1.0') { throw 'The replacement worker failed to publish the latest stable release and module.' }
  Start-PwshProfileUpdateCheck -StorePath $updateCheckRoot -Repository 'owner/repository' -CurrentVersion '1.0.0' -Prerelease
  & $script:Worker
  & $expiredWorker
  $completed = [IO.File]::ReadAllText($statePath) | ConvertFrom-Json
  if ($completed.latestVersion -ne '3.0.0-rc.1' -or $completed.latestModules.'PwshProfile.Dns'.version -ne '1.1.0') {
    throw 'A stale stable worker must not replace a completed preview check.'
  }
  'PASS: launch contention, worker ownership and paginated stable, preview and module discovery.'
} finally {
  Remove-Item -LiteralPath $updateCheckRoot -Recurse -Force -ErrorAction Ignore
  Remove-Item Function:Start-Process -ErrorAction Ignore
  Remove-Item Function:Invoke-RestMethod -ErrorAction Ignore
  Remove-Item Function:Start-PwshProfileUpdateCheck -ErrorAction Ignore
  Remove-Item Function:global:Compare-PwshProfileSemanticVersion -ErrorAction Ignore
  Remove-Item Function:global:Get-PwshProfileReleasePages -ErrorAction Ignore
}
'PASS: failed update-check launch does not suppress retries.'
'PASS: abandoned update-check workers are retried after the pending lease expires.'
if (Get-Command oh-my-posh -ErrorAction Ignore) {
  $theme = Join-Path $root 'src/themes/quick-term-cloud.omp.json'
  foreach ($iteration in 1..2) {
    $initialization = oh-my-posh init pwsh --config $theme
    if ($LASTEXITCODE -ne 0 -or -not $initialization) { throw 'OMP initialization generation failed.' }
    $initialization | Invoke-Expression
    $activeModule = (Get-Command prompt -CommandType Function).Module
    if (-not $activeModule -or $activeModule.Name -ne 'oh-my-posh-core') { throw 'Active OMP prompt module could not be resolved.' }
  }
  'PASS: active OMP module resolved after initial and repeated initialization.'
}
