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
# Export a single repo to the default ./git-sync-exports folder
pwsh ./backup.ps1 -RepositoryPath 'D:\src\my-app'

# Export multiple repos to a custom location and remote
pwsh ./backup.ps1 `
		-RepositoryPath 'D:\src\my-app','D:\src\infra-svc' `
		-OutputRoot 'E:\GitSyncBackups' `
		-RemoteName 'origin'

# Use a config file and override ignored file behavior
pwsh ./backup.ps1 -ConfigPath .\backup.config.json -IgnoredIncludePattern 'publish/**'

# Include multiple ignored folders (per repo or glob paths)
pwsh ./backup.ps1 `
	-RepositoryPath 'D:\source\leadsquared-core-platform\lsq-platform-dotnetcore-v1api' `
	-IgnoredIncludePattern \
		'MX.Radon.Rest.Service.Core/bin/Debug/net8.0/publish/**', \
		'PlatformDependencies/**'
```

The backup script stores each run under `<OutputRoot>/<repo>/<timestamp>/` with:
- `metadata.json` describing the repo and export details
- `patches/` containing stash patches and the working tree diff
- `files/untracked` and `files/ignored` for copied content
- `logs/export.log` summarizing the export

## Restoring Repositories

```powershell
# Restore a single exported repository to D:\Worktree\my-app
pwsh ./restore.ps1 `
		-BundlePath 'E:\GitSyncBackups\my-app\20251013-153045' `
		-TargetRoot 'D:\Worktree'

# Restore everything from a backup root, skipping file copy
pwsh ./restore.ps1 -BundlePath 'E:\GitSyncBackups' -SkipFiles

# Restore using a local mirror to speed up cloning
pwsh ./restore.ps1 `
	-BundlePath 'E:\GitSyncBackups\my-app\20251013-153045' `
	-TargetRoot 'D:\Worktree' `
	-MirrorRoot 'D:\git-mirrors'

# Use configuration plus flags for finer control
pwsh ./restore.ps1 `
		-BundlePath 'E:\GitSyncBackups' `
		-ConfigPath .\restore.config.json `
		-SkipStashes
```

Restore will:
- Clone the recorded remote into the requested target path (path must not already exist)
- Apply the working tree patch
- Copy untracked/ignored files (unless skipped)
- Recreate stashes in chronological order, preserving timestamps when available
- Create a backup of the cloned repo under `<bundle>/backups/` unless `-SkipBackup` is specified

## Configuration Files
- JSON and `.psd1` files are supported for both scripts.
- Example `backup.config.json`:

```json
{
	"repositories": [
		"D:\\src\\my-app",
		"D:\\src\\infra-svc"
	],
	"outputRoot": "E:\\GitSyncBackups",
	"remoteName": "origin",
	"includeUntrackedFiles": true,
	"includeIgnoredFiles": true,
	"ignoredIncludePatterns": [
		"publish/**",
		"MX.Radon.Rest.Service.Core/bin/Debug/net8.0/publish/**",
		"PlatformDependencies/**"
	]
}
```

Command-line parameters always override values in the config file.

- Example `restore.config.json` (partial):

```json
{
	"targetRoot": "D:\\Worktree",
	"mirrorRoot": "D:\\git-mirrors",
	"mirrors": {
		"my-app": "D:\\git-mirrors\\my-app.git"
	}
}
```

When `mirrors` is provided, matching repository names use the explicit path; `mirrorRoot` serves as a default base (the script checks both `<name>.git` and `<name>` folders under the root).

## Additional Notes
- `backup.ps1` defaults to remote name `origin` when not provided.
- `backup.ps1` can narrow ignored content using `-IgnoredIncludePattern` (or the matching config entry) to copy only the ignored paths you specify.
- `restore.ps1` can clone from a local bare mirror via `-MirrorRoot` or `mirrors` config entries; after cloning it repoints the remote to the original URL.
- Both scripts emit summary information to the console and detailed logs inside each bundle.
- The PRD in `docs/product-requirements.md` tracks future enhancements and outstanding questions.
