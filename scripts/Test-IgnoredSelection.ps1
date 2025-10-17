#requires -Version 7.0
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$RepositoryPath,
    [string[]]$IncludePatterns = @("**/publish/**", "PlatformDependencies/**", "**/Properties/**"),
    [string[]]$ExcludePatterns = @("node_modules/**", "**/node_modules/**", ".pnpm/**", "**/logs/**")
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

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

function Test-HasDirectoryAncestor {
    param(
        [string]$NormalizedPath,
        [System.Collections.Generic.HashSet[string]]$DirectorySet
    )

    if (-not $DirectorySet -or $DirectorySet.Count -eq 0) { return $false }
    foreach ($dir in $DirectorySet) {
        if ($NormalizedPath.Length -le $dir.Length) { continue }
        if ($NormalizedPath.StartsWith("$dir/", [StringComparison]::OrdinalIgnoreCase)) { return $true }
    }
    return $false
}

$resolvedRepo = (Resolve-Path -LiteralPath $RepositoryPath -ErrorAction Stop).Path
if (-not (Test-Path -LiteralPath (Join-Path -Path $resolvedRepo -ChildPath '.git'))) {
    throw "Path '$resolvedRepo' is not a Git repository."
}

$includeWildcards = New-WildcardPatternList -Patterns $IncludePatterns
$excludeWildcards = New-WildcardPatternList -Patterns $ExcludePatterns

if (@($includeWildcards).Count -eq 0) {
    Write-Host 'No include patterns supplied. Nothing to test.'
    return
}

$repoRoot = Get-Item -LiteralPath $resolvedRepo
$directoryMatches = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
$pending = [System.Collections.Generic.Queue[System.IO.DirectoryInfo]]::new()
$pending.Enqueue($repoRoot)

$candidateObjects = [System.Collections.Generic.List[pscustomobject]]::new()

while ($pending.Count -gt 0) {
    $currentDir = $pending.Dequeue()
    $relativeDir = [System.IO.Path]::GetRelativePath($resolvedRepo, $currentDir.FullName)
    if ($relativeDir -eq '.') { $relativeDir = '' }
    $normalizedDir = ($relativeDir -replace '\\', '/')

    if (-not [string]::IsNullOrEmpty($normalizedDir)) {
        $normalizedWithSlash = "$normalizedDir/"
        if (Test-WildcardMatch -Value $normalizedWithSlash -Patterns $excludeWildcards) { continue }
        if (-not $directoryMatches.Contains($normalizedDir) -and Test-WildcardMatch -Value $normalizedWithSlash -Patterns $includeWildcards) {
            $directoryMatches.Add($normalizedDir) | Out-Null
            $candidateObjects.Add([pscustomobject]@{
                    RelativePath   = $relativeDir
                    NormalizedPath = $normalizedDir
                    IsDirectory    = $true
                })
            # Skip further descent once a directory is captured.
            continue
        }
    }

    try {
        foreach ($child in $currentDir.EnumerateDirectories('*', [System.IO.SearchOption]::TopDirectoryOnly)) {
            if ($child.Name -eq '.git') { continue }
            $pending.Enqueue($child)
        }
    }
    catch {
        # Ignore directories we cannot enumerate.
    }
}

foreach ($matchedDir in $directoryMatches) {
    $fullDirPath = Join-Path -Path $resolvedRepo -ChildPath $matchedDir
    try {
        foreach ($file in [System.IO.Directory]::EnumerateFiles($fullDirPath, '*', [System.IO.SearchOption]::AllDirectories)) {
            $relativePath = [System.IO.Path]::GetRelativePath($resolvedRepo, $file)
            $normalizedFile = ($relativePath -replace '\\', '/')
            if (Test-WildcardMatch -Value $normalizedFile -Patterns $excludeWildcards) { continue }
            $candidateObjects.Add([pscustomobject]@{
                    RelativePath   = $relativePath
                    NormalizedPath = $normalizedFile
                    IsDirectory    = $false
                })
        }
    }
    catch {
        # Skip directories that cannot be traversed.
    }
}

Write-Host "Candidate count (pre git validation): $($candidateObjects.Count)"
if ($candidateObjects.Count -eq 0) {
    return
}

$psi = New-Object System.Diagnostics.ProcessStartInfo
$psi.FileName = 'git'
$psi.WorkingDirectory = $resolvedRepo
$null = $psi.ArgumentList.Add('check-ignore')
$null = $psi.ArgumentList.Add('--stdin')
$psi.RedirectStandardInput = $true
$psi.RedirectStandardOutput = $true
$psi.RedirectStandardError = $true
$psi.UseShellExecute = $false

$process = [System.Diagnostics.Process]::Start($psi)
if (-not $process) {
    throw 'Failed to start git check-ignore.'
}

try {
    foreach ($candidate in $candidateObjects) {
        $pathForGit = ($candidate.RelativePath -replace '\\', '/')
        if ($candidate.IsDirectory -and -not $pathForGit.EndsWith('/')) {
            $pathForGit += '/'
        }
        $process.StandardInput.WriteLine($pathForGit)
    }
    $process.StandardInput.Close()

    $stdout = $process.StandardOutput.ReadToEnd()
    $stderr = $process.StandardError.ReadToEnd()
    $process.WaitForExit()

    if ($process.ExitCode -ne 0) {
        $trimmedError = $stderr.Trim()
        throw "git check-ignore failed: $trimmedError"
    }

    $stdoutLines = ($stdout -split "`r?`n") | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
    $matchedAll = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $matchedDirs = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)

    foreach ($line in $stdoutLines) {
        $normalized = ($line.Trim() -replace '\\', '/')
        $isDir = $normalized.EndsWith('/')
        $trimmed = $normalized.TrimEnd('/')
        if (-not [string]::IsNullOrEmpty($trimmed)) {
            $matchedAll.Add($trimmed) | Out-Null
            if ($isDir) { $matchedDirs.Add($trimmed) | Out-Null }
        }
    }

    $validated = @($candidateObjects | Where-Object {
            $entry = $_
            if (-not $entry) { return $false }
            $key = $entry.NormalizedPath
            if ($entry.IsDirectory) {
                return $matchedAll.Contains($key) -or $matchedDirs.Contains($key)
            }
            else {
                return $matchedAll.Contains($key) -or (Test-HasDirectoryAncestor -NormalizedPath $key -DirectorySet $matchedDirs)
            }
        })

    $validatedFiles = @($validated | Where-Object { $_ -and -not $_.IsDirectory })

    Write-Host "Ignored after git check-ignore: $($validated.Count)"
    Write-Host "Ignored files retained: $($validatedFiles.Count)"

    if ($validatedFiles.Count -gt 0) {
        Write-Host ''
        Write-Host 'Sample retained files:'
        foreach ($item in $validatedFiles | Select-Object -First 10) {
            Write-Host "  $($item.RelativePath)"
        }
        if ($validatedFiles.Count -gt 10) {
            Write-Host "  ... ($($validatedFiles.Count - 10) more)"
        }
    }
}
finally {
    if ($process) {
        $process.Dispose()
    }
}
