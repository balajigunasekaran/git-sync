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
    [bool]$Resume = $true,
    [ValidateSet('Skip', 'Replace')]
    [string]$WhenExists = 'Skip'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$script:CurrentLogTarget = $null
$script:RemoteNameCache = @{}

function Add-LogEntry {
    param(
        [Parameter(Mandatory = $true)][string]$Message,
        $Log
    )

    if ([string]::IsNullOrWhiteSpace($Message)) { return }
    if ($null -eq $Log) { $Log = $script:CurrentLogTarget }
    if ($Log -and $Log.PSObject.Methods.Match('Add').Count -gt 0) {
        $Log.Add($Message)
    }
}

function Invoke-WithSuppressedProgress {
    param([Parameter(Mandatory = $true)][scriptblock]$Action)

    $previous = $ProgressPreference
    try {
        $ProgressPreference = 'SilentlyContinue'
        & $Action
    }
    finally {
        $ProgressPreference = $previous
    }
}

function Write-ConsoleMessage {
    param(
        [Parameter(Mandatory = $true)][string]$Message,
        [ValidateSet('Default', 'Info', 'Success', 'Warning', 'Error', 'Highlight')]
        [string]$Style = 'Default'
    )

    $color = switch ($Style) {
        'Info' { 'Cyan' }
        'Success' { 'Green' }
        'Warning' { 'Yellow' }
        'Error' { 'Red' }
        'Highlight' { 'Magenta' }
        default { $null }
    }

    $params = @{ Object = $Message }
    if ($color) {
        $params['ForegroundColor'] = $color
    }

    Write-Host @params
}

function Move-PathWithTimestamp {
    param([Parameter(Mandatory = $true)][string]$Path)

    if (-not (Test-Path -LiteralPath $Path)) { return $null }

    $parent = Split-Path -Path $Path -Parent
    $leaf = Split-Path -Path $Path -Leaf
    $timestamp = Get-Date -Format 'yyyyMMddHHmmss'
    $candidateLeaf = "${leaf}_${timestamp}"
    $destination = if ($parent) {
        Join-Path -Path $parent -ChildPath $candidateLeaf
    }
    else {
        $candidateLeaf
    }

    $suffix = 1
    while (Test-Path -LiteralPath $destination) {
        $candidateLeaf = "${leaf}_${timestamp}_${suffix}"
        $destination = if ($parent) {
            Join-Path -Path $parent -ChildPath $candidateLeaf
        }
        else {
            $candidateLeaf
        }
        $suffix++
    }

    Move-Item -LiteralPath $Path -Destination $destination -Force
    return $destination
}

function Get-RepositoryPrimaryRemote {
    param([Parameter(Mandatory = $true)][string]$RepositoryPath)

    $normalized = ([System.IO.Path]::GetFullPath($RepositoryPath)).ToLowerInvariant()
    if ($script:RemoteNameCache.ContainsKey($normalized)) {
        return $script:RemoteNameCache[$normalized]
    }

    try {
        $remotes = Invoke-GitCommand -RepositoryPath $RepositoryPath -Arguments @('remote')
        if ($remotes) {
            $remote = ($remotes | Select-Object -First 1).Trim()
            if ($remote) {
                $script:RemoteNameCache[$normalized] = $remote
                return $remote
            }
        }
    }
    catch {
    Write-Verbose "Falling back to default remote name 'origin' for ${RepositoryPath}: $($_.Exception.Message)"
    }

    $script:RemoteNameCache[$normalized] = 'origin'
    return 'origin'
}

function Invoke-GitContextFetch {
    param(
        [Parameter(Mandatory = $true)][string]$RepositoryPath,
        [string]$CommitId,
        [string]$BranchName,
        [string]$ContextLabel
    )

    $remote = Get-RepositoryPrimaryRemote -RepositoryPath $RepositoryPath
    $fetched = $false

    if ($BranchName) {
        try {
            Invoke-GitCommand -RepositoryPath $RepositoryPath -Arguments @('fetch', '--no-tags', $remote, $BranchName) | Out-Null
            Write-Verbose "Fetched branch $BranchName from $remote for $ContextLabel."
            $fetched = $true
        }
        catch {
            Write-Verbose "Fetch of branch $BranchName from $remote for $ContextLabel failed: $($_.Exception.Message)"
        }
    }

    if (-not $fetched -and $CommitId) {
        try {
            Invoke-GitCommand -RepositoryPath $RepositoryPath -Arguments @('fetch', '--no-tags', $remote, $CommitId) | Out-Null
            Write-Verbose "Fetched commit $CommitId from $remote for $ContextLabel."
            $fetched = $true
        }
        catch {
            Write-Verbose "Fetch of commit $CommitId from $remote for $ContextLabel failed: $($_.Exception.Message)"
        }
    }

    return $fetched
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
    Write-ConsoleMessage -Message "Seeding Git cache mirror at $mirrorFolder" -Style 'Info'
    try {
        Invoke-GitCommand -RepositoryPath (Split-Path -Path $mirrorFolder -Parent) -Arguments @('clone', '--mirror', $RemoteUrl, $mirrorFolder) | Out-Null
    }
    catch {
    Write-Warning "Failed to seed Git cache mirror for '$RepositoryName'."
    Invoke-WithSuppressedProgress { Remove-Item -LiteralPath $mirrorFolder -Recurse -Force -ErrorAction SilentlyContinue }
        return $null
    }

    return (Resolve-Path -LiteralPath $mirrorFolder).Path
}

function Update-GitCacheMirror {
    param([string]$MirrorPath)

    if (-not $MirrorPath -or -not (Test-Path -LiteralPath $MirrorPath)) { return $null }

    try {
        Invoke-GitCommand -RepositoryPath $MirrorPath -Arguments @('remote', 'update') | Out-Null
    }
    catch {
        Write-Warning "Failed to update Git cache mirror at '$MirrorPath'."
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
    $defaultBranch = if ($Bundle.Metadata.defaultBranch) { [string]$Bundle.Metadata.defaultBranch } else { $null }

    Invoke-GitCommand -RepositoryPath $RepositoryPath -Arguments @('fetch', '--all', '--prune') | Out-Null
    if ($Log) { $Log.Add('Fetched remote updates.') }

    $checkoutPerformed = $false
    $commitCheckedOut = $false

    if ($headCommit) {
        $attemptedFetch = $false
        while (-not $commitCheckedOut) {
            try {
                Invoke-GitCommand -RepositoryPath $RepositoryPath -Arguments @('checkout', '--detach', $headCommit) | Out-Null
                if ($Log) { $Log.Add("Checked out recorded commit $headCommit") }
                $commitCheckedOut = $true
                $checkoutPerformed = $true
            }
            catch {
                if (-not $attemptedFetch) {
                    $attemptedFetch = $true
                    $fetched = Invoke-GitContextFetch -RepositoryPath $RepositoryPath -CommitId $headCommit -BranchName $branchName -ContextLabel 'recorded commit'
                    if ($fetched) { continue }
                }

                $warning = "Unable to checkout recorded commit '$headCommit': $($_.Exception.Message)"
                Write-Warning $warning
                if ($Log) { $Log.Add("Warning: $warning") }
                break
            }
        }
    }

    $branchCheckedOut = $false
    if ($branchName) {
        if ($commitCheckedOut) {
            try {
                Invoke-GitCommand -RepositoryPath $RepositoryPath -Arguments @('branch', '-f', $branchName, $headCommit) | Out-Null
            }
            catch {
                $warning = "Unable to fast-forward branch '$branchName' to '$headCommit': $($_.Exception.Message)"
                Write-Warning $warning
                if ($Log) { $Log.Add("Warning: $warning") }
            }
        }

        $attemptedFetchForBranch = $false
        while (-not $branchCheckedOut) {
            try {
                Invoke-GitCommand -RepositoryPath $RepositoryPath -Arguments @('checkout', $branchName) | Out-Null
                $branchCheckedOut = $true
                $checkoutPerformed = $true
                if ($Log) { $Log.Add("Checked out branch $branchName") }
                break
            }
            catch {
                if (-not $attemptedFetchForBranch) {
                    $attemptedFetchForBranch = $true
                    $fetchedBranch = Invoke-GitContextFetch -RepositoryPath $RepositoryPath -CommitId $headCommit -BranchName $branchName -ContextLabel "branch '$branchName'"
                    if ($fetchedBranch) { continue }
                }

                try {
                    Invoke-GitCommand -RepositoryPath $RepositoryPath -Arguments @('checkout', '-b', $branchName, "$remoteName/$branchName") | Out-Null
                    $branchCheckedOut = $true
                    $checkoutPerformed = $true
                    if ($Log) { $Log.Add("Created branch $branchName from $remoteName/$branchName") }
                    break
                }
                catch {
                    $warning = "Unable to checkout branch '$branchName': $($_.Exception.Message)"
                    Write-Warning $warning
                    if ($Log) { $Log.Add("Warning: $warning") }
                    break
                }
            }
        }

        if ($branchCheckedOut) {
            try {
                Invoke-GitCommand -RepositoryPath $RepositoryPath -Arguments @('branch', '--set-upstream-to', "$remoteName/$branchName", $branchName) | Out-Null
            }
            catch {
                $warning = "Unable to set upstream for branch '$branchName': $($_.Exception.Message)"
                Write-Warning $warning
                if ($Log) { $Log.Add("Warning: upstream not set for $branchName") }
            }
        }
    }

    if (-not $checkoutPerformed -and $defaultBranch -and $defaultBranch -ne $branchName) {
        $attemptedFetchDefault = $false
        while (-not $checkoutPerformed) {
            try {
                Invoke-GitCommand -RepositoryPath $RepositoryPath -Arguments @('checkout', $defaultBranch) | Out-Null
                $checkoutPerformed = $true
                if ($Log) { $Log.Add("Checked out fallback branch $defaultBranch") }
                break
            }
            catch {
                if (-not $attemptedFetchDefault) {
                    $attemptedFetchDefault = $true
                    $fetchedDefault = Invoke-GitContextFetch -RepositoryPath $RepositoryPath -CommitId $null -BranchName $defaultBranch -ContextLabel "fallback branch '$defaultBranch'"
                    if ($fetchedDefault) { continue }
                }

                $warning = "Unable to checkout fallback branch '$defaultBranch': $($_.Exception.Message)"
                Write-Warning $warning
                if ($Log) { $Log.Add("Warning: $warning") }
                break
            }
        }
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
    param(
        [string]$RepositoryPath,
        [string[]]$Arguments,
        $Log = $null
    )

    $formattedArgs = $Arguments | ForEach-Object {
        if ($_ -match '\s') { '"' + $_.Replace('"', '`"') + '"' } else { $_ }
    }
    $commandText = "git " + ($formattedArgs -join ' ')
    $displayPath = if ($RepositoryPath) { $RepositoryPath } else { (Get-Location).ProviderPath }
    Add-LogEntry -Log $Log -Message "CMD START: [$displayPath] $commandText"

    Push-Location -LiteralPath $RepositoryPath
    try {
        $output = git @Arguments
        $exitCode = $LASTEXITCODE
        if ($exitCode -ne 0) {
            Add-LogEntry -Log $Log -Message "CMD FAIL ($exitCode): [$displayPath] $commandText"
            throw "Git command failed (exit $exitCode): git $($formattedArgs -join ' ')"
        }

        if ($output) {
            foreach ($line in $output) {
                Add-LogEntry -Log $Log -Message "CMD OUT: $line"
            }
        }

        Add-LogEntry -Log $Log -Message "CMD END: [$displayPath] $commandText (exit 0)"
        return $output
    }
    finally {
        Pop-Location
    }
}

function Restore-WorkingTreeState {
    param([Parameter(Mandatory = $true)][string]$RepositoryPath)

    try {
        Invoke-GitCommand -RepositoryPath $RepositoryPath -Arguments @('reset', '--hard', 'HEAD') | Out-Null
    }
    catch {
        Write-Warning "Failed to reset working tree at '$RepositoryPath': $($_.Exception.Message)"
    }

    try {
        Invoke-GitCommand -RepositoryPath $RepositoryPath -Arguments @('clean', '-fd') | Out-Null
    }
    catch {
        Write-Warning "Failed to clean working tree at '$RepositoryPath': $($_.Exception.Message)"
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
        $attemptedFetch = $false
        while ($true) {
            try {
                Invoke-GitCommand -RepositoryPath $RepositoryPath -Arguments @('checkout', '--detach', $CommitId) | Out-Null
                $state.Changed = $true
                if ($ContextLabel) { Write-Verbose "Checked out commit $CommitId for $ContextLabel." }
                return $state
            }
            catch {
                if (-not $attemptedFetch) {
                    $attemptedFetch = $true
                    $fetched = Invoke-GitContextFetch -RepositoryPath $RepositoryPath -CommitId $CommitId -BranchName $BranchName -ContextLabel $ContextLabel
                    if ($fetched) { continue }
                }
                Write-Warning "Unable to checkout commit '$CommitId' for ${ContextLabel}: $($_.Exception.Message)"
                break
            }
        }
    }

    if ($BranchName) {
        $attemptedFetch = $false
        while ($true) {
            try {
                Invoke-GitCommand -RepositoryPath $RepositoryPath -Arguments @('checkout', $BranchName) | Out-Null
                $state.Changed = $true
                if ($ContextLabel) { Write-Verbose "Checked out branch $BranchName for $ContextLabel." }
                return $state
            }
            catch {
                if (-not $attemptedFetch) {
                    $attemptedFetch = $true
                    $fetched = Invoke-GitContextFetch -RepositoryPath $RepositoryPath -CommitId $CommitId -BranchName $BranchName -ContextLabel $ContextLabel
                    if ($fetched) { continue }
                }
                Write-Warning "Unable to checkout branch '$BranchName' for ${ContextLabel}: $($_.Exception.Message)"
                break
            }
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
        [string]$MirrorPath,
        $Log = $null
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
    $cloneMessage = "Cloning from mirror $MirrorPath to $TargetPath"
    Write-ConsoleMessage -Message $cloneMessage -Style 'Info'
        Add-LogEntry -Log $Log -Message $cloneMessage
        Invoke-GitCommand -RepositoryPath $parent -Arguments @('clone', $MirrorPath, $TargetPath) -Log $Log | Out-Null

        Invoke-GitCommand -RepositoryPath $TargetPath -Arguments @('remote', 'set-url', $remoteName, $remoteUrl) -Log $Log | Out-Null
    }
    else {
    $cloneMessage = "Cloning $remoteUrl to $TargetPath"
    Write-ConsoleMessage -Message $cloneMessage -Style 'Info'
        Add-LogEntry -Log $Log -Message $cloneMessage
        Invoke-GitCommand -RepositoryPath $parent -Arguments @('clone', $remoteUrl, $TargetPath) -Log $Log | Out-Null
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
        $cmdDirect = "git apply --whitespace=nowarn $PatchPath"
        Add-LogEntry -Message "CMD START: [$RepositoryPath] $cmdDirect"
        git apply --whitespace=nowarn $PatchPath | Out-Null
        $exitCode = $LASTEXITCODE
        if ($exitCode -eq 0) {
            Add-LogEntry -Message "CMD END: [$RepositoryPath] $cmdDirect (exit 0)"
            $result.Applied = $true
            $result.Strategy = 'direct'
            return $result
        }
        Add-LogEntry -Message "CMD FAIL ($exitCode): [$RepositoryPath] $cmdDirect"

        $cmdThreeWay = "git apply --whitespace=nowarn --3way $PatchPath"
        Add-LogEntry -Message "CMD START: [$RepositoryPath] $cmdThreeWay"
        git apply --whitespace=nowarn --3way $PatchPath | Out-Null
        $exitCode = $LASTEXITCODE
        if ($exitCode -eq 0) {
            Add-LogEntry -Message "CMD END: [$RepositoryPath] $cmdThreeWay (exit 0)"
            $result.Applied = $true
            $result.Strategy = '3-way'
            return $result
        }
        Add-LogEntry -Message "CMD FAIL ($exitCode): [$RepositoryPath] $cmdThreeWay"

        $cmdCheck = "git apply --reverse --check $PatchPath"
        Add-LogEntry -Message "CMD START: [$RepositoryPath] $cmdCheck"
        git apply --reverse --check $PatchPath | Out-Null
        $exitCode = $LASTEXITCODE
        if ($exitCode -eq 0) {
            Add-LogEntry -Message "CMD END: [$RepositoryPath] $cmdCheck (exit 0)"
            $result.AlreadyApplied = $true
            Write-Verbose "Patch already present for $Context; skipping."
            return $result
        }
        Add-LogEntry -Message "CMD FAIL ($exitCode): [$RepositoryPath] $cmdCheck"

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
    param(
        [string]$RepositoryPath,
        $Bundle,
        $Log
    )

    $stashes = @($Bundle.Metadata.stashes)
    if (-not $stashes -or $stashes.Count -eq 0) { return [pscustomobject]@{ Restored = 0; Failures = @() } }

    $ordered = $stashes | Sort-Object {
        try { [datetime]$_.createdOn }
        catch { [datetime]::MinValue }
    }

    $restored = 0
    $failures = [System.Collections.Generic.List[string]]::new()

    foreach ($stash in $ordered) {
            $identifier = if ($stash.identifier) { [string]$stash.identifier } else { $null }
            $patchPath = if ($stash.patchPath) { [string]$stash.patchPath } else { $null }
            $stashLabel = if ($identifier -and $patchPath) { "$identifier ($patchPath)" } elseif ($identifier) { $identifier } elseif ($patchPath) { $patchPath } else { 'stash' }
            Add-LogEntry -Log $Log -Message "Stash restore starting: $stashLabel"
            Write-ConsoleMessage -Message "[stash] starting: $stashLabel" -Style 'Info'
            $absolute = Get-PatchPath -Bundle $Bundle -RelativePath $stash.patchPath
            $snapshot = $null
            $contextLabel = "stash '$($stash.patchPath)'"
            $state = Enter-PatchContext -RepositoryPath $RepositoryPath -CommitId $stash.commitId -BranchName $stash.branchName -ContextLabel $contextLabel

            try {
                $patchResult = Invoke-GitPatch -RepositoryPath $RepositoryPath -PatchPath $absolute -Context "stash patch '$($stash.patchPath)'"
                if ($patchResult.AlreadyApplied) {
                    Write-Verbose "Stash patch '$($stash.patchPath)' already present; continuing."
                    Add-LogEntry -Log $Log -Message "Stash restore skipped (already present): $stashLabel"
                    Write-ConsoleMessage -Message "[stash] already present: $stashLabel" -Style 'Warning'
                }

                if ($stash.createdOn) { $snapshot = Set-GitTimestampEnvironment -Timestamp $stash.createdOn }
                $stashMessage = if ($stash.message) { [string]$stash.message } else { 'Restored stash' }
                Invoke-GitCommand -RepositoryPath $RepositoryPath -Arguments @('stash', 'push', '--include-untracked', '-m', $stashMessage) -Log $Log | Out-Null
                $restored++
                Add-LogEntry -Log $Log -Message "Stash restore succeeded: $stashLabel"
                Write-ConsoleMessage -Message "[stash] succeeded: $stashLabel" -Style 'Success'
            }
            catch {
                $failureMessage = "Failed to restore stash '$($stash.patchPath)' from '$absolute': $($_.Exception.Message)"
                Write-Warning $failureMessage
                $failures.Add($failureMessage)
                Add-LogEntry -Log $Log -Message "Stash restore failed: $stashLabel"
                Write-ConsoleMessage -Message "[stash] failed: $stashLabel" -Style 'Error'
                Restore-WorkingTreeState -RepositoryPath $RepositoryPath
            }
            finally {
                if ($snapshot) { Restore-GitTimestampEnvironment -Snapshot $snapshot }
                Exit-PatchContext -RepositoryPath $RepositoryPath -State $state -ContextLabel $contextLabel
            }
    }

    return [pscustomobject]@{
        Restored = $restored
        Failures = $failures
    }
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
        [switch]$SkipFiles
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
    $patchApplied = $false
    $filesRestored = 0
    $stashesRestored = 0
    $stashFailureMessages = @()
    $stashResult = $null
    $previousLogTarget = $script:CurrentLogTarget

    try {
        $bundleHeading = "Import started at $(Get-Date -Format o)"
        $bundleLogWriter = Start-ImportLog -Path $bundleLogPath -Heading $bundleHeading
        if ($bundleLogWriter) { $logFanout.AddTarget($bundleLogWriter) }

        $logFanout.Add("Bundle: $($Bundle.BundlePath)")
        $script:CurrentLogTarget = $logFanout

    $repoPath = Initialize-Repository -Bundle $Bundle -TargetPath $TargetPath -SkipClone:$SkipClone -MirrorPath $MirrorPath -Log $logFanout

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

        if (-not $SkipStashes) {
            $stashResult = Invoke-StashRestore -RepositoryPath $repoPath -Bundle $Bundle -Log $logFanout
            if ($stashResult -is [System.Array]) {
                $stashResult = $stashResult | Select-Object -Last 1
            }
            $stashesRestored = $stashResult.Restored
            if ($stashesRestored -gt 0) { $logFanout.Add("Stashes recreated: $stashesRestored") }
            $stashFailureMessages = @($stashResult.Failures | Where-Object { $_ })
            foreach ($failure in $stashFailureMessages) {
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

        $logFanout.Add('Import summary table:')
        $logFanout.Add('| Metric            | Value |')
        $logFanout.Add('|-------------------|-------|')
        $logFanout.Add("| Stashes recreated | $stashesRestored |")
        $logFanout.Add("| Working patch     | $patchApplied |")
        $logFanout.Add("| Files restored    | $filesRestored |")
        $logFanout.Add("| Stash failures    | $($stashFailureMessages.Count) |")

        $logFanout.Add("Import finished at $(Get-Date -Format o)")

        $result = [pscustomobject]@{
            Repository      = $Bundle.Metadata.repositoryName
            TargetPath      = $repoPath
            PatchApplied    = $patchApplied
            FilesRestored   = $filesRestored
            StashesRestored = $stashesRestored
            StashFailures   = $stashFailureMessages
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
        $script:CurrentLogTarget = $previousLogTarget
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
            Write-ConsoleMessage -Message "Detected previous failed restore; archiving $targetPath" -Style 'Warning'
            try {
                $archivedPath = Move-PathWithTimestamp -Path $targetPath
                if ($archivedPath) {
                    Write-ConsoleMessage -Message "Archived previous restore to $archivedPath" -Style 'Info'
                }
            }
            catch {
                Write-Warning "Failed to archive '$targetPath' prior to retry: $($_.Exception.Message)"
            }
        }

        if ($WhenExists -eq 'Replace' -and (Test-Path -LiteralPath $targetPath)) {
            Write-ConsoleMessage -Message "Replacing existing repository at $targetPath" -Style 'Warning'
            try {
                $archivedPath = Move-PathWithTimestamp -Path $targetPath
                if ($archivedPath) {
                    Write-ConsoleMessage -Message "Archived existing repository to $archivedPath" -Style 'Info'
                }
                else {
                    throw "Archive target path could not be determined."
                }
            }
            catch {
                throw "Unable to archive existing repository at '$targetPath': $($_.Exception.Message)"
            }
        }

        if ($Resume -and $statusInfo -and $statusInfo.status -eq 'success' -and $statusInfo.targetPath -and [System.String]::Equals($statusInfo.targetPath, $targetPath, [System.StringComparison]::OrdinalIgnoreCase) -and (Test-Path -LiteralPath $targetPath)) {
            Write-ConsoleMessage -Message "Skipping import for $($bundle.Metadata.repositoryName); previous restore succeeded at $targetPath." -Style 'Info'
            $summary += [pscustomobject]@{
                Repository      = $bundle.Metadata.repositoryName
                TargetPath      = $targetPath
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

    $result = Invoke-BundleImport -Bundle $bundle -TargetPath $targetPath -MirrorPath $mirrorPath -SkipClone:$SkipClone -SkipCleanCheck:$SkipCleanCheck -SkipWorkingTree:$SkipWorkingTree -SkipStashes:$SkipStashes -SkipFiles:$SkipFiles
        if ($result -is [System.Array]) {
            $result = $result | Select-Object -Last 1
        }
        $summary += $result
        if ($result -and $result.PSObject.Properties.Match('Repository').Count -gt 0) {
            Write-ConsoleMessage -Message "Import completed: $($result.Repository)" -Style 'Success'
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
Write-ConsoleMessage -Message 'Import summary:' -Style 'Highlight'
$consoleRows = [System.Collections.Generic.List[pscustomobject]]::new()
foreach ($item in $summary) {
    if (-not $item -or $item.PSObject.Properties.Match('Error').Count -eq 0) {
        Write-Warning 'Summary entry missing expected metadata.'
        continue
    }

    if ($item.Skipped) {
    Write-ConsoleMessage -Message " - $($item.Repository): SKIPPED (already restored)" -Style 'Info'
        if ($item.LogPath) {
            Write-ConsoleMessage -Message "   Last log: $($item.LogPath)" -Style 'Info'
        }
        continue
    }

    if ($item.Error) {
    Write-ConsoleMessage -Message " - $($item.Repository): FAILED - $($item.Error)" -Style 'Error'
    }
    else {
    Write-ConsoleMessage -Message " - $($item.Repository): stashes=$($item.StashesRestored) files=$($item.FilesRestored) patch=$($item.PatchApplied)" -Style 'Success'
        if ($item.RepositoryLog) {
            Write-ConsoleMessage -Message "   Log: $($item.RepositoryLog)" -Style 'Info'
        }
        $stashWarnings = @()
        if ($item.PSObject.Properties.Match('StashFailures').Count -gt 0 -and $null -ne $item.StashFailures) {
            $stashWarnings = @($item.StashFailures | Where-Object { $_ })
        }

        if ($stashWarnings.Count -gt 0) {
            foreach ($warning in $stashWarnings) {
                Write-ConsoleMessage -Message "   Warning: $warning" -Style 'Warning'
            }
        }
    }

    $statusLabel = if ($item.Error) {
        'FAILED'
    }
    elseif ($item.Skipped) {
        'SKIPPED'
    }
    else {
        'OK'
    }

    $consoleRows.Add([pscustomobject]@{
        Repository = $item.Repository
        Status     = $statusLabel
        Stashes    = $item.StashesRestored
        Files      = $item.FilesRestored
        Patch      = $item.PatchApplied
    })
}

if ($consoleRows.Count -gt 0) {
    $nameLengths = $consoleRows | ForEach-Object { ($_.Repository ?? '').Length }
    $nameWidth = if ($nameLengths) {
        [Math]::Max(10, ($nameLengths | Measure-Object -Maximum).Maximum)
    }
    else { 10 }

    $header = "{0} | {1} | {2} | {3} | {4}" -f 'Repository'.PadRight($nameWidth), 'Status'.PadRight(7), 'Stashes'.PadLeft(7), 'Files'.PadLeft(5), 'Patch'.PadLeft(5)
    $separator = ('-' * $nameWidth) + '-|--------|---------|-------|-----'
    Write-ConsoleMessage -Message 'Summary table:' -Style 'Highlight'
    Write-ConsoleMessage -Message $header -Style 'Info'
    Write-ConsoleMessage -Message $separator -Style 'Info'
    foreach ($row in $consoleRows) {
        $line = "{0} | {1} | {2} | {3} | {4}" -f ($row.Repository ?? '').PadRight($nameWidth), $row.Status.PadRight(7), ($row.Stashes ?? 0).ToString().PadLeft(7), ($row.Files ?? 0).ToString().PadLeft(5), ($row.Patch ? 'True' : 'False').PadLeft(5)
        $style = switch ($row.Status) {
            'FAILED' { 'Error' }
            'SKIPPED' { 'Warning' }
            default { 'Success' }
        }
        Write-ConsoleMessage -Message $line -Style $style
    }
}

