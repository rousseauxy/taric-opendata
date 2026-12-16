# Downloads US Harmonized Tariff Schedule (HTS) from USITC.
# Source: https://hts.usitc.gov/
# Uses /reststop/currentRelease for revision-based change detection (~10 revisions/year).
# Downloads the full HTS (chapters 01-99) as both JSON and CSV in a single API call each.
#
# In GitHub Actions, pre-populate hts-version.json from the prior release before calling
# this script so the revision check works without a checkout of previous downloads.
param(
    [string]$OutputFolder = "downloads/us",
    [string[]]$SkipFiles  = @(),
    [switch]$Force
)

$ErrorActionPreference = "Stop"
Import-Module (Join-Path $PSScriptRoot 'lib/Http.psm1') -Force

$OutputFolder = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputFolder)
New-Item -ItemType Directory -Force -Path $OutputFolder | Out-Null

$BaseUrl = "https://hts.usitc.gov/reststop"
# Akamai in front of hts.usitc.gov refuses a browser-looking user agent from a client that is
# not a browser (HTTP 403 "Access Denied", from GitHub runners since 2026-12-13, and from OCI),
# and also wget, PowerShell's own and custom ones; curl's is let through. Measured from OCI on
# 2026-12-16: curl/8.5.0 and python-requests 200, the old truncated Mozilla string 403.
$UA      = "curl/8.5.0"

# ─── Check current revision ───────────────────────────────────────────────────

$rel = (Invoke-WithRetry -What "HTS currentRelease" -Action {
    Invoke-WebRequest -Uri "$BaseUrl/currentRelease" -UserAgent $UA -UseBasicParsing -TimeoutSec 30
}).Content |
    ConvertFrom-Json
$release = $rel.name    # e.g. "2026HTSRev10"
Write-Host "Current HTS release: $release ($($rel.title))"

$versionFile = Join-Path $OutputFolder "hts-version.json"
if (-not $Force -and (Test-Path $versionFile)) {
    $stored = (Get-Content $versionFile -Raw | ConvertFrom-Json).name
    if ($stored -eq $release) {
        Write-Host "Already at latest release ($release) — nothing to download."
        exit 0
    }
    Write-Host "Revision changed: $stored → $release"
}

# ─── Download full HTS ───────────────────────────────────────────────────────

$jsonFile = Join-Path $OutputFolder "hts-us.json"
$csvFile  = Join-Path $OutputFolder "hts-us.csv"

Write-Host "Downloading JSON (all chapters 01-99)..."
Invoke-Download -Uri "$BaseUrl/exportList?from=0101&to=9999.99.99.99&format=JSON&styles=false" `
    -OutFile $jsonFile -UserAgent $UA -TimeoutSec 180 -What "HTS JSON"
Write-Host "  → $([math]::Round((Get-Item $jsonFile).Length / 1MB, 1)) MB"

Write-Host "Downloading CSV (all chapters 01-99)..."
Invoke-Download -Uri "$BaseUrl/exportList?from=0101&to=9999.99.99.99&format=CSV&styles=false" `
    -OutFile $csvFile -UserAgent $UA -TimeoutSec 180 -What "HTS CSV"
Write-Host "  → $([math]::Round((Get-Item $csvFile).Length / 1MB, 1)) MB"

# Write version marker (used as change-detection sentinel on next run)
$rel | ConvertTo-Json | Set-Content $versionFile -NoNewline

Write-Host ""
Write-Host "Downloaded: $release"
