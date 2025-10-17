# Git Sync

Git Sync is a PowerShell 7+ toolkit for exporting and restoring the full working state of one or more Git repositories. It captures stashes, working tree changes, untracked and ignored files, plus repository metadata so you can reproduce an in-progress workspace on a new machine.

- **Export script:** `backup.ps1`
- **Restore script:** `restore.ps1`
- **Product requirements:** `docs/product-requirements.md`

## Requirements
- Windows with PowerShell 7 or later
- Git CLI available on `PATH`

## Backing Up Repositories

```powershell
# Export a single repo to the default ./output folder
pwsh ./backup.ps1 -RepositoryPath 'D:\src\my-app'

# Export multiple repos to a custom location and remote
pwsh ./backup.ps1 `
		-RepositoryPath 'D:\src\my-app','D:\src\infra-svc' `
		-ExportRoot 'E:\GitSyncBackups' `
		-RemoteName 'origin'

# Discover repositories under a common root (single directory depth)
pwsh ./backup.ps1 `
	-RepositoryRoot 'D:\source\leadsquared-core-platform' `
	-ExportRoot 'E:\GitSyncBackups'

# Include specific ignored folders and exclude heavyweight subtrees
pwsh ./backup.ps1 `
	-RepositoryPath 'D:\source\leadsquared-core-platform\lsq-platform-dotnetcore-v1api' `
	-IgnoredIncludePattern \
		'MX.Radon.Rest.Service.Core/bin/Debug/net8.0/publish/**', \
		'PlatformDependencies/**' `
	-IgnoredExcludePattern \
		'**/node_modules/**', \
		'**/logs/**'

# Archive the previous export before writing a new bundle
pwsh ./backup.ps1 `
	-RepositoryPath 'D:\src\my-app' `
	-ExportRoot 'E:\GitSyncBackups' `
	-ArchiveExisting
```

The backup script stores each run under `<ExportRoot>/<repo>/` with:
- `metadata.json` describing the repo (remote URL, branch/commit, paths, status)
- `patches/` containing stash patches and the working tree diff
- `files/untracked` and `files/ignored` for copied content
- `logs/export.log` summarizing the export

When you pass `-ArchiveExisting` (or enable `archiveExisting` in configuration), the previous export folder is moved into `_archives/<repo>/<timestamp>` before the new bundle is written. The archive timestamp is taken from the prior bundle's `metadata.json` when available, otherwise the current time is used.

## Restoring Repositories

```powershell
# Restore a single exported repository to D:\Worktree\my-app
pwsh ./restore.ps1 `
	-ExportRoot 'E:\GitSyncBackups\my-app' `
	-RepositoryRoot 'D:\Worktree'

# Restore everything from a backup root, skipping file copy
pwsh ./restore.ps1 -ExportRoot 'E:\GitSyncBackups' -SkipFiles

# Restore using a local mirror to speed up cloning
pwsh ./restore.ps1 `
	-ExportRoot 'E:\GitSyncBackups\my-app' `
	-RepositoryRoot 'D:\Worktree' `
	-GitCacheRoot 'D:\git-cache'

# Skip bundles that already succeeded (default behavior)
pwsh ./restore.ps1 `
	-ExportRoot 'E:\GitSyncBackups' `
	-RepositoryRoot 'D:\Worktree'

# Replace an existing repository folder before restoring
pwsh ./restore.ps1 `
	-ExportRoot 'E:\GitSyncBackups' `
	-RepositoryRoot 'D:\Worktree' `
	-WhenExists Replace

# Force all bundles to re-run even if a prior restore succeeded
pwsh ./restore.ps1 `
	-ExportRoot 'E:\GitSyncBackups' `
	-RepositoryRoot 'D:\Worktree' `
	-Resume:$false
```

Restore will:
- Clone the recorded remote into the requested repository path (path must not already exist)
- Apply the working tree patch
- Copy untracked/ignored files (unless skipped)
- Recreate stashes in chronological order, preserving timestamps when available
- Write import activity logs to `<bundle>/logs/import.log` and `<bundle>/logs/repository/import.log`
- Reset the freshly cloned repository to the recorded branch/commit before replaying working tree changes
- Persist a status file at `<bundle>/logs/import-status.json` summarizing the last restore outcome so `-Resume` can skip already-imported bundles and failed runs are automatically cleaned up before retrying
- Archive any pre-existing target directory (whether from a failed restore or when `-WhenExists Replace` is specified) by renaming it to `<name>_<timestamp>` before starting a new import

## Additional Notes
- `backup.ps1` defaults to remote name `origin` when not provided.
- `backup.ps1` accepts `-RepositoryRoot` to auto-discover top-level directories that contain a `.git` folder; combine with `-RepositoryPath` when you need to mix explicit and discovered repos.
- `backup.ps1` can narrow ignored content using `-IgnoredIncludePattern` and can subtract glob exclusions with `-IgnoredExcludePattern`.
- `backup.ps1` gathers ignored entries directly from the filesystem by default (faster for huge ignored trees); add `-UseGitIgnoredEnumeration` to fall back to the previous `git ls-files --ignored` pipeline.
- `restore.ps1` skips bundles that already restored successfully by default; pass `-Resume:$false` to force re-importing everything.
- `restore.ps1` automatically archives leftover repositories from failed restores (and when `-WhenExists Replace` is used) by renaming the existing folder with a timestamp, preserving the previous state for inspection.
- `restore.ps1` captures the branch and commit for both the working tree diff and every stash; during restore it temporarily checks out that recorded context before applying each patch to minimize conflicts.
- `restore.ps1` can seed clones from a local Git cache via `-GitCacheRoot` (defaults to `%TEMP%\git-sync-cache`); when a cache is missing it creates a bare mirror automatically, refreshes existing mirrors, and then repoints the restored remote to the original URL. Mirror locations embedded in `metadata.json` are also honored.
- Both scripts rely entirely on bundle metadata and command-line parameters—there is no config file support.
- Both scripts emit summary information to the console and detailed logs inside each bundle.
- The PRD in `docs/product-requirements.md` tracks future enhancements and outstanding questions.
