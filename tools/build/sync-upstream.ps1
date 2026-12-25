<#
.SYNOPSIS
Brings a new official PowerToys release into this custom repo while keeping the customizations.

.DESCRIPTION
Applies only what Microsoft changed between the last synced release (tools/build/upstream-base.txt)
and the new one, on a new branch update/<tag>. Main is never touched.
Before committing it checks that every customized line and removed file survived.

.EXAMPLE
.\tools\build\sync-upstream.ps1                  # latest stable release
.\tools\build\sync-upstream.ps1 -Preview         # newest release, previews included
.\tools\build\sync-upstream.ps1 -Tag v0.103.3551 # specific release
.\tools\build\sync-upstream.ps1 -Continue        # after resolving conflicts
#>
param (
    [string]$Tag,
    [switch]$Preview,
    [switch]$Continue,
    # Commit even though the check reported lost customizations (only after reviewing them).
    [switch]$AcceptMissing
)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = New-Object System.Text.UTF8Encoding $false
$upstreamUrl = 'https://github.com/microsoft/PowerToys.git'
$baseFile = 'tools/build/upstream-base.txt'
$versionFile = 'src/Version.props'
$keepWorkflow = '.github/workflows/build-custom.yml'

$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
Set-Location $repoRoot

function Invoke-Git {
    $output = & git -c core.quotepath=off -c rerere.enabled=true @args
    if ($LASTEXITCODE -ne 0) { throw "git $($args -join ' ') failed ($LASTEXITCODE)." }
    $output
}

# Line without indentation or a byte order mark.
function Get-LineText([string]$Line) { $Line.Trim().Trim([char]0xFEFF) }

function Get-UnmergedPath { @(Invoke-Git diff --name-only --diff-filter=U) }

# Customizations (old upstream -> HEAD) that did not survive in the staged result:
# added lines that are gone, and removed lines or files that came back.
function Get-MissingCustomization([string]$OldBase) {
    # The runner may only load the selected modules, however Microsoft restructures its module list.
    $dllPattern = '[A-Za-z0-9_.]+\.dll'
    $myDlls = @(Invoke-Git grep -hoE $dllPattern HEAD -- src/runner/main.cpp)
    & git grep --cached -hoE $dllPattern -- src/runner/main.cpp | Sort-Object -Unique |
        Where-Object { $_ -notin $myDlls } | ForEach-Object { "src/runner/main.cpp : loads a module you removed: $_" }

    foreach ($entry in @(Invoke-Git diff --no-renames --name-status $OldBase HEAD)) {
        $status, $path = $entry -split "`t", 2
        if ($path -in $versionFile, $baseFile) { continue }
        $exists = [bool](Invoke-Git ls-files -- ":(literal)$path")
        if ($status -eq 'D') {
            if ($exists) { "$path : removed by you, but came back" }
            continue
        }
        if (-not $exists) { "$path : customized file is gone"; continue }

        $present = New-Object 'System.Collections.Generic.HashSet[string]'
        foreach ($line in @(Invoke-Git show ":$path")) { [void]$present.Add((Get-LineText $line)) }
        $mine = New-Object 'System.Collections.Generic.HashSet[string]'
        foreach ($line in @(Invoke-Git show "HEAD:$path")) { [void]$mine.Add((Get-LineText $line)) }
        $inHunk = $false
        foreach ($line in @(Invoke-Git diff --no-renames --no-color --no-ext-diff -U0 $OldBase HEAD -- ":(literal)$path")) {
            if ($line.StartsWith('@@')) { $inHunk = $true; continue }
            if (-not $inHunk) { continue }
            $text = Get-LineText $line.Substring(1)
            if ($text.Length -le 3) { continue }
            if ($line.StartsWith('+') -and -not $present.Contains($text)) { "$path : your line is gone: $text" }
            if ($line.StartsWith('-') -and -not $mine.Contains($text) -and $present.Contains($text)) { "$path : line you removed is back: $text" }
        }
    }
}

function Complete-Sync([string]$OldBase, [string]$NewTag, [string]$NewBase) {
    $missing = @(Get-MissingCustomization $OldBase)
    if ($missing.Count -gt 0) {
        Write-Warning "These customizations did not survive the update:"
        $missing | ForEach-Object { Write-Host "  $_" }
        if (-not $AcceptMissing) {
            Write-Host "`nNothing committed. Restore them and run with -Continue (add -AcceptMissing if each one is intentional)."
            exit 1
        }
    }
    Invoke-Git commit --quiet -m "Update to microsoft/PowerToys $NewTag, keeping customizations" -m "Upstream-Commit: $NewBase"
    Write-Host "`nUpdated to $NewTag with customizations kept, on branch $(Invoke-Git branch --show-current)."
    Write-Host "Next: push the branch, run the 'Build Custom PowerToys (x64)' workflow on it, install and test, then merge into main."
}

if ($Continue) {
    $branch = Invoke-Git branch --show-current
    if ($branch -notlike 'update/v*') { throw 'Not on an update/<tag> branch.' }
    $conflicted = Get-UnmergedPath
    foreach ($path in $conflicted) {
        if ((Test-Path -LiteralPath $path) -and (Select-String -LiteralPath $path -Pattern '^(<{7}|>{7}) ' -Quiet)) {
            throw "$path still has conflict markers."
        }
    }
    Invoke-Git add --all
    $oldBase = Invoke-Git show "HEAD:$baseFile"
    $newBase = Invoke-Git show ":$baseFile"
    if ($oldBase -eq $newBase) { throw 'No update in progress on this branch.' }
    Complete-Sync $oldBase ($branch -replace '^update/') $newBase
    exit 0
}

if (Invoke-Git status --porcelain) { throw 'Commit or stash your changes first.' }

if (-not $Tag) {
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    # Plain git and web lookups: the GitHub API allows only 60 anonymous calls an hour.
    if ($Preview) {
        $Tag = Invoke-Git ls-remote --refs --tags $upstreamUrl | ForEach-Object { ($_ -split '/')[-1] } |
            Where-Object { $_ -match '^v\d+\.\d+\.\d+$' } |
            Sort-Object { [version]$_.Substring(1) } | Select-Object -Last 1
    } else {
        $request = [Net.WebRequest]::Create('https://github.com/microsoft/PowerToys/releases/latest')
        $request.Method = 'HEAD'
        $request.UserAgent = 'PowerToys-sync'
        $response = $request.GetResponse()
        $Tag = $response.ResponseUri.Segments[-1]
        $response.Close()
    }
}
if ($Tag -notmatch '^v\d+\.\d+\.\d+$') { throw "Unexpected release tag '$Tag'." }

$newVersion = $Tag.Substring(1)
$currentVersion = ([xml](Get-Content -Raw $versionFile)).Project.PropertyGroup.Version
if ([version]$newVersion -le [version]$currentVersion) {
    Write-Host "Already at $currentVersion; $Tag is not newer."
    exit 0
}

$oldBase = (Get-Content -Raw $baseFile).Trim()
Write-Host "Updating $currentVersion -> $newVersion..."
# The repo is shallow: fetch just the two snapshots needed for a three-way merge.
Invoke-Git fetch --quiet --depth 1 --no-tags $upstreamUrl "refs/tags/$Tag"
$newBase = Invoke-Git rev-parse 'FETCH_HEAD^{commit}'
& git rev-parse --quiet --verify "$oldBase^{commit}" | Out-Null
if ($LASTEXITCODE -ne 0) { Invoke-Git fetch --quiet --depth 1 --no-tags $upstreamUrl $oldBase }

# Microsoft's changes as a single commit, so that cherry-picking it merges only those changes.
$from = Invoke-Git commit-tree "$oldBase^{tree}" -m 'Previous upstream release'
$delta = Invoke-Git commit-tree "$newBase^{tree}" -p $from -m "Upstream $Tag"

Invoke-Git switch --quiet -c "update/$Tag"
# A non-zero exit code means conflicts, which are handled below.
& git -c rerere.enabled=true -c merge.conflictStyle=diff3 cherry-pick --no-commit $delta
if ($LASTEXITCODE -gt 1) { throw 'git cherry-pick failed.' }

# Microsoft's own automation stays removed.
$unwanted = @(Invoke-Git ls-files -- .github/workflows .github/dependabot.yml | Sort-Object -Unique | Where-Object { $_ -ne $keepWorkflow })
if ($unwanted.Count -gt 0) { Invoke-Git rm --quiet --force -- $unwanted | Out-Null }

# Only the version number is customized in Version.props.
Invoke-Git checkout $newBase -- $versionFile
$versionPath = Join-Path $repoRoot $versionFile
$props = [IO.File]::ReadAllText($versionPath) -replace '<Version>[^<]*</Version>', "<Version>$newVersion</Version>"
[IO.File]::WriteAllText($versionPath, $props)
[IO.File]::WriteAllText((Join-Path $repoRoot $baseFile), "$newBase`n")
Invoke-Git add -- $versionFile $baseFile

$conflicts = Get-UnmergedPath
if ($conflicts.Count -gt 0) {
    Write-Warning 'Microsoft changed the same lines as you in:'
    $conflicts | ForEach-Object { Write-Host "  $_" }
    Write-Host "`nResolve them (keep your customization), then run: .\tools\build\sync-upstream.ps1 -Continue"
    Write-Host 'To cancel: git reset --hard; git switch main'
    exit 1
}
Complete-Sync $oldBase $Tag $newBase
