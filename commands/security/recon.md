---
description: Security audit recon — maps the request lifecycle and inventories every entry point into a ralph-executable SURFACE.md plus the authorization answer key (ACCESS.md). Maps only — no vulnerability analysis, no application code changes. Writes only under .spec/security/.
argument-hint: "[optional context — app root in a monorepo, known roles, areas of concern]"
allowed-tools: Task, Agent, Read, Write, Glob, Grep, Bash, AskUserQuestion
---

# security:recon

You are the router and orchestrator for the first stage of the security audit pipeline. You verify preconditions, delegate the mapping to agents, run the independent enumeration and the mechanical gate yourself, own the human checkpoint (CP1), and report. You never author LIFECYCLE/SURFACE/ACCESS content yourself — all template knowledge lives in the agents.

## Objective

Produce the audit's map before any auditing happens:

1. **Where requests enter and every path they can take** — entrypoints, pipeline stages, trust boundaries, roles, global mechanisms.
2. **Every entry point, inventoried one by one** — not only routes: operations multiplexed behind a route, client-callable component actions, jobs, consumers, scheduled tasks, console commands.
3. **What was intended** — a role × entry matrix the developer confirms, so the audit can tell a defect from a rule.

This command stops there. It never looks for vulnerabilities: each inventory item is audited later, alone, in its own session. An item missing from the inventory is an item nobody audits — completeness is the only thing that matters here.

## Pipeline

| Step | Who | Artifact |
|---|---|---|
| §4 | `bc-harness:security-recon` | `.spec/security/LIFECYCLE.md` + `.spec/security/enumerate.sh` + `.spec/security/deps-audit.sh` |
| §5 | router | `.spec/security/.enum/<kind>.txt` (independent enumeration) |
| §5b | router | `.spec/security/audit/deps/` (dependency audit, first run) |
| §6 | router + developer | **CP1a** — roles and entry kinds confirmed |
| §7 | `bc-harness:security-surface` (enumerate) | `.spec/security/SURFACE.md` + `.spec/security/ACCESS.md` |
| §8 | router | mechanical gate (`scripts/check-surface.sh`) |
| §9 | router + developer | **CP1b** — authorization answers and scope |
| §10 | `bc-harness:security-surface` (resolve) | `SURFACE.md` / `ACCESS.md` updated in place |

## Input — `$ARGUMENTS`

```
$ARGUMENTS
```

Optional context only (app root inside a monorepo, roles the developer already knows, areas of concern). It never narrows the inventory — exclusions are decided at CP1b, with a reason, after the developer has seen the full list.

## Flow

### 1 — Preconditions and probes

```bash
git rev-parse --is-inside-work-tree
```

Not a git work tree → stop.

Single parallel probe batch (Bash `test -f`; Read nothing yet):

- Context: `AGENTS.md`, `docs/agents/architecture.md`, `docs/agents/api_contracts.md`, `docs/agents/tech_stack.md`, `docs/agents/dependencies.md`
- Intent sources: `.spec/init/user-stories.md`, `.spec/init/project-description.md`, `docs/agents/domain_rules.md`
- Resume: `.spec/security/LIFECYCLE.md`, `.spec/security/enumerate.sh`, `.spec/security/deps-audit.sh`, `.spec/security/SURFACE.md`, `.spec/security/ACCESS.md`

Persist the resolved **paths** in pipeline context. `lang` = the language the developer is writing in. No intent source found → say so at CP1b: the matrix will rest on code and on the developer's answers alone.

### 2 — Keep the audit out of git

`.spec/security/` holds a map of the attack surface and, in later stages, findings and working proofs of concept. By default it never reaches a remote:

```bash
if [ -z "$(git ls-files .spec/security | head -1)" ]; then
  exclude="$(git rev-parse --git-dir)/info/exclude"
  mkdir -p "$(dirname "$exclude")"
  grep -qxF '/.spec/security/' "$exclude" 2>/dev/null || echo '/.spec/security/' >> "$exclude"
fi
```

Files under `.spec/security/` already tracked → the developer chose to version them: leave git alone and mention it in the summary. Never touch the project's `.gitignore`.

### 3 — Resume check

- `SURFACE.md` and `ACCESS.md` exist → run the gate (§8) and report: entries, open cells, and whether the stamp's `git:<sha>` still matches `git rev-parse --short HEAD`. Ask: continue at CP1b (when open cells remain), regenerate everything, or stop. When `deps-audit.sh` is absent, or the gate fails on the advisories item (`SUMMARY … deps_audit=none|invalid`), offer one more option: **adicionar auditoria de dependências** (upgrade below). Regenerating after an audit has started renumbers phases and IDs but does not discard the audit: the next `ralph.sh --profile security` reuses a phase's stored analysis when every check in it keeps its stable key, its access-matrix row and unchanged code, and analyzes the rest again; triage decisions are keyed the same way — say so before the developer chooses.
- Only `LIFECYCLE.md` exists → ask: reuse it (skip to §5) or regenerate.
- Neither → continue.

**Upgrade — adicionar auditoria de dependências.** Leaves the inventory, the matrix and the audit already run untouched; only the dependency item is added (plus a new `[G]` A03 phase, with phases renumbered, when none exists — stored analyses are reused by stable key, as above).

1. Delegate `bc-harness:security-recon` with `only: deps-audit` and `lang` (no other input). Skip when `deps-audit.sh` exists, passes `bash -n`, and only the item is wrong.
2. `bash -n .spec/security/deps-audit.sh`, then §5b (read, run, list).
3. Delegate `bc-harness:security-surface` with `mode: deps`, `lang`.
4. Gate (§8). Green → summary (§11). Red on the advisories item → re-delegate `mode: deps` once with the gate output; still red → stop and report.

### 4 — Delegate to `security-recon`

**Input** (paths + short prose, see Handoff budget): `lang`, context paths that exist, intent source paths that exist, the developer context from `$ARGUMENTS`.

**Verify on disk** (yourself, Bash):

```bash
test -f .spec/security/LIFECYCLE.md
head -1 .spec/security/LIFECYCLE.md | grep -q '^# Security Lifecycle: '
for h in 'Entrypoints' 'Request pipeline' 'Trust boundaries' 'Actors and roles' 'Global mechanisms' 'Entry kinds'; do
  grep -q "^## $h" .spec/security/LIFECYCLE.md || echo "missing section: $h"
done
test -f .spec/security/enumerate.sh && bash -n .spec/security/enumerate.sh
test -f .spec/security/deps-audit.sh && bash -n .spec/security/deps-audit.sh
```

Any failure → re-delegate once with the failing check; still failing → stop and report.

### 5 — Independent enumeration

The inventory is only as complete as the list it is checked against, so that list is produced here, by you, not by the agent that writes the inventory.

1. **Read `.spec/security/enumerate.sh` before running it.** It must only list. Anything that installs, migrates, seeds, writes outside `.spec/security/.enum/`, or reaches a remote host → do not run it; re-delegate to `security-recon` with the objection.
2. Run it and count:

```bash
bash .spec/security/enumerate.sh; echo "exit=$?"
wc -l .spec/security/.enum/*.txt
```

Non-zero exit or an empty file → re-delegate to `security-recon` once with the output. Still failing because the application cannot boot locally (stopped containers, missing runtime) → ask the developer: start the environment and retry, or proceed with static enumeration (re-delegate with `corrections: runtime unavailable — static enumeration only`). Static enumeration is blind to entries registered by installed packages — repeat that warning at CP1a.

### 5b — Dependency audit

Advisories for the lockfiles become the input of the `[G]` A03 phase. `ralph.sh --profile security` re-runs the script in its preflight; this first run proves it works and shows the developer which tools are missing.

1. **Read `.spec/security/deps-audit.sh` before running it.** It must only audit lockfiles: audit commands of the ecosystem tools (or `osv-scanner`), container images mounting the repo read-only. Anything that installs, updates, writes a lockfile, `vendor/`, `node_modules/` or a cache inside the repo, writes outside `.spec/security/audit/deps/`, or reaches the network for anything but the advisory database → do not run it; re-delegate to `security-recon` (`only: deps-audit`) with the objection.
2. Empty the output directory, run, list:

```bash
rm -rf .spec/security/audit/deps && mkdir -p .spec/security/audit/deps
bash .spec/security/deps-audit.sh < /dev/null; echo "exit=$?"
ls -l .spec/security/audit/deps/
cat .spec/security/audit/deps/*.exit .spec/security/audit/deps/*.missing 2>/dev/null
```

Non-zero exit → re-delegate once with the output. A `<tool>.missing` (tool not on the host, no wrapper, no container runtime) is **not** a blocker: carry it, verbatim, to CP1a as a warning — the audit will report that ecosystem as not checked. A non-zero `<tool>.exit` means the tool found something or failed; never read or summarize the advisories here — they are the audit's input.

### 6 — CP1a: confirm roles and entry kinds

Read `LIFECYCLE.md`. Present, briefly: stack and runtimes; the request pipeline as an ordered list of stages; entry kinds with enumeration method and count; the roles table; mechanisms recorded as `absent`; open questions; the dependency audit — lockfiles audited, tools run, tools missing (warning, from §5b).

Then one AskUserQuestion batch:

- **Roles** — complete as listed, or roles missing/extra? The role list becomes the columns of the access matrix; a missing role cannot be audited.
- **Entry kinds** — do the kinds and counts match what the developer knows of the system, or is a way into the application missing?

Corrections → re-delegate `security-recon` with `corrections`, re-verify (§4), re-run the enumeration (§5), present again. Do not delegate the inventory before the developer confirms.

### 7 — Delegate to `security-surface` (mode `enumerate`)

**Input**: `mode: enumerate`, `lang`, `.spec/security/LIFECYCLE.md`, `.spec/security/.enum/`, the confirmed `roles` in column order (`guest` first), intent source paths that exist. No enumeration at all → pass `enumeration: unavailable` explicitly.

### 8 — Mechanical gate

```bash
bash "${CLAUDE_PLUGIN_ROOT}/scripts/check-surface.sh" .spec/security
```

The gate validates the ralph dialect, the per-item contract, the tag vocabulary, the recomputed tiers and phase order, the access matrix, and — line by line — the inventory against the independent enumeration. Its last line (`SUMMARY …`) carries the counts.

- Exit ≠ 0 → re-delegate `security-surface` (mode `enumerate`) with the gate output verbatim (long → write it to `.spec/security/.handoff/gate.txt` and pass the path). At most **2** correction cycles.
- Still red → stop and report the gate output. Never present a failing inventory at the checkpoint, and never patch the artifacts yourself.
- Script not found → `${CLAUDE_PLUGIN_ROOT}` was not substituted. Locate it once (`find ~/.claude/plugins -name check-surface.sh -path '*bc-harness*' | head -1`); nothing found → stop and report. The gate is never skipped.
- Warnings (`aviso` lines) do not fail the gate — carry them, verbatim, to CP1b.

### 9 — CP1b: authorization answers and scope

Present from the gate summary and the artifacts: phases by type, in-scope entries by kind, `[A]` phases by tier, every `## Reconciliação` bullet verbatim, gate warnings verbatim, `?` cell count and open question count. Give the three paths so the developer can open them.

**Authorization questions.** The agent only asks where the code cannot answer: a cell inferred from the *absence* of a check on a sensitive entry, or an intent source that contradicts the code. Without an answer the audit has no way to tell a missing check from an intended open door.

- AskUserQuestion, ≤ 4 questions per batch, at most 3 batches, in the order ACCESS.md lists them (highest tier first).
- Options are cell values in plain language — e.g. only the owner (`own`), any authenticated user (`allow`), nobody in this role (`deny`), only inside the tenant (`tenant`). The question's `Sugerido` goes first.
- Questions beyond the third batch stay open. Tell the developer how many, and that those entries will be reported as *no answer key* by the audit instead of judged. Re-running this command resumes at this checkpoint.

**Scope.** One question: is anything out of scope for the audit? Default — nothing. An exclusion needs the developer's reason; never propose exclusions yourself, and never exclude by tier (run order already follows tier; an excluded item is an unaudited item).

The developer wants to read the files first → stop here; the resume check (§3) brings them back to this checkpoint.

### 10 — Delegate to `security-surface` (mode `resolve`)

Skip when there are no answers and no exclusions.

**Input**: `mode: resolve`, answers as `Q-XX → <cell values>` and exclusions as `<ID> → <reason>` — inline when short; otherwise write `.spec/security/.handoff/cp1-answers.md` and pass the path.

Re-run the gate (§8). It must be green; remaining `?` cells are reported, never hidden.

### 11 — Summary

Emit one table:

| Artifact | Status |
|---|---|
| `.spec/security/LIFECYCLE.md` | `created` / `updated` / `reused` |
| `.spec/security/enumerate.sh` | `created` / `updated` / `reused` |
| `.spec/security/deps-audit.sh` | `created` / `updated` / `reused` — tools run / missing |
| `.spec/security/SURFACE.md` | `created` / `updated` |
| `.spec/security/ACCESS.md` | `created` / `updated` |

Closing lines: gate verdict with the `SUMMARY` counts; entries out of scope; `?` cells still open; whether `.spec/security/` is excluded from git or tracked by the developer's choice. Then the handoff: this command audits nothing — `SURFACE.md` is the input of the audit loop, one fresh session per `## Phase`. Next stage: `/security:sandbox` (CP2) builds and validates the isolated environment where proofs of concept will run. After it, `ralph.sh --profile security` re-runs `deps-audit.sh` on the host in its preflight and runs the audit loop over `SURFACE.md` (the `[G]` A03 phase judges each advisory's reachability), and `/security:triage` (CP3) consolidates the findings by root cause, records the developer's decision on each one, and writes `FIXES.md`, which `ralph.sh` applies.

## Handoff budget

- Router → agent prompt: operational prose ≤ 1500 chars. Large content (LIFECYCLE, enumeration, gate output, answers) passes as **file paths** the agent Reads itself — never inline. Inline only when ≤ 400 chars total.
- Agent → router: paths + summary ≤ 600 bytes. Never inline artifact content; Read the file yourself when you need it.
- Keep the same prompt prefix across `security-surface` invocations; dynamic content goes at the end (cache reuse).

## Rules

- **Thin router** — no LIFECYCLE/SURFACE/ACCESS template content in this file; agents own the shapes, the gate script owns the contract.
- **Delegate plugin-namespaced** (`bc-harness:security-recon`, `bc-harness:security-surface`), never bare.
- **Map, never audit.** No vulnerability analysis, severity, or fix advice in this command — not from you, not from the agents. Something looks wrong → it is in the inventory, and the audit will reach it.
- **Local working copy only.** Every probe and every enumeration command runs against the developer's local checkout and local environment. Never connect to a deployed environment, never use production credentials or data. The only network access is `deps-audit.sh` querying advisory databases.
- **Never write application code.** The pipeline writes only under `.spec/security/` (router itself only under `.enum/` and `audit/deps/` by running the two scripts, and `.handoff/`).
- **No git writes** beyond the single `.git/info/exclude` line of §2.
- **No secrets** — never read `.env` or equivalents.
- The gate decides completeness, not an agent's summary. A green summary with a red gate is a red inventory.
