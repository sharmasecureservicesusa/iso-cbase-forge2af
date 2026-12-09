#Requires -Version 5.1
<#
.SYNOPSIS
    Download every UUP file needed to build the latest bleeding-edge Windows
    Server release (all editions, all languages, all options) from UUP Dump.

.DESCRIPTION
    Uses the UUP Dump JSON API (https://api.uupdump.net/) to:

      1. Locate the newest known Windows Server build matching the requested
         architecture via /listid.php (sorted by date).
      2. Retrieve the full UUP set for that build via /get.php. When neither
         'lang' nor 'edition' is supplied, /get.php returns every file in the
         package, which is exactly what is needed to later generate an ISO for
         any edition in any language via UUP Dump's conversion scripts.
      3. Download each file in parallel using Start-ThreadJob, with retries
         and SHA-1 verification.

    The raw /get.php response is also written to <OutputPath>\uupset.json so
    the UUP Dump convert scripts (e.g. uup_download_windows.cmd / .sh or the
    PowerShell converter) can be pointed at this folder afterwards.

.PARAMETER OutputPath
    Destination directory. Defaults to .\UUP-<build>-<arch>.

.PARAMETER Arch
    Architecture filter: amd64 (default), arm64, x86, or all.

.PARAMETER Search
    Search query passed to /listid.php. Defaults to "Windows Server".

.PARAMETER Language
    Language (xx-xx) passed to /get.php to filter the UUP set. Defaults to
    'en-us'. Use 'all' to download every language (large: tens of GiB extra
    per edition).

.PARAMETER Edition
    Edition to restrict the UUP set to, e.g. SERVERSTANDARD,
    SERVERDATACENTER, SERVERSTANDARDCORE, SERVERDATACENTERCORE,
    SERVERTURBINECORE. Case-insensitive. May be a comma-separated list to
    include multiple editions. Omit (default) to include every edition for
    the selected language. Requires -Language to be a specific language
    (i.e. not 'all'), per the UUP Dump API contract.

.PARAMETER ListEditions
    After locating the target build, print the available editions for the
    selected language and exit. Useful for discovering valid -Edition values.

.PARAMETER IncludeCumulativeUpdates
    Include update-package builds (Cumulative/OOBE/Preview updates and the
    like). These are single-file update payloads, not fresh installable media,
    so they are excluded by default when hunting for the newest full build.

.PARAMETER BuildId
    Explicit UUP Dump build UUID (e.g. d31d956f-779c-4be6-835a-d5833f12d7b0).
    When supplied, /listid.php search is skipped entirely.

.PARAMETER ThrottleLimit
    Maximum concurrent downloads. Defaults to 8.

.PARAMETER MaxRetries
    Maximum per-file retry attempts. Defaults to 5.

.PARAMETER ApiBase
    UUP Dump JSON API base URL. Defaults to https://api.uupdump.net.

.PARAMETER SkipHashCheck
    Skip SHA-1 verification of downloaded files.

.PARAMETER DryRun
    Query the API and print the file list, sizes, and total size, but do not
    download anything. Useful for smoke-testing against the live API.

.EXAMPLE
    .\dluup.ps1

    Download the newest known Windows Server amd64 build into .\UUP-<build>-amd64.

.EXAMPLE
    .\dluup.ps1 -Arch arm64 -ThrottleLimit 16 -OutputPath D:\UUP

    Download the newest known Windows Server arm64 build into D:\UUP with 16
    parallel workers.
#>
[CmdletBinding()]
param(
    [string]$OutputPath,

    [ValidateSet('amd64', 'arm64', 'x86', 'all')]
    [string]$Arch = 'amd64',

    [string]$Search = 'Windows Server',

    [ValidatePattern('^(all|[a-z]{2,3}-[A-Za-z0-9]{2,4})$')]
    [string]$Language = 'en-us',

    [string[]]$Edition,

    [switch]$ListEditions,

    [switch]$IncludeCumulativeUpdates,

    [string]$BuildId,

    [ValidateRange(1, 64)]
    [int]$ThrottleLimit = 8,

    [ValidateRange(1, 20)]
    [int]$MaxRetries = 5,

    [string]$ApiBase = 'https://api.uupdump.net',

    [switch]$SkipHashCheck,

    [switch]$DryRun
)

$ErrorActionPreference = 'Stop'

# TLS 1.2 is required for api.uupdump.net on Windows PowerShell 5.1.
try {
    [System.Net.ServicePointManager]::SecurityProtocol =
        [System.Net.ServicePointManager]::SecurityProtocol -bor [System.Net.SecurityProtocolType]::Tls12
} catch { }

#------------------------------------------------------------------------------
# Ensure Start-ThreadJob is available (ships in PS 7+, add-on for 5.1).
#------------------------------------------------------------------------------
if (-not (Get-Command Start-ThreadJob -ErrorAction SilentlyContinue)) {
    if (-not (Get-Module -ListAvailable -Name ThreadJob)) {
        Write-Host 'Installing ThreadJob module for current user...' -ForegroundColor Yellow
        Install-Module -Name ThreadJob -Scope CurrentUser -Force -AllowClobber | Out-Null
    }
    Import-Module ThreadJob -ErrorAction Stop
}

#------------------------------------------------------------------------------
# API helper with retry/backoff (handles 429 rate limits gracefully).
#------------------------------------------------------------------------------
function Invoke-UupApi {
    param(
        [Parameter(Mandatory)][string]$Endpoint,
        [hashtable]$Query = @{}
    )

    $qs = ($Query.GetEnumerator() | ForEach-Object {
            '{0}={1}' -f [uri]::EscapeDataString($_.Key), [uri]::EscapeDataString([string]$_.Value)
        }) -join '&'

    $uri = '{0}/{1}' -f $ApiBase.TrimEnd('/'), $Endpoint
    if ($qs) { $uri += "?$qs" }

    $attempt = 0
    while ($true) {
        $attempt++
        try {
            return Invoke-RestMethod -Uri $uri -Method Get -UseBasicParsing -TimeoutSec 120
        }
        catch {
            $status = $null
            if ($_.Exception.Response) { $status = [int]$_.Exception.Response.StatusCode }

            if ($attempt -ge $MaxRetries) { throw }

            $wait = [math]::Min(60, [math]::Pow(2, $attempt))
            if ($status -eq 429) {
                Write-Warning "API rate limited (HTTP 429). Sleeping ${wait}s before retry $attempt/$MaxRetries..."
            }
            else {
                Write-Warning "API call failed ($($_.Exception.Message)). Retrying in ${wait}s (attempt $attempt/$MaxRetries)..."
            }
            Start-Sleep -Seconds $wait
        }
    }
}

function Test-InstallableBuildTitle {
    # UUP Dump's date-sorted search mixes real installable builds with update
    # packages, e.g. "OOBE Update for Windows 11 - KB5130475 (26300.9792)",
    # "Preview Update for Windows 11 (26300.10075)" or the classic
    # "Cumulative Update for Windows Server 2025 (...)". Update packages are
    # single-file payloads: /get.php rejects them with UNSUPPORTED_COMBINATION
    # when asked for every edition, so they must never be picked as the target
    # build. They are consistently titled "<Something> Update for Windows ...";
    # installable builds are titled "Windows ... Build/channel". "Feature update
    # to Windows ..." entries carry full install media and do not match.
    param([string]$Title)
    return ($Title -notmatch 'Update for Windows')
}

#------------------------------------------------------------------------------
# Step 1 - locate the newest matching build in the UUP Dump database.
#------------------------------------------------------------------------------
if ($BuildId) {
    Write-Host "Using specified UUP Dump build UUID: $BuildId" -ForegroundColor Cyan
    $target = [PSCustomObject]@{
        uuid  = $BuildId
        title = "Build $BuildId"
        build = $BuildId
        arch  = $Arch
    }
}
else {
    Write-Host "Querying UUP Dump for '$Search' builds..." -ForegroundColor Cyan
    $list = Invoke-UupApi -Endpoint 'listid.php' -Query @{ search = $Search; sortByDate = 1 }

    if (-not $list.response.builds) {
        throw "No builds returned for search '$Search'."
    }

    # /listid.php returns `builds` as a JSON object keyed by position ("37", "43",
    # ...), not an array. Enumerate the properties to flatten it into a list of
    # build objects.
    $buildsRaw = $list.response.builds
    $builds = foreach ($p in $buildsRaw.PSObject.Properties) { $p.Value }

    if ($Arch -ne 'all') {
        $builds = @($builds | Where-Object { $_.arch -eq $Arch })
    }
    if (-not $IncludeCumulativeUpdates) {
        $builds = @($builds | Where-Object { Test-InstallableBuildTitle $_.title })
    }
    if (-not $builds) {
        throw "No builds match arch '$Arch' for search '$Search' (IncludeCumulativeUpdates=$IncludeCumulativeUpdates)."
    }

    # listid.php was called with sortByDate=1, so the newest build is first.
    $target = $builds | Select-Object -First 1
}

#------------------------------------------------------------------------------
# Optional: list available editions and exit.
# Also used to validate -Edition values up-front so we fail fast.
#------------------------------------------------------------------------------
$availableEditions = $null
if ($ListEditions -or $Edition) {
    if ($Language -eq 'all') {
        throw "-Edition / -ListEditions requires a specific -Language (not 'all')."
    }
    Write-Host ("Querying available editions for language '{0}'..." -f $Language) -ForegroundColor Cyan
    $edResp = Invoke-UupApi -Endpoint 'listeditions.php' -Query @{
        id   = $target.uuid
        lang = $Language
    }
    $availableEditions = @($edResp.response.editionList)

    if ($ListEditions) {
        Write-Host ''
        Write-Host ("Available editions for {0} / {1}:" -f $target.title, $Language) -ForegroundColor Green
        $fancy = $edResp.response.editionFancyNames
        foreach ($e in $availableEditions) {
            $name = if ($fancy -and $fancy.$e) { $fancy.$e } else { '' }
            Write-Host ("  {0,-28} {1}" -f $e, $name)
        }
        return
    }

    # Accept comma- or semicolon-separated values even when PS 'File' mode
    # delivered them as a single string.
    $editionsRequested = $Edition |
        ForEach-Object { $_ -split '[,;]' } |
        ForEach-Object { $_.Trim() } |
        Where-Object   { $_ }

    # Validate (case-insensitive) and normalize to the API's casing.
    $normalized = foreach ($e in $editionsRequested) {
        $match = $availableEditions | Where-Object { $_ -ieq $e } | Select-Object -First 1
        if (-not $match) {
            throw ("Edition '{0}' is not available for this build/language. Run with -ListEditions to see valid values." -f $e)
        }
        $match
    }
    $Edition = @($normalized | Select-Object -Unique)
}

Write-Host ''
Write-Host 'Newest matching build:' -ForegroundColor Green
Write-Host "  Title : $($target.title)"
Write-Host "  Build : $($target.build)"
Write-Host "  Arch  : $($target.arch)"
Write-Host "  UUID  : $($target.uuid)"
Write-Host ("  Added : {0}" -f [DateTimeOffset]::FromUnixTimeSeconds([int64]$target.created).LocalDateTime)
Write-Host ''

#------------------------------------------------------------------------------
# Step 2 - fetch the UUP set.
# Per /get.php contract: 'edition' requires 'lang', but 'lang' alone is fine
# and yields every edition in that language. Omitting both returns every
# edition in every language.
#------------------------------------------------------------------------------
# /get.php only accepts one edition per request. For multi-edition selections,
# query each edition and merge the resulting file maps (dedup by filename;
# shared packages are identical bytes across editions).
$languageDesc = if ($Language -eq 'all') { 'all languages' } else { "language='$Language'" }
$queries = if ($Edition) {
    foreach ($e in $Edition) {
        $q = @{ id = $target.uuid; lang = $Language; edition = $e }
        [PSCustomObject]@{ Label = "edition='$e', $languageDesc"; Query = $q }
    }
} else {
    $q = @{ id = $target.uuid }
    if ($Language -ne 'all') { $q['lang'] = $Language }
    @([PSCustomObject]@{ Label = "all editions, $languageDesc"; Query = $q })
}

$mergedFiles = [ordered]@{}
$lastResponse = $null
foreach ($q in $queries) {
    Write-Host ("Requesting file list ({0})..." -f $q.Label) -ForegroundColor Cyan
    $resp = Invoke-UupApi -Endpoint 'get.php' -Query $q.Query
    $lastResponse = $resp
    if (-not $resp.response.files) {
        throw ("get.php returned no files for query: {0}" -f $q.Label)
    }
    foreach ($prop in $resp.response.files.PSObject.Properties) {
        if (-not $mergedFiles.Contains($prop.Name)) {
            $mergedFiles[$prop.Name] = $prop.Value
        }
    }
}

# Reshape into an object that looks like a single /get.php response so the
# saved uupset.json stays compatible with downstream tools.
$set = [PSCustomObject]@{
    response = [PSCustomObject]@{
        apiVersion  = $lastResponse.response.apiVersion
        updateName  = $lastResponse.response.updateName
        arch        = $lastResponse.response.arch
        build       = $lastResponse.response.build
        editions    = $Edition
        files       = $mergedFiles
    }
    jsonApiVersion = $lastResponse.jsonApiVersion
}

# If a direct -BuildId was passed, enrich $target with real metadata from /get.php
if ($lastResponse.response.build)      { $target.build = $lastResponse.response.build }
if ($lastResponse.response.updateName) { $target.title = $lastResponse.response.updateName }
if ($lastResponse.response.arch)       { $target.arch  = $lastResponse.response.arch }

$entries = foreach ($kv in $mergedFiles.GetEnumerator()) {
    [PSCustomObject]@{
        Name = $kv.Key
        Sha1 = $kv.Value.sha1
        Size = [int64]$kv.Value.size
        Url  = $kv.Value.url
    }
}

# Drop entries that for some reason have no download URL (shouldn't happen
# without noLinks=1, but be defensive).
$entries = @($entries | Where-Object { $_.Url })

$totalBytes = ($entries | Measure-Object -Property Size -Sum).Sum
Write-Host ("Files to download : {0}" -f $entries.Count) -ForegroundColor Green
Write-Host ("Total size        : {0:N2} GiB" -f ($totalBytes / 1GB)) -ForegroundColor Green
Write-Host ''

#------------------------------------------------------------------------------
# Prepare output directory and persist the raw API response for later use by
# UUP Dump's convert scripts.
#------------------------------------------------------------------------------
if (-not $OutputPath) {
    $safe       = ($target.build -replace '[^0-9A-Za-z\.\-_]', '_')
    $edTag      = if ($Edition) { '-' + (($Edition -join '_') -replace '[^0-9A-Za-z\-_]', '') } else { '' }
    $langTag    = if ($Language -ne 'all') { "-$Language" } else { '-alllang' }
    $OutputPath = Join-Path -Path (Get-Location) -ChildPath "UUP-$safe-$($target.arch)$langTag$edTag"
}
New-Item -ItemType Directory -Force -Path $OutputPath | Out-Null

$metaPath = Join-Path $OutputPath 'uupset.json'
$set | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $metaPath -Encoding utf8

Write-Host "Downloading to : $OutputPath" -ForegroundColor Cyan
Write-Host "Metadata saved : $metaPath"
Write-Host ''

#------------------------------------------------------------------------------
# Dry run: list files and exit without downloading.
#------------------------------------------------------------------------------
if ($DryRun) {
    $entries |
        Sort-Object Name |
        Select-Object `
            Name,
            @{ n = 'SizeMiB'; e = { [math]::Round($_.Size / 1MB, 2) } },
            Sha1 |
        Format-Table -AutoSize

    Write-Host ''
    Write-Host '-- Dry run --' -ForegroundColor Yellow
    Write-Host ("Would download {0} file(s), {1:N2} GiB total." -f $entries.Count, ($totalBytes / 1GB)) -ForegroundColor Yellow
    Write-Host "Metadata written to: $metaPath" -ForegroundColor Yellow
    return
}

#------------------------------------------------------------------------------
# Step 3 - download every file in parallel with Start-ThreadJob.
#------------------------------------------------------------------------------
$downloadScript = {
    param($Entry, $Destination, $SkipHashCheck, $MaxRetries)

    # Progress UI inside IWR is extremely slow; disable it in the worker.
    $ProgressPreference  = 'SilentlyContinue'
    $ErrorActionPreference = 'Stop'

    try {
        [System.Net.ServicePointManager]::SecurityProtocol =
            [System.Net.ServicePointManager]::SecurityProtocol -bor [System.Net.SecurityProtocolType]::Tls12
    } catch { }

    $final = Join-Path $Destination $Entry.Name
    $tmp   = "$final.part"
    $originalPath = Join-Path $Destination (Join-Path 'Original' $Entry.Name)

    # Resume/skip handling: if the final file exists and the size (and hash,
    # unless skipped) match, treat it as done.
    if (Test-Path -LiteralPath $final) {
        $sizeOk = (Get-Item -LiteralPath $final).Length -eq $Entry.Size
        if ($sizeOk) {
            if ($SkipHashCheck) {
                return [PSCustomObject]@{ Name = $Entry.Name; Status = 'Skipped'; Error = $null }
            }
            $hash = (Get-FileHash -LiteralPath $final -Algorithm SHA1).Hash
            if ($hash -ieq $Entry.Sha1) {
                return [PSCustomObject]@{ Name = $Entry.Name; Status = 'Skipped'; Error = $null }
            }
        }
        Remove-Item -LiteralPath $final -Force
    }

    # The native UUP converter (convert-UUP.cmd) moves most base .cab files
    # into an Original\ subfolder. If a previous build left them there, move
    # them back to the top level instead of re-downloading.
    if (Test-Path -LiteralPath $originalPath) {
        Write-Verbose "Recovering $($Entry.Name) from Original\ subfolder"
        Move-Item -LiteralPath $originalPath -Destination $final -Force
        $sizeOk = (Get-Item -LiteralPath $final).Length -eq $Entry.Size
        if ($sizeOk) {
            if ($SkipHashCheck) {
                return [PSCustomObject]@{ Name = $Entry.Name; Status = 'Recovered'; Error = $null }
            }
            $hash = (Get-FileHash -LiteralPath $final -Algorithm SHA1).Hash
            if ($hash -ieq $Entry.Sha1) {
                return [PSCustomObject]@{ Name = $Entry.Name; Status = 'Recovered'; Error = $null }
            }
        }
        Remove-Item -LiteralPath $final -Force
    }
    if (Test-Path -LiteralPath $tmp) {
        Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
    }

    $attempt = 0
    while ($true) {
        $attempt++
        try {
            Invoke-WebRequest -Uri $Entry.Url -OutFile $tmp `
                -UseBasicParsing -TimeoutSec 900 -ErrorAction Stop

            if (-not $SkipHashCheck) {
                $hash = (Get-FileHash -LiteralPath $tmp -Algorithm SHA1).Hash
                if ($hash -ine $Entry.Sha1) {
                    throw "SHA-1 mismatch (expected $($Entry.Sha1), got $hash)"
                }
            }

            Move-Item -LiteralPath $tmp -Destination $final -Force
            return [PSCustomObject]@{ Name = $Entry.Name; Status = 'Downloaded'; Error = $null }
        }
        catch {
            if (Test-Path -LiteralPath $tmp) {
                Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
            }
            if ($attempt -ge $MaxRetries) {
                return [PSCustomObject]@{
                    Name   = $Entry.Name
                    Status = 'Failed'
                    Error  = $_.Exception.Message
                }
            }
            Start-Sleep -Seconds ([math]::Min(30, [math]::Pow(2, $attempt)))
        }
    }
}

# Start-ThreadJob's -ThrottleLimit is shared across all jobs in the session,
# so queueing all of them up front yields the desired N-at-a-time behaviour.
$jobs = foreach ($e in $entries) {
    Start-ThreadJob `
        -Name          $e.Name `
        -ThrottleLimit $ThrottleLimit `
        -ScriptBlock   $downloadScript `
        -ArgumentList  $e, $OutputPath, [bool]$SkipHashCheck, $MaxRetries
}

# Progress loop while workers churn through the queue.
$total = $jobs.Count
try {
    while ($true) {
        $running = @($jobs | Where-Object State -eq 'Running')
        $done    = $total - $running.Count
        Write-Progress `
            -Activity 'Downloading UUP files' `
            -Status  "$done of $total complete" `
            -PercentComplete ([int](($done / $total) * 100))

        if ($running.Count -eq 0) { break }
        Start-Sleep -Seconds 2
    }
}
finally {
    Write-Progress -Activity 'Downloading UUP files' -Completed
}

$results = $jobs | Receive-Job -Wait -AutoRemoveJob

#------------------------------------------------------------------------------
# Summary
#------------------------------------------------------------------------------
Write-Host ''
Write-Host '=== Download Summary ===' -ForegroundColor Cyan
foreach ($g in ($results | Group-Object Status | Sort-Object Name)) {
    Write-Host ('  {0,-12} {1}' -f $g.Name, $g.Count)
}

$failed = @($results | Where-Object Status -eq 'Failed')
if ($failed) {
    Write-Host ''
    Write-Host 'Failures:' -ForegroundColor Red
    $failed | ForEach-Object {
        Write-Host (' - {0}: {1}' -f $_.Name, $_.Error) -ForegroundColor Red
    }
    exit 1
}

Write-Host ''
Write-Host "All files downloaded to: $OutputPath" -ForegroundColor Green
Write-Host "UUP set metadata      : $metaPath" -ForegroundColor Green
Write-Host 'Point UUP Dump''s converter scripts at this folder to build ISOs for any edition.' -ForegroundColor Yellow
