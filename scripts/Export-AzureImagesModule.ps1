[CmdletBinding()]
param (
    [Parameter(Mandatory)] [string] $SourcePath,
    [Parameter(Mandatory)] [string] $CatalogPath,
    [Parameter(Mandatory)] [string] $Destination
)

$ErrorActionPreference = 'Stop'
$source = (Resolve-Path -LiteralPath $SourcePath).ProviderPath
$catalog = (Resolve-Path -LiteralPath $CatalogPath).ProviderPath
$outputPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Destination)
if ($outputPath -in @($source, $catalog)) { throw 'Destination must be a separate staged file.' }

$scriptText = [IO.File]::ReadAllText($source)
$loader = [regex]'(?m)^(?<indent>[ \t]*)\$script:AzureImagesCatalog = Get-Content [^\r\n]+'
if ($loader.Matches($scriptText).Count -ne 1) { throw 'Expected exactly one Azure image catalogue loader.' }
$json = [IO.File]::ReadAllText($catalog).Trim()
$data = ConvertFrom-Json -InputObject $json
if ($data.SchemaVersion -ne 1 -or $data.Cloud -ne 'AzureCloud' -or
    $data.Locations -isnot [array] -or -not $data.Locations.Count -or
    $data.AvailableLocations -isnot [array] -or -not $data.AvailableLocations.Count -or
    $data.Presets -isnot [array] -or -not $data.Presets.Count -or
    $data.Images -isnot [array] -or -not $data.Images.Count -or
    $data.Lifecycles -isnot [array] -or -not $data.Lifecycles.Count) {
    throw 'Expected a populated schemaVersion 1 public Azure image catalogue.'
}

# Escape literal quotes so catalogue text cannot terminate the PowerShell string.
$literal = [Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent($json)
$assignment = "`$script:AzureImagesCatalog = '$literal' | ConvertFrom-Json -ErrorAction Stop"
$staged = $loader.Replace($scriptText, [Text.RegularExpressions.MatchEvaluator] { param($match) $match.Groups['indent'].Value + $assignment })
$tokens = $null
$parseErrors = $null
$null = [Management.Automation.Language.Parser]::ParseInput($staged, [ref]$tokens, [ref]$parseErrors)
if ($parseErrors.Count) { throw ($parseErrors.Message -join '; ') }
[IO.File]::WriteAllText($outputPath, $staged, [Text.UTF8Encoding]::new($true))
