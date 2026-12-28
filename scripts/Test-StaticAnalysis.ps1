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
    'PSAvoidDefaultValueSwitchParameter'
    'PSAvoidDefaultValueForMandatoryParameter'
    'PSAvoidUsingDeprecatedManifestFields'
    'PSAvoidUsingComputerNameHardcoded'
    'PSMisleadingBacktick'
    'PSMissingModuleManifestField'
    'PSPossibleIncorrectComparisonWithNull'
    'PSPossibleIncorrectUsageOfAssignmentOperator'
    'PSPossibleIncorrectUsageOfRedirectionOperator'
    'PSReservedParams'
)

$findings = foreach ($folder in 'src', 'scripts', 'tests') {
    Invoke-ScriptAnalyzer -Path (Join-Path $root $folder) -Recurse -IncludeRule $rules
}
if ($findings) {
    foreach ($finding in $findings) {
        Write-Warning "$($finding.ScriptPath):$($finding.Line): $($finding.RuleName): $($finding.Message)"
    }
    throw 'PowerShell static analysis failed.'
}

# Local variables use camelCase. Parameters, $script:/$global: state and
# PowerShell's own preference variables keep their PascalCase names.
$builtInVariables = @(
    'ConfirmPreference', 'DebugPreference', 'ErrorActionPreference', 'InformationPreference', 'LASTEXITCODE',
    'OutputEncoding', 'PROFILE', 'ProgressPreference', 'PSDefaultParameterValues', 'PSNativeCommandUseErrorActionPreference',
    'VerbosePreference', 'WarningPreference', 'WhatIfPreference'
)
$namingFindings = foreach ($file in Get-ChildItem -Path (Join-Path $root 'src'), (Join-Path $root 'scripts'), (Join-Path $root 'tests') -Recurse -Include '*.ps1', '*.psm1') {
    $ast = [Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$null, [ref]$null)
    $parameterNames = @($ast.FindAll({ param($node) $node -is [Management.Automation.Language.ParameterAst] }, $true) |
        ForEach-Object { $_.Name.VariablePath.UserPath })
    $declarations = $ast.FindAll({
            param($node)
            $node -is [Management.Automation.Language.AssignmentStatementAst] -or
            $node -is [Management.Automation.Language.ForEachStatementAst]
        }, $true)
    foreach ($declaration in $declarations) {
        $target = if ($declaration -is [Management.Automation.Language.ForEachStatementAst]) { $declaration.Variable } else { $declaration.Left }
        $variable = $target.Find({ param($node) $node -is [Management.Automation.Language.VariableExpressionAst] }, $true)
        if (-not $variable) { continue }
        $name = $variable.VariablePath.UserPath
        if ($name -match ':' -or $name -eq 'null' -or $name -in $builtInVariables -or $name -in $parameterNames) { continue }
        if ($name -cnotmatch '^[a-z][a-zA-Z0-9]*$') {
            "$($file.FullName):$($variable.Extent.StartLineNumber): `$$name is not camelCase."
        }
    }
}
if ($namingFindings) {
    $namingFindings | Sort-Object -Unique | ForEach-Object { Write-Warning $_ }
    throw 'PowerShell variable naming check failed.'
}
Write-Host "PASS: PowerShell static analysis ($($rules.Count) rules) and camelCase local variables."
