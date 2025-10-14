#requires -Version 7.0
[CmdletBinding()]
param(
    [Parameter(ValueFromPipeline = $true, ValueFromPipelineByPropertyName = $true)]
    [string[]]$RepositoryPath,
    [string]$OutputRoot,
    [string]$RemoteName,
    [string]$ConfigPath,
    [switch]$DryRun,
    [switch]$ExcludeUntracked,
    [switch]$ExcludeIgnored,
    [string[]]$IgnoredIncludePattern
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

function Get-ConfigValue {
    param($Config, [string]$Name)

    if (-not $Config) { return $null }
    if ($Config -is [System.Collections.IDictionary]) {
        if ($Config.Contains($Name)) { return $Config[$Name] }
        return $null
    }

    $property = $Config.PSObject.Properties | Where-Object { $_.Name -eq $Name }
    if ($property) { return $property.Value }
    return $null
}

function Resolve-Settings {
    param(
        $Config,
        [string[]]$CliRepositories,
        [string]$CliOutputRoot,
        [string]$CliRemoteName,
        [switch]$CliExcludeUntracked,
        [switch]$CliExcludeIgnored,
        [string[]]$CliIgnoredIncludePattern
    )

    $repositories = @()
    $configRepositories = Get-ConfigValue -Config $Config -Name 'repositories'
    if ($CliRepositories) { $repositories += $CliRepositories }
    elseif ($configRepositories) { $repositories += $configRepositories }
    if (-not $repositories) { throw 'At least one repository path must be provided.' }

    $configOutputRoot = Get-ConfigValue -Config $Config -Name 'outputRoot'
    $outputRoot = if ($CliOutputRoot) { $CliOutputRoot }
    elseif ($configOutputRoot) { $configOutputRoot }
    else { Join-Path -Path (Get-Location).Path -ChildPath 'output' }

    $configRemoteName = Get-ConfigValue -Config $Config -Name 'remoteName'
    $remoteName = if ($CliRemoteName) { $CliRemoteName }
        elseif ($configRemoteName) { $configRemoteName }
        else { 'origin' }

    $configIncludeUntracked = Get-ConfigValue -Config $Config -Name 'includeUntrackedFiles'
    $includeUntracked = if ($CliExcludeUntracked.IsPresent) { -not $CliExcludeUntracked }
        elseif ($null -ne $configIncludeUntracked) { [bool]$configIncludeUntracked }
        else { $true }

    $configIncludeIgnored = Get-ConfigValue -Config $Config -Name 'includeIgnoredFiles'
    $includeIgnored = if ($CliExcludeIgnored.IsPresent) { -not $CliExcludeIgnored }
        elseif ($null -ne $configIncludeIgnored) { [bool]$configIncludeIgnored }
        else { $true }

    $configIgnoredIncludes = Get-ConfigValue -Config $Config -Name 'ignoredIncludePatterns'
    $ignoredIncludePatterns = if ($CliIgnoredIncludePattern) { $CliIgnoredIncludePattern }
        elseif ($configIgnoredIncludes) { $configIgnoredIncludes }
        else { @() }

    return [pscustomobject]@{
        Repositories            = $repositories
        OutputRoot              = [System.IO.Path]::GetFullPath($outputRoot)
        RemoteName              = $remoteName
        IncludeUntracked        = $includeUntracked
        IncludeIgnored          = $includeIgnored
        IgnoredIncludePatterns  = @($ignoredIncludePatterns)
    }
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

    return [pscustomobject]@{
        Name          = $name
        Path          = $resolved
        Remote        = $RemoteName
        RemoteUrl     = $remoteUrl
        DefaultBranch = $defaultBranch
        HeadCommit    = $headCommit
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
        [string]$PatchRoot,
        [switch]$IsDryRun
    )

    $records = Get-StashRecords -RepositoryPath $RepositoryPath
    if (-not $records) { return @() }

    $relativeFolder = Join-Path -Path 'patches' -ChildPath 'stashes'
    $targetFolder = Join-Path -Path $PatchRoot -ChildPath $relativeFolder
    Initialize-Directory -Path $targetFolder -IsDryRun:$IsDryRun | Out-Null

    $exported = @()
    foreach ($record in $records | Sort-Object Index -Descending) {
        $safeName = ($record.Identifier -replace '[{}:@]', '_')
        $relativePath = Join-Path -Path $relativeFolder -ChildPath "$safeName.patch"
        $absolutePath = Join-Path -Path $PatchRoot -ChildPath $relativePath
        if (-not $IsDryRun) {
            Push-Location -LiteralPath $RepositoryPath
            try {
                git stash show --patch --include-untracked $record.Identifier | Out-File -Encoding ascii -FilePath $absolutePath
                if ($LASTEXITCODE -ne 0) { throw "Failed to export stash $($record.Identifier)." }
            }
            finally {
                Pop-Location
            }
        }
        $exported += [pscustomobject]@{
            identifier = $record.Identifier
            createdOn  = $record.CreatedOn
            message    = $record.Message
            patchPath  = $relativePath
        }
    }
    return $exported
}

function Export-WorkingTreePatch {
    param([string]$RepositoryPath, [string]$PatchRoot, [switch]$IsDryRun)

    $diff = Invoke-GitCommand -RepositoryPath $RepositoryPath -Arguments @('diff', '--binary', 'HEAD')
    if (-not $diff) { return $null }

    $relativePath = 'patches/working-tree.patch'
    $absolutePath = Join-Path -Path $PatchRoot -ChildPath $relativePath
    Initialize-Directory -Path (Split-Path -Path $absolutePath -Parent) -IsDryRun:$IsDryRun | Out-Null

    if (-not $IsDryRun) {
        $diff | Out-File -Encoding ascii -FilePath $absolutePath
    }

    return $relativePath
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
        [switch]$IsDryRun,
        $RollingLog,
        $LogWriter
    )

    if (-not $RelativePaths -or $RelativePaths.Count -eq 0) { return 0 }

    $count = 0
    foreach ($relative in $RelativePaths) {
        $source = Join-Path -Path $RepositoryPath -ChildPath $relative
        $target = Join-Path -Path $DestinationRoot -ChildPath $relative
        Initialize-Directory -Path (Split-Path -Path $target -Parent) -IsDryRun:$IsDryRun | Out-Null
        if (-not $IsDryRun) {
            Copy-Item -LiteralPath $source -Destination $target -Force -Recurse
        }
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
    param([string]$Destination, [switch]$IsDryRun)

    $logFolder = Join-Path -Path $Destination -ChildPath 'logs'
    Initialize-Directory -Path $logFolder -IsDryRun:$IsDryRun | Out-Null
    $logPath = Join-Path -Path $logFolder -ChildPath 'export.log'

    $stream = $null
    if (-not $IsDryRun) {
        $stream = New-Object System.IO.StreamWriter($logPath, $false, [System.Text.Encoding]::ASCII)
    }

    $log = [pscustomobject]@{
        Path   = $logPath
        Stream = $stream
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
    }

    return $log
}

function Write-Metadata {
    param([string]$Destination, $Metadata, [switch]$IsDryRun)

    $path = Join-Path -Path $Destination -ChildPath 'metadata.json'
    if ($IsDryRun) { return $path }
    $Metadata | ConvertTo-Json -Depth 12 | Out-File -Encoding ascii -FilePath $path
    return (Resolve-Path -LiteralPath $path).Path
}

function Write-FailureLog {
    param(
        [string]$OutputRoot,
        [string]$RepositoryPath,
        [string]$ExistingLogPath,
        [string]$ErrorMessage,
        [switch]$IsDryRun
    )

    $repoName = Split-Path -Path $RepositoryPath -Leaf
    $timestamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $failureRoot = Join-Path -Path $OutputRoot -ChildPath '_failures'
    $target = Join-Path -Path $failureRoot -ChildPath "$repoName-$timestamp"
    Initialize-Directory -Path $target -IsDryRun:$IsDryRun | Out-Null
    $logPath = Join-Path -Path $target -ChildPath 'export.log'
    if (-not $IsDryRun) {
        if ($ExistingLogPath -and (Test-Path -LiteralPath $ExistingLogPath)) {
            Copy-Item -LiteralPath $ExistingLogPath -Destination $logPath -Force
            Add-Content -LiteralPath $logPath -Value "ERROR: $ErrorMessage" -Encoding Ascii
        }
        else {
            "ERROR: $ErrorMessage" | Out-File -Encoding ascii -FilePath $logPath
        }
    }
    return $logPath
}

function Export-RepositoryState {
    param(
        $Context,
        [string]$OutputRoot,
        [bool]$IncludeUntracked,
        [bool]$IncludeIgnored,
        [string[]]$IgnoredIncludePatterns,
        $LogWriter,
        [switch]$IsDryRun
    )

    $repoRoot = Join-Path -Path $OutputRoot -ChildPath $Context.Name
    $timestamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $targetFolder = Join-Path -Path $repoRoot -ChildPath $timestamp
    Initialize-Directory -Path $targetFolder -IsDryRun:$IsDryRun | Out-Null

    $log = $LogWriter
    if (-not $log) {
        $log = Start-ExportLog -Destination $targetFolder -IsDryRun:$IsDryRun
    }

    $log.WriteLine("Export started at $(Get-Date -Format o)")
    $log.WriteLine("Source: $($Context.Path)")
    Write-Host "  Exporting stashes..."

    $stashes = Export-Stashes -RepositoryPath $Context.Path -PatchRoot $targetFolder -IsDryRun:$IsDryRun
    $log.WriteLine("Stashes exported: $($stashes.Count)")
    foreach ($stash in $stashes) {
        $log.WriteLine("  STASH PATCH: $($stash.identifier) -> $($stash.patchPath)")
    }
    Write-Host "  Stashes exported: $($stashes.Count)"

    $workingPatch = Export-WorkingTreePatch -RepositoryPath $Context.Path -PatchRoot $targetFolder -IsDryRun:$IsDryRun
    if ($workingPatch) {
        $log.WriteLine("Working tree patch captured at $workingPatch")
    }
    else {
        $log.WriteLine('Working tree had no changes.')
    }
    Write-Host ($workingPatch ? "  Working tree patch captured." : "  Working tree had no changes.")

    $untracked = @()
    if ($IncludeUntracked) {
        Write-Host "  Collecting untracked files..."
        $untracked = Get-RelativePaths -RepositoryPath $Context.Path -Arguments @('ls-files', '--others', '--exclude-standard')
        $log.WriteLine("Untracked candidate count: $(@($untracked).Count)")
        if ($untracked) {
            $destination = Join-Path -Path $targetFolder -ChildPath 'files/untracked'
            Initialize-Directory -Path $destination -IsDryRun:$IsDryRun | Out-Null
            $copied = Copy-RepositoryItems -RepositoryPath $Context.Path -RelativePaths $untracked -DestinationRoot $destination -IsDryRun:$IsDryRun -LogWriter $log
            $log.WriteLine("Untracked files copied: $copied")
            Write-Host "  Untracked files copied: $copied"
        }
        else {
            $log.WriteLine('No untracked files detected.')
            Write-Host "  No untracked files detected."
        }
    }
    $untracked = @($untracked | Where-Object { $_ })

    $ignored = @()
    if ($IncludeIgnored) {
        Write-Host "  Selecting ignored files for include patterns..."
        $ignoredAll = Get-RelativePaths -RepositoryPath $Context.Path -Arguments @('ls-files', '--others', '-i', '--exclude-standard')
        $log.WriteLine("Ignored candidate count: $(@($ignoredAll).Count)")
        if ($IgnoredIncludePatterns -and $IgnoredIncludePatterns.Count -gt 0) {
            $log.WriteLine("Ignored include patterns: $($IgnoredIncludePatterns -join ', ')")
        }
        else {
            $log.WriteLine('Ignored include patterns: <none specified>')
        }
        $ignored = Select-FilteredPaths -Paths $ignoredAll -IncludePatterns $IgnoredIncludePatterns
        $log.WriteLine("Ignored after filtering: $(@($ignored).Count)")
        if ($ignored) {
            $destination = Join-Path -Path $targetFolder -ChildPath 'files/ignored'
            Initialize-Directory -Path $destination -IsDryRun:$IsDryRun | Out-Null
            Write-Host "  Exporting included files..."
            $includedLog = New-RollingLogDisplay -Label 'Exported files' -MaxEntries 5
            $copied = Copy-RepositoryItems -RepositoryPath $Context.Path -RelativePaths $ignored -DestinationRoot $destination -IsDryRun:$IsDryRun -RollingLog $includedLog -LogWriter $log
            $log.WriteLine("Ignored files copied: $copied")
            Write-Host "  Ignored files copied: $copied"
        }
        else {
            $log.WriteLine('No ignored files detected.')
            Write-Host "  No ignored files matched include patterns."
        }
    }
    $ignored = @($ignored | Where-Object { $_ })

    $metadata = [pscustomobject]@{
        repositoryName = $Context.Name
        repositoryUrl  = $Context.RemoteUrl
        repositoryPath = $Context.Path
        remoteName     = $Context.Remote
        defaultBranch  = $Context.DefaultBranch
        headCommit     = $Context.HeadCommit
        exportedOnUtc  = (Get-Date).ToUniversalTime().ToString('o')
        gitStatus      = $Context.Status
        stashes        = $stashes
        workingTree    = if ($workingPatch) { @{ patchPath = $workingPatch } } else { $null }
        files          = @{ untracked = $untracked; ignored = $ignored }
    }

    $metadataPath = $null
    $logPath = $null
    try {
        $metadataPath = Write-Metadata -Destination $targetFolder -Metadata $metadata -IsDryRun:$IsDryRun
        $log.WriteLine("Metadata saved to $metadataPath")
        $logPath = $log.Path
        Write-Host "  Metadata and logs saved."

        return [pscustomobject]@{
            Repository   = $Context.Name
            OutputFolder = $targetFolder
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

$config = Read-Config -Path $ConfigPath
$settings = Resolve-Settings -Config $config -CliRepositories $RepositoryPath -CliOutputRoot $OutputRoot -CliRemoteName $RemoteName -CliExcludeUntracked:$ExcludeUntracked -CliExcludeIgnored:$ExcludeIgnored -CliIgnoredIncludePattern $IgnoredIncludePattern

Initialize-Directory -Path $settings.OutputRoot -IsDryRun:$DryRun | Out-Null

$reports = @()
foreach ($repo in $settings.Repositories) {
    Write-Host "Starting export: $repo"
    try {
        $context = Get-RepositoryContext -RepositoryPath $repo -RemoteName $settings.RemoteName
        $result = Export-RepositoryState -Context $context -OutputRoot $settings.OutputRoot -IncludeUntracked:$settings.IncludeUntracked -IncludeIgnored:$settings.IncludeIgnored -IgnoredIncludePatterns $settings.IgnoredIncludePatterns -IsDryRun:$DryRun
        $reports += $result
        Write-Host "Export completed: $repo"
        Write-Host "  Bundle: $($result.OutputFolder)"
        Write-Host "  Log: $($result.LogPath)"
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
            $failureLog = Write-FailureLog -OutputRoot $settings.OutputRoot -RepositoryPath $repo -ExistingLogPath $existingLog -ErrorMessage $_ -IsDryRun:$DryRun
        }
        if ($failureLog) { Write-Host "  Failure log: $failureLog" }
        $reports += [pscustomobject]@{
            Repository   = $repo
            OutputFolder = $null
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
Write-Host 'Export summary:'
foreach ($report in $reports) {
    $hasError = $false
    if ($null -ne $report) {
        if ($report.PSObject.Properties.Match('Error').Count -gt 0 -and $report.Error) {
            $hasError = $true
        }
    }

    if ($hasError) {
        Write-Host " - $($report.Repository): FAILED - $($report.Error)"
    }
    else {
        Write-Host " - $($report.Repository): stashes=$($report.Stashes) diff=$($report.WorkingDiff) untracked=$($report.Untracked) ignored=$($report.Ignored)"
    }
}

if ($DryRun) { Write-Host 'Dry-run completed. No files were written.' }
