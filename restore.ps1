#requires -Version 7.0
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true, Position = 0)]
    [string]$BundlePath,
    [string]$ConfigPath,
    [string]$TargetRoot,
    [string]$MirrorRoot,
    [switch]$SkipClone,
    [switch]$SkipCleanCheck,
    [switch]$SkipWorkingTree,
    [switch]$SkipStashes,
    [switch]$SkipFiles,
    [switch]$DryRun,
    [switch]$Force,
    [switch]$SkipBackup
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Read-Config {
    param([string]$Path)

    if (-not $Path) { return @{} }
    if (-not (Test-Path -LiteralPath $Path)) { throw "Configuration file not found at '$Path'." }

    $raw = Get-Content -LiteralPath $Path -Raw
    switch ([System.IO.Path]::GetExtension($Path).ToLowerInvariant()) {
        '.json' { return $raw | ConvertFrom-Json -Depth 12 }
        '.psd1' { return Invoke-Expression $raw }
        default { throw "Unsupported configuration format '$Path'." }
    }
}

function Resolve-BundleTargets {
    param([string]$Root)

    $resolved = (Resolve-Path -LiteralPath $Root -ErrorAction Stop).Path
    if (Test-Path -LiteralPath (Join-Path -Path $resolved -ChildPath 'metadata.json')) {
        return @($resolved)
    }

    $bundles = Get-ChildItem -Path $resolved -Directory -ErrorAction Stop | Where-Object { Test-Path -LiteralPath (Join-Path -Path $_.FullName -ChildPath 'metadata.json') }
    if (-not $bundles) { throw "No export bundles with metadata.json found in '$resolved'." }
    return $bundles.FullName
}

function Read-BundleMetadata {
    param([string]$BundleFolder)

    $metadataPath = Join-Path -Path $BundleFolder -ChildPath 'metadata.json'
    $metadata = Get-Content -LiteralPath $metadataPath -Raw | ConvertFrom-Json -Depth 12
    return [pscustomobject]@{ BundlePath = $BundleFolder; Metadata = $metadata }
}

function Resolve-TargetPath {
    param($Bundle, [string]$RootOverride)

    if ($RootOverride) { return [System.IO.Path]::GetFullPath((Join-Path -Path $RootOverride -ChildPath $Bundle.Metadata.repositoryName)) }
    if ($Bundle.Metadata.repositoryPath) { return [System.IO.Path]::GetFullPath($Bundle.Metadata.repositoryPath) }
    throw "Repository path is not defined in metadata and no target root override was provided."
}

function Resolve-MirrorPath {
    param(
        $Bundle,
        [string]$CliMirrorRoot,
        $Config
    )

    $repoName = $Bundle.Metadata.repositoryName
    if (-not $repoName) { return $null }

    $candidates = [System.Collections.Generic.List[string]]::new()

    if ($Config.mirrors) {
        if ($Config.mirrors -is [System.Collections.IDictionary]) {
            if ($Config.mirrors.Contains($repoName)) {
                $candidates.Add($Config.mirrors[$repoName])
            }
        }
        else {
            $property = $Config.mirrors.PSObject.Properties | Where-Object { $_.Name -eq $repoName }
            if ($property) { $candidates.Add($property.Value) }
        }
    }

    $roots = @()
    if ($CliMirrorRoot) { $roots += $CliMirrorRoot }
    if ($Config.mirrorRoot) { $roots += $Config.mirrorRoot }

    foreach ($root in $roots) {
        if (-not $root) { continue }
        $candidates.Add((Join-Path -Path $root -ChildPath ("$repoName.git")))
        $candidates.Add((Join-Path -Path $root -ChildPath $repoName))
    }

    foreach ($candidate in $candidates) {
        if (-not $candidate) { continue }
        if (Test-Path -LiteralPath $candidate) {
            return (Resolve-Path -LiteralPath $candidate).Path
        }
    }

    return $null
}

function Initialize-Directory {
    param([string]$Path, [switch]$IsDryRun)

    if ($IsDryRun) { return $Path }
    if (-not (Test-Path -LiteralPath $Path)) {
        New-Item -ItemType Directory -Path $Path -Force | Out-Null
    }
    return (Resolve-Path -LiteralPath $Path).Path
}

function Invoke-GitCommand {
    param([string]$RepositoryPath, [string[]]$Arguments)

    Push-Location -LiteralPath $RepositoryPath
    try {
        $output = git @Arguments
        if ($LASTEXITCODE -ne 0) { throw "Git command failed: git $($Arguments -join ' ')" }
        return $output
    }
    finally {
        Pop-Location
    }
}

function Initialize-Repository {
    param(
        $Bundle,
        [string]$TargetPath,
        [switch]$SkipClone,
        [switch]$IsDryRun,
        [string]$MirrorPath
    )

    if (Test-Path -LiteralPath $TargetPath) {
        throw "Repository already exists at '$TargetPath'. Remove it or choose a different target before importing."
    }
    if ($SkipClone) { throw "Repository not found at '$TargetPath' and cloning is disabled." }

    $parent = Split-Path -Path $TargetPath -Parent
    Initialize-Directory -Path $parent -IsDryRun:$IsDryRun | Out-Null
    if ($IsDryRun) { return $TargetPath }

    $remoteName = if ($Bundle.Metadata.remoteName) { $Bundle.Metadata.remoteName } else { 'origin' }
    $remoteUrl = $Bundle.Metadata.repositoryUrl

    if ($MirrorPath) {
        Write-Host "Cloning from mirror $MirrorPath to $TargetPath"
        git clone $MirrorPath $TargetPath
        if ($LASTEXITCODE -ne 0) { throw "Git clone failed for mirror '$MirrorPath'." }

        Push-Location -LiteralPath $TargetPath
        try {
            git remote set-url $remoteName $remoteUrl
            if ($LASTEXITCODE -ne 0) { throw "Failed to set remote '$remoteName' to '$remoteUrl'." }
        }
        finally {
            Pop-Location
        }
    }
    else {
        Write-Host "Cloning $remoteUrl to $TargetPath"
        git clone $remoteUrl $TargetPath
        if ($LASTEXITCODE -ne 0) { throw "Git clone failed for '$remoteUrl'." }
    }

    return (Resolve-Path -LiteralPath $TargetPath).Path
}

function Test-CleanWorkingTree {
    param([string]$RepositoryPath)

    $status = Invoke-GitCommand -RepositoryPath $RepositoryPath -Arguments @('status', '--porcelain')
    if ($status) { throw "Repository at '$RepositoryPath' has pending changes." }
}

function Get-PatchPath {
    param($Bundle, [string]$RelativePath)
    return Join-Path -Path $Bundle.BundlePath -ChildPath $RelativePath
}

function Invoke-WorkingPatchRestore {
    param([string]$RepositoryPath, $Bundle, [switch]$IsDryRun)

    $working = $Bundle.Metadata.workingTree
    if (-not $working -or -not $working.patchPath) { return $false }

    $absolute = Get-PatchPath -Bundle $Bundle -RelativePath $working.patchPath
    if (-not (Test-Path -LiteralPath $absolute)) { throw "Working tree patch not found at '$absolute'." }
    if ($IsDryRun) { return $true }

    Push-Location -LiteralPath $RepositoryPath
    try {
        git apply --whitespace=nowarn $absolute
        if ($LASTEXITCODE -ne 0) { throw 'Failed to apply working tree patch.' }
    }
    finally {
        Pop-Location
    }
    return $true
}

function Restore-FileCategory {
    param([string]$RepositoryPath, [string]$BundlePath, [string]$Category, [switch]$IsDryRun)

    $sourceRoot = Join-Path -Path $BundlePath -ChildPath "files/$Category"
    if (-not (Test-Path -LiteralPath $sourceRoot)) { return 0 }

    $items = Get-ChildItem -Path $sourceRoot -Recurse -File -ErrorAction SilentlyContinue
    if (-not $items) { return 0 }

    foreach ($item in $items) {
        $relative = $item.FullName.Substring($sourceRoot.Length).TrimStart([System.IO.Path]::DirectorySeparatorChar, [System.IO.Path]::AltDirectorySeparatorChar)
        $destination = Join-Path -Path $RepositoryPath -ChildPath $relative
        Initialize-Directory -Path (Split-Path -Path $destination -Parent) -IsDryRun:$IsDryRun | Out-Null
        if (-not $IsDryRun) {
            Copy-Item -LiteralPath $item.FullName -Destination $destination -Force
        }
    }
    return $items.Count
}

function Set-GitTimestampEnvironment {
    param([string]$Timestamp)

    $snapshot = [pscustomobject]@{
        Author    = $env:GIT_AUTHOR_DATE
        Committer = $env:GIT_COMMITTER_DATE
    }
    $env:GIT_AUTHOR_DATE = $Timestamp
    $env:GIT_COMMITTER_DATE = $Timestamp
    return $snapshot
}

function Restore-GitTimestampEnvironment {
    param($Snapshot)

    if ($null -ne $Snapshot.Author) { $env:GIT_AUTHOR_DATE = $Snapshot.Author } else { Remove-Item Env:GIT_AUTHOR_DATE -ErrorAction SilentlyContinue }
    if ($null -ne $Snapshot.Committer) { $env:GIT_COMMITTER_DATE = $Snapshot.Committer } else { Remove-Item Env:GIT_COMMITTER_DATE -ErrorAction SilentlyContinue }
}

function Invoke-StashRestore {
    param([string]$RepositoryPath, $Bundle, [switch]$IsDryRun)

    $stashes = @($Bundle.Metadata.stashes)
    if (-not $stashes -or $stashes.Count -eq 0) { return 0 }

    $ordered = $stashes | Sort-Object {
        try { [datetime]$_.createdOn }
        catch { [datetime]::MinValue }
    }

    Push-Location -LiteralPath $RepositoryPath
    try {
        foreach ($stash in $ordered) {
            $absolute = Get-PatchPath -Bundle $Bundle -RelativePath $stash.patchPath
            if (-not (Test-Path -LiteralPath $absolute)) { throw "Stash patch missing at '$absolute'." }
            if ($IsDryRun) { continue }

            git apply --whitespace=nowarn $absolute
            if ($LASTEXITCODE -ne 0) { throw "Failed to apply stash patch '$($stash.patchPath)'." }

            $snapshot = $null
            if ($stash.createdOn) { $snapshot = Set-GitTimestampEnvironment -Timestamp $stash.createdOn }
            try {
                git stash push --include-untracked -m ($stash.message ?? 'Restored stash')
                if ($LASTEXITCODE -ne 0) { throw "Failed to recreate stash for '$($stash.patchPath)'." }
            }
            finally {
                if ($snapshot) { Restore-GitTimestampEnvironment -Snapshot $snapshot }
            }
        }
    }
    finally {
        Pop-Location
    }

    return $stashes.Count
}

function New-RepositoryBackup {
    param([string]$RepositoryPath, [string]$BundleRoot, [switch]$IsDryRun)

    if (-not (Test-Path -LiteralPath $RepositoryPath)) { return $null }

    $timestamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $backupRoot = Join-Path -Path $BundleRoot -ChildPath 'backups'
    Initialize-Directory -Path $backupRoot -IsDryRun:$IsDryRun | Out-Null
    $repoName = Split-Path -Path $RepositoryPath -Leaf
    $backupPath = Join-Path -Path $backupRoot -ChildPath "$repoName-$timestamp"

    if ($IsDryRun) { return $backupPath }

    Copy-Item -LiteralPath $RepositoryPath -Destination $backupPath -Recurse -Force
    return $backupPath
}

function Invoke-BundleImport {
    param(
        $Bundle,
        [string]$TargetPath,
        [string]$MirrorPath,
        [switch]$SkipClone,
        [switch]$SkipCleanCheck,
        [switch]$SkipWorkingTree,
        [switch]$SkipStashes,
        [switch]$SkipFiles,
        [switch]$IsDryRun,
        [switch]$Force,
        [switch]$SkipBackup
    )

    $log = [System.Collections.Generic.List[string]]::new()
    $log.Add("Import started at $(Get-Date -Format o)")
    $log.Add("Bundle: $($Bundle.BundlePath)")

    $repoPath = Initialize-Repository -Bundle $Bundle -TargetPath $TargetPath -SkipClone:$SkipClone -IsDryRun:$IsDryRun -MirrorPath $MirrorPath
    if ($MirrorPath) { $log.Add("Mirror used: $MirrorPath") }

    if (-not $SkipCleanCheck) {
        try {
            Test-CleanWorkingTree -RepositoryPath $repoPath
        }
        catch {
            if (-not $Force) { throw }
            $log.Add('Working tree not clean; proceeding due to Force flag.')
        }
    }

    $backupPath = $null
    if (-not $SkipBackup) {
        $backupPath = New-RepositoryBackup -RepositoryPath $repoPath -BundleRoot $Bundle.BundlePath -IsDryRun:$IsDryRun
        if ($backupPath) { $log.Add("Backup created at $backupPath") }
    }

    $patchApplied = $false
    if (-not $SkipWorkingTree) {
        $patchApplied = Invoke-WorkingPatchRestore -RepositoryPath $repoPath -Bundle $Bundle -IsDryRun:$IsDryRun
        if ($patchApplied) { $log.Add('Working tree patch applied.') }
    }

    $filesRestored = 0
    if (-not $SkipFiles) {
        $filesRestored += Restore-FileCategory -RepositoryPath $repoPath -BundlePath $Bundle.BundlePath -Category 'untracked' -IsDryRun:$IsDryRun
        $filesRestored += Restore-FileCategory -RepositoryPath $repoPath -BundlePath $Bundle.BundlePath -Category 'ignored' -IsDryRun:$IsDryRun
        if ($filesRestored -gt 0) { $log.Add("Files restored: $filesRestored") }
    }

    $stashesRestored = 0
    if (-not $SkipStashes) {
        $stashesRestored = Invoke-StashRestore -RepositoryPath $repoPath -Bundle $Bundle -IsDryRun:$IsDryRun
        if ($stashesRestored -gt 0) { $log.Add("Stashes recreated: $stashesRestored") }
    }

    $log.Add("Import finished at $(Get-Date -Format o)")

    $logFolder = Join-Path -Path $Bundle.BundlePath -ChildPath 'logs'
    Initialize-Directory -Path $logFolder -IsDryRun:$IsDryRun | Out-Null
    $logPath = Join-Path -Path $logFolder -ChildPath 'import.log'
    if (-not $IsDryRun) { $log | Out-File -Encoding ascii -FilePath $logPath }

    return [pscustomobject]@{
        Repository      = $Bundle.Metadata.repositoryName
        TargetPath      = $repoPath
        BackupPath      = $backupPath
        PatchApplied    = $patchApplied
        FilesRestored   = $filesRestored
        StashesRestored = $stashesRestored
        LogPath         = $logPath
    }
}

$config = Read-Config -Path $ConfigPath
$bundleFolders = Resolve-BundleTargets -Root $BundlePath

$summary = @()
foreach ($folder in $bundleFolders) {
    try {
        $bundle = Read-BundleMetadata -BundleFolder $folder
        $effectiveRoot = if ($TargetRoot) { $TargetRoot }
            elseif ($config.targetRoot) { $config.targetRoot }
            else { $null }
        $targetPath = Resolve-TargetPath -Bundle $bundle -RootOverride $effectiveRoot

        $mirrorPath = Resolve-MirrorPath -Bundle $bundle -CliMirrorRoot $MirrorRoot -Config $config

        $result = Invoke-BundleImport -Bundle $bundle -TargetPath $targetPath -MirrorPath $mirrorPath -SkipClone:($SkipClone -or $config.skipClone) -SkipCleanCheck:($SkipCleanCheck -or $config.skipCleanCheck) -SkipWorkingTree:($SkipWorkingTree -or $config.skipWorkingTree) -SkipStashes:($SkipStashes -or $config.skipStashes) -SkipFiles:($SkipFiles -or $config.skipFiles) -IsDryRun:$DryRun -Force:($Force -or $config.force) -SkipBackup:($SkipBackup -or $config.skipBackup)
        $summary += $result
        Write-Host "Import completed: $($result.Repository)"
    }
    catch {
        Write-Error "Import failed for bundle '$folder': $_"
        $summary += [pscustomobject]@{
            Repository      = Split-Path -Path $folder -Leaf
            TargetPath      = $null
            BackupPath      = $null
            PatchApplied    = $false
            FilesRestored   = 0
            StashesRestored = 0
            LogPath         = $null
            Error           = $_.Exception.Message
        }
    }
}

Write-Host ''
Write-Host 'Import summary:'
foreach ($item in $summary) {
    if ($item.Error) {
        Write-Host " - $($item.Repository): FAILED - $($item.Error)"
    }
    else {
        Write-Host " - $($item.Repository): stashes=$($item.StashesRestored) files=$($item.FilesRestored) patch=$($item.PatchApplied)"
    }
}

if ($DryRun) { Write-Host 'Dry-run completed. No changes were applied.' }
