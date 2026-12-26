# Downloads EU TARIC data from two sources:
#   Monthly XLSX extractions from CIRCABC (European Commission DG TAXUD).
#     Source: https://circabc.europa.eu/ui/group/0e5f18c2-4b2f-42e9-aed4-dfe50ae1263b/library/64db9d0f-e7c9-4084-afe9-f47e70e53c10
#     Access: CIRCABC's own REST API with ?guest=true (public content, no login required).
#   Daily delta (update) ZIPs from the EC DDS2 TARIC portal.
#     Source: https://ec.europa.eu/taxation_customs/dds2/taric/daily_publications.jsp?Lang=en
#     Rolling ~6-week window; already-downloaded files are skipped.
param(
    [string]$OutputFolder = "downloads/eu",
    [string[]]$SkipFiles  = @(),
    # The release's current monthly zip, if it has one. Used to decide whether CIRCABC has
    # published anything since it was built — see the monthly-ZIP block below.
    [string]$ExistingZip  = "",
    [switch]$Force
)

$ErrorActionPreference = "Stop"
Import-Module (Join-Path $PSScriptRoot 'lib/Http.psm1') -Force
$OutputFolder = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputFolder)
New-Item -ItemType Directory -Force -Path $OutputFolder | Out-Null

$TaricDataFolderId = "64db9d0f-e7c9-4084-afe9-f47e70e53c10"
# The API and the download address CIRCABC's own web interface uses. The generic Alfresco node API
# (/service/api/node/workspace/SpacesStore/<id>) answers 404 for every node since 2026-12-21.
$ApiUrl      = "https://circabc.europa.eu/service/circabc"
$DownloadUrl = "https://circabc.europa.eu/rest/download"
$UA      = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36"
# CIRCABC answers 401 to Basic `guest:` since 2026-12-10; the guest=true query parameter is what
# its own public links use now.
$Guest   = "guest=true"

# Both publishers stall occasionally, and a stall used to fail the whole run: on 2026-08-08 the
# listing fetch below hit its 30-second timeout, the job went red, and the CIRCABC work it had
# already finished was thrown away with it. Nothing was actually missing — the Commission had not
# published that day's delta yet (they land ~19:1x) and the next run recovers anything unpublished
# anyway, because the skip list is derived from the release's own assets. So the cost was a false
# red rather than lost data, which is precisely the kind of noise that trains people to ignore a
# failing sync.
#
# Four attempts with exponential backoff, matching sync-eurlex-meta.ps1. Deliberately still throws
# on the last one: a publisher that is genuinely down must fail loudly, not silently produce a
# partial release.
#
# The listing is paged, so it is read until it holds as many entries as `total` announces. A body
# without `data` (an error page served with 200) and a listing that stays short both throw: an
# empty answer would otherwise pass for an empty folder and turn the run green without data.
function Get-Children($nodeId) {
    $pageSize = 100
    $entries  = @()
    $page     = 1
    do {
        $listing = Invoke-WithRetry -What "CIRCABC children" -Action {
            $body = Invoke-RestMethod -Uri "$ApiUrl/spaces/$nodeId/children?$Guest&limit=$pageSize&page=$page" `
                -UserAgent $UA -TimeoutSec 30
            if ($null -eq $body.data -or $null -eq $body.total) { throw "CIRCABC sent no listing for $nodeId" }
            $body
        }
        $batch    = @($listing.data)
        $entries += $batch
        $page++
    } while ($batch.Count -gt 0 -and $entries.Count -lt $listing.total)
    if ($entries.Count -ne $listing.total) {
        throw "CIRCABC listed $($entries.Count) of $($listing.total) entries for $nodeId"
    }

    $entries | ForEach-Object {
        $isFolder = $_.type -match '\}folder$'
        [PSCustomObject]@{
            Title         = $_.name
            NodeId        = $_.id
            IsFolder      = $isFolder
            # Some spreadsheets carry the mimetype "null", so the extension counts as well.
            IsSpreadsheet = -not $isFolder -and
                ($_.properties.mimetype -match 'spreadsheet|excel' -or $_.name -match '\.xlsx?$')
            Size          = [long]($_.properties.size ?? 0)
        }
    }
}

# Downloads one listed file, and retries when the body is not the size the listing announced: an
# error page or a truncated file must not end up in the release.
function Save-CircabcFile($file, [string]$outPath, [int]$timeoutSec) {
    Invoke-WithRetry -What $file.Title -Action {
        if (Test-Path -LiteralPath $outPath) { Remove-Item -LiteralPath $outPath -Force }
        Invoke-WebRequest -Uri "$DownloadUrl/$($file.NodeId)" -UserAgent $UA -UseBasicParsing `
            -OutFile $outPath -TimeoutSec $timeoutSec
        $length = (Get-Item -LiteralPath $outPath).Length
        if ($length -ne $file.Size) {
            Remove-Item -LiteralPath $outPath -Force
            throw "got $length bytes, CIRCABC lists $($file.Size)"
        }
    }
}

# ─── Daily delta updates ─────────────────────────────────────────────────────
#
# First, because they come from another host than the monthly files and are listed for about six
# weeks only. In December 2026 CIRCABC refused 14 runs, and each stopped before it reached the
# deltas. The workflow publishes what is here even when the monthly part below throws.

$DailyBase = "https://ec.europa.eu/taxation_customs/dds2/taric"
Write-Host "Syncing TARIC daily delta updates..."
$dailyHtml = (Invoke-WithRetry -What "daily listing" -Action {
    Invoke-WebRequest -Uri "$DailyBase/daily_publications.jsp?Lang=en" -UseBasicParsing -UserAgent $UA -TimeoutSec 30
}).Content

$dailyEntries = [System.Text.RegularExpressions.Regex]::Matches(
    $dailyHtml,
    'publicationDate=(\d{4}-\d{2}-\d{2} \d{2}:\d{2})&(?:amp;)?message=extract'
) | ForEach-Object {
    $pubDate = $_.Groups[1].Value
    $time    = ($pubDate -split ' ')[1] -replace ':', ''
    $day     = ($pubDate -split ' ')[0] -replace '-', ''
    $zipName = "TARIC_${day}_${time}.zip"
    $dlUrl   = "$DailyBase/taric_management.jsp?publicationDate=$([uri]::EscapeDataString($pubDate))&message=extract"
    [PSCustomObject]@{ ZipName = $zipName; Url = $dlUrl; PubDate = $pubDate }
}

Write-Host "Found $($dailyEntries.Count) daily update(s) listed"
$dlCount = 0; $skipCount = 0
foreach ($e in $dailyEntries) {
    $outPath = Join-Path $OutputFolder $e.ZipName
    if (-not $Force -and ($SkipFiles -contains $e.ZipName -or (Test-Path $outPath))) { $skipCount++; continue }
    Write-Host "  $($e.ZipName)  ($($e.PubDate))..." -NoNewline
    # A stalled delta leaves a truncated file behind. It only gets its .zip name once it is whole:
    # the publish step uploads every .zip, also after a failure, and a rerun skips those it finds.
    Invoke-WithRetry -What $e.ZipName -Action {
        Invoke-WebRequest -Uri $e.Url -UserAgent $UA -UseBasicParsing -OutFile "$outPath.tmp" -TimeoutSec 60
    }
    Move-Item "$outPath.tmp" $outPath -Force
    Write-Host " $([math]::Round((Get-Item $outPath).Length / 1KB, 0)) KB"
    $dlCount++
}
if ($skipCount -gt 0) { Write-Host "Skipped (already present): $skipCount" }
Write-Host "Daily deltas downloaded: $dlCount"
Write-Host ""

# ─── Find the newest month that holds spreadsheets ───────────────────────────
#
# CIRCABC creates a month's folder before it fills it: `2027/01 - January` was there, empty, on
# 2026-12-26. An empty folder counts as "not published yet", exactly like a missing one, and the
# newest earlier month is used, across the year boundary if needed. Later months are left out.

$thisMonth   = Get-Date -Format 'yyyy-MM'
$monthFolder = $null
$files       = @()

$yearFolders = @(Get-Children $TaricDataFolderId |
    Where-Object { $_.IsFolder -and $_.Title -match '^\d{4}$' -and $_.Title -le $thisMonth.Substring(0, 4) } |
    Sort-Object Title -Descending)
:search foreach ($yearFolder in $yearFolders) {
    $monthFolders = @(Get-Children $yearFolder.NodeId |
        Where-Object { $_.IsFolder -and $_.Title -match '^\d{2} ' -and
                       "$($yearFolder.Title)-$($_.Title.Substring(0, 2))" -le $thisMonth } |
        Sort-Object Title -Descending)
    foreach ($candidate in $monthFolders) {
        $files = @(Get-Children $candidate.NodeId | Where-Object { $_.IsSpreadsheet })
        if ($files.Count -gt 0) {
            $monthFolder = $candidate
            $zipMonth    = "$($yearFolder.Title)-$($candidate.Title.Substring(0, 2))"   # "2026-06" from "06 - June"
            break search
        }
        Write-Host "No XLSX files in $($yearFolder.Title)/$($candidate.Title) yet"
    }
}
# No month at all means CIRCABC changed its layout, not that nothing was published.
if (-not $monthFolder) { throw "CIRCABC lists no month with spreadsheets up to $thisMonth" }
if ($zipMonth -ne $thisMonth) { Write-Host "Month $thisMonth not in CIRCABC yet — using $zipMonth" }

$monthlyZipName = "eu-taric-$zipMonth.zip"
Write-Host "Syncing CIRCABC TARIC data: $zipMonth ($($monthFolder.Title))"

# ─── Download XLSX files and pack monthly ZIP ─────────────────────────────────
#
# The month's folder is NOT complete when it first appears. CIRCABC publishes the core
# extractions on day 1-3 and fills in the remaining ~20 language files over the following days:
# August 2026 had 17 spreadsheets when it first showed up and 37 by the end of the month.
#
# So "the asset already exists" is the wrong skip condition, and using it froze each month at
# whatever partial snapshot happened to be there on the first run. That is why TaricHive had no
# Dutch commodity descriptions at all — `Nomenclature NL.xlsx` lands after our snapshot and the
# zip could never gain it. July looked fine purely by luck: it was first captured on 1 August,
# by which point the month was finished.
#
# Files are also replaced under the same name: on 2026-12-04 CIRCABC replaced 17 of December's 18,
# and a comparison by name alone kept the zip of 1 December.
#
# The condition is now content: re-list the folder every run (one cheap API call) and rebuild
# only when CIRCABC holds a file the existing zip does not, or holds it with another size. A
# replacement of exactly the same size goes unnoticed. The publish step clobbers, and TaricHive
# re-imports on its own because the asset digest changes.

Write-Host "CIRCABC holds $($files.Count) XLSX file(s) for $($monthFolder.Title)"

# ExistingZip is the release's copy of the current month, downloaded by the workflow when there is
# one. After a fallback to an earlier month it is another month's zip and says nothing about this one.
$haveCopy = $ExistingZip -and (Test-Path $ExistingZip) -and (Split-Path $ExistingZip -Leaf) -eq $monthlyZipName

$toCapture = @($files | ForEach-Object { $_.Title })
if (-not $Force -and $haveCopy) {
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $have = @{}
    $zipReader = [System.IO.Compression.ZipFile]::OpenRead((Resolve-Path $ExistingZip).ProviderPath)
    try   { foreach ($entry in $zipReader.Entries) { $have[$entry.Name] = $entry.Length } }
    finally { $zipReader.Dispose() }
    $toCapture = @(foreach ($f in $files) {
        $safeName = $f.Title -replace '[<>:"/\\|?*]', '_'
        if (-not $have.ContainsKey($safeName)) { "$($f.Title) (new)" }
        elseif ($have[$safeName] -ne $f.Size)  { "$($f.Title) ($($have[$safeName]) -> $($f.Size) bytes)" }
    })
    Write-Host "Existing $monthlyZipName has $($have.Count) file(s); $($toCapture.Count) new or changed on CIRCABC"
}

# No copy to compare against, but the release already lists the asset. That happens when the
# current month is not in CIRCABC yet and we fell back to an earlier one — a finished month, so
# there is nothing to gain by rebuilding it. Falling through would download ~50 MB on every run
# for a zip nobody would upload.
if (-not $Force -and -not $haveCopy -and $SkipFiles -contains $monthlyZipName) {
    Write-Host "$monthlyZipName already in release and no copy to compare — skipping CIRCABC download."
    $toCapture = @()
}

if ($toCapture.Count -eq 0) {
    Write-Host "$monthlyZipName is already complete against CIRCABC — skipping download."
} else {
    Write-Host "Rebuilding $monthlyZipName — new or changed since last capture: $($toCapture -join ', ')"

    $tmpDir = Join-Path ([System.IO.Path]::GetTempPath()) "eu-taric-$zipMonth"
    New-Item -ItemType Directory -Force -Path $tmpDir | Out-Null

    $count = 0
    foreach ($f in $files) {
        $safeName = $f.Title -replace '[<>:"/\\|?*]', '_'
        $outPath  = Join-Path $tmpDir $safeName
        Write-Host "  $($f.Title)..." -NoNewline
        Save-CircabcFile $f $outPath 120
        Write-Host " $([math]::Round((Get-Item $outPath).Length / 1KB, 0)) KB"
        $count++
    }

    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $zipPath = Join-Path $OutputFolder $monthlyZipName
    $tmpZip  = "$zipPath.tmp"
    if (Test-Path $tmpZip) { Remove-Item $tmpZip }
    [System.IO.Compression.ZipFile]::CreateFromDirectory($tmpDir, $tmpZip, [System.IO.Compression.CompressionLevel]::Optimal, $false)
    Remove-Item $tmpDir -Recurse -Force
    Move-Item $tmpZip $zipPath -Force

    Write-Host ""
    Write-Host "Downloaded: $count file(s) → $monthlyZipName ($([math]::Round((Get-Item $zipPath).Length / 1MB, 1)) MB)"
}
