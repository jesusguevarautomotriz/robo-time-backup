---
name: powershell-modular-best-practices
description: Enforces pragmatic PowerShell best practices across repositories, including explicit exports, composable execution contexts, non-blocking fallback chains with manual recovery alternatives, self-descriptive naming, transparent command previews, cross-version compatibility (5.1 and 7+), full-severity AST/PSScriptAnalyzer validation, and honest reporting.
---

# PowerShell Modular Best Practices & Standards

## Architecture: 
- Encapsulate domain logic a thin orchestrator.

## Scope & Incremental Adoption [Non-Negotiable]
- **Touch Only Requested Code:** Apply these standards to newly created modules, added functions, and explicitly edited blocks.
- **Targeted Full-Severity Validation:** Run the PowerShell AST parser and `Invoke-ScriptAnalyzer -Severity Error, Warning, Information` on every modified `.ps1` and `.psm1` file before finishing.

## Unified & Composable Operational Modes [Non-Negotiable]
- Encapsulate runtime flags in a single execution context or explicit parameters rather than duplicating functions per mode.

## Flexible Non-Blocking Fallback Chains [Non-Negotiable]
- Check local sources first, support graceful skip/recovery prompts when interactive, and print copy-pasteable manual fallback commands when automated retrieval fails.

## Transparent Execution & Command Previews [Non-Negotiable]
- Print resolved, copy-pasteable commands before executing external tools or state-changing actions, without polluting structured return objects.

## Naming, Compatibility & Error Handling [Non-Negotiable]
- Dual compatibility for Windows PowerShell 5.1 and PowerShell 7+.
- No cmdlet aliases or shortened parameter names
- Use `try/catch` with `-ErrorAction Stop`, `SupportsShouldProcess` on mutating functions, and `[OutputType(...)]` where return contracts are known.
- Stream purity: avoid `Write-Host` for structured output; use `Write-Information` (with `-InformationAction Continue`), `Write-Verbose`, `Write-Warning`, or `Write-Error`.

## Mandatory Code Validation & Linting [Non-Negotiable]
1. AST check: `[System.Management.Automation.Language.Parser]::ParseFile(...)` with zero parse errors.
2. Full-severity `Invoke-ScriptAnalyzer -Path <file> -Severity Error, Warning, Information`.
3. Honest reporting: disclose exact `-Severity` filter, scope checked, and counts per severity.