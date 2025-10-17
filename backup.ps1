#requires -Version 7.0
[CmdletBinding()]
param(
    [Parameter(ValueFromPipeline = $true, ValueFromPipelineByPropertyName = $true)]
    [string[]]$RepositoryPath,
    [Parameter(ValueFromPipelineByPropertyName = $true)]
    [string[]]$RepositoryRoot,
    [string]$ExportRoot,
    [string]$RemoteName,
    [switch]$ExcludeUntracked,
    [switch]$ExcludeIgnored,
    [switch]$ExcludeStashes,
    [string[]]$IgnoredIncludePattern,
    [string[]]$IgnoredExcludePattern,
    [switch]$ArchiveExisting
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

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

function Resolve-Settings {
    param(
        [string[]]$CliRepositories,
        [string[]]$CliRepositoryRoots,
        [string]$CliExportRoot,
        [string]$CliRemoteName,
        [switch]$CliExcludeUntracked,
        [switch]$CliExcludeIgnored,
    [switch]$CliExcludeStashes,
    [string[]]$CliIgnoredIncludePattern,
    [string[]]$CliIgnoredExcludePattern,
    [switch]$CliArchiveExisting
    )

    $repositories = @()
    if ($CliRepositories) { $repositories += $CliRepositories }

    if ($CliRepositoryRoots) {
        foreach ($root in $CliRepositoryRoots) {
            $resolvedRoot = (Resolve-Path -LiteralPath $root -ErrorAction Stop).Path
            $children = Get-ChildItem -LiteralPath $resolvedRoot -Directory -ErrorAction Stop
            foreach ($child in $children) {
                $gitFolder = Join-Path -Path $child.FullName -ChildPath '.git'
                if (Test-Path -LiteralPath $gitFolder) {
                    $repositories += $child.FullName
                }
            }
        }
    }

    $repositories = @($repositories | Select-Object -Unique)
    if (-not $repositories -or $repositories.Count -eq 0) { throw 'No repositories found. Provide -RepositoryPath or specify a root whose immediate child folders contain Git repositories.' }

    $repositories = $repositories | ForEach-Object { (Resolve-Path -LiteralPath $_ -ErrorAction Stop).Path }

    $exportRoot = if ($CliExportRoot) { $CliExportRoot }
    else { Join-Path -Path (Get-Location).Path -ChildPath 'output' }

    $remoteName = if ($CliRemoteName) { $CliRemoteName }
        else { 'origin' }

    $includeUntracked = -not $CliExcludeUntracked.IsPresent

    $includeIgnored = -not $CliExcludeIgnored.IsPresent

    $includeStashes = -not $CliExcludeStashes.IsPresent

    $ignoredIncludePatterns = if ($CliIgnoredIncludePattern) { $CliIgnoredIncludePattern }
        else { @() }

    $ignoredExcludePatterns = if ($CliIgnoredExcludePattern) { $CliIgnoredExcludePattern }
        else { @() }

    $archiveExisting = $CliArchiveExisting.IsPresent

    return [pscustomobject]@{
    Repositories            = $repositories
        ExportRoot              = [System.IO.Path]::GetFullPath($exportRoot)
        RemoteName              = $remoteName
        IncludeUntracked        = $includeUntracked
        IncludeIgnored          = $includeIgnored
        IncludeStashes          = $includeStashes
        IgnoredIncludePatterns  = @($ignoredIncludePatterns)
        IgnoredExcludePatterns  = @($ignoredExcludePatterns)
        ArchiveExisting         = $archiveExisting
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

function Get-RepositoryContext {
    param([string]$RepositoryPath, [string]$RemoteName)

    $resolved = (Resolve-Path -LiteralPath $RepositoryPath -ErrorAction Stop).Path
    if (-not (Test-Path -LiteralPath (Join-Path -Path $resolved -ChildPath '.git'))) {
        throw "Path '$resolved' is not a Git repository."
    }

    $name = Split-Path -Path $resolved -Leaf
    $remoteUrl = Invoke-GitCommand -RepositoryPath $resolved -Arguments @('remote', 'get-url', $RemoteName) | Select-Object -First 1
    $defaultBranchRef = Invoke-GitCommand -RepositoryPath $resolved -Arguments @('symbolic-ref', '--short', "refs/remotes/$RemoteName/HEAD")
    $defaultBranch = if ($defaultBranchRef) { $defaultBranchRef -replace "^$RemoteName/", '' } else { $null }
    $headCommit = Invoke-GitCommand -RepositoryPath $resolved -Arguments @('rev-parse', 'HEAD')
    $status = Invoke-GitCommand -RepositoryPath $resolved -Arguments @('status', '--branch', '--short')

    $currentBranch = $null
    if ($status) {
        $branchLine = $status | Select-Object -First 1
        if ($branchLine -and ($branchLine -match '^##\s+([^\.]+)')) {
            $candidate = $Matches[1].Trim()
            if ($candidate -and -not ($candidate -like 'HEAD*')) {
                $currentBranch = $candidate
            }
        }
    }

    return [pscustomobject]@{
        Name          = $name
        Path          = $resolved
        Remote        = $RemoteName
        RemoteUrl     = $remoteUrl
        DefaultBranch = $defaultBranch
        HeadCommit    = $headCommit
        CurrentBranch = $currentBranch
        Status        = $status -join [Environment]::NewLine
    }
}

function Get-StashRecords {
    param([string]$RepositoryPath)

    $stashOutput = Invoke-GitCommand -RepositoryPath $RepositoryPath -Arguments @('stash', 'list', '--date=iso8601', "--pretty=%gd|%cd|%gs")
    $index = 0
    $records = @()
    foreach ($line in $stashOutput) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        $parts = $line.Split('|', 3)
        if ($parts.Count -lt 3) { continue }
        $records += [pscustomobject]@{
            Identifier = $parts[0]
            CreatedOn  = $parts[1]
            Message    = $parts[2]
            Index      = $index
        }
        $index++
    }
    return $records
}

function Export-Stashes {
    param(
        [string]$RepositoryPath,
        [string]$PatchRoot
    )

    $records = Get-StashRecords -RepositoryPath $RepositoryPath
    if (-not $records) { return @() }

    $relativeFolder = Join-Path -Path 'patches' -ChildPath 'stashes'
    $targetFolder = Join-Path -Path $PatchRoot -ChildPath $relativeFolder
    Initialize-Directory -Path $targetFolder | Out-Null

    $exported = @()
    $sortedRecords = $records | Sort-Object Index
    $sequenceNumber = 1
    foreach ($record in $sortedRecords) {
        $sequenceLabel = "{0:D3}" -f $sequenceNumber
        $fileName = "stash_$sequenceLabel.patch"
        $relativePath = Join-Path -Path $relativeFolder -ChildPath $fileName
        $absolutePath = Join-Path -Path $PatchRoot -ChildPath $relativePath
        $branchName = $null
        if ($record.Message -match '^(?:WIP on|On)\s+([^:]+):') {
            $branchName = $Matches[1].Trim()
        }
        $baseCommit = $null
        Push-Location -LiteralPath $RepositoryPath
        try {
            $commitOutput = git rev-parse "$($record.Identifier)^1"
            if ($LASTEXITCODE -eq 0 -and $commitOutput) {
                $baseCommit = ($commitOutput | Select-Object -First 1).Trim()
            }

            if (Test-Path -LiteralPath $absolutePath) {
                Remove-Item -LiteralPath $absolutePath -Force
            }

            $processStartInfo = [System.Diagnostics.ProcessStartInfo]::new()
            $processStartInfo.FileName = 'git'
            $processStartInfo.WorkingDirectory = $RepositoryPath
            $null = $processStartInfo.ArgumentList.Add('stash')
            $null = $processStartInfo.ArgumentList.Add('show')
            $null = $processStartInfo.ArgumentList.Add('--patch')
            $null = $processStartInfo.ArgumentList.Add('--include-untracked')
            $null = $processStartInfo.ArgumentList.Add('--binary')
            $null = $processStartInfo.ArgumentList.Add($record.Identifier)
            $processStartInfo.RedirectStandardOutput = $true
            $processStartInfo.RedirectStandardError = $true
            $processStartInfo.UseShellExecute = $false

            $process = [System.Diagnostics.Process]::Start($processStartInfo)
            try {
                $fileStream = [System.IO.FileStream]::new($absolutePath, [System.IO.FileMode]::Create, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
                try {
                    $process.StandardOutput.BaseStream.CopyTo($fileStream)
                }
                finally {
                    $fileStream.Dispose()
                }
                $stderr = $process.StandardError.ReadToEnd()
                $process.WaitForExit()
                if ($process.ExitCode -ne 0) { throw "Failed to export stash $($record.Identifier). Git exited with code $($process.ExitCode). stderr: $stderr" }
            }
            finally {
                if ($process) { $process.Dispose() }
            }
        }
        finally {
            Pop-Location
        }
        $exported += [pscustomobject]@{
            identifier = $record.Identifier
            createdOn  = $record.CreatedOn
            message    = $record.Message
            patchPath  = $relativePath
            branchName = $branchName
            commitId   = $baseCommit
        }
        $sequenceNumber++
    }
    return $exported
}

function Export-WorkingTreePatch {
    param(
        [string]$RepositoryPath,
        [string]$PatchRoot,
        [string]$BranchName,
        [string]$CommitId
    )

    $relativePath = 'patches/working-tree.patch'
    $absolutePath = Join-Path -Path $PatchRoot -ChildPath $relativePath
    Initialize-Directory -Path (Split-Path -Path $absolutePath -Parent) | Out-Null

    if (Test-Path -LiteralPath $absolutePath) {
        Remove-Item -LiteralPath $absolutePath -Force
    }

    Invoke-GitCommand -RepositoryPath $RepositoryPath -Arguments @('diff', '--binary', 'HEAD', '--output', $absolutePath) | Out-Null

    if (-not (Test-Path -LiteralPath $absolutePath)) {
        return $null
    }

    $fileInfo = Get-Item -LiteralPath $absolutePath
    if ($fileInfo.Length -eq 0) {
        Remove-Item -LiteralPath $absolutePath -Force
        return $null
    }

    return [pscustomobject]@{
        patchPath  = $relativePath
        branchName = $BranchName
        commitId   = $CommitId
    }
}

function Get-RelativePaths {
    param([string]$RepositoryPath, [string[]]$Arguments)
    $entries = Invoke-GitCommand -RepositoryPath $RepositoryPath -Arguments $Arguments
    return $entries | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
}

function Copy-RepositoryItems {
    param(
        [string]$RepositoryPath,
        [string[]]$RelativePaths,
        [string]$DestinationRoot,
        $RollingLog,
        $LogWriter
    )

    if (-not $RelativePaths -or $RelativePaths.Count -eq 0) { return 0 }

    $count = 0
    foreach ($relative in $RelativePaths) {
        $source = Join-Path -Path $RepositoryPath -ChildPath $relative
        $target = Join-Path -Path $DestinationRoot -ChildPath $relative
        Initialize-Directory -Path (Split-Path -Path $target -Parent) | Out-Null
        Copy-Item -LiteralPath $source -Destination $target -Force -Recurse
        $count++

        if ($LogWriter -and $LogWriter.PSObject.Methods.Match('WriteLine').Count -gt 0) {
            $LogWriter.WriteLine("COPIED: $relative -> $target")
        }

        if ($RollingLog -and $RollingLog.PSObject.Properties.Match('Queue').Count -gt 0) {
            $RollingLog.Queue.Enqueue($relative)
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
    return $count
}

function Select-FilteredPaths {
    param(
        [string[]]$Paths,
        [string[]]$IncludePatterns
    )

    if (-not $Paths) { return @() }

    $result = $Paths

    if ($IncludePatterns -and $IncludePatterns.Count -gt 0) {
        $result = foreach ($path in $result) {
            foreach ($pattern in $IncludePatterns) {
                if (-not $pattern) { continue }
                $wildcard = [System.Management.Automation.WildcardPattern]::new($pattern, [System.Management.Automation.WildcardOptions]::IgnoreCase)
                if ($wildcard.IsMatch($path)) {
                    $path
                    break
                }
            }
        }
    }

    return @($result | Where-Object { $_ })
}

function New-WildcardPatternList {
    param([string[]]$Patterns)

    $patternArray = @($Patterns) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
    if ($patternArray.Count -eq 0) { return @() }

    $list = [System.Collections.Generic.List[System.Management.Automation.WildcardPattern]]::new()
    foreach ($pattern in $patternArray) {
        $list.Add([System.Management.Automation.WildcardPattern]::new($pattern, [System.Management.Automation.WildcardOptions]::IgnoreCase))
    }

    return $list.ToArray()
}

function Test-WildcardMatch {
    param(
        [string]$Value,
        [System.Management.Automation.WildcardPattern[]]$Patterns
    )

    if ($null -eq $Patterns) { return $false }
    foreach ($pattern in @($Patterns)) {
        if ($null -eq $pattern) { continue }
        if ($pattern.IsMatch($Value)) { return $true }
    }
    return $false
}

function Test-WildcardMatchWithAncestors {
    param(
        [string]$NormalizedPath,
        [System.Management.Automation.WildcardPattern[]]$Patterns
    )

    if (-not $Patterns -or $Patterns.Count -eq 0) { return $false }

    if (Test-WildcardMatch -Value $NormalizedPath -Patterns $Patterns) { return $true }

    if ([string]::IsNullOrEmpty($NormalizedPath)) { return $false }

    $segments = $NormalizedPath -split '/'
    if ($segments.Length -le 1) { return $false }

    for ($i = 0; $i -lt $segments.Length - 1; $i++) {
        $prefix = ($segments[0..$i] -join '/')
        if ([string]::IsNullOrEmpty($prefix)) { continue }
        $candidate = "$prefix/"
        if (Test-WildcardMatch -Value $candidate -Patterns $Patterns) { return $true }
    }

    return $false
}

function Get-FilesystemIgnoredPaths {
    param(
        [string]$RepositoryPath,
        [System.Management.Automation.WildcardPattern[]]$IncludePatterns,
        [System.Management.Automation.WildcardPattern[]]$ExcludePatterns
    )

    $includeArray = @($IncludePatterns) | Where-Object { $_ }
    if ($includeArray.Count -eq 0) { return @() }

    $excludeArray = @($ExcludePatterns) | Where-Object { $_ }

    $results = [System.Collections.Generic.List[string]]::new()

    $stack = [System.Collections.Generic.Stack[string]]::new()
    $stack.Push($RepositoryPath)

    while ($stack.Count -gt 0) {
        $current = $stack.Pop()

        $relativeDir = if ($current -eq $RepositoryPath) { '' }
            else { [System.IO.Path]::GetRelativePath($RepositoryPath, $current) }

        $normalizedDir = if ([string]::IsNullOrWhiteSpace($relativeDir)) { '' }
            else { ($relativeDir -replace '\\', '/') + '/' }

        if ($normalizedDir) {
            if (Test-WildcardMatchWithAncestors -NormalizedPath $normalizedDir -Patterns $excludeArray) {
                continue
            }
        }

        try {
            foreach ($directory in [System.IO.Directory]::EnumerateDirectories($current)) {
                $stack.Push($directory)
            }
        }
        catch {
            continue
        }

        try {
            foreach ($file in [System.IO.Directory]::EnumerateFiles($current)) {
                $relativePath = [System.IO.Path]::GetRelativePath($RepositoryPath, $file)
                if ([string]::IsNullOrWhiteSpace($relativePath)) { continue }

                $normalized = $relativePath -replace '\\', '/'

                if (-not (Test-WildcardMatchWithAncestors -NormalizedPath $normalized -Patterns $includeArray)) { continue }
                if (Test-WildcardMatchWithAncestors -NormalizedPath $normalized -Patterns $excludeArray) { continue }

                $results.Add($relativePath) | Out-Null
            }
        }
        catch {
            continue
        }
    }

    if ($results.Count -eq 0) { return @() }
    return $results.ToArray()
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
    }
}

function Show-RollingLog {
    param($RollingLog)

    if (-not $RollingLog) { return }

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

function Start-ExportLog {
    param([string]$Destination)

    $logFolder = Join-Path -Path $Destination -ChildPath 'logs'
    Initialize-Directory -Path $logFolder | Out-Null
    $logPath = Join-Path -Path $logFolder -ChildPath 'export.log'

    # Open the log with relaxed sharing so a half-finished export does not hard-lock the file.
    $fileStream = [System.IO.FileStream]::new(
        $logPath,
        [System.IO.FileMode]::Create,
        [System.IO.FileAccess]::Write,
        [System.IO.FileShare]::Read -bor [System.IO.FileShare]::Write -bor [System.IO.FileShare]::Delete
    )
    $stream = New-Object System.IO.StreamWriter($fileStream, [System.Text.Encoding]::ASCII)

    $log = [pscustomobject]@{
        Path   = $logPath
        Stream = $stream
        FileStream = $fileStream
    }

    $log | Add-Member -MemberType ScriptMethod -Name WriteLine -Value {
        param([string]$line)
        if ($this.Stream) {
            $this.Stream.WriteLine($line)
            $this.Stream.Flush()
        }
    }

    $log | Add-Member -MemberType ScriptMethod -Name Dispose -Value {
        if ($this.Stream) {
            $this.Stream.Dispose()
            $this.Stream = $null
        }
        if ($this.FileStream) {
            $this.FileStream.Dispose()
            $this.FileStream = $null
        }
    }

    return $log
}

function Write-Metadata {
    param([string]$Destination, $Metadata)

    $path = Join-Path -Path $Destination -ChildPath 'metadata.json'
    $Metadata | ConvertTo-Json -Depth 12 | Out-File -Encoding ascii -FilePath $path
    return (Resolve-Path -LiteralPath $path).Path
}

function Write-FailureLog {
    param(
        [string]$ExportRoot,
        [string]$RepositoryPath,
        [string]$ExistingLogPath,
        [string]$ErrorMessage
    )

    $repoName = Split-Path -Path $RepositoryPath -Leaf
    $timestamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $failureRoot = Join-Path -Path $ExportRoot -ChildPath '_failures'
    $target = Join-Path -Path $failureRoot -ChildPath "$repoName-$timestamp"
    Initialize-Directory -Path $target | Out-Null
    $logPath = Join-Path -Path $target -ChildPath 'export.log'
    if ($ExistingLogPath -and (Test-Path -LiteralPath $ExistingLogPath)) {
        Copy-Item -LiteralPath $ExistingLogPath -Destination $logPath -Force
        Add-Content -LiteralPath $logPath -Value "ERROR: $ErrorMessage" -Encoding Ascii
    }
    else {
        "ERROR: $ErrorMessage" | Out-File -Encoding ascii -FilePath $logPath
    }
    return $logPath
}

function Get-ArchiveTimestampFromMetadata {
    param([string]$SourcePath)

    $metadataPath = Join-Path -Path $SourcePath -ChildPath 'metadata.json'
    if (-not (Test-Path -LiteralPath $metadataPath)) { return $null }

    try {
        $raw = Get-Content -LiteralPath $metadataPath -Raw
        $metadata = $raw | ConvertFrom-Json -Depth 12
        $exportedOnUtc = $metadata.exportedOnUtc
        if ([string]::IsNullOrWhiteSpace($exportedOnUtc)) { return $null }

        $styles = [System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal
        $parsedUtc = [DateTime]::Parse($exportedOnUtc, [System.Globalization.CultureInfo]::InvariantCulture, $styles)
        return $parsedUtc.ToLocalTime()
    }
    catch {
        return $null
    }
}

function Get-ArchiveLabel {
    param([string]$SourcePath)

    $timestamp = Get-ArchiveTimestampFromMetadata -SourcePath $SourcePath
    if ($timestamp) { return $timestamp.ToString('yyyyMMdd-HHmmss') }
    return (Get-Date).ToString('yyyyMMdd-HHmmss')
}

function Get-AvailableArchivePath {
    param(
        [string]$ArchiveRoot,
        [string]$BaseName
    )

    $candidatePath = Join-Path -Path $ArchiveRoot -ChildPath $BaseName
    $index = 1

    while (Test-Path -LiteralPath $candidatePath) {
        $candidatePath = Join-Path -Path $ArchiveRoot -ChildPath ("$BaseName-$index")
        $index++
    }

    return $candidatePath
}

function Save-RepositoryArchive {
    param(
        [string]$SourcePath,
        [string]$ExportRoot,
        [string]$RepositoryName
    )

    if (-not (Test-Path -LiteralPath $SourcePath)) { return $null }

    $archiveRoot = Join-Path -Path $ExportRoot -ChildPath '_archives'
    $repoArchiveRoot = Join-Path -Path $archiveRoot -ChildPath $RepositoryName
    Initialize-Directory -Path $repoArchiveRoot | Out-Null

    $archiveLabel = Get-ArchiveLabel -SourcePath $SourcePath
    $targetPath = Get-AvailableArchivePath -ArchiveRoot $repoArchiveRoot -BaseName $archiveLabel

    Move-Item -LiteralPath $SourcePath -Destination $targetPath -Force

    return $targetPath
}

function Initialize-ExportDestination {
    param(
        $Context,
        [string]$ExportRoot,
        [bool]$ArchiveExisting
    )

    $repoRoot = Join-Path -Path $ExportRoot -ChildPath $Context.Name
    $targetFolder = $repoRoot
    $archivedPath = $null
    $clearedExisting = $false

    if (Test-Path -LiteralPath $targetFolder) {
        if ($ArchiveExisting) {
            Write-ConsoleMessage -Message '  Archiving previous export...' -Style 'Warning'
            $archivedPath = Save-RepositoryArchive -SourcePath $targetFolder -ExportRoot $ExportRoot -RepositoryName $Context.Name
            Write-ConsoleMessage -Message "  Existing export archived to $archivedPath" -Style 'Info'
        }
        else {
            Write-ConsoleMessage -Message '  Clearing previous export...' -Style 'Warning'
            Remove-Item -LiteralPath $targetFolder -Recurse -Force
            Write-ConsoleMessage -Message '  Previous export removed.' -Style 'Info'
            $clearedExisting = $true
        }
    }

    $resolvedTarget = Initialize-Directory -Path $targetFolder

    return [pscustomobject]@{
        TargetPath      = $resolvedTarget
        ArchivedPath    = $archivedPath
        ClearedExisting = $clearedExisting
    }
}

function Export-UntrackedFiles {
    param(
        $Context,
        [string]$TargetFolder,
        [bool]$IncludeUntracked,
        $Log
    )

    if (-not $IncludeUntracked) { return @() }

    Write-ConsoleMessage -Message '  Collecting untracked files...' -Style 'Info'
    $untracked = Get-RelativePaths -RepositoryPath $Context.Path -Arguments @('ls-files', '--others', '--exclude-standard')
    $Log.WriteLine("Untracked candidate count: $(@($untracked).Count)")

    if ($untracked) {
        $destination = Join-Path -Path $TargetFolder -ChildPath 'files/untracked'
        Initialize-Directory -Path $destination | Out-Null
        $copied = Copy-RepositoryItems -RepositoryPath $Context.Path -RelativePaths $untracked -DestinationRoot $destination -LogWriter $Log
        $Log.WriteLine("Untracked files copied: $copied")
    Write-ConsoleMessage -Message "  Untracked files copied: $copied" -Style 'Success'
    }
    else {
        $Log.WriteLine('No untracked files detected.')
    Write-ConsoleMessage -Message '  No untracked files detected.' -Style 'Info'
    }

    return @($untracked | Where-Object { $_ })
}

function Export-IgnoredFiles {
    param(
        $Context,
        [string]$TargetFolder,
        [bool]$IncludeIgnored,
        [string[]]$IncludePatterns,
        [string[]]$ExcludePatterns,
        $Log
    )

    if (-not $IncludeIgnored) { return @() }

    $includePatternValues = @($IncludePatterns) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
    $excludePatternValues = @($ExcludePatterns) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }

    if ($includePatternValues.Count -eq 0) {
        $Log.WriteLine('Ignored include patterns: <none specified>')
        Write-ConsoleMessage -Message '  No ignored include patterns were provided.' -Style 'Info'
        return @()
    }

    Write-ConsoleMessage -Message '  Selecting ignored files for include patterns...' -Style 'Info'

    $includeWildcards = New-WildcardPatternList -Patterns $includePatternValues
    $excludeWildcards = New-WildcardPatternList -Patterns $excludePatternValues

    $Log.WriteLine('Ignored enumeration mode: filesystem')

    $Log.WriteLine("Ignored include patterns: $($includePatternValues -join ', ')")
    if ($excludePatternValues.Count -gt 0) {
        $Log.WriteLine("Ignored exclude patterns: $($excludePatternValues -join ', ')")
    }
    else {
        $Log.WriteLine('Ignored exclude patterns: <none specified>')
    }

    $filesystemMatches = @(Get-FilesystemIgnoredPaths -RepositoryPath $Context.Path -IncludePatterns $includeWildcards -ExcludePatterns $excludeWildcards)
    $Log.WriteLine("Filesystem matches before dedupe: $($filesystemMatches.Count)")

    if ($filesystemMatches.Count -eq 0) {
        $Log.WriteLine('No ignored files detected via filesystem enumeration.')
        Write-ConsoleMessage -Message '  No ignored files matched include patterns.' -Style 'Info'
        return @()
    }

    $ignored = @($filesystemMatches | Sort-Object -Unique)
    $Log.WriteLine("Ignored entries retained after filesystem filter: $(@($ignored).Count)")

    if (@($ignored).Count -gt 0) {
        $destination = Join-Path -Path $TargetFolder -ChildPath 'files/ignored'
        Initialize-Directory -Path $destination | Out-Null
        Write-ConsoleMessage -Message '  Exporting included files...' -Style 'Info'
        $rollingLog = New-RollingLogDisplay -Label 'Exported files' -MaxEntries 5
        $copied = Copy-RepositoryItems -RepositoryPath $Context.Path -RelativePaths $ignored -DestinationRoot $destination -RollingLog $rollingLog -LogWriter $Log
        $Log.WriteLine("Ignored files copied: $copied")
        Write-ConsoleMessage -Message "  Ignored files copied: $copied" -Style 'Success'
    }
    else {
        $Log.WriteLine('No ignored files detected.')
        Write-ConsoleMessage -Message '  No ignored files matched include patterns.' -Style 'Info'
    }

    return @($ignored | Where-Object { $_ })
}

function New-ExportMetadata {
    param(
        $Context,
        $Stashes,
        $WorkingPatch,
        [string[]]$Untracked,
        [string[]]$Ignored
    )

    return [pscustomobject]@{
        repositoryName = $Context.Name
        repositoryUrl  = $Context.RemoteUrl
        repositoryPath = $Context.Path
        remoteName     = $Context.Remote
        defaultBranch  = $Context.DefaultBranch
        headCommit     = $Context.HeadCommit
        currentBranch  = $Context.CurrentBranch
        exportedOnUtc  = (Get-Date).ToUniversalTime().ToString('o')
        gitStatus      = $Context.Status
        stashes        = $Stashes
        workingTree    = if ($WorkingPatch) {
            @{ patchPath = $WorkingPatch.patchPath; branchName = $WorkingPatch.branchName; commitId = $WorkingPatch.commitId }
        }
        else { $null }
        files          = @{ untracked = $Untracked; ignored = $Ignored }
    }
}

function Export-RepositoryState {
    param(
        $Context,
        [string]$ExportRoot,
        [bool]$IncludeUntracked,
        [bool]$IncludeIgnored,
        [bool]$IncludeStashes,
        [string[]]$IgnoredIncludePatterns,
        [string[]]$IgnoredExcludePatterns,
        $LogWriter,
        [bool]$ArchiveExisting
    )

    $destination = Initialize-ExportDestination -Context $Context -ExportRoot $ExportRoot -ArchiveExisting:$ArchiveExisting
    $targetFolder = $destination.TargetPath
    $archivedPath = $destination.ArchivedPath
    $clearedExisting = $destination.ClearedExisting

    $log = $LogWriter
    if (-not $log) {
    $log = Start-ExportLog -Destination $targetFolder
    }

    if ($archivedPath) {
        $log.WriteLine("Previous export archived to $archivedPath")
    }
    elseif ($clearedExisting) {
            $log.WriteLine('Existing export removed before new export.')
    }

    $log.WriteLine("Export started at $(Get-Date -Format o)")
    $log.WriteLine("Source: $($Context.Path)")
    $log.WriteLine('Ignored enumeration mode: filesystem')
    Write-ConsoleMessage -Message '  Using filesystem ignored enumeration.' -Style 'Info'

    $stashes = @()
    if ($IncludeStashes) {
        Write-ConsoleMessage -Message '  Exporting stashes...' -Style 'Info'
        $stashes = @(Export-Stashes -RepositoryPath $Context.Path -PatchRoot $targetFolder)
        $log.WriteLine("Stashes exported: $($stashes.Count)")
        foreach ($stash in $stashes) {
            $log.WriteLine("  STASH PATCH: $($stash.identifier) -> $($stash.patchPath)")
        }
        Write-ConsoleMessage -Message "  Stashes exported: $($stashes.Count)" -Style 'Success'
    }
    else {
        $log.WriteLine('Stash export skipped by configuration.')
        Write-ConsoleMessage -Message '  Stash export skipped.' -Style 'Info'
    }

    $workingPatch = Export-WorkingTreePatch -RepositoryPath $Context.Path -PatchRoot $targetFolder -BranchName $Context.CurrentBranch -CommitId $Context.HeadCommit
    if ($workingPatch) {
        $log.WriteLine("Working tree patch captured at $($workingPatch.patchPath)")
    }
    else {
        $log.WriteLine('Working tree had no changes.')
    }
    if ($workingPatch) {
        Write-ConsoleMessage -Message '  Working tree patch captured.' -Style 'Success'
    }
    else {
        Write-ConsoleMessage -Message '  Working tree had no changes.' -Style 'Info'
    }

    $untracked = @(Export-UntrackedFiles -Context $Context -TargetFolder $targetFolder -IncludeUntracked:$IncludeUntracked -Log $log)
    $ignored = @(Export-IgnoredFiles -Context $Context -TargetFolder $targetFolder -IncludeIgnored:$IncludeIgnored -IncludePatterns $IgnoredIncludePatterns -ExcludePatterns $IgnoredExcludePatterns -Log $log)

    $metadata = New-ExportMetadata -Context $Context -Stashes $stashes -WorkingPatch $workingPatch -Untracked $untracked -Ignored $ignored

    $metadataPath = $null
    $logPath = $null
    try {
    $metadataPath = Write-Metadata -Destination $targetFolder -Metadata $metadata
        $log.WriteLine("Metadata saved to $metadataPath")
        $logPath = $log.Path
    Write-ConsoleMessage -Message '  Metadata and logs saved.' -Style 'Success'

        return [pscustomobject]@{
            Repository   = $Context.Name
            ExportFolder = $targetFolder
            MetadataPath = $metadataPath
            LogPath      = $logPath
            Stashes      = $stashes.Count
            WorkingDiff  = [bool]$workingPatch
            Untracked    = $untracked.Count
            Ignored      = $ignored.Count
        }
    }
    catch {
        $log.WriteLine("ERROR: $($_.Exception.Message)")
        $logPath = $log.Path
        $_.Exception.Data['GitSyncLogPath'] = $logPath
        $_.Exception.Data['GitSyncTargetFolder'] = $targetFolder
        throw
    }
    finally {
        if ($log -and $log.PSObject.Methods.Match('Dispose').Count -gt 0) {
            $log.Dispose()
        }
    }
}

$settings = Resolve-Settings -CliRepositories $RepositoryPath -CliRepositoryRoots $RepositoryRoot -CliExportRoot $ExportRoot -CliRemoteName $RemoteName -CliExcludeUntracked:$ExcludeUntracked -CliExcludeIgnored:$ExcludeIgnored -CliExcludeStashes:$ExcludeStashes -CliIgnoredIncludePattern $IgnoredIncludePattern -CliIgnoredExcludePattern $IgnoredExcludePattern -CliArchiveExisting:$ArchiveExisting

Initialize-Directory -Path $settings.ExportRoot | Out-Null

$reports = @()
foreach ($repo in $settings.Repositories) {
    Write-ConsoleMessage -Message "Starting export: $repo" -Style 'Highlight'
    try {
        $context = Get-RepositoryContext -RepositoryPath $repo -RemoteName $settings.RemoteName
    $result = Export-RepositoryState -Context $context -ExportRoot $settings.ExportRoot -IncludeUntracked:$settings.IncludeUntracked -IncludeIgnored:$settings.IncludeIgnored -IncludeStashes:$settings.IncludeStashes -IgnoredIncludePatterns $settings.IgnoredIncludePatterns -IgnoredExcludePatterns $settings.IgnoredExcludePatterns -ArchiveExisting:$settings.ArchiveExisting
        $reports += $result
    Write-ConsoleMessage -Message "Export completed: $repo" -Style 'Success'
    Write-ConsoleMessage -Message "  Bundle: $($result.ExportFolder)" -Style 'Info'
    Write-ConsoleMessage -Message "  Log: $($result.LogPath)" -Style 'Info'
    }
    catch {
        Write-Error "Export failed for '$repo': $_"
        $existingLog = $null
        $failureLog = $null
        if ($_.Exception.Data.Contains('GitSyncLogPath')) {
            $existingLog = $_.Exception.Data['GitSyncLogPath']
            $failureLog = $existingLog
        }
        if (-not $failureLog) {
            $failureLog = Write-FailureLog -ExportRoot $settings.ExportRoot -RepositoryPath $repo -ExistingLogPath $existingLog -ErrorMessage $_
        }
    if ($failureLog) { Write-ConsoleMessage -Message "  Failure log: $failureLog" -Style 'Warning' }
        $reports += [pscustomobject]@{
            Repository   = $repo
            ExportFolder = $null
            MetadataPath = $null
            LogPath      = $failureLog
            Stashes      = 0
            WorkingDiff  = $false
            Untracked    = 0
            Ignored      = 0
            Error        = $_.Exception.Message
        }
    }
}

Write-Host ''
Write-ConsoleMessage -Message 'Export summary:' -Style 'Highlight'
foreach ($report in $reports) {
    $hasError = $false
    if ($null -ne $report) {
        if ($report.PSObject.Properties.Match('Error').Count -gt 0 -and $report.Error) {
            $hasError = $true
        }
    }

    if ($hasError) {
    Write-ConsoleMessage -Message " - $($report.Repository): FAILED - $($report.Error)" -Style 'Error'
    }
    else {
    Write-ConsoleMessage -Message " - $($report.Repository): stashes=$($report.Stashes) diff=$($report.WorkingDiff) untracked=$($report.Untracked) ignored=$($report.Ignored)" -Style 'Success'
    }
}
