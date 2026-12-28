#requires -Version 7.0
#requires -Modules @{ ModuleName = 'PSScriptAnalyzer'; RequiredVersion = '1.24.0' }

$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent

# Focus on correctness and unsafe defaults, not legacy formatting or profile conventions.
$rules = @(
    'PSAvoidUsingAllowUnencryptedAuthentication'
    'PSAvoidUsingBrokenHashAlgorithms'
    'PSAvoidUsingConvertToSecureStringWithPlainText'
    'PSAvoidUsingUsernameAndPasswordParams'
    'PSMisleadingBacktick'
    'PSMissingModuleManifestField'
    'PSPossibleIncorrectComparisonWithNull'
    'PSPossibleIncorrectUsageOfAssignmentOperator'
    'PSPossibleIncorrectUsageOfRedirectionOperator'
    'PSReservedParams'
)

$findings = foreach ($folder in 'src', 'scripts') {
    Invoke-ScriptAnalyzer -Path (Join-Path $root $folder) -Recurse -IncludeRule $rules
}
if ($findings) {
    foreach ($finding in $findings) {
        Write-Warning "$($finding.ScriptPath):$($finding.Line): $($finding.RuleName): $($finding.Message)"
    }
    throw 'PowerShell static analysis failed.'
}
Write-Host "PASS: PowerShell static analysis ($($rules.Count) rules)."
