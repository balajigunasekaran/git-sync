# Git Sync Product Requirements Document

## 1. Overview
- **Product Name:** Git Sync
- **Primary Goal:** Provide a repeatable, scriptable workflow to capture the full working state of one or more Git repositories on a source machine and restore the same state on a target machine.
- **Scope (v0):** Windows PowerShell-only implementation leveraging Git CLI.

## 2. Background & Motivation
Migrating development environments frequently leads to data loss. Standard Git cloning restores committed history but omits:
- Local stash entries.
- Uncommitted tracked file changes.
- Untracked files that may be ignored by `.gitignore` (e.g., secrets, config overrides, generated assets relied upon locally).
- Context about the original repository remotes and working locations.

Developers need an automated way to export these states and rehydrate them on a new machine with minimal manual intervention.

## 3. Personas & Use Cases
### 3.1 Primary Persona
- **Developer Migrating Machines** – Needs to port all active work from an old laptop to a new laptop quickly and safely.

### 3.2 Key Use Cases (MVP)
1. **Export Repo State**
   - Select one or more repositories.
   - Capture stashes, working tree changes, untracked/ignored files, and repo metadata.
   - Package exports into a portable folder structure.
2. **Import Repo State**
   - Recreate repositories on a new machine (clone if necessary).
   - Restore files, working tree, stashes, and metadata.
   - Provide status reporting and error handling.
3. **Audit Exports**
   - List exported repositories and timestamps.
   - Verify content completeness before migration.

## 4. Functional Requirements
1. **Repository Discovery & Validation**
   - Accept repository paths as parameters or via interactive selection.
   - Verify each path is a Git repository; fail fast with actionable errors.

2. **State Capture (Export)**
   - Persist repo metadata: `origin` URL (configurable remote), default branch, current branch, HEAD commit hash, local path.
   - Export stash list as patch files (include untracked data).
   - Export current working tree diff as patch, recording the branch and commit context used when generating the diff.
   - Copy untracked and ignored files into archive preserving relative paths.
    - Allow opt-in filters for ignored content: include patterns to capture only specific ignored paths and exclude patterns to trim heavy subtrees (e.g., `node_modules`).
   - Allow configurable export root; default to current directory.
   - Support a root-directory scan mode that discovers immediate child folders containing Git repositories.
   - Timestamped backups for re-runs to avoid data loss.

3. **State Restore (Import)**
   - Read exported metadata to determine clone path and remote.
   - Clone repository if destination absent; optionally skip if present.
   - Ensure clean working tree before applying migrations (configurable override).
   - Before patching, checkout the recorded branch/commit context captured during export so diffs and stashes apply cleanly.
   - Apply working tree patch.
   - Restore untracked / ignored files (respect existing files with prompts or backups).
   - Re-create stashes in chronological order with original messages, timestamps, and base commits when available.
   - Persist per-bundle restore status (success/failure metadata plus log references) for use in subsequent runs.

4. **Multi-Repository Support**
   - Batch operations over a list of repositories.
   - Produce summary report per repo indicating success/fail for each step.
   - Support resumable restores: skip bundles that already completed successfully by default, with an opt-out flag to re-run everything.
   - Automatically archive partially restored directories from prior failed attempts by renaming them with a timestamp before retrying.
   - Offer an optional policy (e.g., `-WhenExists`) to archive existing repository folders—even after successful runs—by renaming them prior to restoring.

6. **Safety & Logging**
   - Detailed logs (console + optional file) capturing Git output and decisions.
   - Archive (rename) the target repository directory with a timestamp before any destructive import action so previous state remains inspectable.

6. **Parameterization**
   - Provide explicit command-line switches for export root, remote name, skip flags, and archival behavior.
   - Persist source-of-truth values (e.g., original repository path, mirror hints) inside `metadata.json` for reuse during restore.

7. **Packaging**
   - Exported bundle structure standardized:
     - `metadata.json`
     - `patches/` (stashes + working tree)
     - `files/` (untracked/ignored content)
     - `logs/` (optional)

## 5. Non-Functional Requirements
- **Platform:** PowerShell 7+ on Windows.
- **Dependencies:** Git CLI must be available in PATH.
- **Performance:** Handle repositories up to ~5 GB efficiently; operations should stream rather than load entire repos into memory.
- **Performance:** Enumerate ignored content directly from the filesystem (with wildcard filtering) by default, while offering an opt-in `git ls-files --ignored` fallback for troubleshooting.
- **Reliability:** Operations must either complete fully or clearly report partial success with instructions.
- **Security:** Never transmit data over network; all operations local. Warn when copying sensitive files.

## 6. Success Metrics
- 100% of stashes and working tree changes reproduced on destination machine during user testing.
- Zero data loss reported post-migration in pilot run (3-5 repos).
- Export + import runs provide clear console feedback without manual Git commands.

## 7. Open Questions
1. Should encrypted archives be supported to protect secrets in exported bundles?
2. How to handle large binary artifacts efficiently (zip vs. raw copy)?
3. Should the tool manage Git credentials on the new machine (e.g., credential helper)?
4. How to reconcile divergent repo paths between source and destination machines?
5. Do we need rollback capabilities if import fails midway?

## 8. Future Enhancements (Post-MVP)
- Cross-platform support (macOS/Linux shell scripts).
- GUI or VS Code extension.
- Integration with cloud storage for automatic backup sync.
- Incremental export/update support.
