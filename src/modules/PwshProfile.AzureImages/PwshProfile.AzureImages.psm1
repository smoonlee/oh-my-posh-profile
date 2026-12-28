$script:AzureImagesCatalog = $null

function Get-AzureImagesCatalog {
  if ($null -eq $script:AzureImagesCatalog) {
    $script:AzureImagesCatalog = Get-Content -LiteralPath (Join-Path $PSScriptRoot '../../../AzureImagesCatalog.json') -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
  }
  $script:AzureImagesCatalog
}

# Kept local to each Azure module so standalone installations need no shared files.
function Invoke-AzureCliProcess {
  param($Command, [string[]] $Arguments, [int] $TimeoutSeconds = 300)

  if ($Command.CommandType -eq 'Alias') { $Command = $Command.ResolvedCommand }
  if ($Command.CommandType -notin 'Application', 'ExternalScript') {
    $output = & $Command.Name @Arguments 2>&1
    return @{ ExitCode = $LASTEXITCODE; Output = $output }
  }

  $info = [Diagnostics.ProcessStartInfo]::new($Command.Path)
  $info.UseShellExecute = $false
  $info.CreateNoWindow = $true
  $info.RedirectStandardOutput = $info.RedirectStandardError = $true
  if ($Command.CommandType -eq 'ExternalScript') {
    $info.FileName = if ($PSVersionTable.PSEdition -eq 'Desktop') { "$PSHOME\powershell.exe" } else { Join-Path $PSHOME 'pwsh' }
    if ($env:OS -eq 'Windows_NT' -and $PSVersionTable.PSEdition -ne 'Desktop') { $info.FileName += '.exe' }
    $Arguments = @('-NoProfile', '-NonInteractive', '-File', $Command.Path) + $Arguments
  }
  $batch = $env:OS -eq 'Windows_NT' -and $Command.Path -match '\.(cmd|bat)$'
  if ($batch -or -not $info.PSObject.Properties['ArgumentList']) {
    # Windows PowerShell lacks ArgumentList. Keep batch arguments quoted through cmd.exe.
    if ($Arguments -match '["\r\n]' -or ($batch -and $Arguments -match '%')) {
      throw 'Unsupported character in Azure CLI arguments.'
    }
    $info.Arguments = ($Arguments | ForEach-Object { '"' + ($_ -replace '(\\+)$', '$1$1') + '"' }) -join ' '
    if ($batch) {
      $info.FileName = $env:ComSpec
      $info.Arguments = '/d /v:off /s /c ""{0}" {1}"' -f $Command.Path, $info.Arguments
    }
  } else {
    foreach ($argument in $Arguments) { $info.ArgumentList.Add($argument) }
  }

  $process = [Diagnostics.Process]::Start($info)
  try {
    $stdout = $process.StandardOutput.ReadToEndAsync()
    $stderr = $process.StandardError.ReadToEndAsync()
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $limit = $TimeoutSeconds * 1000
    # Short waits keep Ctrl+C responsive; one long .NET wait would block it.
    while (-not ($process.WaitForExit(100) -and [Threading.Tasks.Task]::WaitAll(@($stdout, $stderr), 100))) {
      if ($clock.ElapsedMilliseconds -ge $limit) {
        throw [TimeoutException]::new("Azure CLI timed out after $TimeoutSeconds seconds.")
      }
    }
    $output = $stdout.Result
    if ($process.ExitCode -ne 0) { $output += "`n" + $stderr.Result }
    return @{ ExitCode = $process.ExitCode; Output = $output }
  } finally {
    try {
      if (-not $process.HasExited) {
        if ($PSVersionTable.PSVersion.Major -ge 7) { $process.Kill($true) }
        elseif ($env:OS -ne 'Windows_NT') { $process.Kill() }
        else {
          # .NET Framework has no Kill(entireProcessTree) overload.
          $killer = [Diagnostics.Process]::Start("$env:SystemRoot\System32\taskkill.exe", "/PID $($process.Id) /T /F")
          try { if (-not $killer.WaitForExit(2000)) { $killer.Kill() } } finally { $killer.Dispose() }
        }
        if (-not $process.WaitForExit(1000)) { $process.Kill() }
      }
    } catch {
      if (-not $process.HasExited) { $process.Kill() }
    } finally { $process.Dispose() }
  }
}

function Invoke-AzureImagesCli {
  param([string[]] $Arguments)

  $azCommand = Get-Command -Name az -ErrorAction Ignore
  if (-not $azCommand) {
    throw 'Azure CLI (az) was not found. Install Azure CLI and sign in with az login, then try again.'
  }

  $ErrorActionPreference = 'Continue'
  $PSNativeCommandUseErrorActionPreference = $false
  $response = Invoke-AzureCliProcess $azCommand ($Arguments + @('--output', 'json', '--only-show-errors'))
  $output = $response.Output
  if ($response.ExitCode -ne 0) {
    $exception = [System.InvalidOperationException]::new("Azure image lookup failed. $(($output | Out-String).Trim())")
    $exception.Data['AzureCliExitCode'] = $response.ExitCode
    throw $exception
  }

  $json = ($output | Where-Object { $_ -isnot [System.Management.Automation.ErrorRecord] } | Out-String).Trim()
  try {
    if (-not $json) { throw 'Empty response.' }
    $result = ConvertFrom-Json -InputObject $json -ErrorAction Stop
    if ($json -notmatch '^\[') { throw 'Expected an array.' }
    $result
  } catch {
    throw "Azure CLI returned invalid JSON for the image lookup. $($_.Exception.Message)"
  }
}

function Test-AzureImageStandard {
  param([string] $Publisher, [string] $Offer, [string] $Sku)
  $name = "$Offer-$Sku"
  if ($name -match '(^|[-_.])(cis|hardened|fips|minimal)([-_.]|$)') { return $false }
  if ($Publisher -eq 'Canonical' -and $name -match '(^|[-_.])pro([-_.]|$)') { return $false }
  return $true
}

$script:AzureImageLifecycleCache = @{}
$script:AzureImageLifecycleProducts = @('windows', 'windows-server', 'ubuntu', 'debian', 'rhel', 'sles', 'oracle-linux', 'rocky-linux', 'almalinux', 'freebsd', 'flatcar')

function Get-AzureImageLifecycleReference {
  param([string] $Publisher, [string] $Offer, [string] $Sku)

  if ("$Offer-$Sku" -match '(^|[-_.])(preview|insider|beta|rc|eus|els|esu|esm|ltss)([-_.]|$)') { return }
  $product = $null
  $cycle = $null
  switch ($Publisher) {
    'MicrosoftWindowsDesktop' {
      $windowsVersion = if ($Offer -match '^windows-(10|11)$') { $Matches[1] }
      elseif ($Offer -eq 'office-365' -and $Sku -match '^win(10|11)-') { $Matches[1] }
      if ($windowsVersion) {
        if ($Sku -match '^(?:win(?:10|11)-)?(?<release>\d{2}h[12]|\d{4})-(?<edition>.+)$') {
          $release = $Matches.release.ToLowerInvariant()
          $edition = $Matches.edition
          $aliases = @{ '19h1' = '1903'; '19h2' = '1909'; '20h1' = '2004' }
          if ($aliases.ContainsKey($release)) { $release = $aliases[$release] }
          $channel = if ($edition -match '^(ent|entn|enterprise|evd|avd|edu|education)(-|$)') { 'e' }
          elseif ($edition -match '^(pro|pron|home)(-|$)') { 'w' }
          if ($edition -match '(^|-)(lts|ltsc|ltsb)(-|$)') {
            $ltsAliases = @{ '2015' = '1507'; '2016' = '1607'; '2019' = '1809'; '2021' = '21h2'; '2024' = '24h2' }
            if ($ltsAliases.ContainsKey($release)) { $release = $ltsAliases[$release] }
            $channel = if ($edition -match '(^|-)iot(-|$)') { 'iot-lts' } elseif ($channel -eq 'e') { 'e-lts' }
          } elseif ($edition -match '(^|-)iot(-|$)') { $channel = $null }
          if ($channel) {
            $product = 'windows'
            $cycle = "$windowsVersion-$release-$channel"
            if ($windowsVersion -eq '10' -and $release -eq '22h2' -and $channel -in @('e', 'w')) { $cycle = '10-22h2' }
          }
        }
      }
    }
    'MicrosoftWindowsServer' {
      if ($Offer -eq 'WindowsServer' -and $Sku -match '^(\d{4}(?:-r2)?)-') {
        $product = 'windows-server'; $cycle = $Matches[1]
      }
    }
    'Canonical' {
      if ($Offer -like '*ubuntu*' -and "$Offer-$Sku" -match '(?:^|[-_])(?<release>\d{2}[._]\d{2})(?:[-_]|$)') {
        $product = 'ubuntu'; $cycle = $Matches.release.Replace('_', '.')
      }
    }
    'Debian' {
      if ($Offer -match '^debian[-_](\d+)(?:[-_]|$)') { $product = 'debian'; $cycle = $Matches[1] }
    }
    'RedHat' {
      if ($Offer -like 'rhel*' -and $Sku -match '^(\d+)(?:[._-]|$)') { $product = 'rhel'; $cycle = $Matches[1] }
    }
    'SUSE' {
      if ($Offer -match '^sles-(?:sap-)?(?<major>\d+)-sp(?<minor>\d+)(?:-|$)') {
        $product = 'sles'; $cycle = '{0}.{1}' -f $Matches.major, $Matches.minor
      } elseif ($Offer -match '^sles-(?<major>\d+)-(?<minor>\d+)(?:-|$)') {
        $product = 'sles'; $cycle = '{0}.{1}' -f $Matches.major, $Matches.minor
      } elseif ($Offer -match '^sles-(?<major>\d+)(?:-|$)' -and $Sku -match '^(?<major>\d+)[._-](?<minor>\d+)(?:[._-]|$)') {
        $product = 'sles'; $cycle = '{0}.{1}' -f $Matches.major, $Matches.minor
      }
    }
    'Oracle' {
      if ($Offer -like 'Oracle-Linux*' -and $Sku -match '^(?:ol)?(\d+)(?:[._-]|$)') { $product = 'oracle-linux'; $cycle = $Matches[1] }
    }
    'resf' {
      if ($Offer -match '^rockylinux[-_](\d+)(?:[._-]|$)') { $product = 'rocky-linux'; $cycle = $Matches[1] }
      elseif ($Offer -like 'rockylinux*' -and $Sku -match '^(\d+)(?:[._-]|$)') { $product = 'rocky-linux'; $cycle = $Matches[1] }
    }
    'almalinux' {
      if ($Offer -like 'almalinux*' -and $Sku -match '^(\d+)(?:[._-]|$)') { $product = 'almalinux'; $cycle = $Matches[1] }
    }
    'ciq' {
      if ($Offer -eq 'rocky-community-editions' -and $Sku -match '^rocky-community-(\d+)(?:-|$)') {
        $product = 'rocky-linux'; $cycle = $Matches[1]
      }
    }
    'kinvolk' {
      if ($Offer -like 'flatcar-container-linux*' -and $Sku -match '^stable(?:-|$)') {
        $product = 'flatcar'; $cycle = 'stable'
      }
    }
    { $_ -in @('FreeBSD', 'TheFreeBSDFoundation') } {
      if ("$Offer-$Sku" -match '(?:^|[-_])(?<major>\d{2})[._-](?<minor>\d+)(?:[-_]|$)') {
        $product = 'freebsd'; $cycle = '{0}.{1}' -f $Matches.major, $Matches.minor
      }
    }
  }
  if ($product -and $cycle) { [pscustomobject]@{ Product = $product; Cycle = $cycle } }
}

function Get-AzureImageLifecycleData {
  param([string] $Product)

  $cached = $script:AzureImageLifecycleCache[$Product]
  if ($cached -and $cached.Expires -gt [datetime]::UtcNow) { return $cached.Entries }
  try {
    if ($Product -eq 'flatcar') {
      $feed = Invoke-RestMethod -Uri 'https://www.flatcar.org/releases-json/releases-stable.json' -Headers @{ 'User-Agent' = 'pwsh-profile-azure-images' } -TimeoutSec 30 -ErrorAction Stop
      $releaseDate = [datetimeoffset]::MinValue
      if ($feed.current.channel -ne 'stable' -or -not [datetimeoffset]::TryParse([string]$feed.current.release_date, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$releaseDate)) {
        throw 'Invalid Flatcar stable channel response.'
      }
      $response = @([pscustomobject]@{ cycle = 'stable'; releaseDate = $releaseDate.UtcDateTime.ToString('yyyy-MM-dd'); eol = $false })
    } else {
      $response = Invoke-RestMethod -Uri "https://endoflife.date/api/$Product.json" -Headers @{ 'User-Agent' = 'pwsh-profile-azure-images' } -TimeoutSec 30 -ErrorAction Stop
    }
    $entries = @($response)
    if (-not $entries.Count) { throw 'Empty lifecycle response.' }
    $cycles = @{}
    $normalized = @(foreach ($entry in $entries) {
        if (-not $entry.cycle -or $cycles.ContainsKey([string]$entry.cycle)) { throw 'Missing or duplicate lifecycle cycle.' }
        $cycles[[string]$entry.cycle] = $true
        $parsedDate = [datetime]::MinValue
        if (-not [datetime]::TryParseExact([string]$entry.releaseDate, 'yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$parsedDate)) { throw 'Invalid lifecycle release date.' }
        if ($entry.eol -isnot [bool] -and -not [datetime]::TryParseExact([string]$entry.eol, 'yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$parsedDate)) { throw 'Invalid lifecycle end-of-life date.' }
        [pscustomobject][ordered]@{ Product = $Product; Cycle = [string]$entry.cycle; ReleaseDate = $entry.releaseDate; Eol = $entry.eol }
      })
  } catch {
    throw "Unable to retrieve lifecycle data for '$Product'. No supported-only results can be verified. Use -IncludeUnsupported to bypass lifecycle filtering. $($_.Exception.Message)"
  }
  $script:AzureImageLifecycleCache[$Product] = @{ Entries = $normalized; Expires = [datetime]::UtcNow.AddHours(1) }
  $normalized
}

function Test-AzureImageSupported {
  param([string] $Publisher, [string] $Offer, [string] $Sku, [switch] $Catalog, [datetime] $CurrentDate = [datetime]::UtcNow)

  $reference = Get-AzureImageLifecycleReference $Publisher $Offer $Sku
  if (-not $reference) { return $false }
  $entries = if ($Catalog) { (Get-AzureImagesCatalog).Lifecycles } else { Get-AzureImageLifecycleData -Product $reference.Product }
  $cycle = @($entries | Where-Object { $_.Product -eq $reference.Product -and $_.Cycle -eq $reference.Cycle })
  if ($cycle.Count -ne 1) { return $false }
  $releaseDate = [datetime]::MinValue
  if (-not [datetime]::TryParseExact([string]$cycle[0].ReleaseDate, 'yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$releaseDate) -or $releaseDate.Date -gt $CurrentDate.Date) { return $false }
  $eol = $cycle[0].Eol
  if ($eol -is [bool]) { return -not $eol }
  $endDate = [datetime]::MinValue
  if (-not [datetime]::TryParseExact([string]$eol, 'yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$endDate)) { return $false }
  return $endDate.Date -ge $CurrentDate.Date
}

function Get-AzureImagePlatform {
  param([string] $Architecture, [string] $Generation)
  [pscustomobject]@{
    Architecture = switch ($Architecture) {
      { $_ -in @('x64', 'amd64') } { 'amd64'; break }
      { $_ -in @('arm', 'arm64') } { 'arm64'; break }
      default { 'Unknown' }
    }
    Generation   = switch ($Generation) {
      { $_ -in @('V1', 'Gen1') } { 'Gen1'; break }
      { $_ -in @('V2', 'Gen2') } { 'Gen2'; break }
      default { 'Unknown' }
    }
  }
}

function Get-AzureVmImage {
  <#
  .SYNOPSIS
      Finds Azure Marketplace VM image SKUs available in a region.
  .DESCRIPTION
      Queries Azure CLI using its signed-in account. Returns one object per offer/SKU
      with the unresolved version alias latest. Does not enumerate all image
      versions unless -ListVersions is specified with one exact SKU.
      Catalog searches the bundled snapshot without Azure calls; it is not live availability.
    By default, returns only released OS cycles within normal security support,
    using endoflife.date and the official Flatcar stable feed. Unknown and preview images are excluded.
    Paid extended support is not included. Live lifecycle data is cached for one hour.
  .PARAMETER Location
      Azure region, for example uksouth. Required for live queries, optional for Catalog.
  .PARAMETER OS
      OS preset from the bundled catalogue. Defaults to WindowsServer for live
      queries, or all OS families for Catalog. All queries every configured preset.
      Use tab completion for supported names or Publisher for other vendors.
  .PARAMETER Catalog
      Search the bundled catalogue without authentication. Results have Source=Catalog
      and must be checked live in the target region before deployment.
  .PARAMETER Publisher
      Exact Marketplace publisher, instead of OS. Discovers its offers when Offer is omitted.
  .PARAMETER Offer
      Marketplace offer name or wildcard pattern. Defaults to all offers for Publisher.
  .PARAMETER Sku
      SKU wildcard pattern, or an exact SKU when listing versions.
  .PARAMETER Search
      Case-insensitive literal substring to find in the offer or SKU name.
      Dots and underscores are equivalent, so 22.04 also matches 22_04.
  .PARAMETER Expanded
      Include Ubuntu Pro, CIS, hardened, FIPS and minimal offer/SKU variants.
      Default filtering is name-based, not a licensing or security classification.
  .PARAMETER IncludeUnsupported
      Bypass lifecycle filtering, including end-of-life and unclassified images.
      Does not enable specialised variants; combine with Expanded for those.
      Also bypasses lifecycle HTTP requests. Catalog always uses bundled lifecycle data.
  .PARAMETER Arch
      Filter verified image architecture: amd64 (alias x64) or arm64 (alias arm).
      Live queries fetch image metadata; unknown values do not match a filter.
  .PARAMETER Generation
      Filter verified Hyper-V generation, Gen1 or Gen2. ARM is an architecture,
      not a generation; combine Arch and Generation when needed.
  .PARAMETER IncludeMetadata
      Architecture and generation are fetched by default for each matching live image.
      Adds one image-details request per candidate. Use -IncludeMetadata:$false for
      a quicker name-only lookup; Arch or Generation filters always fetch metadata.
      Warns and skips SKUs whose latest version Azure cannot resolve. Other lookup
      errors still stop discovery, as do failures when listing explicit versions.
  .PARAMETER ListVersions
      Query published versions of one exact SKU instead of returning latest,
      sorted newest first within each offer. Use Publisher and Offer to select
      one Ubuntu release when SKU names are shared across offers.
  .PARAMETER Subscription
      Subscription name or ID. Defaults to the Azure CLI active subscription.
  .EXAMPLE
      Get-AzureVmImage -Location uksouth -OS WindowsServer -Search 2025
  .EXAMPLE
      Get-AzureVmImage -Location uksouth -OS Ubuntu
  .EXAMPLE
      Get-AzureVmImage -Location uksouth -OS Ubuntu -Search 26.04
  .EXAMPLE
      Get-AzureVmImage -Location uksouth -Publisher MicrosoftWindowsServer -Offer WindowsServer -Sku '*2025*'
  .EXAMPLE
      Get-AzureVmImage -Location uksouth -Sku '2025-datacenter-azure-edition' -ListVersions
  #>
  [CmdletBinding(DefaultParameterSetName = 'Preset')]
  [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidDefaultValueSwitchParameter', '', Justification = 'Metadata is intentionally enabled by default; callers can explicitly opt out.')]
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory, Position = 0, ParameterSetName = 'Preset')]
    [Parameter(Mandatory, Position = 0, ParameterSetName = 'Custom')]
    [Parameter(Position = 0, ParameterSetName = 'Catalog')]
    [ValidateNotNullOrEmpty()]
    [string] $Location,

    [Parameter(ParameterSetName = 'Preset')]
    [Parameter(ParameterSetName = 'Catalog')]
    [ValidateNotNullOrEmpty()]
    [string] $OS = 'WindowsServer',

    [Parameter(Mandatory, ParameterSetName = 'Custom')]
    [Parameter(ParameterSetName = 'Catalog')]
    [ValidateNotNullOrEmpty()]
    [string] $Publisher,

    [Parameter(ParameterSetName = 'Custom')]
    [Parameter(ParameterSetName = 'Catalog')]
    [ValidateNotNullOrEmpty()]
    [string] $Offer = '*',

    [ValidateNotNullOrEmpty()]
    [string] $Sku = '*',

    [ValidateNotNullOrEmpty()]
    [string] $Search,

    [switch] $Expanded,

    [switch] $IncludeUnsupported,

    [Alias('Architecture')]
    [ValidateSet('amd64', 'x64', 'arm64', 'arm')]
    [string] $Arch,

    [ValidateSet('Gen1', 'Gen2')]
    [string] $Generation,

    [Parameter(ParameterSetName = 'Preset')]
    [Parameter(ParameterSetName = 'Custom')]
    [switch] $IncludeMetadata = $true,

    [Parameter(Mandatory, ParameterSetName = 'Catalog')]
    [switch] $Catalog,

    [Parameter(ParameterSetName = 'Preset')]
    [Parameter(ParameterSetName = 'Custom')]
    [switch] $ListVersions,

    [Parameter(ParameterSetName = 'Preset')]
    [Parameter(ParameterSetName = 'Custom')]
    [ValidateNotNullOrEmpty()]
    [string] $Subscription
  )

  if ($ListVersions -and [System.Management.Automation.WildcardPattern]::ContainsWildcardCharacters($Sku)) {
    throw 'Use -ListVersions with one exact -Sku (no wildcards).'
  }
  if ($PSCmdlet.ParameterSetName -ne 'Custom') {
    $catalogData = Get-AzureImagesCatalog
    if ($OS -ne 'All' -and $OS -notin $catalogData.Presets.OS) {
      throw "Unknown OS '$OS'. Use OS tab completion, All, or -Publisher for an unlisted vendor."
    }
  }
  if ($PSCmdlet.ParameterSetName -eq 'Preset') {
    $queryParameters = @{}
    foreach ($key in $PSBoundParameters.Keys) {
      if ($key -ne 'OS') { $queryParameters[$key] = $PSBoundParameters[$key] }
    }
    $presets = @($catalogData.Presets | Where-Object { $OS -eq 'All' -or $_.OS -eq $OS })
    if (@($presets.Publisher | Select-Object -Unique).Count -gt 1) {
      $publisherArguments = @('vm', 'image', 'list-publishers', '--location', $Location)
      if ($Subscription) { $publisherArguments += @('--subscription', $Subscription) }
      $publishers = @(Invoke-AzureImagesCli -Arguments $publisherArguments)
      $presets = @($presets | Where-Object { $_.Publisher -in $publishers.name })
    }
    foreach ($preset in $presets) {
      $queryParameters.Publisher = $preset.Publisher
      $queryParameters.Offer = $preset.Offer
      Get-AzureVmImage @queryParameters
    }
    return
  }
  $searchText = if ($Search) { $Search.Replace('_', '.') } else { $null }
  $requestedPlatform = Get-AzureImagePlatform -Architecture $Arch -Generation $Generation
  if ($PSCmdlet.ParameterSetName -eq 'Catalog') {
    if (-not @($catalogData.Images).Count) {
      throw 'The bundled image catalogue has not been populated. Run the catalogue update workflow or omit -Catalog to query Azure live.'
    }
    if (-not $IncludeUnsupported -and -not @($catalogData.Lifecycles).Count) {
      throw 'The bundled catalogue has no lifecycle data. Refresh the catalogue or use -IncludeUnsupported.'
    }
    foreach ($image in $catalogData.Images) {
      if ($PSBoundParameters.ContainsKey('OS') -and $OS -ne 'All' -and $image.OS -ne $OS) { continue }
      if ($Location -and $image.Location -ne $Location) { continue }
      if ($Publisher -and $image.Publisher -ne $Publisher) { continue }
      if ($image.Offer -notlike $Offer -or $image.Sku -notlike $Sku) { continue }
      if (-not $Expanded -and -not (Test-AzureImageStandard $image.Publisher $image.Offer $image.Sku)) { continue }
      $platform = Get-AzureImagePlatform -Architecture $image.Architecture -Generation $image.Generation
      if ($Arch -and $platform.Architecture -ne $requestedPlatform.Architecture) { continue }
      if ($Generation -and $platform.Generation -ne $requestedPlatform.Generation) { continue }
      $searchable = '{0}:{1}:{2}:{3}' -f $image.OS, $image.Publisher, $image.Offer, $image.Sku
      if ($searchText -and $searchable.Replace('_', '.').IndexOf($searchText, [StringComparison]::OrdinalIgnoreCase) -lt 0) { continue }
      if (-not $IncludeUnsupported -and -not (Test-AzureImageSupported $image.Publisher $image.Offer $image.Sku -Catalog)) { continue }
      $result = $image | Select-Object Location, Publisher, Offer, Sku, Version, Urn, OS,
      @{ Name = 'Architecture'; Expression = { $platform.Architecture } },
      @{ Name = 'Generation'; Expression = { $platform.Generation } },
      @{ Name = 'Source'; Expression = { 'Catalog' } }
      $result.PSObject.TypeNames.Insert(0, 'PwshProfile.AzureVmImage')
      $result
    }
    return
  }

  $scopeArguments = @('--location', $Location, '--publisher', $Publisher)
  if ($PSBoundParameters.ContainsKey('Subscription')) {
    $scopeArguments += @('--subscription', $Subscription)
  }
  Write-Progress -Activity 'Get-AzureVmImage' -Status "Querying images in '$Location'..."
  try {
    $offers = @($Offer)
    if ([System.Management.Automation.WildcardPattern]::ContainsWildcardCharacters($Offer)) {
      $offers = @(Invoke-AzureImagesCli -Arguments (@('vm', 'image', 'list-offers') + $scopeArguments) |
        Where-Object { $_.name -like $Offer } |
        Select-Object -ExpandProperty name | Sort-Object -Unique)
    }
    foreach ($imageOffer in $offers) {
      if (-not $Expanded -and -not (Test-AzureImageStandard $Publisher $imageOffer '')) { continue }
      Write-Progress -Activity 'Get-AzureVmImage' -Status "Querying '$imageOffer' in '$Location'..."
      $arguments = @('vm', 'image', 'list-skus') + $scopeArguments + @('--offer', $imageOffer)
      if ($ListVersions) {
        $arguments[2] = 'list'
        $arguments += @('--sku', $Sku, '--all')
      }
      $images = @(Invoke-AzureImagesCli -Arguments $arguments)
      if ($ListVersions) {
        $images = @($images | Where-Object {
            $_.publisher -eq $Publisher -and $_.offer -eq $imageOffer -and $_.sku -eq $Sku
          } | Sort-Object { [version]$_.version } -Descending)
      } else {
        $images = @($images | Sort-Object name)
      }

      foreach ($image in $images) {
        $imageSku = if ($ListVersions) { [string]$image.sku } else { [string]$image.name }
        if (-not $imageSku) { throw 'Azure CLI returned an image without a SKU name.' }
        if ($imageSku -notlike $Sku) { continue }
        if (-not $Expanded -and -not (Test-AzureImageStandard $Publisher $imageOffer $imageSku)) { continue }
        if ($searchText -and
          $imageSku.Replace('_', '.').IndexOf($searchText, [StringComparison]::OrdinalIgnoreCase) -lt 0 -and
          $imageOffer.Replace('_', '.').IndexOf($searchText, [StringComparison]::OrdinalIgnoreCase) -lt 0) { continue }
        if (-not $IncludeUnsupported -and -not (Test-AzureImageSupported $Publisher $imageOffer $imageSku)) { continue }
        $imageVersion = if ($ListVersions) { [string]$image.version } else { 'latest' }
        $urn = '{0}:{1}:{2}:{3}' -f $Publisher, $imageOffer, $imageSku, $imageVersion
        $platform = Get-AzureImagePlatform
        if ($IncludeMetadata -or $Arch -or $Generation) {
          $metadataArguments = @('vm', 'image', 'show', '--location', $Location, '--urn', $urn, '--query', '[@]')
          if ($Subscription) { $metadataArguments += @('--subscription', $Subscription) }
          try {
            $metadata = @(Invoke-AzureImagesCli -Arguments $metadataArguments)
          } catch {
            $unresolvedMessage = "ERROR: Can't resolve the version of '{0}:{1}:{2}'" -f $Publisher, $imageOffer, $imageSku
            if (-not $ListVersions -and $_.Exception.Data['AzureCliExitCode'] -and $_.Exception.Message.Contains($unresolvedMessage)) {
              Write-Warning "Skipping '$urn' in '$Location': Azure cannot resolve its latest image version."
              continue
            }
            throw
          }
          if ($metadata.Count -ne 1 -or $null -eq $metadata[0]) { throw "Azure returned no unique metadata for '$urn'." }
          $platform = Get-AzureImagePlatform -Architecture $metadata[0].architecture -Generation $metadata[0].hyperVGeneration
        }
        if ($Arch -and $platform.Architecture -ne $requestedPlatform.Architecture) { continue }
        if ($Generation -and $platform.Generation -ne $requestedPlatform.Generation) { continue }
        $result = [pscustomobject][ordered]@{
          PSTypeName   = 'PwshProfile.AzureVmImage'
          Location     = $Location
          Publisher    = $Publisher
          Offer        = $imageOffer
          Sku          = $imageSku
          Version      = $imageVersion
          Urn          = $urn
          Architecture = $platform.Architecture
          Generation   = $platform.Generation
          Source       = 'Live'
        }
        $result
      }
    }
  } finally {
    Write-Progress -Activity 'Get-AzureVmImage' -Completed
  }
}

function ConvertTo-AzureVmImageBicep {
  <#
  .SYNOPSIS
      Formats an image object as a Bicep imageReference property.
  .DESCRIPTION
      Accepts selected Get-AzureVmImage results. Does not resolve latest or
      validate VM compatibility. Marketplace purchase plans and terms, when
      required, must be handled separately.
  .PARAMETER InputObject
      An object with Publisher, Offer, Sku and Version properties.
  .EXAMPLE
      Get-AzureVmImage -Location uksouth -Sku '2025-datacenter-azure-edition' | ConvertTo-AzureVmImageBicep
  #>
  [CmdletBinding()]
  [OutputType([string])]
  param (
    [Parameter(Mandatory, ValueFromPipeline)]
    [ValidateNotNull()]
    [psobject] $InputObject
  )
  process {
    foreach ($property in @('Publisher', 'Offer', 'Sku', 'Version')) {
      if ([string]$InputObject.$property -notmatch '\A[a-zA-Z0-9._-]+\z') {
        throw "Image $property must be a non-empty Marketplace identifier containing only letters, digits, dots, underscores or hyphens."
      }
    }
    "imageReference: {`n  publisher: '$($InputObject.Publisher)'`n  offer: '$($InputObject.Offer)'`n  sku: '$($InputObject.Sku)'`n  version: '$($InputObject.Version)'`n}"
  }
}

Register-ArgumentCompleter -CommandName Get-AzureVmImage -ParameterName Location -ScriptBlock {
  param($commandName, $parameterName, $wordToComplete, $commandAst, $fakeBoundParameters)
  $catalogData = Get-AzureImagesCatalog
  @($catalogData.AvailableLocations + $catalogData.Locations | Sort-Object -Unique) |
  Where-Object { $_ -like "$wordToComplete*" } |
  ForEach-Object { [System.Management.Automation.CompletionResult]::new($_, $_, 'ParameterValue', $_) }
}

Register-ArgumentCompleter -CommandName Get-AzureVmImage -ParameterName OS -ScriptBlock {
  param($commandName, $parameterName, $wordToComplete, $commandAst, $fakeBoundParameters)
  @(@('All') + @((Get-AzureImagesCatalog).Presets.OS) | Sort-Object -Unique) |
  Where-Object { $_ -like "$wordToComplete*" } |
  ForEach-Object { [System.Management.Automation.CompletionResult]::new($_, $_, 'ParameterValue', $_) }
}

Export-ModuleMember -Function Get-AzureVmImage, ConvertTo-AzureVmImageBicep
