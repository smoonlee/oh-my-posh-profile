#requires -Version 7.0
using namespace System.Management.Automation.Language

$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
$commands = @{}
$issues = [Collections.Generic.List[string]]::new()

function Read-SourceAst($path) {
    $parseErrors = $null
    $ast = [Parser]::ParseFile($path, [ref]$null, [ref]$parseErrors)
    if ($parseErrors) { throw "$path`: $parseErrors" }
    return $ast
}

function Get-ParameterNames($paramBlock) {
    foreach ($parameter in $paramBlock.Parameters) {
        $parameter.Name.VariablePath.UserPath
        foreach ($attribute in $parameter.Attributes) {
            if ($attribute.TypeName.Name -eq 'Alias') {
                foreach ($alias in $attribute.PositionalArguments) { $alias.Value }
            }
        }
    }
    if ($paramBlock.Attributes.TypeName.Name -contains 'CmdletBinding') {
        [System.Management.Automation.PSCmdlet]::CommonParameters
        if ($paramBlock.Attributes.NamedArguments.ArgumentName -contains 'SupportsShouldProcess') {
            'WhatIf'
            'Confirm'
        }
    }
}

# Never import the profile or execute examples. Module manifests define the public surface.
$profileAst = Read-SourceAst (Join-Path $root 'src\profile\Microsoft.PowerShell_profile.ps1')
foreach ($fn in $profileAst.FindAll({ param($n) $n -is [FunctionDefinitionAst] }, $true)) {
    if ($fn.Name -match '^global:(.+)$') {
        $commands[$Matches[1]] = @(Get-ParameterNames $fn.Body.ParamBlock)
    }
}
foreach ($file in Get-ChildItem (Join-Path $root 'src\modules') -Recurse -Filter '*.psd1') {
    $manifest = Import-PowerShellDataFile -LiteralPath $file.FullName
    $moduleAst = Read-SourceAst (Join-Path $file.DirectoryName $manifest.RootModule)
    $functions = $moduleAst.FindAll({ param($n) $n -is [FunctionDefinitionAst] }, $false)
    foreach ($name in $manifest.FunctionsToExport) {
        $fn = $functions | Where-Object Name -EQ $name
        if (-not $fn) { throw "$($file.Name): no function definition for $name" }
        $commands[$name] = @(Get-ParameterNames $fn.Body.ParamBlock)
    }
}
$installer = 'Invoke-PwshProfileSetup.ps1'
$commands[$installer] = @(Get-ParameterNames (Read-SourceAst (Join-Path $root "src\$installer")).ParamBlock)
$commands["src\$installer"] = $commands[$installer]
foreach ($scriptFile in Get-ChildItem -Path $PSScriptRoot -Filter '*.ps1' -File) {
    $commands["scripts\$($scriptFile.Name)"] = @(Get-ParameterNames (Read-SourceAst $scriptFile.FullName).ParamBlock)
}
$publicParameters = $commands.Values.ForEach({ $_ })

# Ignore external cmdlets, but don't silently accept misspelled project commands.
$externalCommands = (Get-Command -CommandType Cmdlet -Module Microsoft.PowerShell.*).Name
$externalCommands += 'Set-PoshContext'

function Test-Example($text, $lineOffset) {
    $parseErrors = $null
    $example = [Parser]::ParseInput($text, [ref]$null, [ref]$parseErrors)
    foreach ($errorRecord in $parseErrors) {
        $issues.Add("$($doc.Name):$($lineOffset + $errorRecord.Extent.StartLineNumber): $($errorRecord.Message)")
    }
    foreach ($call in $example.FindAll({ param($n) $n -is [CommandAst] }, $true)) {
        $name = $call.GetCommandName()
        if ($call.CommandElements[0].Extent.Text -eq '$setup') { $name = $installer }
        if (-not $name) { continue }
        $location = "$($doc.Name):$($lineOffset + $call.Extent.StartLineNumber)"
        if ($name -match '\.ps1$') {
            $name = $name.Replace('/', '\') -replace '^\.\\', ''
        } elseif ($name -notmatch '^[a-z]+-[a-z]\w*$' -or $name -in $externalCommands) { continue }
        if (-not $commands.ContainsKey($name)) {
            $issues.Add("$location unknown command $name")
            continue
        }
        foreach ($element in $call.CommandElements) {
            if ($element -is [CommandParameterAst] -and $element.ParameterName -notin $commands[$name]) {
                $issues.Add("$location unknown parameter -$($element.ParameterName) on $name")
            }
        }
    }
}

$documents = @{}
$headings = @{}
$files = Get-ChildItem -Path $root -Filter '*.md' -File
$files += Get-ChildItem -Path "$root\docs", "$root\src" -Filter '*.md' -File -Recurse
foreach ($file in $files) {
    $tokens = (ConvertFrom-Markdown -LiteralPath $file.FullName).Tokens
    $nodes = @([Markdig.Syntax.MarkdownObjectExtensions]::Descendants($tokens))
    $documents[$file.FullName] = $nodes
    $headings[$file.FullName] = foreach ($node in $nodes) {
        if ($node -is [Markdig.Syntax.HeadingBlock]) {
            [Markdig.Renderers.Html.HtmlAttributesExtensions]::GetAttributes($node).Id
        }
    }
}
foreach ($path in $documents.Keys) {
    $doc = Get-Item -LiteralPath $path
    foreach ($node in $documents[$path]) {
        if ($node -is [Markdig.Syntax.Inlines.LinkInline]) {
            if ($node.Url -match '^(?:[a-z][a-z0-9+.-]*:|//)') { continue }
            $relative, $fragment = $node.Url -split '#', 2
            $relative = [Uri]::UnescapeDataString(($relative -split '\?')[0])
            $target = if (-not $relative) { $path } else {
                $base = if ($relative.StartsWith('/')) { $root } else { $doc.DirectoryName }
                [IO.Path]::GetFullPath((Join-Path $base $relative))
            }
            if ([IO.Path]::GetRelativePath($root, $target) -match '^\.\.([\\/]|$)' -or
                -not (Test-Path -LiteralPath $target) -or
                ($fragment -and $target -like '*.md' -and [Uri]::UnescapeDataString($fragment) -notin $headings[$target])) {
                $issues.Add("$($doc.Name):$($node.Line + 1): broken link $($node.Url)")
            }
        }
        # Historical release notes and reviews are not current command references.
        if ($doc.Name -like '*review.md' -or $doc.Name -eq 'CHANGELOG.md') { continue }
        if ($node -is [Markdig.Syntax.FencedCodeBlock] -and $node.Info -in 'powershell', 'pwsh', 'ps1') {
            Test-Example $node.Lines.ToString() ($node.Line + 1)
        } elseif ($node -is [Markdig.Syntax.Inlines.CodeInline]) {
            if ($node.Content -match '^(?:[a-z]+-[a-z]\w*|(?:\.[\\/])?(?:src|scripts)[\\/][\w.-]+\.ps1|&\s+\$setup)(\s|$)') {
                # Inline usage strings may use <placeholder> instead of executable values.
                Test-Example ($node.Content -replace '<[\w.-]+>', 'placeholder') $node.Line
            } elseif ($node.Content -match '^-[a-z]') {
                foreach ($option in [regex]::Matches($node.Content, '(?:^|\s)-([a-zA-Z]\w*)')) {
                    if ($option.Groups[1].Value -notin $publicParameters) {
                        $issues.Add("$($doc.Name):$($node.Line + 1): unknown parameter $($option.Value.Trim())")
                    }
                }
            }
        }
    }
}
if ($issues.Count) { throw ($issues -join "`n") }
Write-Host "PASS: checked local links and PowerShell examples in $($documents.Count) Markdown files."
