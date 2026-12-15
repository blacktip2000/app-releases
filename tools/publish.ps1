# Publish an app installer to blacktip2000/app-releases and update apps/<App>/latest.json
# Usage: powershell -ExecutionPolicy Bypass -File tools\publish.ps1 -App CCCAN -Version 0.3.0 -Installer path\to\Setup.exe -NotesFile notes.md
#        [-LinuxX64 path\to\cccan_0.3.0_amd64.deb] [-LinuxArm64 path\to\cccan_0.3.0_arm64.deb]
#        [-MacUniversal path\to\CCCAN-0.3.0-macos-universal.dmg]   (platform key macos-universal)
#        [-KeepOldReleases]   after publishing, older releases (binaries) of the app are deleted unless this is set
#        tools\publish.ps1 -App CCCAN -Version 0.3.0 -PruneOnly   (only delete releases of CCCAN other than v0.3.0)
#        tools\publish.ps1 -App CCCAN -Version 0.3.0 -CompactOnly (fill latest.json history, keep only versions\0.3.0.json)
# History: built from the previous latest.json (its version + its history) plus any versions\*.json still present,
#          so apps/<App>/versions keeps only the latest record. Older records stay in git history.
# Policy: version records (apps/<App>/versions/*.json), git history and tags are kept; only the latest release binaries are kept.
#
# Notes file (UTF-8 markdown). Optional summary section at the top, shown first in the app's update dialog:
#   ### <summary heading: Korean "yoyak" (U+C694 U+C57D) or "Summary">
#   - one-line change
#   - ...
#   ### Added
#   - **Feature**: details
# Manifest fields: summary (from the summary section), history (summaries of previous versions from apps/<App>/versions/*.json).
# This script file stays ASCII-only (Windows PowerShell 5.1 reads BOM-less scripts as ANSI).
param(
    [Parameter(Mandatory = $true)][string]$App,
    [Parameter(Mandatory = $true)][string]$Version,
    [string]$Installer = "",
    [string]$NotesFile = "",
    [string]$Repo = "blacktip2000/app-releases",
    [string]$ManifestName = "latest.json",
    [int]$HistoryCount = 10,
    [string]$LinuxX64 = "",
    [string]$LinuxArm64 = "",
    [string]$MacUniversal = "",
    [switch]$ManifestOnly,  # rebuild manifest for an already released version (no new release / asset)
    [switch]$KeepOldReleases,  # do not delete this app's older releases after publishing
    [switch]$PruneOnly,        # only delete this app's releases older than -Version (needs -App -Version)
    [switch]$CompactOnly       # only rebuild latest.json history and delete older versions\*.json (needs -App -Version = current latest)
)
$ErrorActionPreference = "Continue"  # native tools write warnings to stderr; check $LASTEXITCODE instead
$root = Split-Path -Parent $PSScriptRoot

if ($App -notmatch '^[A-Za-z0-9_-]+$') { throw "invalid app name: $App" }
if ($Version -notmatch '^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)(-[0-9A-Za-z.-]+)?$') { throw "invalid SemVer: $Version" }
$tag = "$App-v$Version"

# Delete GitHub releases (= binaries) of this app except $tag. Git tags and version records stay (change history).
function Remove-OldReleases {
    $null = gh release view $tag -R $Repo 2>&1
    if ($LASTEXITCODE -ne 0) { throw "release $tag not found - refusing to prune" }
    $all = gh release list -R $Repo -L 1000 --json tagName | ConvertFrom-Json
    if ($LASTEXITCODE -ne 0) { throw "gh release list failed" }
    # Pinned versions (apps/<App>/pinned.txt, one version per line, # comments) are never pruned:
    # their download links were shared outside (forums etc.) and must keep working.
    $pinFile = Join-Path $root "apps\$App\pinned.txt"
    $pinned = @()
    if (Test-Path $pinFile) {
        $pinned = @(Get-Content $pinFile -Encoding UTF8 | ForEach-Object { ($_ -replace '#.*$', '').Trim() } | Where-Object { $_ } | ForEach-Object { "$App-v$_" })
    }
    $old = @($all | ForEach-Object { $_.tagName } | Where-Object { $_ -like "$App-v*" -and $_ -ne $tag -and $pinned -notcontains $_ })
    foreach ($p in $pinned) { Write-Host "  keep pinned release $p" }
    if (-not $old.Count) { Write-Host "  nothing to prune"; return }
    foreach ($t in $old) {
        gh release delete $t -R $Repo --yes 2>&1 | Out-Null
        if ($LASTEXITCODE -eq 0) { Write-Host "  deleted release $t (tag kept)" } else { Write-Warning "  failed to delete release $t" }
    }
}

if ($PruneOnly) {
    Write-Host "prune older $App releases (keep $tag)"
    Remove-OldReleases
    exit 0
}

if (-not $CompactOnly) {
    if (-not $Installer -or -not (Test-Path $Installer)) { throw "installer not found: $Installer" }
    if (-not $NotesFile -or -not (Test-Path $NotesFile)) { throw "notes file not found: $NotesFile" }
}

$KoSummary = -join [char[]](0xC694, 0xC57D)                                          # Korean "summary"
$KoPrev = -join [char[]](0xC774, 0xC804, 0x20, 0xBC84, 0xC804, 0x20, 0xC694, 0xC57D)  # Korean "previous version summary"

function Get-Summary([string]$text) {
    $out = New-Object System.Collections.Generic.List[string]
    $in = $false
    foreach ($l in ($text -split "`r?`n")) {
        if ($l -match '^#+\s*(.+?)\s*$') {
            $h = $Matches[1].ToLowerInvariant()
            $in = ($h -eq $KoSummary) -or ($h -eq 'summary') -or ($h -eq 'highlights')
            continue
        }
        if ($in -and $l -match '^[-*]\s+(.+)$') {
            $t = ($Matches[1] -replace '\*\*', '' -replace '`', '').Trim()
            if ($t) { $out.Add($t) }
        }
    }
    return , $out.ToArray()
}

function Get-Ver([string]$v) { [version]($v -replace '-.*$', '') }

# manifest / version record / history entry -> history entry
function To-Entry($v) {
    $s = @()
    if ($v.summary) { $s = @($v.summary) }
    $n = [string]$v.notes
    $cut = $n.IndexOf("`n### $KoPrev")
    if ($cut -ge 0) { $n = $n.Substring(0, $cut) }
    if (-not $s.Count) { $s = Get-Summary $n }
    $e = [ordered]@{ version = [string]$v.version; published = [string]$v.published; summary = @($s) }
    if (-not $s.Count) { $e.notes = $(if ($n.Length -gt 2000) { $n.Substring(0, 2000) } else { $n }) }
    return $e
}

# previous versions (newest first): previous latest.json (+ its history) and any remaining versions\*.json
function Get-History([string]$appDir, [string]$ver) {
    $cur = Get-Ver $ver
    $cands = New-Object System.Collections.Generic.List[object]
    $lp = Join-Path $appDir $ManifestName
    if (Test-Path $lp) {
        $m = [IO.File]::ReadAllText($lp, [Text.Encoding]::UTF8) | ConvertFrom-Json
        $cands.Add($m)
        foreach ($h in @($m.history)) { if ($h) { $cands.Add($h) } }
    }
    Get-ChildItem (Join-Path $appDir "versions") -Filter *.json -ErrorAction SilentlyContinue | ForEach-Object {
        $cands.Add(([IO.File]::ReadAllText($_.FullName, [Text.Encoding]::UTF8) | ConvertFrom-Json))
    }
    $seen = @{}
    $out = @()
    foreach ($c in $cands) {
        $v = [string]$c.version
        if ($v -notmatch '^\d+\.\d+\.\d+' -or $v -eq $ver -or $seen.ContainsKey($v)) { continue }
        if ((Get-Ver $v) -ge $cur) { continue }
        $seen[$v] = $true
        $out += , (To-Entry $c)
    }
    return , @($out | Sort-Object { Get-Ver $_.version } -Descending | Select-Object -First $HistoryCount)
}

function Get-PrevLines($history) {
    $lines = @()
    foreach ($h in ($history | Select-Object -First 3)) {
        if ($h.summary.Count) {
            $lines += "v$($h.version)"
            foreach ($l in $h.summary) { $lines += "- $l" }
        }
    }
    return , $lines
}

# keep only versions\<ver>.json (older records remain in git history)
function Remove-OldRecords([string]$appDir, [string]$ver) {
    Get-ChildItem (Join-Path $appDir "versions") -Filter *.json -ErrorAction SilentlyContinue |
        Where-Object { $_.BaseName -ne $ver } | ForEach-Object { Remove-Item $_.FullName; Write-Host "  removed record $($_.Name)" }
}

if ($CompactOnly) {
    $appDir = Join-Path $root "apps\$App"
    $lp = Join-Path $appDir $ManifestName
    if (-not (Test-Path $lp)) { throw "manifest not found: $lp" }
    $m = [IO.File]::ReadAllText($lp, [Text.Encoding]::UTF8) | ConvertFrom-Json
    if ($m.version -ne $Version) { throw "latest.json is $($m.version), not $Version" }
    git -C $root pull -q --rebase 2>&1 | Out-Null
    $history = Get-History $appDir $Version
    $n = [string]$m.notes
    $cut = $n.IndexOf("`n`n### $KoPrev")
    if ($cut -ge 0) { $n = $n.Substring(0, $cut) }
    $pl = Get-PrevLines $history
    if ($pl.Count) { $n += "`n`n### $KoPrev`n" + ($pl -join "`n") }
    $m.notes = $n
    $m.history = @($history)
    $json = $m | ConvertTo-Json -Depth 6
    $utf8 = New-Object Text.UTF8Encoding($false)
    New-Item -ItemType Directory -Force -Path (Join-Path $appDir "versions") | Out-Null
    [IO.File]::WriteAllText($lp, $json, $utf8)
    [IO.File]::WriteAllText((Join-Path $appDir "versions\$Version.json"), $json, $utf8)
    Write-Host "$App $Version history: $(($history | ForEach-Object { $_.version }) -join ', ')"
    Remove-OldRecords $appDir $Version
    git -C $root add -A "apps/$App" 2>&1 | Out-Null
    git -C $root commit -q -m "$App $Version history in latest.json, keep only the latest version record" 2>&1 | Out-Null
    git -C $root push -q 2>&1 | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "git push failed" }
    exit 0
}

$inst = Get-Item $Installer
$name = $inst.Name
if ($name -notmatch '^[A-Za-z0-9._-]+\.exe$') { throw "installer file name must be [A-Za-z0-9._-]+.exe: $name" }
$sha = (Get-FileHash $inst.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
$size = $inst.Length
$tag = "$App-v$Version"

# platform key -> file (windows-x64 is the -Installer)
$assets = [ordered]@{ "windows-x64" = $inst }
foreach ($p in @(@("linux-x64", $LinuxX64), @("linux-arm64", $LinuxArm64))) {
    if ($p[1]) {
        if (-not (Test-Path $p[1])) { throw "package not found: $($p[1])" }
        $f = Get-Item $p[1]
        if ($f.Name -notmatch '^[A-Za-z0-9._+-]+\.deb$') { throw "linux package name must be *.deb: $($f.Name)" }
        $assets[$p[0]] = $f
    }
}
if ($MacUniversal) {
    if (-not (Test-Path $MacUniversal)) { throw "package not found: $MacUniversal" }
    $f = Get-Item $MacUniversal
    if ($f.Name -notmatch '^[A-Za-z0-9._+-]+\.dmg$') { throw "mac package name must be *.dmg: $($f.Name)" }
    $assets["macos-universal"] = $f
}
$notesMd = [IO.File]::ReadAllText((Resolve-Path $NotesFile), [Text.Encoding]::UTF8)
$summary = Get-Summary $notesMd
$appDir = Join-Path $root "apps\$App"
New-Item -ItemType Directory -Force -Path (Join-Path $appDir "versions") | Out-Null

# history: previous versions (newest first) - from the previous latest.json and remaining version records
$history = Get-History $appDir $Version

# manifest notes: plain-ish text (old apps show it raw) + previous version summaries for apps that only read "notes"
$notes = ($notesMd -replace '\*\*', '' -replace '`', '').TrimEnd()
if ($notes.Length -gt 6000) { $notes = $notes.Substring(0, 6000) + "`n..." }
$prevLines = Get-PrevLines $history
if ($prevLines.Count) { $notes += "`n`n### $KoPrev`n" + ($prevLines -join "`n") }

if (-not $ManifestOnly) {
    Write-Host "[1/5] release $tag ($($assets.Keys -join ', '))"
    $null = gh release view $tag -R $Repo 2>&1
    if ($LASTEXITCODE -eq 0) {
        # Never replace an asset: the download CDN may keep serving the old bytes, and clients verify SHA-256.
        throw "release $tag already exists. Publish a new version instead of replacing assets."
    }
    $files = @($assets.Values | ForEach-Object { $_.FullName })
    gh release create $tag @files -R $Repo --title "$App v$Version" --notes-file $NotesFile
    if ($LASTEXITCODE -ne 0) { throw "gh release failed" }
} else {
    Write-Host "[1/5] manifest only (release $tag must already exist)"
    $null = gh release view $tag -R $Repo 2>&1
    if ($LASTEXITCODE -ne 0) { throw "release $tag not found" }
}

Write-Host "[2/5] manifest (summary $($summary.Count), history $($history.Count))"
$published = Get-Date -Format "yyyy-MM-dd"
$existing = Join-Path $appDir "versions\$Version.json"
if ($ManifestOnly -and (Test-Path $existing)) { $published = ([IO.File]::ReadAllText($existing, [Text.Encoding]::UTF8) | ConvertFrom-Json).published }
$installers = [ordered]@{}
foreach ($k in $assets.Keys) {
    $f = $assets[$k]
    $installers[$k] = [ordered]@{
        url    = "https://github.com/$Repo/releases/download/$tag/$($f.Name)"
        sha256 = (Get-FileHash $f.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
        size   = $f.Length
    }
}
$manifest = [ordered]@{
    schema    = 1
    app       = $App
    version   = $Version
    tag       = $tag
    published = $published
    summary   = @($summary)
    notes     = $notes
    notesUrl  = "https://github.com/$Repo/releases/tag/$tag"
    history   = @($history)
    installer = [ordered]@{
        url    = "https://github.com/$Repo/releases/download/$tag/$name"
        sha256 = $sha
        size   = $size
    }
    installers = $installers
}
$json = $manifest | ConvertTo-Json -Depth 6
$utf8 = New-Object Text.UTF8Encoding($false)
[IO.File]::WriteAllText($existing, $json, $utf8)
[IO.File]::WriteAllText((Join-Path $appDir $ManifestName), $json, $utf8)
Remove-OldRecords $appDir $Version

Write-Host "[3/5] commit & push"
git -C $root pull -q --rebase 2>&1 | Out-Null
git -C $root add -A "apps/$App" "tools" 2>&1 | Out-Null
git -C $root commit -q -m "$App $Version ($ManifestName)" 2>&1 | Out-Null
git -C $root push -q 2>&1 | Out-Null
if ($LASTEXITCODE -ne 0) { throw "git push failed" }

Write-Host "[4/5] verify"
$url = "https://raw.githubusercontent.com/$Repo/main/apps/$App/$ManifestName"
$visible = $false
for ($i = 0; $i -lt 12; $i++) {
    try {
        $m = Invoke-RestMethod -Uri $url -Headers @{ "Cache-Control" = "no-cache" }
        if ($m.version -eq $Version -and $m.installer.sha256 -eq $sha -and $m.published -eq $published) { Write-Host "OK: $url -> $Version"; $visible = $true; break }
    } catch { }
    Start-Sleep -Seconds 10
}
if (-not $visible) { Write-Warning "manifest not visible yet at $url (CDN cache up to ~5 min)" }

# Policy (2026-12-08): keep the change history (apps/<App>/versions/*.json, git log, tags) but only the
# latest release binaries. Delete this app's older GitHub releases (their assets); git tags are kept.
# Skipped while the new manifest is not visible yet, so clients reading a cached latest.json still find the previous asset.
Write-Host "[5/5] prune older $App releases (binaries)"
if ($KeepOldReleases -or $ManifestOnly) {
    Write-Host "  skip"
} elseif (-not $visible) {
    Write-Warning "  skip: manifest not visible yet. Run later: tools\publish.ps1 -App $App -Version $Version -PruneOnly"
} else {
    Remove-OldReleases
}
