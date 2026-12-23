# Sync clean source files from the sibling Argus workspace into this repository folder.
# Uses relative paths only so no machine-specific paths are stored.

$ErrorActionPreference = "Stop"

$repoRoot = Resolve-Path (Join-Path $PSScriptRoot "..")
$sourceRoot = Join-Path (Split-Path -Parent $repoRoot) "Argus"

$pcSrc = Join-Path $sourceRoot "Argus"
$iosSrc = Join-Path $sourceRoot "Argus-iOS"

if (-not (Test-Path $pcSrc)) {
    throw "Source folder not found: $pcSrc"
}
if (-not (Test-Path $iosSrc)) {
    throw "Source folder not found: $iosSrc"
}

$pcDst = Join-Path $repoRoot "Argus"
$iosDst = Join-Path $repoRoot "Argus-iOS"

Write-Host "Syncing PC source: $pcSrc -> $pcDst"
robocopy $pcSrc $pcDst /MIR /XD ".git" "target" "node_modules" /NFL /NDL /NJH /NJS /NC /NS /NP
$rc1 = $LASTEXITCODE
if ($rc1 -ge 8) {
    throw "robocopy failed for Argus (exit code: $rc1)"
}

Write-Host "Syncing iOS source: $iosSrc -> $iosDst"
robocopy $iosSrc $iosDst /MIR /XD ".build" ".bsp" "xtool" /XF "GEMINI.md" /NFL /NDL /NJH /NJS /NC /NS /NP
$rc2 = $LASTEXITCODE
if ($rc2 -ge 8) {
    throw "robocopy failed for Argus-iOS (exit code: $rc2)"
}

Copy-Item -Path (Join-Path $pcSrc "LICENSE") -Destination (Join-Path $repoRoot "LICENSE") -Force

Write-Host "Sync complete (Argus=$rc1, Argus-iOS=$rc2)."
