# Common Azure regions for AKS; shared by -ListRegions and the -Location tab completer.
$script:AksCommonRegions = @(
  'eastus', 'eastus2', 'westus', 'westus2', 'westus3',
  'canadacentral', 'canadaeast',
  'northeurope', 'westeurope', 'francecentral', 'germanynorth', 'germanywestcentral', 'switzerlandnorth', 'switzerlandwest', 'uksouth', 'ukwest',
  'japaneast', 'japanwest', 'koreacentral', 'koreasouth',
  'southeastasia', 'australiaeast', 'australiasoutheast', 'newzealandnorth',
  'southcentralus', 'southindia', 'centralindia', 'northindia',
  'brazilsouth', 'brazilsoutheast',
  'norwaywest', 'norwayeast',
  'uaenorth', 'qatarcentral',
  'southafricanorth', 'southafricawest'
) | Sort-Object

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

function Get-AksVersion {
  <#
  .SYNOPSIS
      Gets Kubernetes versions currently available for Azure Kubernetes Service in a region.

  .DESCRIPTION
      Uses Azure CLI to return structured version information from
      `az aks get-versions`. Preview versions are excluded by default. Use
      -IncludePreview to include them. Use -OpenReleaseTracker to open the AKS
      release tracker instead of querying Azure CLI.

  .PARAMETER Location
      Azure region name, such as eastus or australiaeast.

  .PARAMETER Subscription
      Azure subscription name or ID used for this query. When omitted, Azure CLI
      uses its active subscription.

  .PARAMETER IncludePreview
      Include Kubernetes versions marked as preview by AKS.

  .PARAMETER OpenReleaseTracker
      Open the AKS Kubernetes version release tracker in the default browser.

  .PARAMETER ListRegions
      List commonly available Azure regions for AKS.

  .EXAMPLE
      Get-AksVersion -Location eastus

  .EXAMPLE
      Get-AksVersion -Location australiaeast -IncludePreview

  .EXAMPLE
      Get-AksVersion -OpenReleaseTracker

  .EXAMPLE
      Get-AksVersion -ListRegions
  #>
  [CmdletBinding(DefaultParameterSetName = 'Versions')]
  [OutputType([pscustomobject])]
  param (
    [Parameter(Mandatory, Position = 0, ParameterSetName = 'Versions')]
    [ValidateNotNullOrEmpty()]
    [string] $Location,

    [Parameter(ParameterSetName = 'Versions')]
    [ValidateNotNullOrEmpty()]
    [string] $Subscription,

    [Parameter(ParameterSetName = 'Versions')]
    [switch] $IncludePreview,

    [Parameter(Mandatory, ParameterSetName = 'ReleaseTracker')]
    [switch] $OpenReleaseTracker,

    [Parameter(Mandatory, ParameterSetName = 'ListRegions')]
    [switch] $ListRegions
  )

  if ($ListRegions) {
    return $script:AksCommonRegions
  }

  if ($OpenReleaseTracker) {
    try {
      Start-Process 'https://releases.aks.azure.com/KubernetesVersions' -ErrorAction Stop
    }
    catch {
      Write-Warning "Could not open the AKS release tracker. $($_.Exception.Message)"
    }
    return
  }

  $azCommand = Get-Command -Name az -ErrorAction Ignore
  if (-not $azCommand) {
    throw 'Azure CLI (az) was not found. Install Azure CLI, sign in with az login, then run the command again.'
  }

  $arguments = @(
    'aks', 'get-versions',
    '--location', $Location,
    '--output', 'json',
    '--only-show-errors'
  )
  if ($PSBoundParameters.ContainsKey('Subscription')) {
    $arguments += @('--subscription', $Subscription)
  }

  Write-Progress -Activity 'Get-AksVersion' -Status "Querying Azure CLI for '$Location'..."
  try {
    $response = Invoke-AzureCliProcess $azCommand $arguments
    $output = $response.Output
  }
  finally {
    Write-Progress -Activity 'Get-AksVersion' -Completed
  }
  if ($response.ExitCode -ne 0) {
    $details = ($output | Out-String).Trim()
    if (-not $details) {
      $details = 'Azure CLI did not return an error message.'
    }
    throw "Could not retrieve AKS versions for '$Location'. $details"
  }

  try {
    $result = ($output | Out-String) | ConvertFrom-Json -ErrorAction Stop
  }
  catch {
    throw "Azure CLI returned invalid JSON for AKS versions in '$Location'. $($_.Exception.Message)"
  }

  $invalidResponse = "Azure CLI returned an invalid AKS version response for '$Location'."
  if ($result -isnot [pscustomobject]) { throw $invalidResponse }
  $orchestratorsProperty = $result.PSObject.Properties['orchestrators']
  if ($orchestratorsProperty) {
    if ($orchestratorsProperty.Value -isnot [array]) { throw $invalidResponse }
    # Older az CLI versions return a flat orchestrators array with per-patch metadata.
    foreach ($version in @($orchestratorsProperty.Value)) {
      if ($null -eq $version -or [string]$version.orchestratorVersion -notmatch '\A\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?(?:\+[0-9A-Za-z.-]+)?\z') {
        throw $invalidResponse
      }
      $isPreview = [bool]$version.isPreview
      if ($isPreview -and -not $IncludePreview) {
        continue
      }

      [pscustomobject][ordered]@{
        Location = $Location
        KubernetesVersion = [string]$version.orchestratorVersion
        IsDefault = [bool]$version.default
        IsPreview = $isPreview
      }
    }
    return
  }

  $valuesProperty = $result.PSObject.Properties['values']
  if (-not $valuesProperty -or $valuesProperty.Value -isnot [array]) {
    throw $invalidResponse
  }
  # Current az CLI versions group patch versions under each minor version entry.
  foreach ($minorVersion in @($valuesProperty.Value)) {
    if ($minorVersion -isnot [pscustomobject]) { throw $invalidResponse }
    $patchVersionsProperty = $minorVersion.PSObject.Properties['patchVersions']
    if (-not $patchVersionsProperty -or $patchVersionsProperty.Value -isnot [pscustomobject]) {
      throw $invalidResponse
    }
    $isPreview = [bool]$minorVersion.isPreview
    if ($isPreview -and -not $IncludePreview) {
      continue
    }
    $isDefault = [bool]$minorVersion.isDefault

    $patchVersions = @($patchVersionsProperty.Value.PSObject.Properties | ForEach-Object { $_.Name })
    foreach ($patchVersion in $patchVersions) {
      if ($patchVersion -notmatch '\A\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?(?:\+[0-9A-Za-z.-]+)?\z') {
        throw $invalidResponse
      }
      [pscustomobject][ordered]@{
        Location = $Location
        KubernetesVersion = $patchVersion
        IsDefault = $isDefault
        IsPreview = $isPreview
      }
    }
  }
}

Register-ArgumentCompleter -CommandName Get-AksVersion -ParameterName Location -ScriptBlock {
  param($commandName, $parameterName, $wordToComplete, $commandAst, $fakeBoundParameters)
  $script:AksCommonRegions |
    Where-Object { $_ -like "$wordToComplete*" } |
    ForEach-Object { [System.Management.Automation.CompletionResult]::new($_, $_, 'ParameterValue', $_) }
}

Export-ModuleMember -Function Get-AksVersion
