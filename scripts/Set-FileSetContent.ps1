#requires -Version 5.1
<#
.SYNOPSIS
    Writes several text files as one unit.
.DESCRIPTION
    Stages every new file first, then swaps them into place. If any write fails,
    files already replaced are restored so that callers never leave a partial update.
.PARAMETER Files
    Ordered map of destination path to new content. Unchanged files are skipped.
#>
[CmdletBinding()]
param (
  [Parameter(Mandatory)]
  [System.Collections.IDictionary] $Files
)

$ErrorActionPreference = 'Stop'
$utf8 = [Text.UTF8Encoding]::new($false)
$id = [guid]::NewGuid().ToString('N')
$staged = [Collections.Generic.List[object]]::new()
$replaced = [Collections.Generic.List[object]]::new()
$keepBackups = $false
try {
  foreach ($entry in $Files.GetEnumerator()) {
    $path = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($entry.Key)
    $exists = [IO.File]::Exists($path)
    if ($exists -and [IO.File]::ReadAllText($path) -ceq $entry.Value) { continue }
    $item = [pscustomobject]@{ Path = $path; Temporary = "$path.$id.tmp"; Backup = "$path.$id.bak"; Existed = $exists }
    $staged.Add($item)
    [IO.File]::WriteAllText($item.Temporary, $entry.Value, $utf8)
  }
  foreach ($item in $staged) {
    if ($item.Existed) { [IO.File]::Replace($item.Temporary, $item.Path, $item.Backup) }
    else { [IO.File]::Move($item.Temporary, $item.Path) }
    $replaced.Add($item)
  }
} catch {
  foreach ($item in $replaced) {
    try {
      if ($item.Existed) { [IO.File]::Copy($item.Backup, $item.Path, $true) }
      else { [IO.File]::Delete($item.Path) }
    } catch {
      $keepBackups = $true
      Write-Warning "Could not restore '$($item.Path)'. Its backup is '$($item.Backup)'."
    }
  }
  throw
} finally {
  foreach ($item in $staged) {
    Remove-Item -LiteralPath $item.Temporary -Force -ErrorAction Ignore
    if (-not $keepBackups) { Remove-Item -LiteralPath $item.Backup -Force -ErrorAction Ignore }
  }
}
