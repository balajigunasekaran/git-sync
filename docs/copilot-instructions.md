# Copilot Collaboration Guidelines

These notes describe how GitHub Copilot (and similar coding assistants) should interact with the Git Sync project.

## Tone & Style
- Prefer concise, action-oriented responses.
- Highlight assumptions or uncertainties explicitly.
- Reference files with relative paths (e.g., `scripts/export.ps1`).
- Always keep the readme.md, docs/product-requirements.md and docs/copilot-instructions.md files up to date during code generations.

## Coding Conventions
- PowerShell scripts must target PowerShell 7+ exclusively.
- Use advanced functions with `CmdletBinding` when creating reusable commands.
- Default to ASCII output for generated files unless UTF-8 is required.
- Add comments sparingly—only when necessary to explain non-obvious logic.

## Git & Tooling Practices
- Never discard or overwrite user changes silently; back up before destructive operations.
- Prefer built-in PowerShell and Git CLI commands over external dependencies.
- When manipulating files, use workspace-relative paths.
- Run linting or tests (e.g., `Invoke-Pester`) after significant changes.

## Documentation Expectations
- Update `README.md` and relevant docs whenever CLI parameters or workflows change.
- Maintain changelog-style notes in pull requests summarizing key modifications and rationale.

## Review Checklist
Before submitting work:
1. Scripts are idempotent and safe to run multiple times.
2. Logging is informative and errors are actionable.
3. Backups are created prior to mutating user data.
4. Tests or validation steps are noted (even if manual).
