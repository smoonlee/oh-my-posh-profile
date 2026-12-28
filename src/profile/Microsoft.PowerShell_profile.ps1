<#
.SYNOPSIS
    PowerShell profile configuration.
#>

$script:PwshProfileVersion = '4.2.0'
$script:PwshProfileRepository = 'smoonlee/oh-my-posh-profile'
$script:PwshProfileStorePath = Join-Path $env:APPDATA 'PwshProfile'
$global:PwshProfileVersion = $script:PwshProfileVersion

function global:Get-PwshProfileReleasePages {
  [CmdletBinding()]
  param([string] $Uri, [hashtable] $Headers, [int] $TimeoutSec = 15)
  $timer = [Diagnostics.Stopwatch]::StartNew()
  for ($page = 1; ; $page++) {
    # Share one time budget across pages. A zero request timeout means unlimited.
    $remaining = [Math]::Ceiling($TimeoutSec - $timer.Elapsed.TotalSeconds)
    if ($remaining -le 0) { throw 'Release discovery timed out.' }
    $items = Invoke-RestMethod -Uri "$Uri&page=$page" -Headers $Headers -TimeoutSec $remaining -ErrorAction Stop
    $items
    if ($items.Count -lt 100) { break }
    $items = $null
  }
}

function global:Compare-PwshProfileSemanticVersion {
  [CmdletBinding()]
  param (
    [Parameter(Mandatory)]
    [string] $Left,

    [Parameter(Mandatory)]
    [string] $Right
  )

  $parseVersion = {
    param([string] $Value)

    $pattern = '^(?<core>(?<major>0|[1-9]\d*)\.(?<minor>0|[1-9]\d*)\.(?<patch>0|[1-9]\d*))(?:-(?<prerelease>(?:0|[1-9]\d*|[0-9A-Za-z-]*[A-Za-z-][0-9A-Za-z-]*)(?:\.(?:0|[1-9]\d*|[0-9A-Za-z-]*[A-Za-z-][0-9A-Za-z-]*))*))?(?:\+(?<build>[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*))?$'
    if ($Value -notmatch $pattern) {
      throw "'$Value' is not a valid SemVer 2.0 version."
    }

    [pscustomobject]@{
      Core       = [version]$Matches.core
      Prerelease = @(if ($Matches.prerelease) { $Matches.prerelease -split '\.' })
    }
  }

  $leftVersion = & $parseVersion $Left
  $rightVersion = & $parseVersion $Right
  $coreComparison = $leftVersion.Core.CompareTo($rightVersion.Core)
  if ($coreComparison -ne 0) {
    return [Math]::Sign($coreComparison)
  }

  if ($leftVersion.Prerelease.Count -eq 0 -and $rightVersion.Prerelease.Count -eq 0) { return 0 }
  if ($leftVersion.Prerelease.Count -eq 0) { return 1 }
  if ($rightVersion.Prerelease.Count -eq 0) { return -1 }

  $identifierCount = [Math]::Max($leftVersion.Prerelease.Count, $rightVersion.Prerelease.Count)
  for ($index = 0; $index -lt $identifierCount; $index++) {
    if ($index -ge $leftVersion.Prerelease.Count) { return -1 }
    if ($index -ge $rightVersion.Prerelease.Count) { return 1 }

    $leftIdentifier = $leftVersion.Prerelease[$index]
    $rightIdentifier = $rightVersion.Prerelease[$index]
    $leftIsNumeric = $leftIdentifier -match '^\d+$'
    $rightIsNumeric = $rightIdentifier -match '^\d+$'
    if ($leftIsNumeric -and $rightIsNumeric) {
      $identifierComparison = [System.Numerics.BigInteger]::Parse($leftIdentifier).CompareTo(
        [System.Numerics.BigInteger]::Parse($rightIdentifier)
      )
    } elseif ($leftIsNumeric) {
      $identifierComparison = -1
    } elseif ($rightIsNumeric) {
      $identifierComparison = 1
    } else {
      $identifierComparison = [string]::CompareOrdinal($leftIdentifier, $rightIdentifier)
    }
    if ($identifierComparison -ne 0) {
      return [Math]::Sign($identifierComparison)
    }
  }

  0
}

function global:Get-PwshProfile {
  [CmdletBinding()]
  param (
    [switch] $SettingsOnly,
    [Parameter(DontShow)]
    [switch] $Startup
  )

  $storePath = Join-Path $env:APPDATA 'PwshProfile'
  $configPath = Join-Path $storePath 'config\settings.json'
  $definitions = [ordered]@{
    PublicIP        = 'Look up public IP address details'
    NetworkCidr     = 'Subnet / CIDR range calculator'
    EndOfLife       = 'Product end-of-life and support lookup'
    AzureKubernetes = 'AKS version and upgrade helper'
    AzureImages     = 'Azure VM image discovery and Bicep references'
    AzureCompute    = 'Azure VM sizes and subscription restrictions'
    Dns             = 'DNS resolution helper'
    TlsCertificate  = 'TLS certificate inspection and PFX tools'
  }
  $settings = @{}
  $enablePreReleaseUpdate = $false
  if (Test-Path -LiteralPath $configPath -PathType Leaf) {
    try {
      $json = Get-Content -LiteralPath $configPath -Raw -ErrorAction Stop
      if ($json -notmatch '^\s*\{') { throw 'Expected a JSON object.' }
      $settings = $json | ConvertFrom-Json -ErrorAction Stop
      if ($settings.PSObject.Properties['schemaVersion'] -and
        (($settings.schemaVersion -isnot [int] -and $settings.schemaVersion -isnot [long]) -or
          $settings.schemaVersion -lt 1 -or $settings.schemaVersion -gt 4)) {
        throw 'Unsupported settings schema version.'
      }
      foreach ($property in $settings.PSObject.Properties) {
        if ($property.Name -like 'enable*' -and $property.Value -isnot [bool]) {
          throw "Expected a JSON boolean for '$($property.Name)'."
        }
      }
      $enablePreReleaseUpdate = [bool]$settings.enablePreReleaseUpdate
    } catch {
      $settings = @{}
      Write-Warning "Ignoring invalid Pwsh Profile settings at '$configPath'. $($_.Exception.Message)"
    }
  }

  # Startup needs paths and opt-ins only. Leave installed-version reads to
  # the cached update check and preserve the public -SettingsOnly result.
  if ($Startup) {
    return [pscustomobject]@{
      EnablePreReleaseUpdate = $enablePreReleaseUpdate
      OptionalModules = @(foreach ($shortName in $definitions.Keys) {
        $name = "PwshProfile.$shortName"
        [pscustomobject]@{
          Name = $name
          Enabled = [bool]$settings."enable$shortName"
          Path = Join-Path $storePath "modules\$name\$name.psd1"
        }
      })
    }
  }

  $stableVersion = $null
  $previewVersion = $null
  $latestIndependentModuleVersions = @{}
  $remoteQuerySucceeded = $false
  if (-not $SettingsOnly) {
    try {
      Get-PwshProfileReleasePages `
        -Uri 'https://api.github.com/repos/smoonlee/oh-my-posh-profile/releases?per_page=100' `
        -Headers @{ 'User-Agent' = 'pwsh-profile-status' } `
        -TimeoutSec 15 `
        -ErrorAction Stop | ForEach-Object {
        if ($_.draft) { return }
        if ([string]$_.tag_name -match '^(?<moduleName>PwshProfile\.[A-Za-z0-9_.-]+)-v(?<moduleVersion>(?:0|[1-9]\d*)\.(?:0|[1-9]\d*)\.(?:0|[1-9]\d*))$' -and
          -not $_.prerelease) {
          $candidateModuleName = $Matches.moduleName
          $candidateModuleVersion = $Matches.moduleVersion
          if (-not $latestIndependentModuleVersions.ContainsKey($candidateModuleName) -or
            (Compare-PwshProfileSemanticVersion -Left $candidateModuleVersion -Right $latestIndependentModuleVersions[$candidateModuleName]) -gt 0) {
            $latestIndependentModuleVersions[$candidateModuleName] = $candidateModuleVersion
          }
        }
        if ([string]$_.tag_name -notmatch '^v(?<version>(?:0|[1-9]\d*)\.(?:0|[1-9]\d*)\.(?:0|[1-9]\d*)(?:-(?<prerelease>(?:0|[1-9]\d*|[0-9A-Za-z-]*[A-Za-z-][0-9A-Za-z-]*)(?:\.(?:0|[1-9]\d*|[0-9A-Za-z-]*[A-Za-z-][0-9A-Za-z-]*))*))?(?:\+[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?)$') {
          return
        }

        $candidateVersion = $Matches.version
        $isPreview = [bool]$Matches.prerelease
        if ([bool]$_.prerelease -ne $isPreview) {
          return
        }

        if ($isPreview) {
          if (-not $previewVersion -or
            (Compare-PwshProfileSemanticVersion -Left $candidateVersion -Right $previewVersion) -gt 0) {
            $previewVersion = $candidateVersion
          }
        } elseif (-not $stableVersion -or
          (Compare-PwshProfileSemanticVersion -Left $candidateVersion -Right $stableVersion) -gt 0) {
          $stableVersion = $candidateVersion
        }
      }
      $remoteQuerySucceeded = $true
    } catch {
      $stableVersion = $previewVersion = $null
      $latestIndependentModuleVersions.Clear()
      Write-Warning "Could not query published Pwsh Profile versions. $($_.Exception.Message)"
    }
  }

  $selectedRemoteVersion = if ($enablePreReleaseUpdate) {
    $previewVersion
  } else {
    $stableVersion
  }
  $bundleUpdateAvailable = $false
  if ($selectedRemoteVersion) {
    try {
      $bundleUpdateAvailable = (Compare-PwshProfileSemanticVersion `
          -Left $selectedRemoteVersion `
          -Right $global:PwshProfileVersion) -gt 0
    } catch {
      $bundleUpdateAvailable = $false
    }
  }

  $moduleStatuses = @(
    foreach ($shortName in $definitions.Keys) {
      $module = [pscustomobject]@{
        Name = "PwshProfile.$shortName"
        Description = $definitions[$shortName]
        Enabled = [bool]$settings."enable$shortName"
      }
      $modulePath = Join-Path $storePath "modules\$($module.Name)\$($module.Name).psd1"
      $moduleVersion = $null
      $moduleInstalled = Test-Path -LiteralPath $modulePath -PathType Leaf
      if ($moduleInstalled) {
        try {
          $moduleManifest = Import-PowerShellDataFile -LiteralPath $modulePath -ErrorAction Stop
          if ($moduleManifest.ModuleVersion) {
            $moduleVersion = [string]$moduleManifest.ModuleVersion
          }
        } catch {
          $moduleVersion = 'Invalid manifest'
        }
      }

      $latestModuleVersion = if ($latestIndependentModuleVersions.ContainsKey($module.Name)) {
        $latestIndependentModuleVersions[$module.Name]
      } else { $null }
      $moduleUpdateAvailable = $false
      if ($moduleInstalled -and $moduleVersion -and $latestModuleVersion) {
        try {
          $moduleUpdateAvailable = (Compare-PwshProfileSemanticVersion `
              -Left $latestModuleVersion `
              -Right $moduleVersion) -gt 0
        } catch {
          $moduleUpdateAvailable = $false
        }
      }

      $moduleStatusText = if (-not $moduleInstalled) {
        'Not Installed'
      } elseif (-not $module.Enabled) {
        'Disabled'
      } elseif ($moduleUpdateAvailable) {
        'Update Available'
      } else {
        'Enabled'
      }

      [pscustomobject]@{
        PSTypeName          = 'PwshProfile.OptionalModule'
        ShortName           = $shortName
        Name                = $module.Name
        Description         = $module.Description
        Enabled             = [bool]$module.Enabled
        Installed           = $moduleInstalled
        ModuleVersion       = $moduleVersion
        BundleVersion       = $global:PwshProfileVersion
        LatestBundleVersion = $selectedRemoteVersion
        LatestModuleVersion = $latestModuleVersion
        UpdateAvailable     = $moduleUpdateAvailable
        Status              = $moduleStatusText
        Path                = $modulePath
      }
    }
  )

  $result = [pscustomobject]@{
    PSTypeName                = 'PwshProfile.Status'
    LocalVersion              = $global:PwshProfileVersion
    BundleUpdateAvailable     = $bundleUpdateAvailable
    StableVersion             = if ($stableVersion) {
      $stableVersion
    } elseif ($SettingsOnly) {
      $null
    } elseif ($remoteQuerySucceeded) {
      'Not published'
    } else {
      'Unavailable'
    }
    PreviewVersion            = if ($previewVersion) {
      $previewVersion
    } elseif ($SettingsOnly) {
      $null
    } elseif ($remoteQuerySucceeded) {
      'Not published'
    } else {
      'Unavailable'
    }
    EnablePreReleaseUpdate    = $enablePreReleaseUpdate
    UpdateChannel             = if ($enablePreReleaseUpdate) { 'prerelease' } else { 'stable' }
    OptionalModules           = $moduleStatuses
    EnabledModules            = @($moduleStatuses | Where-Object Enabled | Select-Object -ExpandProperty Name)
    DisabledModules           = @($moduleStatuses | Where-Object { -not $_.Enabled } | Select-Object -ExpandProperty Name)
    ModulesAvailableForUpdate = @($moduleStatuses | Where-Object UpdateAvailable | Select-Object -ExpandProperty Name)
    ConfigPath                = $configPath
  }

  foreach ($module in $moduleStatuses) {
    $result.PSObject.Properties.Add([psnoteproperty]::new("Enable$($module.ShortName)", $module.Enabled))
  }
  if (Test-Path -LiteralPath Function:\Register-PwshProfileStatusFormat) { Register-PwshProfileStatusFormat }
  $result
}

function global:Set-PwshProfile {
  [CmdletBinding(DefaultParameterSetName = 'Status')]
  param (
    [Parameter(ParameterSetName = 'Stable')]
    [switch] $EnableReleaseUpdate,

    [Parameter(ParameterSetName = 'Preview')]
    [switch] $EnablePreReleaseUpdate,

    [Parameter(ParameterSetName = 'PublicIP')]
    [switch] $EnablePublicIP,

    [Parameter(ParameterSetName = 'NetworkCidr')]
    [switch] $EnableNetworkCidr,

    [Parameter(ParameterSetName = 'EndOfLife')]
    [switch] $EnableEndOfLife,

    [Parameter(ParameterSetName = 'AzureKubernetes')]
    [switch] $EnableAzureKubernetes,

    [Parameter(ParameterSetName = 'AzureImages')]
    [switch] $EnableAzureImages,

    [Parameter(ParameterSetName = 'AzureCompute')]
    [switch] $EnableAzureCompute,

    [Parameter(ParameterSetName = 'Dns')]
    [switch] $EnableDns,

    [Parameter(ParameterSetName = 'TlsCertificate')]
    [switch] $EnableTlsCertificate,

    [switch] $PassThru
  )

  if ($PSCmdlet.ParameterSetName -eq 'Status') {
    return Get-PwshProfile
  }

  $current = Get-PwshProfile -SettingsOnly -WarningAction Stop
  $usePrerelease = [bool]$current.EnablePreReleaseUpdate
  $changedModuleName = $null
  switch ($PSCmdlet.ParameterSetName) {
    'Stable' { $usePrerelease = $false }
    'Preview' { $usePrerelease = [bool]$EnablePreReleaseUpdate }
    default {
      $changedModuleName = "PwshProfile.$($PSCmdlet.ParameterSetName)"
      $changedModuleEnabled = [bool]$PSBoundParameters["Enable$($PSCmdlet.ParameterSetName)"]
      if ($changedModuleName -notin $current.OptionalModules.Name) {
        throw "Unknown optional module: $changedModuleName"
      }
    }
  }
  $configPath = $current.ConfigPath
  $configDirectory = Split-Path -Path $configPath -Parent
  if (-not (Test-Path -LiteralPath $configDirectory -PathType Container)) {
    New-Item -ItemType Directory -Path $configDirectory -Force -ErrorAction Stop | Out-Null
  }

  $settings = [ordered]@{
    schemaVersion          = 4
    enablePreReleaseUpdate = $usePrerelease
    updatedAt              = [DateTimeOffset]::UtcNow.ToString('o')
  }
  foreach ($module in $current.OptionalModules) {
    $key = "enable$($module.ShortName)"
    $settings[$key] = if ($module.Name -eq $changedModuleName) { $changedModuleEnabled } else { $module.Enabled }
  }
  $temporaryPath = "$configPath.$PID.tmp"
  $backupPath = "$configPath.$PID.bak"
  $json = $settings | ConvertTo-Json -Depth 3
  try {
    [System.IO.File]::WriteAllText(
      [System.IO.Path]::GetFullPath($temporaryPath),
      "$json`n",
      [System.Text.UTF8Encoding]::new($false)
    )
    if (Test-Path -LiteralPath $configPath -PathType Leaf) {
      [System.IO.File]::Replace(
        [System.IO.Path]::GetFullPath($temporaryPath),
        [System.IO.Path]::GetFullPath($configPath),
        [System.IO.Path]::GetFullPath($backupPath),
        $true
      )
    } else {
      [System.IO.File]::Move(
        [System.IO.Path]::GetFullPath($temporaryPath),
        [System.IO.Path]::GetFullPath($configPath)
      )
    }
  } finally {
    Remove-Item -LiteralPath $temporaryPath, $backupPath -Force -ErrorAction Ignore
  }

  if (-not $changedModuleName) {
    # Force the newly selected channel to be checked on the next profile load.
    Remove-Item -LiteralPath (Join-Path $env:APPDATA 'PwshProfile\update-state.json') `
      -Force -ErrorAction Ignore
    $channel = if ($usePrerelease) { 'prerelease' } else { 'stable' }
    Write-Host "Pwsh Profile OTA channel set to $channel. Reload the profile to start a fresh update check."
  } else {
    $moduleDisplayName = $changedModuleName -replace '^PwshProfile\.', ''
    if ($changedModuleEnabled) {
      $modulePath = ($current.OptionalModules | Where-Object Name -EQ $changedModuleName).Path
      if (-not (Test-Path -LiteralPath $modulePath -PathType Leaf)) {
        Write-Warning "The enabled $changedModuleName module was not found: $modulePath. Run Repair-PwshProfile to preview recovery."
      } else {
        try {
          Import-Module -Name $modulePath -Global -Force -ErrorAction Stop
          Write-Host "Pwsh Profile $moduleDisplayName module enabled and loaded."
        } catch {
          Write-Warning "Pwsh Profile $moduleDisplayName module was enabled but could not be loaded. $($_.Exception.Message)"
        }
      }
    } else {
      Remove-Module -Name $changedModuleName -Force -ErrorAction Ignore
      Write-Host "Pwsh Profile $moduleDisplayName module disabled and unloaded."
    }
  }

  if ($PassThru) {
    Get-PwshProfile
  }
}

function global:Get-PwshProfileVersion {
  [CmdletBinding()]
  param ()

  $statePath = Join-Path $env:APPDATA 'PwshProfile\update-state.json'
  $state = if (Test-Path -LiteralPath $statePath -PathType Leaf) {
    try {
      Get-Content -LiteralPath $statePath -Raw -ErrorAction Stop |
      ConvertFrom-Json -ErrorAction Stop
    } catch {
      $null
    }
  }

  $latestVersion = if ($state -and $state.latestVersion) { [string]$state.latestVersion } else { $null }
  $updateAvailable = $false
  if ($latestVersion) {
    try {
      $updateAvailable = (Compare-PwshProfileSemanticVersion `
          -Left $latestVersion `
          -Right $global:PwshProfileVersion) -gt 0
    } catch {
      $updateAvailable = $false
    }
  }

  [pscustomobject]@{
    CurrentVersion    = $global:PwshProfileVersion
    LatestVersion     = $latestVersion
    LatestTag         = if ($state) { $state.latestTag } else { $null }
    UpdateAvailable   = $updateAvailable
    CheckedChannel    = if ($state) { $state.channel } else { $null }
    ConfiguredChannel = (Get-PwshProfile -SettingsOnly).UpdateChannel
    LastChecked       = if ($state) { $state.checkedAt } else { $null }
    ReleaseUrl        = if ($state) { $state.releaseUrl } else { $null }
  }
}

function global:Test-PwshProfile {
  [CmdletBinding()]
  param ()

  $root = Join-Path $env:APPDATA 'PwshProfile'
  $baselinePath = Join-Path $root 'version.json'
  if (-not (Test-Path -LiteralPath $baselinePath -PathType Leaf)) {
    throw "No installation baseline at '$baselinePath'. Run the Profile setup phase."
  }
  $baseline = Get-Content -LiteralPath $baselinePath -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
  if ($baseline.schemaVersion -ne 2 -or -not $baseline.artifacts -or
    $baseline.repository -ne 'smoonlee/oh-my-posh-profile' -or -not $baseline.version) {
    throw "Invalid installation baseline at '$baselinePath'. Run the Profile setup phase."
  }
  if (Test-Path -LiteralPath (Join-Path $root 'update-journal.json')) {
    Write-Warning 'An interrupted update requires manual recovery before repair.'
  }
  $paths = [ordered]@{
    profile = Join-Path (Split-Path $PROFILE.CurrentUserCurrentHost -Parent) 'Microsoft.PowerShell_profile.ps1'
    theme   = Join-Path $root 'themes\quick-term-cloud.omp.json'
    setup   = Join-Path $root 'functions\Invoke-PwshProfileSetup.ps1'
  }
  foreach ($module in (Get-PwshProfile -SettingsOnly).OptionalModules) {
    $prefix = $module.ShortName.Substring(0, 1).ToLowerInvariant() + $module.ShortName.Substring(1)
    $paths["${prefix}Manifest"] = $module.Path
    $paths["${prefix}Script"] = [IO.Path]::ChangeExtension($module.Path, 'psm1')
    if ($module.ShortName -notin 'PublicIP','AzureKubernetes') {
      $paths["${prefix}Format"] = [IO.Path]::ChangeExtension($module.Path, 'Format.ps1xml')
    }
  }
  foreach ($key in $paths.Keys) {
    $path = $paths[$key]
    $entry = $baseline.artifacts.$key
    $actual = $null
    $status = if ($entry.file -ne [IO.Path]::GetFileName($path) -or $entry.sha256 -notmatch '^[a-f0-9]{64}$') {
      'InvalidBaseline'
    } elseif (-not (Test-Path -LiteralPath $path -PathType Leaf -ErrorAction Stop)) {
      'Missing'
    } else {
      $actual = (Get-FileHash -LiteralPath $path -Algorithm SHA256 -ErrorAction Stop).Hash
      if ($actual -eq $entry.sha256) { 'OK' } else { 'Modified' }
    }
    [pscustomobject]@{
      Artifact = $key
      Status = $status
      Path = $path
      ExpectedHash = $entry.sha256
      ActualHash = $actual
      SourceTag = if ($entry.sourceTag) { $entry.sourceTag } else { $baseline.tag }
    }
  }
}

function global:Repair-PwshProfile {
  [CmdletBinding()]
  param (
    [switch] $Apply,
    [string] $SourcePath
  )

  $root = Join-Path $env:APPDATA 'PwshProfile'
  $plan = @(Test-PwshProfile | Where-Object Status -NE 'OK')
  if (-not $Apply -or -not $plan.Count) { return $plan }
  if ($plan.Status -contains 'InvalidBaseline') {
    throw 'Repair requires a complete baseline. Reinstall with the Profile setup phase.'
  }
  if (Test-Path -LiteralPath (Join-Path $root 'update-journal.json')) {
    throw 'Resolve the interrupted update before repairing files.'
  }
  foreach ($item in $plan) {
    if (-not $SourcePath -and $item.SourceTag -notmatch '^(?:PwshProfile\.[A-Za-z0-9]+-)?v[0-9]+\.[0-9]+\.[0-9]+[-+A-Za-z0-9.]*$') {
      throw "No release source for $($item.Artifact). Supply -SourcePath with matching backup files."
    }
    Write-Host "$($item.Status): $($item.Path)"
  }
  if ((Read-Host 'Type REPAIR to restore these files and back up modified copies') -cne 'REPAIR') {
    Write-Warning 'Repair cancelled. No files changed.'
    return
  }

  if ($SourcePath) { $SourcePath = (Resolve-Path -LiteralPath $SourcePath -ErrorAction Stop).ProviderPath }
  $lockPath = Join-Path $root 'update.lock'
  foreach ($directory in @($root, (Join-Path $root 'modules'))) {
    if ((Test-Path -LiteralPath $directory) -and (Get-Item -LiteralPath $directory -Force -ErrorAction Stop).LinkType) {
      throw "Repair will not write through a linked directory: $directory"
    }
  }
  $lock = [IO.File]::Open($lockPath, 'OpenOrCreate', 'ReadWrite', 'None')
  $staged = @{}
  $restored = [Collections.Generic.List[object]]::new()
  $id = [guid]::NewGuid().ToString('N')
  try {
    if (Test-Path -LiteralPath (Join-Path $root 'update-journal.json')) { throw 'An interrupted update blocks repair.' }
    $current = @(Test-PwshProfile | Where-Object Status -NE 'OK')
    if (($plan | ConvertTo-Json -Compress) -cne ($current | ConvertTo-Json -Compress)) {
      throw 'Installation changed during confirmation. Preview repair again.'
    }
    foreach ($item in $plan) {
      $path = $item.Path
      $parent = Split-Path $path -Parent
      if (-not (Test-Path -LiteralPath $parent -PathType Container)) {
        $null = [IO.Directory]::CreateDirectory($parent)
      }
      if ((Get-Item -LiteralPath $parent -Force -ErrorAction Stop).LinkType -or
        ((Test-Path -LiteralPath $path) -and (Get-Item -LiteralPath $path -Force -ErrorAction Stop).LinkType)) {
        throw "Repair will not replace a linked file or directory: $path. Run from the original installation host."
      }
      $file = [IO.Path]::GetFileName($path)
      $temp = "$path.$id.tmp"
      $staged[$path] = $temp
      if ($SourcePath) {
        [IO.File]::Copy((Join-Path $SourcePath $file), $temp)
      } else {
        $tag = [uri]::EscapeDataString($item.SourceTag)
        $uri = "https://github.com/smoonlee/oh-my-posh-profile/releases/download/$tag/$file"
        Invoke-WebRequest -Uri $uri -OutFile $temp -UseBasicParsing -ErrorAction Stop
      }
      if ((Get-FileHash -LiteralPath $temp -Algorithm SHA256 -ErrorAction Stop).Hash -ne $item.ExpectedHash) {
        throw "Repair source does not match the installed baseline: $file"
      }
    }
    foreach ($item in $plan) {
      $path = $item.Path
      if ($item.Status -eq 'Missing') {
        [IO.File]::Move($staged[$path], $path)
      } else {
        if ((Get-FileHash -LiteralPath $path -Algorithm SHA256 -ErrorAction Stop).Hash -ne $item.ActualHash) {
          throw "File changed during repair: $path"
        }
        [IO.File]::Replace($staged[$path], $path, "$path.$id.bak")
      }
      $restored.Add($item)
    }
    $verified = @(Test-PwshProfile | Where-Object Artifact -In $plan.Artifact)
    if ($verified.Count -ne $plan.Count -or @($verified | Where-Object Status -NE 'OK').Count) {
      throw 'Repaired files failed final verification.'
    }
    $verified
  } catch {
    $failure = $_
    $rollbackErrors = @()
    foreach ($item in $restored) {
      $path = $item.Path
      try {
        if ((Get-FileHash -LiteralPath $path -Algorithm SHA256 -ErrorAction Stop).Hash -ne $item.ExpectedHash) {
          throw "File changed after replacement: $path"
        }
        if ($item.Status -eq 'Missing') {
          [IO.File]::Delete($path)
        } else {
          [IO.File]::Replace("$path.$id.bak", $path, $staged[$path])
        }
      } catch { $rollbackErrors += "$path : $($_.Exception.Message)" }
    }
    if ($rollbackErrors.Count) {
      throw "Repair failed: $failure. Rollback incomplete: $($rollbackErrors -join '; '). Check *.$id.bak backups."
    }
    throw $failure
  } finally {
    $lock.Dispose()
    foreach ($temp in $staged.Values) { Remove-Item -LiteralPath $temp -Force -ErrorAction Ignore }
  }
}

function global:Clear-PwshProfileBackup {
  <#
  .SYNOPSIS
      Removes old installer backups, keeping the newest ones for each file.
  .PARAMETER Keep
      Number of backup generations to keep for each file. Defaults to 3.
  .EXAMPLE
      Clear-PwshProfileBackup -WhatIf
  .EXAMPLE
      Clear-PwshProfileBackup -Keep 1
  #>
  [CmdletBinding(SupportsShouldProcess)]
  param (
    [ValidateRange(1, 100)]
    [int] $Keep = 3,

    [Parameter(DontShow)]
    [string] $DocumentsPath = [Environment]::GetFolderPath('MyDocuments')
  )

  $root = Join-Path $env:APPDATA 'PwshProfile'
  if (Test-Path -LiteralPath (Join-Path $root 'update-journal.json')) {
    throw 'An interrupted update still needs its backups. Recover it before removing any.'
  }

  $files = @(
    if (Test-Path -LiteralPath $root -PathType Container) {
      Get-ChildItem -LiteralPath $root -File -Recurse -Force -ErrorAction Stop
    }
    foreach ($folder in 'PowerShell', 'WindowsPowerShell') {
      $directory = Join-Path $DocumentsPath $folder
      # A linked folder shows the same files as its target, which is scanned itself.
      if ((Test-Path -LiteralPath $directory -PathType Container) -and
        -not (Get-Item -LiteralPath $directory -Force).LinkType) {
        Get-ChildItem -LiteralPath $directory -File -Force -ErrorAction Stop |
        Where-Object Name -Like 'Microsoft.PowerShell_profile.ps1.*'
      }
    }
  )

  # Only the exact names written by the installer, updater and repair commands.
  $pattern = '^(?<original>.+?)\.(?:(?<stamp>\d{14})(?:\.[a-f0-9]{32})?|[a-f0-9]{32})\.bak(?:\.recovery)?$'
  $backups = foreach ($file in $files) {
    if ($file.Name -cnotmatch $pattern) { continue }
    [pscustomobject]@{
      File       = $file
      Original   = Join-Path $file.DirectoryName $Matches.original
      Generation = if ($Matches.stamp) { $Matches.stamp } else { $file.LastWriteTimeUtc.ToString('yyyyMMddHHmmss') }
    }
  }

  foreach ($original in @($backups | Group-Object Original)) {
    $expired = @($original.Group | Group-Object Generation | Sort-Object Name -Descending | Select-Object -Skip $Keep)
    foreach ($backup in @($expired.Group)) {
      if (-not $backup) { continue }
      if ($PSCmdlet.ShouldProcess($backup.File.FullName, 'Remove backup')) {
        Remove-Item -LiteralPath $backup.File.FullName -Force -ErrorAction Stop
        [pscustomobject]@{ Removed = $backup.File.FullName; Bytes = $backup.File.Length }
      }
    }
  }
}

function global:Update-PwshProfile {
  [CmdletBinding()]
  param (
    [switch] $Prerelease
  )

  $setupPath = Join-Path $env:APPDATA 'PwshProfile\functions\Invoke-PwshProfileSetup.ps1'
  if (-not (Test-Path -LiteralPath $setupPath -PathType Leaf)) {
    Write-Warning "The local profile updater was not found. Run Repair-PwshProfile to preview recovery."
    return
  }

  $usePrerelease = if ($PSBoundParameters.ContainsKey('Prerelease')) {
    [bool]$Prerelease
  } else {
    [bool](Get-PwshProfile -SettingsOnly).EnablePreReleaseUpdate
  }
  & $setupPath -RunPhase ProfileUpdate -Prerelease:$usePrerelease
}

function Import-PwshProfileModules {
  [CmdletBinding()]
  param (
    [Parameter(Mandatory)]
    [object] $Settings
  )

  foreach ($module in $Settings.OptionalModules) {
    if (-not $module.Enabled) {
      Remove-Module -Name $module.Name -Force -ErrorAction Ignore
      continue
    }

    # Already loaded on a profile reload; skip the redundant reimport cost.
    if (Get-Module -Name $module.Name) { continue }

    $modulePath = $module.Path
    if (-not (Test-Path -LiteralPath $modulePath -PathType Leaf)) {
      Write-Warning "The enabled $($module.Name) module was not found: $modulePath. Run Repair-PwshProfile to preview recovery."
      continue
    }

    try {
      Import-Module -Name $modulePath -Global -ErrorAction Stop
    } catch {
      Write-Warning "Could not import the enabled $($module.Name) module. $($_.Exception.Message)"
    }
  }
}

function Start-PwshProfileUpdateCheck {
  [CmdletBinding()]
  param (
    [Parameter(Mandatory)]
    [string] $StorePath,

    [Parameter(Mandatory)]
    [string] $Repository,

    [Parameter(Mandatory)]
    [string] $CurrentVersion,

    [switch] $Prerelease
  )

  $channel = if ($Prerelease) { 'prerelease' } else { 'stable' }
  $statePath = Join-Path $StorePath 'update-state.json'
  $snapshot = $null
  $state = if (Test-Path -LiteralPath $statePath -PathType Leaf) {
    try {
      $snapshot = [IO.File]::ReadAllText($statePath)
      $snapshot | ConvertFrom-Json -ErrorAction Stop
    } catch {
      $null
    }
  }

  if ($state -and $state.channel -eq $channel -and $state.latestVersion) {
    try {
      if ((Compare-PwshProfileSemanticVersion `
            -Left ([string]$state.latestVersion) `
            -Right $CurrentVersion) -gt 0) {
        $latestTag = if ($state.latestTag) { [string]$state.latestTag } else { "v$($state.latestVersion)" }
        if ($Prerelease) {
          Write-Warning "Pwsh Profile [Pre Release] Update Available: $latestTag. Run Update-PwshProfile -Prerelease to install it."
        } else {
          Write-Warning "Pwsh Profile Update Available: $latestTag. Run Update-PwshProfile to install it."
        }
      }
    } catch {
      # Ignore invalid cached version data; the next check replaces it.
    }
  }

  if ($state -and $state.latestModules) {
    foreach ($moduleRelease in $state.latestModules.PSObject.Properties) {
      $moduleManifestPath = Join-Path $StorePath "modules\$($moduleRelease.Name)\$($moduleRelease.Name).psd1"
      if (-not (Test-Path -LiteralPath $moduleManifestPath -PathType Leaf)) { continue }
      try {
        $installedModuleVersion = [string](Import-PowerShellDataFile $moduleManifestPath).ModuleVersion
        if ((Compare-PwshProfileSemanticVersion -Left ([string]$moduleRelease.Value.version) -Right $installedModuleVersion) -gt 0) {
          Write-Warning "$($moduleRelease.Name) Update Available: $($moduleRelease.Value.tag). Run Update-PwshProfile to install it."
        }
      } catch {
        # Ignore invalid cached or installed module metadata.
      }
    }
  }

  $checkedAt = [DateTimeOffset]::MinValue
  if ($state -and $state.checkedAt) {
    if ($state.checkedAt -is [DateTimeOffset]) {
      $checkedAt = $state.checkedAt
    } elseif ($state.checkedAt -is [datetime]) {
      $checkedAt = if ($state.checkedAt.Kind -eq [DateTimeKind]::Unspecified) {
        [DateTimeOffset]::new($state.checkedAt, [TimeSpan]::Zero)
      } else {
        [DateTimeOffset]$state.checkedAt
      }
    } else {
      [void][DateTimeOffset]::TryParse(
        [string]$state.checkedAt,
        [Globalization.CultureInfo]::InvariantCulture,
        [Globalization.DateTimeStyles]::AssumeUniversal,
        [ref]$checkedAt
      )
    }
  }
  if ($state -and $state.channel -eq $channel -and $state.updateAttemptId) {
    if ([DateTimeOffset]::UtcNow - $checkedAt -lt [TimeSpan]::FromMinutes(15)) {
      return
    }
  } elseif ($state -and $state.channel -eq $channel -and
    [DateTimeOffset]::UtcNow - $checkedAt -lt [TimeSpan]::FromDays(1)) {
    return
  }

  if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) {
    return
  }

  if (-not (Test-Path -LiteralPath $StorePath -PathType Container)) {
    New-Item -ItemType Directory -Path $StorePath -Force -ErrorAction Ignore | Out-Null
  }

  $updateAttemptId = [guid]::NewGuid().ToString('n')
  $pendingState = [ordered]@{
    schemaVersion   = 3
    updateAttemptId = $updateAttemptId
    channel         = $channel
    checkedAt       = [DateTimeOffset]::UtcNow.ToString('o')
    latestVersion   = if ($state -and $state.channel -eq $channel) { $state.latestVersion } else { $null }
    latestTag       = if ($state -and $state.channel -eq $channel) { $state.latestTag } else { $null }
    releaseUrl      = if ($state -and $state.channel -eq $channel) { $state.releaseUrl } else { $null }
    latestModules   = if ($state -and $state.latestModules) { $state.latestModules } else { [ordered]@{} }
    error           = $null
  }
  $pendingJson = $pendingState | ConvertTo-Json -Depth 3

  $escapedStatePath = $statePath.Replace("'", "''")
  $escapedRepository = $Repository.Replace("'", "''")
  $compareFunctionBody = ${function:global:Compare-PwshProfileSemanticVersion}.ToString()
  $checkTemplate = @'
function Compare-PwshProfileSemanticVersion {
__COMPARE_FUNCTION_BODY__
}

__RELEASE_PAGES_FUNCTION__

$statePath = '__STATE_PATH__'
$updateAttemptId = '__UPDATE_ATTEMPT_ID__'
$repository = '__REPOSITORY__'
$prerelease = [bool]::Parse('__PRERELEASE__')
$channel = if ($prerelease) { 'prerelease' } else { 'stable' }
$state = [ordered]@{
  schemaVersion = 3
  channel = $channel
  checkedAt = [DateTimeOffset]::UtcNow.ToString('o')
  latestVersion = $null
  latestTag = $null
  releaseUrl = $null
  latestModules = [ordered]@{}
  error = $null
}
try {
  Get-PwshProfileReleasePages -Uri "https://api.github.com/repos/$repository/releases?per_page=100" -Headers @{ 'User-Agent' = 'pwsh-profile-update-check' } -TimeoutSec 5 -ErrorAction Stop | ForEach-Object {
    if ($_.draft) { return }
    $tag = [string]$_.tag_name
    if (-not $_.prerelease -and $tag -match '^(?<moduleName>PwshProfile\.[A-Za-z0-9_.-]+)-v(?<version>(?:0|[1-9]\d*)\.(?:0|[1-9]\d*)\.(?:0|[1-9]\d*))$') {
      $moduleName = $Matches.moduleName
      $candidateVersion = $Matches.version
      $currentModule = $state.latestModules[$moduleName]
      if (-not $currentModule -or
        (Compare-PwshProfileSemanticVersion -Left $candidateVersion -Right $currentModule.version) -gt 0) {
        $state.latestModules[$moduleName] = [ordered]@{ version = $candidateVersion; tag = $tag }
      }
      return
    }
    if ([bool]$_.prerelease -ne $prerelease -or
      $tag -notmatch '^v(?<version>(?:0|[1-9]\d*)\.(?:0|[1-9]\d*)\.(?:0|[1-9]\d*)(?:-(?<prerelease>(?:0|[1-9]\d*|[0-9A-Za-z-]*[A-Za-z-][0-9A-Za-z-]*)(?:\.(?:0|[1-9]\d*|[0-9A-Za-z-]*[A-Za-z-][0-9A-Za-z-]*))*))?(?:\+[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?)$' -or
      [bool]$Matches.prerelease -ne $prerelease) { return }
    $candidateVersion = $Matches.version
    if (-not $state.latestVersion -or
      (Compare-PwshProfileSemanticVersion -Left $candidateVersion -Right $state.latestVersion) -gt 0) {
      $state.latestVersion = $candidateVersion
      $state.latestTag = $tag
      $state.releaseUrl = [string]$_.html_url
    }
  }
  if (-not $state.latestVersion) { $state.error = "No published $channel profile release is available." }
}
catch {
  $state.latestVersion = $state.latestTag = $state.releaseUrl = $null
  $state.latestModules.Clear()
  $state.error = $_.Exception.Message
}
$json = $state | ConvertTo-Json -Depth 3
$temporaryPath = "$statePath.$updateAttemptId.tmp"
try {
  $lock = [IO.File]::Open("$statePath.lock", 'OpenOrCreate', 'ReadWrite', 'None')
} catch { return }
try {
  try {
    $pending = [IO.File]::ReadAllText($statePath) | ConvertFrom-Json -ErrorAction Stop
  } catch { return }
  if ($pending.updateAttemptId -ne $updateAttemptId -or $pending.channel -ne $channel) { return }
  [IO.File]::WriteAllText($temporaryPath, "$json`n", [Text.UTF8Encoding]::new($false))
  [IO.File]::Replace($temporaryPath, $statePath, [NullString]::Value)
} finally {
  $lock.Dispose()
  Remove-Item -LiteralPath $temporaryPath -Force -ErrorAction Ignore
}
'@
  $checkScript = $checkTemplate.
  Replace('__COMPARE_FUNCTION_BODY__', $compareFunctionBody).
  Replace('__RELEASE_PAGES_FUNCTION__', ('function Get-PwshProfileReleasePages {' + ${function:global:Get-PwshProfileReleasePages}.ToString() + '}')).
  Replace('__UPDATE_ATTEMPT_ID__', $updateAttemptId).
  Replace('__STATE_PATH__', $escapedStatePath).
  Replace('__REPOSITORY__', $escapedRepository).
  Replace('__PRERELEASE__', ([bool]$Prerelease).ToString())

  $encodedCommand = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($checkScript))
  $executable = if ($PSVersionTable.PSEdition -eq 'Core') {
    Join-Path $PSHOME 'pwsh.exe'
  } else {
    Join-Path $PSHOME 'powershell.exe'
  }

  # Only serialize the claim and launch, never the network request. A competing
  # shell can finish between our initial read and opening this exclusive handle.
  try {
    $lock = [IO.File]::Open("$statePath.lock", 'OpenOrCreate', 'ReadWrite', 'None')
  } catch { return }
  try {
    $current = if ([IO.File]::Exists($statePath)) { [IO.File]::ReadAllText($statePath) }
    if ($current -cne $snapshot) { return }
    [IO.File]::WriteAllText($statePath, "$pendingJson`n", [Text.UTF8Encoding]::new($false))
    Start-Process -FilePath $executable -ArgumentList @(
      '-NoLogo', '-NoProfile', '-NonInteractive', '-EncodedCommand', $encodedCommand
    ) -WindowStyle Hidden -ErrorAction Stop | Out-Null
  } catch {
    # Restore our own claim on launch failure so another shell can retry.
    try {
      $currentState = Get-Content -LiteralPath $statePath -Raw -ErrorAction Stop |
      ConvertFrom-Json -ErrorAction Stop
      if ([string]$currentState.updateAttemptId -eq $updateAttemptId) {
        if ($null -ne $snapshot) {
          [IO.File]::WriteAllText($statePath, $snapshot, [Text.UTF8Encoding]::new($false))
        } else {
          Remove-Item -LiteralPath $statePath -Force -ErrorAction Ignore
        }
      }
    } catch {
      # Update checks must never delay or break profile startup.
    }
  } finally {
    $lock.Dispose()
  }
}

#
#
# Oh My Posh

$ompThemePath = Join-Path $env:APPDATA 'PwshProfile\themes\quick-term-cloud.omp.json'
$terminalIconsDeferred = $false

# Remove our old subscription even if OMP or the theme has disappeared.
Get-EventSubscriber -SourceIdentifier PowerShell.OnIdle -ErrorAction Ignore |
Where-Object { $_.Action.Name -eq 'PwshProfile.PoshResize' } |
ForEach-Object {
  Unregister-Event -SubscriptionId $_.SubscriptionId
  if ($_.Action) { Remove-Job -Job $_.Action -Force -ErrorAction Ignore }
}

$ompCommand = Get-Command -Name oh-my-posh -ErrorAction Ignore
if ($ompCommand) {
  if (Test-Path -LiteralPath $ompThemePath -PathType Leaf) {
    function global:Update-PwshProfilePoshTerminalWidth {
      try {
        $env:POSH_TERMINAL_WIDTH = [string]$Host.UI.RawUI.WindowSize.Width
      } catch {
        $env:POSH_TERMINAL_WIDTH = '0'
      }
    }

    # Seed the value for the first render.
    Update-PwshProfilePoshTerminalWidth
    $previousPoshModule = (Get-Command prompt -CommandType Function -ErrorAction Ignore).Module
    # Modification time and size detect theme edits without hashing on every load.
    $themeFile = [IO.FileInfo]::new($ompThemePath)
    $ompSignature = "$($ompCommand.Source)|$([IO.File]::GetLastWriteTimeUtc($ompCommand.Source).Ticks)|$ompThemePath|$($themeFile.LastWriteTimeUtc.Ticks)|$($themeFile.Length)"
    if (-not $previousPoshModule -or $previousPoshModule -ne $global:PwshProfilePoshModule -or
        $ompSignature -cne $global:PwshProfilePoshSignature) {
      $ompInit = oh-my-posh init pwsh --config $ompThemePath
      if ($LASTEXITCODE -ne 0 -or -not $ompInit) {
        Write-Warning 'Oh My Posh initialization failed. Reload the profile to retry.'
      } else {
        # OMP's OnRemove resets key handlers and helper functions by name, so
        # old instances must be removed before the new one registers them.
        Get-Module -Name oh-my-posh-core -All | Remove-Module -Force
        $ompInit | Invoke-Expression
        $activePoshModule = (Get-Command prompt -CommandType Function -ErrorAction Ignore).Module
        if ($activePoshModule.Name -eq 'oh-my-posh-core') {
          $global:PwshProfilePoshModule = $activePoshModule
          $global:PwshProfilePoshSignature = $ompSignature
        }
      }
    }

    function Install-PwshProfilePoshContext {
      param([System.Management.Automation.PSModuleInfo] $Module)

      # Install in the scope where OMP resolves its context hook. OMP captures
      # command status before calling it; wrapping prompt would overwrite $?.
      & $Module {
        if (-not (Get-Variable PwshProfilePreviousContext -Scope Script -ErrorAction Ignore)) {
          $script:PwshProfilePreviousContext = ${function:Set-PoshContext}
        }
        function script:Set-PoshContext {
          param($originalStatus)
          if ($script:PwshProfilePreviousContext) {
            & $script:PwshProfilePreviousContext $originalStatus
          }
          Update-PwshProfilePoshTerminalWidth
        }
      }
    }
    # Resolve the module owning the active prompt; a name lookup can return
    # stale instances after reloading the profile.
    $poshModule = (Get-Command prompt -CommandType Function -ErrorAction Ignore).Module
    if ($poshModule -and $poshModule.Name -ne 'oh-my-posh-core') { $poshModule = $null }
    if ($poshModule) {
      Install-PwshProfilePoshContext -Module $poshModule
    }

    function global:Update-PwshProfilePoshIdleLayout {
      # OnIdle runs on the PowerShell event loop, not on a background timer.
      # Keep all console editing on that thread and leave typed input alone.
      try {
        if (-not $global:PwshProfileIconsAttempted) {
          $global:PwshProfileIconsAttempted = $true
          if (-not (Get-Module -Name Terminal-Icons)) {
            try {
              Import-Module -Name Terminal-Icons -Global -ErrorAction Stop
            } catch {
              Write-Warning "Could not import Terminal-Icons. Reload the profile to retry. $($_.Exception.Message)"
            }
          }
        }

        $width = $Host.UI.RawUI.WindowSize.Width
        if ($width -le 0 -or [string]$width -eq $env:POSH_TERMINAL_WIDTH) { return }

        $line = ''
        $cursor = 0
        [Microsoft.PowerShell.PSConsoleReadLine]::GetBufferState([ref]$line, [ref]$cursor)
        if ($line.Length -ne 0) { return }

        # Record the attempt before repainting so a host that cannot redraw
        # does not retry on every idle event. The normal prompt also updates it.
        $env:POSH_TERMINAL_WIDTH = [string]$width
        [Microsoft.PowerShell.PSConsoleReadLine]::InvokePrompt()
      } catch {
        # Unsupported console hosts retain the normal next-prompt refresh.
      }
    }

    if (Get-Command PSConsoleHostReadLine -ErrorAction Ignore) {
      $global:PwshProfileIconsAttempted = $false
      $resizeJob = Register-EngineEvent -SourceIdentifier PowerShell.OnIdle -Action {
        Update-PwshProfilePoshIdleLayout
      }
      $resizeJob.Name = 'PwshProfile.PoshResize'
      $terminalIconsDeferred = $true
    }
  } else {
    Write-Warning "Oh My Posh theme was not found: $ompThemePath"
  }
} else {
  Write-Warning 'Oh My Posh was not found. Install it with: winget install JanDeDobbeleer.OhMyPosh'
}

if (-not $terminalIconsDeferred) {
  try {
    Import-Module -Name Terminal-Icons -ErrorAction Stop
  } catch {
    Write-Warning "Could not import 'Terminal-Icons'. Run the Modules setup phase to restore tracked modules."
  }
}

#
# Azure CLI tab completion
# https://learn.microsoft.com/en-us/cli/azure/install-azure-cli-windows?view=azure-cli-latest&tabs=azure-cli&pivots=winget#enable-tab-completion-in-powershell

function global:Invoke-PwshProfileCompletionProcess {
  param(
    [System.Diagnostics.ProcessStartInfo] $StartInfo,
    [ValidateRange(100, 5000)] [int] $TimeoutMilliseconds = 2000
  )

  $process = [System.Diagnostics.Process]::new()
  $process.StartInfo = $StartInfo
  $started = $false
  try {
    $started = $process.Start()
    if (-not $started) { return $false }

    # Argcomplete writes candidates to its temporary file. Drain diagnostic
    # pipes concurrently so a full pipe cannot stall the child until timeout.
    $timer = [Diagnostics.Stopwatch]::StartNew()
    if (-not [System.Threading.Tasks.Task]::WaitAll(
        [System.Threading.Tasks.Task[]]@(
          $process.StandardOutput.BaseStream.CopyToAsync([System.IO.Stream]::Null)
          $process.StandardError.BaseStream.CopyToAsync([System.IO.Stream]::Null)
        ),
        $TimeoutMilliseconds
      )) {
      return $false
    }
    $remaining = $TimeoutMilliseconds - $timer.ElapsedMilliseconds
    if ($remaining -lt 0 -or -not $process.WaitForExit([int]$remaining)) { return $false }
    return $process.ExitCode -eq 0
  } catch {
    return $false
  } finally {
    if ($started) {
      try {
        if (-not $process.HasExited) {
          # az.cmd launches Python; stopping only cmd.exe leaves that child alive.
          $process.Kill($true)
          $null = $process.WaitForExit(200)
        }
      } catch {
        # The child may exit between HasExited and Kill.
      }
    }
    $process.Dispose()
  }
}

# Completion process arguments and process-tree cleanup require PowerShell 7.
# Windows PowerShell 5.1 retains the normal CLI without this custom completer.
if ($PSVersionTable.PSVersion.Major -ge 7 -and
  (Get-Command -Name Register-ArgumentCompleter -ErrorAction Ignore) -and
  (Get-Command -Name az -ErrorAction Ignore)) {
  Register-ArgumentCompleter -Native -CommandName az -ScriptBlock {
    param($wordToComplete, $commandAst, $cursorPosition)

    $azCommand = Get-Command -Name az -ErrorAction Ignore
    if (-not $azCommand) {
      return
    }

    $completionFile = New-TemporaryFile
    try {
      $startInfo = [System.Diagnostics.ProcessStartInfo]::new()
      $startInfo.UseShellExecute = $false
      $startInfo.RedirectStandardOutput = $true
      $startInfo.RedirectStandardError = $true
      $startInfo.CreateNoWindow = $true

      # az on Windows is usually a .cmd wrapper, which CreateProcess cannot
      # launch directly; route it through cmd.exe when needed.
      if ($azCommand.Source -match '\.(cmd|bat)$') {
        $startInfo.FileName = (Get-Command -Name cmd.exe).Source
        $startInfo.ArgumentList.Add('/d')
        $startInfo.ArgumentList.Add('/c')
        $startInfo.ArgumentList.Add($azCommand.Source)
      } else {
        $startInfo.FileName = $azCommand.Source
      }

      # Set completion-only variables on the CHILD process, never on this
      # PowerShell session. A slow or timed-out completion can then never leak
      # az's autocomplete state into later, real az invocations.
      $startInfo.EnvironmentVariables['ARGCOMPLETE_USE_TEMPFILES'] = '1'
      $startInfo.EnvironmentVariables['_ARGCOMPLETE_STDOUT_FILENAME'] = $completionFile.FullName
      $startInfo.EnvironmentVariables['COMP_LINE'] = $commandAst.ToString()
      $startInfo.EnvironmentVariables['COMP_POINT'] = [string]$cursorPosition
      $startInfo.EnvironmentVariables['_ARGCOMPLETE'] = '1'
      $startInfo.EnvironmentVariables['_ARGCOMPLETE_SUPPRESS_SPACE'] = '0'
      $startInfo.EnvironmentVariables['_ARGCOMPLETE_IFS'] = "`n"
      $startInfo.EnvironmentVariables['_ARGCOMPLETE_SHELL'] = 'powershell'

      # Ignore partial candidates on timeout or failure.
      if (-not (Invoke-PwshProfileCompletionProcess -StartInfo $startInfo)) { return }

      Get-Content -LiteralPath $completionFile.FullName -ErrorAction Ignore |
      Sort-Object -Unique |
      ForEach-Object {
        [System.Management.Automation.CompletionResult]::new($_, $_, 'ParameterValue', $_)
      }
    } finally {
      Remove-Item -LiteralPath $completionFile.FullName -Force -ErrorAction Ignore
    }
  }
}

#
# Pwsh Profile status display formatting

# Registered on first status request so that startup does not pay for it.
function global:Register-PwshProfileStatusFormat {
  # Format data is per-process; skip re-registering it on a profile reload.
  if (Get-FormatData -TypeName 'PwshProfile.Status' -ErrorAction Ignore) { return }
  try {
    $statusFormatPath = Join-Path $env:TEMP 'PwshProfile.Status.Format.ps1xml'
    $statusFormatXml = @'
<Configuration>
  <ViewDefinitions>
    <View>
      <Name>PwshProfile.Status</Name>
      <ViewSelectedBy>
        <TypeName>PwshProfile.Status</TypeName>
      </ViewSelectedBy>
      <ListControl>
        <ListEntries>
          <ListEntry>
            <ListItems>
              <ListItem><PropertyName>LocalVersion</PropertyName></ListItem>
              <ListItem><PropertyName>StableVersion</PropertyName></ListItem>
              <ListItem><PropertyName>PreviewVersion</PropertyName></ListItem>
              <ListItem><PropertyName>UpdateChannel</PropertyName></ListItem>
              <ListItem><PropertyName>BundleUpdateAvailable</PropertyName></ListItem>
              <ListItem><PropertyName>EnablePreReleaseUpdate</PropertyName></ListItem>
              <ListItem><PropertyName>ConfigPath</PropertyName></ListItem>
              <ListItem>
                <Label>Modules</Label>
                <ScriptBlock>($_.OptionalModules | Sort-Object Name | Format-Table -AutoSize | Out-String).TrimEnd()</ScriptBlock>
              </ListItem>
            </ListItems>
          </ListEntry>
        </ListEntries>
      </ListControl>
    </View>
    <View>
      <Name>PwshProfile.OptionalModule</Name>
      <ViewSelectedBy>
        <TypeName>PwshProfile.OptionalModule</TypeName>
      </ViewSelectedBy>
      <TableControl>
        <TableHeaders>
          <TableColumnHeader><Label>Module</Label></TableColumnHeader>
          <TableColumnHeader><Label>Version</Label></TableColumnHeader>
          <TableColumnHeader><Label>Description</Label></TableColumnHeader>
          <TableColumnHeader><Label>Status</Label></TableColumnHeader>
        </TableHeaders>
        <TableRowEntries>
          <TableRowEntry>
            <TableColumnItems>
              <TableColumnItem><ScriptBlock>$_.Name -replace '^PwshProfile\.', ''</ScriptBlock></TableColumnItem>
              <TableColumnItem><PropertyName>ModuleVersion</PropertyName></TableColumnItem>
              <TableColumnItem><PropertyName>Description</PropertyName></TableColumnItem>
              <TableColumnItem><PropertyName>Status</PropertyName></TableColumnItem>
            </TableColumnItems>
          </TableRowEntry>
        </TableRowEntries>
      </TableControl>
    </View>
  </ViewDefinitions>
</Configuration>
'@
    [System.IO.File]::WriteAllText($statusFormatPath, $statusFormatXml, [System.Text.UTF8Encoding]::new($false))
    Update-FormatData -AppendPath $statusFormatPath -ErrorAction Stop
  } catch {
    Write-Warning "Could not load Pwsh Profile status display formatting. $($_.Exception.Message)"
  }
}

#
# Optional modules and OTA update check

$profileSettings = Get-PwshProfile -Startup
Import-PwshProfileModules -Settings $profileSettings
try {
  Start-PwshProfileUpdateCheck `
    -StorePath $script:PwshProfileStorePath `
    -Repository $script:PwshProfileRepository `
    -CurrentVersion $script:PwshProfileVersion `
    -Prerelease:$profileSettings.EnablePreReleaseUpdate
} catch {
  Write-Verbose "Optional profile update check failed: $($_.Exception.Message)"
}

Remove-Item Function:Import-PwshProfileModules -ErrorAction Ignore
Remove-Item Function:Start-PwshProfileUpdateCheck -ErrorAction Ignore
Remove-Variable -Name ompCommand, ompSignature, ompInit, previousPoshModule, activePoshModule, poshModule, resizeJob, ompThemePath, themeFile -ErrorAction Ignore
Remove-Variable -Name PwshProfileRepository, PwshProfileStorePath, profileSettings, terminalIconsDeferred -Scope Script -ErrorAction Ignore
