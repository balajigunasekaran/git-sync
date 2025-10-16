#requires -Version 7.0
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true, Position = 0)]
    [string]$ExportRoot,
    [string]$RepositoryRoot,
    [string]$GitCacheRoot,
    [switch]$SkipClone,
    [switch]$SkipCleanCheck,
    [switch]$SkipWorkingTree,
    [switch]$SkipStashes,
    [switch]$SkipFiles,
    [switch]$SkipBackup,
    [bool]$Resume = $true,
    [ValidateSet('Skip', 'Replace')]
    [string]$WhenExists = 'Skip'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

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

function Get-BundleStatusPath {
    param([string]$BundlePath)

    return Join-Path -Path $BundlePath -ChildPath 'logs/import-status.json'
}

function Read-BundleStatus {
    param($Bundle)

    $path = Get-BundleStatusPath -BundlePath $Bundle.BundlePath
    if (-not (Test-Path -LiteralPath $path)) { return $null }

    try {
        return Get-Content -LiteralPath $path -Raw | ConvertFrom-Json -Depth 6
    }
    catch {
        Write-Warning "Unable to parse bundle status at '$path': $($_.Exception.Message)"
        return $null
    }
}

function Write-BundleStatus {
    param(
        $Bundle,
        [string]$Status,
        [string]$TargetPath,
        [string]$Message,
        [string]$LogPath
    )

    $logsFolder = Join-Path -Path $Bundle.BundlePath -ChildPath 'logs'
    Initialize-Directory -Path $logsFolder | Out-Null

    $payload = [pscustomobject]@{
        status       = $Status
        targetPath   = $TargetPath
        message      = $Message
        logPath      = $LogPath
        updatedOnUtc = (Get-Date).ToUniversalTime().ToString('o')
    }

    $statusPath = Get-BundleStatusPath -BundlePath $Bundle.BundlePath
    $payload | ConvertTo-Json -Depth 6 | Out-File -Encoding ascii -FilePath $statusPath
}

function Resolve-TargetPath {
    param($Bundle, [string]$RootOverride)

    if ($RootOverride) { return [System.IO.Path]::GetFullPath((Join-Path -Path $RootOverride -ChildPath $Bundle.Metadata.repositoryName)) }
    if ($Bundle.Metadata.repositoryPath) { return [System.IO.Path]::GetFullPath($Bundle.Metadata.repositoryPath) }
    throw "Repository path is not defined in metadata and no repository root override was provided."
}

function Resolve-MirrorPath {
    param(
        $Bundle,
        [string]$CliGitCacheRoot
    )

    $repoName = $Bundle.Metadata.repositoryName
    if (-not $repoName) { return $null }

    $candidates = [System.Collections.Generic.List[string]]::new()
    $metadataProperties = $Bundle.Metadata.PSObject.Properties
    $mirrorPathProperty = $metadataProperties.Match('mirrorPath') | Select-Object -First 1

    if ($mirrorPathProperty -and $mirrorPathProperty.Value) {
        $candidates.Add([string]$mirrorPathProperty.Value)
    }

    $mirrorsProperty = $metadataProperties.Match('mirrors') | Select-Object -First 1
    if ($mirrorsProperty -and $null -ne $mirrorsProperty.Value) {
        $mirrors = $mirrorsProperty.Value
        if ($mirrors -is [System.Collections.IDictionary]) {
            if ($mirrors.Contains($repoName)) {
                $value = $mirrors[$repoName]
                if (-not [string]::IsNullOrWhiteSpace($value)) { $candidates.Add([string]$value) }
            }
            foreach ($value in $mirrors.Values) {
                if (-not [string]::IsNullOrWhiteSpace($value)) { $candidates.Add([string]$value) }
            }
        }
        elseif ($mirrors -is [string]) {
            if (-not [string]::IsNullOrWhiteSpace($mirrors)) { $candidates.Add([string]$mirrors) }
        }
        elseif ($mirrors -is [System.Collections.IEnumerable]) {
            foreach ($entry in $mirrors) {
                if (-not [string]::IsNullOrWhiteSpace([string]$entry)) { $candidates.Add([string]$entry) }
            }
        }
        elseif ($mirrors) {
            $candidates.Add([string]$mirrors)
        }
    }

    if ($CliGitCacheRoot) {
        $candidates.Add((Join-Path -Path $CliGitCacheRoot -ChildPath ("$repoName.git")))
        $candidates.Add((Join-Path -Path $CliGitCacheRoot -ChildPath $repoName))
    }

    foreach ($candidate in $candidates) {
        if (-not $candidate) { continue }
        if (Test-Path -LiteralPath $candidate) {
            return (Resolve-Path -LiteralPath $candidate).Path
        }
    }

    return $null
}

function New-GitCacheMirror {
    param(
        [string]$GitCacheRoot,
        [string]$RepositoryName,
        [string]$RemoteUrl
    )

    if (-not $GitCacheRoot -or -not $RepositoryName -or -not $RemoteUrl) { return $null }

    $mirrorFolder = Join-Path -Path $GitCacheRoot -ChildPath ("$RepositoryName.git")
    if (Test-Path -LiteralPath $mirrorFolder) {
        return (Resolve-Path -LiteralPath $mirrorFolder).Path
    }

    Initialize-Directory -Path (Split-Path -Path $mirrorFolder -Parent) | Out-Null
    Write-Host "Seeding Git cache mirror at $mirrorFolder"

    git clone --mirror $RemoteUrl $mirrorFolder
    if ($LASTEXITCODE -ne 0) {
        Write-Warning "Failed to seed Git cache mirror for '$RepositoryName'."
        Remove-Item -LiteralPath $mirrorFolder -Recurse -Force -ErrorAction SilentlyContinue
        return $null
    }

    return (Resolve-Path -LiteralPath $mirrorFolder).Path
}

function Update-GitCacheMirror {
    param([string]$MirrorPath)

    if (-not $MirrorPath -or -not (Test-Path -LiteralPath $MirrorPath)) { return $null }

    Push-Location -LiteralPath $MirrorPath
    try {
        git remote update
        if ($LASTEXITCODE -ne 0) {
            Write-Warning "Failed to update Git cache mirror at '$MirrorPath'."
        }
    }
    finally {
        Pop-Location
    }

    return (Resolve-Path -LiteralPath $MirrorPath).Path
}

function Get-BundleBranchName {
    param($Bundle)

    if (-not $Bundle -or -not $Bundle.Metadata) { return $null }

    $properties = $Bundle.Metadata.PSObject.Properties
    $branchProperty = $properties.Match('currentBranch') | Select-Object -First 1
    if ($branchProperty -and -not [string]::IsNullOrWhiteSpace([string]$branchProperty.Value)) {
        return [string]$branchProperty.Value
    }

    if ($Bundle.Metadata.defaultBranch) {
        return [string]$Bundle.Metadata.defaultBranch
    }

    return $null
}

function Sync-RepositoryState {
    param(
        $Bundle,
        [string]$RepositoryPath,
        $Log
    )

    if (-not $RepositoryPath) { return }

    $headCommit = $Bundle.Metadata.headCommit
    $branchName = Get-BundleBranchName -Bundle $Bundle
    $remoteName = if ($Bundle.Metadata.remoteName) { $Bundle.Metadata.remoteName } else { 'origin' }

    Invoke-GitCommand -RepositoryPath $RepositoryPath -Arguments @('fetch', '--all', '--prune') | Out-Null
    if ($Log) { $Log.Add('Fetched remote updates.') }

    $checkoutPerformed = $false
    if ($headCommit) {
        Invoke-GitCommand -RepositoryPath $RepositoryPath -Arguments @('checkout', '--detach', $headCommit) | Out-Null
        if ($Log) { $Log.Add("Checked out recorded commit $headCommit") }
        $checkoutPerformed = $true

        if ($branchName) {
            Invoke-GitCommand -RepositoryPath $RepositoryPath -Arguments @('branch', '-f', $branchName, $headCommit) | Out-Null
            Invoke-GitCommand -RepositoryPath $RepositoryPath -Arguments @('checkout', $branchName) | Out-Null
            if ($Log) { $Log.Add("Checked out branch $branchName") }

            try {
                Invoke-GitCommand -RepositoryPath $RepositoryPath -Arguments @('branch', '--set-upstream-to', "$remoteName/$branchName", $branchName) | Out-Null
            }
            catch {
                Write-Warning "Unable to set upstream for branch '$branchName': $($_.Exception.Message)"
                if ($Log) { $Log.Add("Warning: upstream not set for $branchName") }
            }
        }
    }
    elseif ($branchName) {
        try {
            Invoke-GitCommand -RepositoryPath $RepositoryPath -Arguments @('checkout', $branchName) | Out-Null
            $checkoutPerformed = $true
        }
        catch {
            Invoke-GitCommand -RepositoryPath $RepositoryPath -Arguments @('checkout', '-b', $branchName, "$remoteName/$branchName") | Out-Null
            $checkoutPerformed = $true
        }

        if ($Log) { $Log.Add("Checked out branch $branchName") }
    }

    if (-not $checkoutPerformed -and $Log) {
        $Log.Add('Repository left on default clone branch.')
    }
}

function Initialize-Directory {
    param([string]$Path)

    if (-not (Test-Path -LiteralPath $Path)) {
        [System.IO.Directory]::CreateDirectory($Path) | Out-Null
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

function Enter-PatchContext {
    param(
        [string]$RepositoryPath,
        [string]$CommitId,
        [string]$BranchName,
        [string]$ContextLabel
    )

    $state = [pscustomobject]@{
        Changed        = $false
        OriginalCommit = $null
        OriginalBranch = $null
    }

    if (-not $CommitId -and -not $BranchName) { return $state }

    $originalCommitOutput = Invoke-GitCommand -RepositoryPath $RepositoryPath -Arguments @('rev-parse', 'HEAD')
    if ($originalCommitOutput) {
        $state.OriginalCommit = ($originalCommitOutput | Select-Object -First 1).Trim()
    }

    try {
        $originalBranchOutput = Invoke-GitCommand -RepositoryPath $RepositoryPath -Arguments @('symbolic-ref', '--quiet', '--short', 'HEAD')
        if ($originalBranchOutput) {
            $state.OriginalBranch = ($originalBranchOutput | Select-Object -First 1).Trim()
        }
    }
    catch {
        $state.OriginalBranch = $null
    }

    if ($CommitId) {
        try {
            Invoke-GitCommand -RepositoryPath $RepositoryPath -Arguments @('checkout', '--detach', $CommitId) | Out-Null
            $state.Changed = $true
            if ($ContextLabel) { Write-Verbose "Checked out commit $CommitId for $ContextLabel." }
            return $state
        }
        catch {
            Write-Warning "Unable to checkout commit '$CommitId' for ${ContextLabel}: $($_.Exception.Message)"
        }
    }

    if ($BranchName) {
        try {
            Invoke-GitCommand -RepositoryPath $RepositoryPath -Arguments @('checkout', $BranchName) | Out-Null
            $state.Changed = $true
            if ($ContextLabel) { Write-Verbose "Checked out branch $BranchName for $ContextLabel." }
            return $state
        }
        catch {
            Write-Warning "Unable to checkout branch '$BranchName' for ${ContextLabel}: $($_.Exception.Message)"
        }
    }

    return $state
}

function Exit-PatchContext {
    param(
        [string]$RepositoryPath,
        $State,
        [string]$ContextLabel
    )

    if (-not $State -or -not $State.Changed) { return }

    if ($State.OriginalBranch) {
        try {
            Invoke-GitCommand -RepositoryPath $RepositoryPath -Arguments @('checkout', $State.OriginalBranch) | Out-Null
            if ($ContextLabel) { Write-Verbose "Restored branch $($State.OriginalBranch) after $ContextLabel." }
            return
        }
        catch {
            throw "Failed to restore branch '$($State.OriginalBranch)' after ${ContextLabel}: $($_.Exception.Message)"
        }
    }

    if ($State.OriginalCommit) {
        try {
            Invoke-GitCommand -RepositoryPath $RepositoryPath -Arguments @('checkout', '--detach', $State.OriginalCommit) | Out-Null
            if ($ContextLabel) { Write-Verbose "Restored commit $($State.OriginalCommit) after $ContextLabel." }
            return
        }
        catch {
            throw "Failed to restore commit '$($State.OriginalCommit)' after ${ContextLabel}: $($_.Exception.Message)"
        }
    }
}

function Initialize-Repository {
    param(
        $Bundle,
        [string]$TargetPath,
        [switch]$SkipClone,
        [string]$MirrorPath
    )

    if (Test-Path -LiteralPath $TargetPath) {
        throw "Repository already exists at '$TargetPath'. Remove it or choose a different target before importing."
    }
    if ($SkipClone) { throw "Repository not found at '$TargetPath' and cloning is disabled." }

    $parent = Split-Path -Path $TargetPath -Parent
    Initialize-Directory -Path $parent | Out-Null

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

    return [System.IO.Path]::GetFullPath($TargetPath)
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

function Initialize-PatchDirectories {
    param(
        [string]$RepositoryPath,
        [string]$PatchPath
    )

    if (-not (Test-Path -LiteralPath $PatchPath)) { return }

    $lines = Get-Content -LiteralPath $PatchPath
    foreach ($line in $lines) {
        if ($line -like '+++ b/*') {
            $relative = $line.Substring(6)
            if ($relative -eq '/dev/null') { continue }
            $normalized = $relative -replace '/', [System.IO.Path]::DirectorySeparatorChar
            $parent = Split-Path -Path $normalized -Parent
            if ([string]::IsNullOrWhiteSpace($parent)) { continue }
            $fullPath = Join-Path -Path $RepositoryPath -ChildPath $parent
            Initialize-Directory -Path $fullPath | Out-Null
        }
    }
}

function Invoke-GitPatch {
    param(
        [string]$RepositoryPath,
        [string]$PatchPath,
        [string]$Context
    )

    if (-not (Test-Path -LiteralPath $PatchPath)) {
        throw "Patch not found at '$PatchPath' for $Context."
    }

    $result = [pscustomobject]@{
        Applied        = $false
        Strategy       = $null
        AlreadyApplied = $false
    }

    Initialize-PatchDirectories -RepositoryPath $RepositoryPath -PatchPath $PatchPath

    Push-Location -LiteralPath $RepositoryPath
    try {
        git apply --whitespace=nowarn $PatchPath | Out-Null
        if ($LASTEXITCODE -eq 0) {
            $result.Applied = $true
            $result.Strategy = 'direct'
            return $result
        }

        git apply --whitespace=nowarn --3way $PatchPath | Out-Null
        if ($LASTEXITCODE -eq 0) {
            $result.Applied = $true
            $result.Strategy = '3-way'
            return $result
        }

        git apply --reverse --check $PatchPath | Out-Null
        if ($LASTEXITCODE -eq 0) {
            $result.AlreadyApplied = $true
            Write-Verbose "Patch already present for $Context; skipping."
            return $result
        }

        throw "Failed to apply $Context from '$PatchPath'."
    }
    finally {
        Pop-Location
    }
}

function Invoke-WorkingPatchRestore {
    param([string]$RepositoryPath, $Bundle)

    $working = $Bundle.Metadata.workingTree
    if (-not $working -or -not $working.patchPath) {
        return [pscustomobject]@{ Applied = $false; Strategy = $null; AlreadyPresent = $false }
    }

    $contextLabel = 'working tree patch'
    $state = Enter-PatchContext -RepositoryPath $RepositoryPath -CommitId $working.commitId -BranchName $working.branchName -ContextLabel $contextLabel
    try {
        $absolute = Get-PatchPath -Bundle $Bundle -RelativePath $working.patchPath
        $patchResult = Invoke-GitPatch -RepositoryPath $RepositoryPath -PatchPath $absolute -Context $contextLabel

        return [pscustomobject]@{
            Applied        = $patchResult.Applied
            Strategy       = if ($patchResult.AlreadyApplied) { 'existing' } else { $patchResult.Strategy }
            AlreadyPresent = $patchResult.AlreadyApplied
        }
    }
    finally {
        Exit-PatchContext -RepositoryPath $RepositoryPath -State $state -ContextLabel $contextLabel
    }
}

function Restore-FileCategory {
    param(
        [string]$RepositoryPath,
        [string]$BundlePath,
        [string]$Category,
        $LogEntries,
        $RollingLog
    )

    $sourceRoot = Join-Path -Path $BundlePath -ChildPath "files/$Category"
    if (-not (Test-Path -LiteralPath $sourceRoot)) { return 0 }

    $items = @(Get-ChildItem -Path $sourceRoot -Recurse -File -ErrorAction SilentlyContinue)
    if (-not $items) { return 0 }

    foreach ($item in $items) {
        $relative = $item.FullName.Substring($sourceRoot.Length).TrimStart([System.IO.Path]::DirectorySeparatorChar, [System.IO.Path]::AltDirectorySeparatorChar)
        $destination = Join-Path -Path $RepositoryPath -ChildPath $relative
        Initialize-Directory -Path (Split-Path -Path $destination -Parent) | Out-Null
        Copy-Item -LiteralPath $item.FullName -Destination $destination -Force

        if ($LogEntries -and $LogEntries.PSObject.Methods.Match('Add').Count -gt 0) {
            $LogEntries.Add("COPY[$Category]: $relative -> $destination")
        }

        if ($RollingLog -and $RollingLog.PSObject.Properties.Match('Queue').Count -gt 0) {
            $RollingLog.Queue.Enqueue("${Category}: $relative")
            $maxEntries = if ($RollingLog.PSObject.Properties.Match('MaxEntries').Count -gt 0 -and $RollingLog.MaxEntries) {
                [int]$RollingLog.MaxEntries
            }
            else { 5 }
            while ($RollingLog.Queue.Count -gt $maxEntries) {
                $null = $RollingLog.Queue.Dequeue()
            }
            Show-RollingLog -RollingLog $RollingLog
        }
    }

    if ($LogEntries -and $LogEntries.PSObject.Methods.Match('Add').Count -gt 0) {
        $LogEntries.Add("CATEGORY[$Category]: restored $($items.Count) files")
    }

    return $items.Count
}

function Test-SupportsVirtualTerminal {
    try {
        if ([System.Console]::IsOutputRedirected) { return $false }
    }
    catch {
        return $false
    }

    try {
        $rendering = $PSStyle.OutputRendering
        if ($rendering -eq 'PlainText') { return $false }
    }
    catch {
        return $false
    }

    return $true
}

function New-RollingLogDisplay {
    param(
        [string]$Label,
        [int]$MaxEntries = 5
    )

    return [pscustomobject]@{
        Label          = $Label
        Queue          = [System.Collections.Generic.Queue[string]]::new()
        MaxEntries     = $MaxEntries
        LinesRendered  = 0
        SupportsDynamic = (Test-SupportsVirtualTerminal)
    }
}

function Show-RollingLog {
    param($RollingLog)

    if (-not $RollingLog) { return }

    if (-not $RollingLog.SupportsDynamic) {
        if ($RollingLog.Queue.Count -gt 0) {
            $latest = $RollingLog.Queue.ToArray()[-1]
            Write-Host "  $($RollingLog.Label): $latest"
        }
        return
    }

    $queue = $RollingLog.Queue
    $lines = @("  $($RollingLog.Label) (last $($queue.Count)):")
    $lines += $queue.ToArray() | ForEach-Object { "    $_" }

    if ([System.Console]::IsOutputRedirected) {
        foreach ($line in $lines) { Write-Host $line }
        $RollingLog.LinesRendered = $lines.Count
        return
    }

    $esc = [char]27
    $rendered = [int]$RollingLog.LinesRendered
    if ($rendered -gt 0) {
        $builder = [System.Text.StringBuilder]::new()
        $null = $builder.AppendFormat("{0}[{1}A", $esc, $rendered)
        for ($i = 0; $i -lt $rendered; $i++) {
            $null = $builder.AppendFormat("{0}[2K", $esc)
            if ($i -lt ($rendered - 1)) {
                $null = $builder.AppendFormat("{0}[1B", $esc)
            }
        }
        if ($rendered -gt 1) {
            $null = $builder.AppendFormat("{0}[{1}A", $esc, $rendered - 1)
        }
        $null = $builder.AppendFormat("{0}[1G", $esc)
        Write-Host -NoNewline $builder.ToString()
    }

    foreach ($line in $lines) {
        Write-Host $line
    }

    $RollingLog.LinesRendered = $lines.Count
}

function Start-ImportLog {
    param(
        [string]$Path,
        [string]$Heading
    )

    if (-not $Path) { return $null }

    $parent = Split-Path -Path $Path -Parent
    Initialize-Directory -Path $parent | Out-Null

    $writer = [System.IO.StreamWriter]::new($Path, $false, [System.Text.Encoding]::ASCII)
    $writer.AutoFlush = $true

    $log = [pscustomobject]@{
        Path   = $Path
        Writer = $writer
    }

    $log | Add-Member -MemberType ScriptMethod -Name Add -Value {
        param([string]$Message)
        if ([string]::IsNullOrWhiteSpace($Message)) {
            $this.Writer.WriteLine()
        }
        else {
            $this.Writer.WriteLine($Message)
        }
    }

    $log | Add-Member -MemberType ScriptMethod -Name Dispose -Value {
        if ($this.Writer) {
            $this.Writer.Flush()
            $this.Writer.Dispose()
        }
    }

    if ($Heading) {
        $log.Add($Heading)
    }

    return $log
}

function New-ImportLogFanout {
    $fanout = [pscustomobject]@{
        Targets = [System.Collections.Generic.List[object]]::new()
        History = [System.Collections.Generic.List[string]]::new()
    }

    $fanout | Add-Member -MemberType ScriptMethod -Name AddTarget -Value {
        param($Target)
        if ($null -ne $Target) {
            $this.Targets.Add($Target)
            foreach ($entry in $this.History) {
                if ($Target.PSObject.Methods.Match('Add').Count -gt 0) {
                    $Target.Add($entry)
                }
            }
        }
        return $this
    }

    $fanout | Add-Member -MemberType ScriptMethod -Name Add -Value {
        param([string]$Message)
        if ($null -ne $Message) {
            $this.History.Add($Message)
        }
        foreach ($target in $this.Targets) {
            if ($target -and $target.PSObject.Methods.Match('Add').Count -gt 0) {
                $target.Add($Message)
            }
        }
    }

    $fanout | Add-Member -MemberType ScriptMethod -Name Dispose -Value {
        foreach ($target in $this.Targets) {
            if ($target -and $target.PSObject.Methods.Match('Dispose').Count -gt 0) {
                $target.Dispose()
            }
        }
        $this.Targets.Clear()
        $this.History.Clear()
    }

    return $fanout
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
    param([string]$RepositoryPath, $Bundle)

    $stashes = @($Bundle.Metadata.stashes)
    if (-not $stashes -or $stashes.Count -eq 0) { return [pscustomobject]@{ Restored = 0; Failures = @() } }

    $ordered = $stashes | Sort-Object {
        try { [datetime]$_.createdOn }
        catch { [datetime]::MinValue }
    }

    $restored = 0
    $failures = [System.Collections.Generic.List[string]]::new()

    Push-Location -LiteralPath $RepositoryPath
    try {
        foreach ($stash in $ordered) {
            $absolute = Get-PatchPath -Bundle $Bundle -RelativePath $stash.patchPath
            $snapshot = $null
            $contextLabel = "stash '$($stash.patchPath)'"
            $state = Enter-PatchContext -RepositoryPath $RepositoryPath -CommitId $stash.commitId -BranchName $stash.branchName -ContextLabel $contextLabel

            try {
                $patchResult = Invoke-GitPatch -RepositoryPath $RepositoryPath -PatchPath $absolute -Context "stash patch '$($stash.patchPath)'"
                if ($patchResult.AlreadyApplied) {
                    Write-Verbose "Stash patch '$($stash.patchPath)' already present; continuing."
                }

                if ($stash.createdOn) { $snapshot = Set-GitTimestampEnvironment -Timestamp $stash.createdOn }
                git stash push --include-untracked -m ($stash.message ?? 'Restored stash') | Out-Null
                if ($LASTEXITCODE -ne 0) { throw "Failed to recreate stash for '$($stash.patchPath)' (exit code $LASTEXITCODE)." }
                $restored++
            }
            catch {
                $failureMessage = "Failed to restore stash '$($stash.patchPath)' from '$absolute': $($_.Exception.Message)"
                Write-Warning $failureMessage
                $failures.Add($failureMessage)
            }
            finally {
                if ($snapshot) { Restore-GitTimestampEnvironment -Snapshot $snapshot }
                Exit-PatchContext -RepositoryPath $RepositoryPath -State $state -ContextLabel $contextLabel
            }
        }
    }
    finally {
        Pop-Location
    }

    return [pscustomobject]@{
        Restored = $restored
        Failures = $failures
    }
}

function New-RepositoryBackup {
    param([string]$RepositoryPath, [string]$BundleRoot)

    if (-not (Test-Path -LiteralPath $RepositoryPath)) { return $null }

    $timestamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $backupRoot = Join-Path -Path $BundleRoot -ChildPath 'backups'
    Initialize-Directory -Path $backupRoot | Out-Null
    $repoName = Split-Path -Path $RepositoryPath -Leaf
    $backupPath = Join-Path -Path $backupRoot -ChildPath "$repoName-$timestamp"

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
        [switch]$SkipBackup
    )

    $bundleLogFolder = Join-Path -Path $Bundle.BundlePath -ChildPath 'logs'
    $bundleLogPath = Join-Path -Path $bundleLogFolder -ChildPath 'import.log'
    $repoLogFolder = $null
    $repoLogPath = $null
    $repoPath = $null
    $repoLogWriter = $null
    $bundleLogWriter = $null
    $logFanout = New-ImportLogFanout
    $result = $null
    $backupPath = $null
    $patchApplied = $false
    $filesRestored = 0
    $stashesRestored = 0
    $stashResult = $null

    try {
        $bundleHeading = "Import started at $(Get-Date -Format o)"
        $bundleLogWriter = Start-ImportLog -Path $bundleLogPath -Heading $bundleHeading
        if ($bundleLogWriter) { $logFanout.AddTarget($bundleLogWriter) }

        $logFanout.Add("Bundle: $($Bundle.BundlePath)")

        $repoPath = Initialize-Repository -Bundle $Bundle -TargetPath $TargetPath -SkipClone:$SkipClone -MirrorPath $MirrorPath

        if ($MirrorPath) {
            $logFanout.Add("Mirror used: $MirrorPath")
        }

        if ($repoPath) {
            # Keep repository logs alongside the bundle to avoid dirtying the clone
            $repoLogFolder = Join-Path -Path $Bundle.BundlePath -ChildPath 'logs/repository'
            $repoLogPath = Join-Path -Path $repoLogFolder -ChildPath 'import.log'
            $repoHeading = "Import started at $(Get-Date -Format o)"
            $repoLogWriter = Start-ImportLog -Path $repoLogPath -Heading $repoHeading
            if ($repoLogWriter) {
                $logFanout.AddTarget($repoLogWriter)
            }
        }

        Sync-RepositoryState -Bundle $Bundle -RepositoryPath $repoPath -Log $logFanout

        if (-not $SkipCleanCheck) {
            Test-CleanWorkingTree -RepositoryPath $repoPath
            $logFanout.Add('Working tree verified clean.')
        }

        if (-not $SkipBackup) {
            $backupPath = New-RepositoryBackup -RepositoryPath $repoPath -BundleRoot $Bundle.BundlePath
            if ($backupPath) { $logFanout.Add("Backup created at $backupPath") }
        }

        if (-not $SkipStashes) {
            $stashResult = Invoke-StashRestore -RepositoryPath $repoPath -Bundle $Bundle
            if ($stashResult -is [System.Array]) {
                $stashResult = $stashResult | Select-Object -Last 1
            }
            $stashesRestored = $stashResult.Restored
            if ($stashesRestored -gt 0) { $logFanout.Add("Stashes recreated: $stashesRestored") }
            foreach ($failure in $stashResult.Failures) {
                $logFanout.Add("Warning: $failure")
            }
        }

        if (-not $SkipWorkingTree) {
            $patchResult = Invoke-WorkingPatchRestore -RepositoryPath $repoPath -Bundle $Bundle
            if ($patchResult.Applied) {
                $patchApplied = $true
                $strategyNote = if ($patchResult.Strategy -eq '3-way') { ' (3-way merge)' } else { '' }
                $logFanout.Add("Working tree patch applied$strategyNote")
            }
            elseif ($patchResult.AlreadyPresent) {
                $logFanout.Add('Working tree changes already present; patch skipped.')
            }
        }

        if (-not $SkipFiles) {
            $fileRollingLog = New-RollingLogDisplay -Label 'Restored files' -MaxEntries 5
            $filesRestored += Restore-FileCategory -RepositoryPath $repoPath -BundlePath $Bundle.BundlePath -Category 'untracked' -LogEntries $logFanout -RollingLog $fileRollingLog
            $filesRestored += Restore-FileCategory -RepositoryPath $repoPath -BundlePath $Bundle.BundlePath -Category 'ignored' -LogEntries $logFanout -RollingLog $fileRollingLog
            if ($filesRestored -gt 0) { $logFanout.Add("Files restored: $filesRestored") }
        }

        $logFanout.Add("Import finished at $(Get-Date -Format o)")

        $result = [pscustomobject]@{
            Repository      = $Bundle.Metadata.repositoryName
            TargetPath      = $repoPath
            BackupPath      = $backupPath
            PatchApplied    = $patchApplied
            FilesRestored   = $filesRestored
            StashesRestored = $stashesRestored
            StashFailures   = if ($null -ne $stashResult) { @($stashResult.Failures) } else { @() }
            LogPath         = $bundleLogPath
            RepositoryLog   = $repoLogPath
            Error           = $null
            Skipped         = $false
        }

        Write-BundleStatus -Bundle $Bundle -Status 'success' -TargetPath $repoPath -Message 'Import completed successfully.' -LogPath $bundleLogPath
    }
    catch {
        $errorMessage = "ERROR: $($_.Exception.Message)"
        $logFanout.Add($errorMessage)
        $_.Exception.Data['GitSyncImportLogPath'] = $bundleLogPath
        if ($repoLogPath) { $_.Exception.Data['GitSyncRepoImportLogPath'] = $repoLogPath }
        $recordedPath = if ($repoPath) { $repoPath } else { $TargetPath }
        Write-BundleStatus -Bundle $Bundle -Status 'failure' -TargetPath $recordedPath -Message $_.Exception.Message -LogPath $bundleLogPath
        throw
    }
    finally {
        $logFanout.Dispose()
    }

    return $result
}

$bundleFolders = Resolve-BundleTargets -Root $ExportRoot

if (-not $GitCacheRoot) {
    $GitCacheRoot = Join-Path ([System.IO.Path]::GetTempPath()) 'git-sync-cache'
}

$GitCacheRoot = Initialize-Directory -Path $GitCacheRoot

$summary = @()
foreach ($folder in $bundleFolders) {
    try {
        $bundle = Read-BundleMetadata -BundleFolder $folder
        $effectiveRoot = if ($RepositoryRoot) { $RepositoryRoot } else { $null }
        $targetPath = Resolve-TargetPath -Bundle $bundle -RootOverride $effectiveRoot

        $statusInfo = Read-BundleStatus -Bundle $bundle

        if ($statusInfo -and $statusInfo.status -eq 'failure' -and $statusInfo.targetPath -and [System.String]::Equals($statusInfo.targetPath, $targetPath, [System.StringComparison]::OrdinalIgnoreCase) -and (Test-Path -LiteralPath $targetPath)) {
            Write-Host "Detected previous failed restore; removing $targetPath"
            try {
                Remove-Item -LiteralPath $targetPath -Recurse -Force -ErrorAction Stop
            }
            catch {
                Write-Warning "Failed to remove '$targetPath' prior to retry: $($_.Exception.Message)"
            }
        }

        if ($WhenExists -eq 'Replace' -and (Test-Path -LiteralPath $targetPath)) {
            Write-Host "Replacing existing repository at $targetPath"
            try {
                Remove-Item -LiteralPath $targetPath -Recurse -Force -ErrorAction Stop
            }
            catch {
                throw "Unable to remove existing repository at '$targetPath': $($_.Exception.Message)"
            }
        }

        if ($Resume -and $statusInfo -and $statusInfo.status -eq 'success' -and $statusInfo.targetPath -and [System.String]::Equals($statusInfo.targetPath, $targetPath, [System.StringComparison]::OrdinalIgnoreCase) -and (Test-Path -LiteralPath $targetPath)) {
            Write-Host "Skipping import for $($bundle.Metadata.repositoryName); previous restore succeeded at $targetPath."
            $summary += [pscustomobject]@{
                Repository      = $bundle.Metadata.repositoryName
                TargetPath      = $targetPath
                BackupPath      = $null
                PatchApplied    = $false
                FilesRestored   = 0
                StashesRestored = 0
                StashFailures   = @()
                LogPath         = $statusInfo.logPath
                RepositoryLog   = $null
                Error           = $null
                Skipped         = $true
            }
            continue
        }

        $mirrorPath = Resolve-MirrorPath -Bundle $bundle -CliGitCacheRoot $GitCacheRoot

    if (-not $mirrorPath -and -not $SkipClone -and $bundle.Metadata.repositoryUrl) {
            $mirrorPath = New-GitCacheMirror -GitCacheRoot $GitCacheRoot -RepositoryName $bundle.Metadata.repositoryName -RemoteUrl $bundle.Metadata.repositoryUrl
        }
        elseif ($mirrorPath -and $mirrorPath.StartsWith($GitCacheRoot, [System.StringComparison]::OrdinalIgnoreCase)) {
            $updatedPath = Update-GitCacheMirror -MirrorPath $mirrorPath
            if ($updatedPath) { $mirrorPath = $updatedPath }
        }

        $result = Invoke-BundleImport -Bundle $bundle -TargetPath $targetPath -MirrorPath $mirrorPath -SkipClone:$SkipClone -SkipCleanCheck:$SkipCleanCheck -SkipWorkingTree:$SkipWorkingTree -SkipStashes:$SkipStashes -SkipFiles:$SkipFiles -SkipBackup:$SkipBackup
        if ($result -is [System.Array]) {
            $result = $result | Select-Object -Last 1
        }
        $summary += $result
        if ($result -and $result.PSObject.Properties.Match('Repository').Count -gt 0) {
            Write-Host "Import completed: $($result.Repository)"
        }
        else {
            $resultType = if ($result) { $result.GetType().FullName } else { 'null' }
            Write-Warning "Import completed with unexpected result type '$resultType'."
        }
    }
    catch {
        Write-Error "Import failed for bundle '$folder': $_"
        $bundleLogPath = $null
        $repoLogPath = $null
        if ($_.Exception.Data.Contains('GitSyncImportLogPath')) {
            $bundleLogPath = $_.Exception.Data['GitSyncImportLogPath']
        }
        if ($_.Exception.Data.Contains('GitSyncRepoImportLogPath')) {
            $repoLogPath = $_.Exception.Data['GitSyncRepoImportLogPath']
        }
        $summary += [pscustomobject]@{
            Repository      = Split-Path -Path $folder -Leaf
            TargetPath      = $null
            BackupPath      = $null
            PatchApplied    = $false
            FilesRestored   = 0
            StashesRestored = 0
            StashFailures   = @()
            LogPath         = $bundleLogPath
            RepositoryLog   = $repoLogPath
            Error           = $_.Exception.Message
            Skipped         = $false
        }
    }
}

Write-Host ''
Write-Host 'Import summary:'
foreach ($item in $summary) {
    if (-not $item -or $item.PSObject.Properties.Match('Error').Count -eq 0) {
        Write-Warning 'Summary entry missing expected metadata.'
        continue
    }

    if ($item.Skipped) {
        Write-Host " - $($item.Repository): SKIPPED (already restored)"
        if ($item.LogPath) {
            Write-Host "   Last log: $($item.LogPath)"
        }
        continue
    }

    if ($item.Error) {
        Write-Host " - $($item.Repository): FAILED - $($item.Error)"
    }
    else {
        Write-Host " - $($item.Repository): stashes=$($item.StashesRestored) files=$($item.FilesRestored) patch=$($item.PatchApplied)"
        if ($item.RepositoryLog) {
            Write-Host "   Log: $($item.RepositoryLog)"
        }
        if ($item.StashFailures -and $item.StashFailures.Count -gt 0) {
            foreach ($warning in $item.StashFailures) {
                Write-Host "   Warning: $warning"
            }
        }
    }
}

