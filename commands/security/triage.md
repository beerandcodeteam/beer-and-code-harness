---
description: Security audit triage — consolidates the audit's findings by root cause into REPORT.md, records the developer's decision on each one (CP3) in DECISIONS.tsv, and turns the fixes into FIXES.md, a ralph-executable plan with the regression test first. A mechanical gate validates every artifact. Runs no proof of concept, no application code changes. Writes only under .spec/security/.
argument-hint: "[optional context — business impact, compensating controls outside the repository, areas of concern]"
allowed-tools: Task, Agent, Read, Write, Glob, Grep, Bash, AskUserQuestion
---

# security:triage

You are the router and orchestrator for the fourth stage of the security audit pipeline. You verify preconditions, run the mechanical collection and every gate yourself, delegate the report and the fix plan to agents, own the human checkpoint (CP3), and report. You never author REPORT/FIXES content yourself and you never write a decision yourself — all template knowledge lives in the agents, all bookkeeping lives in the gate script.

## Objective

Turn the audit's verdicts into decisions, and the decisions into work:

1. **One report, by root cause** — every finding of the audited phases grouped by the control that is missing or broken, with a severity whose criteria are written down. The same missing control at thirty points is one item to decide and one fix, not thirty.
2. **A decision per finding, remembered** — the developer decides at CP3: fix, accept the risk, false positive, or investigate. Decisions are keyed by a stable finding key, so they survive the inventory being regenerated; an accepted risk is not asked again until the code it depends on changes.
3. **A fix plan ralph can execute** — one phase per root cause to fix, the regression test derived from the proof of concept first, then the minimal correction at the root cause.
4. **A closed loop** — after the fixes and an incremental re-audit, findings that are no longer reproduced come back as *resolved*.

This command reads what the audit produced. It runs no proof of concept, starts no sandbox, and changes no application code: fixes are applied later by `ralph.sh`, one commit per phase.

## Finding states

Computed by `check-triage.sh collect` from the audit results and `DECISIONS.tsv` — never by you, never by an agent. A finding is keyed by `fkey` = `<ckey>/<owasp>`: the check's stable key (content, not position) plus its normalized OWASP categories.

| State | Meaning | At CP3 |
|---|---|---|
| `new` | no decision recorded | asked |
| `revalidate` | accepted or false positive, and the code it depends on changed since; or fix decided, the code changed and the finding persists (the fix did not resolve it); or under investigation; or marked resolved earlier and found again | asked, with the previous decision and why it came back |
| `pending-fix` | fix decided, code unchanged — not applied yet | not asked; stays in `FIXES.md` |
| `carried` | accepted or false positive, code unchanged | not asked; listed under `## Decisões herdadas` |
| `resolved` | had an open decision, and the audit no longer finds it (`CLEAN`/`NA`, or a different OWASP category) | not asked; listed under `## Resolvidos` |

## Pipeline

| Step | Who | Artifact |
|---|---|---|
| §2 | router (`check-triage.sh collect`) | `.spec/security/triage/inventory.tsv` |
| §3 | `bc-harness:security-triage` (report, returned as text) → router writes it verbatim + gate `report` | `.spec/security/REPORT.md` |
| §4 | router + developer | **CP3** — `.spec/security/triage/answers.tsv` → `.spec/security/DECISIONS.tsv` (gate `decisions`) |
| §5 | `bc-harness:security-fixplan` + gate `fixes` | `.spec/security/FIXES.md` |

## Input — `$ARGUMENTS`

```
$ARGUMENTS
```

Optional context only (business impact, compensating controls that live outside the repository, areas of concern). It informs severity in the report; it never removes a finding and never decides one — decisions are made at CP3, by the developer.

## Gate script

Every mechanical step runs the same script:

```bash
bash "${CLAUDE_PLUGIN_ROOT}/scripts/check-triage.sh" <mode> .spec/security
```

| Mode | Reads | Writes |
|---|---|---|
| `collect` | `SURFACE.md`, `audit/results/`, `DECISIONS.tsv` | `triage/inventory.tsv` |
| `report` | `REPORT.md`, `triage/inventory.tsv` | nothing |
| `decisions` | `triage/answers.tsv`, `REPORT.md`, `triage/inventory.tsv`, `DECISIONS.tsv` | `DECISIONS.tsv` (atomic upsert) |
| `fixes` | `FIXES.md`, `DECISIONS.tsv`, `REPORT.md`, `triage/inventory.tsv` | nothing |

Exit `0` = ok · `1` = contract violated, one `ERRO: ` line per error · `2` = wrong usage or a missing precondition. The last line is always `SUMMARY …`, even on error:

```
collect    SUMMARY phases=<n> audited=<n> stale=<n> missing=<n> new=<n> revalidate=<n> pending_fix=<n> carried=<n> resolved=<n>
report     SUMMARY rcs=<n> critical=<n> high=<n> medium=<n> low=<n> info=<n> errors=<n>
decisions  SUMMARY decided=<n> fix=<n> accept=<n> false_positive=<n> investigate=<n> resolved=<n> errors=<n>
fixes      SUMMARY phases=<n> fkeys=<n> errors=<n>
```

Script not found → `${CLAUDE_PLUGIN_ROOT}` was not substituted. Locate it once (`find ~/.claude/plugins -name check-triage.sh -path '*bc-harness*' | head -1`) and use that path for every later call; nothing found → stop and report. The gate is never skipped.

## Flow

### 1 — Preconditions and probes

```bash
git rev-parse --is-inside-work-tree
test -f .spec/security/SURFACE.md || echo "missing: SURFACE.md"
ls -A .spec/security/audit/results/ 2>/dev/null | head -1
```

- Not a git work tree → stop.
- `SURFACE.md` missing → stop and point at `/security:recon`.
- `audit/results/` missing or empty → nothing was audited yet: stop and point at `bash .spec/security/sandbox/sandbox.sh up` then `ralph.sh --profile security`.

Single parallel probe batch (Bash `test -f`; Read nothing yet):

- Audit context: `.spec/security/LIFECYCLE.md`, `.spec/security/ACCESS.md`, `.spec/security/SANDBOX.md`
- Project context: `AGENTS.md`, `CLAUDE.md`, `docs/agents/tech_stack.md`, `docs/agents/coding_guidelines.md`
- Resume: `.spec/security/REPORT.md`, `.spec/security/DECISIONS.tsv`, `.spec/security/FIXES.md`

Persist the resolved **paths** in pipeline context. `lang` = the language the developer is writing in.

Snapshot the application tree — nothing outside `.spec/security/` may change during this command (§6 compares):

```bash
mkdir -p .spec/security/.handoff
{ git status --porcelain=v1 --untracked-files=all -- . ':(exclude).spec/security'
  git diff HEAD -- . ':(exclude).spec/security' 2>/dev/null | sha256sum
} > .spec/security/.handoff/triage-app-tree.before
```

### 2 — Collect the inventory

```bash
bash "${CLAUDE_PLUGIN_ROOT}/scripts/check-triage.sh" collect .spec/security
```

- Exit `2` → a precondition is missing: report the output verbatim and stop.
- Exit `1` → a contract violation in the inputs (a malformed `DECISIONS.tsv`, for example): report the `ERRO:` lines verbatim and stop. Never edit `DECISIONS.tsv` or `inventory.tsv` by hand — they are written only by the script.
- Exit `0` → keep every `aviso` line for the developer — each `stale` phase comes with its reason: results in the older 4-column format (the next `ralph.sh --profile security` migrates them), results of another `SURFACE.md` (IDs or check keys differ), a phase number or a check key repeated in `SURFACE.md` (ralph does not reuse those checks), or a malformed results line (verdict, severity hint or dependency hash out of format, an absolute or `..` evidence/PoC path). Then read the `SUMMARY` line and, in order:

1. **Nothing to triage** — `new + revalidate + pending_fix + carried + resolved = 0` → report the coverage (`audited` of `phases`, `stale`, `missing`) and stop. Say which case it is: the audited phases have no finding; or nothing is audited against the current `SURFACE.md` — `stale` phases hold results of an older format or of another inventory, and the next `ralph.sh --profile security` migrates or re-analyzes them; `missing` phases were never audited.
2. **Partial coverage** — `stale + missing > 0` → AskUserQuestion: proceed with a partial triage (default — the report states the coverage, and findings of unaudited phases are triaged in a later run) or stop and complete the audit first (`ralph.sh --profile security` resumes where it stopped and reuses every phase already analyzed).

### 3 — Report: delegate to `security-triage`

**Resume.** `REPORT.md` present → run the report gate (below — output only, no correction cycle). Green means it was written against this exact inventory: ask — reuse it (go to §4) or regenerate. Red → regenerate.

**Input** (paths + short prose, see Handoff budget): `mode: report`, `lang`, the collect `SUMMARY` line, `.spec/security/triage/inventory.tsv`, the audit context paths that exist, the developer context from `$ARGUMENTS`.

**Write the returned report** (yourself). Claude Code refuses report files written by a subagent (`Subagents should return findings as text, not write report files`), so the agent returns `REPORT.md` in its final response, between a line `<<<REPORT.md` and a line `REPORT.md>>>`. Take every line strictly between the two markers and write them, unchanged, to `.spec/security/REPORT.md` with Write — no reformatting, no fixes, no fence, a final newline. You are the scribe, not an author: the content is the agent's and the gate judges it. Then verify on disk (Bash):

```bash
test -f .spec/security/REPORT.md && head -1 .spec/security/REPORT.md | grep -q '^# Security Report: '
```

Markers missing, empty between them, or the check failing → re-delegate once saying which; still failing → stop and report. The agent returned `precondition_failed:` → stop and report it verbatim.

**Gate:**

```bash
bash "${CLAUDE_PLUGIN_ROOT}/scripts/check-triage.sh" report .spec/security
```

The gate validates the stamp against the current inventory, that every `new`/`revalidate`/`pending-fix` finding sits in exactly one root cause and nothing else does, the numbering and the severity order, the recomputed confidence, the OWASP union, every mandatory field, the evidence paths, the inherited decisions (each with its previous decision) and the resolved list against the inventory — `Nenhuma.` / `Nenhum.` when empty — and the seven sections, `## Resumo`, `## Dependências`, `## Limites` and `## Checklist manual` not empty. `## Dependências` cites the advisory item's current ID when `SURFACE.md` has one (the item whose line cites `` `.spec/security/audit/deps/` ``), and says `Auditoria de dependências não executada.` when it does not.

- Exit `1` → re-delegate `security-triage` with `mode: fix` and the gate output verbatim (long → write it to `.spec/security/.handoff/triage-gate.txt` and pass the path). It returns the whole corrected file the same way: write it as above, then run the gate again. At most **2** correction cycles.
- Still red → stop and report the gate output. Never present a failing report at the checkpoint, and never patch `REPORT.md` yourself — what you write is exactly what the agent returned.

### 4 — CP3: decide

Read `REPORT.md` and `triage/inventory.tsv`. Map each root cause (`### RCnn`) to its members (the fkeys of its `- Achados:` line) and each member to its inventory row (state, verdict, phase, ID, previous decision and reason).

Present, briefly: coverage (from the collect `SUMMARY`); one table of every root cause — `RC`, severity, confidence, title, members by state; the dependency advisories by reach (from `## Dependências`: reachable, uncertain, unreachable, not analyzed, and which tools were missing — or that the dependency audit did not run); how many decisions are inherited and how many findings are resolved; the path of `REPORT.md` so the developer can open it.

**Who is asked.** Only root causes with at least one member `new` or `revalidate`. The decision applies to those members; `pending-fix` members of the same root cause keep their `fix` (say so in the question). `carried` and `pending-fix` decisions are revisited only when the developer explicitly asks — then add their lines too. A `carried` finding belongs to no root cause, so it cannot take `fix` (the script rejects it): offer `investigate` instead — it comes back at the next triage inside a root cause, where it can be fixed — or a new accept/false-positive reason. No root cause to ask → skip to writing an empty `answers.tsv` and run `decisions`: resolved findings still have to be recorded.

**How.** AskUserQuestion, at most 4 root causes per call, in report order (severity first). One question per root cause, the four options always in this order:

| Option | Decision | Description to show |
|---|---|---|
| Corrigir / Fix | `fix` | goes into `FIXES.md`: regression test from the PoC, then the correction; ralph applies it |
| Aceitar risco / Accept risk | `accept` | known and accepted; not asked again until the code it depends on changes — reason required |
| Falso positivo / False positive | `false-positive` | the finding does not hold; not asked again until the code it depends on changes — reason required |
| Investigar / Investigate | `investigate` | no decision now; asked again at the next triage |

Labels and descriptions in `lang`. The question names the root cause (`RCnn`, title, severity, confidence) and, in one or two lines, the cause, the exploitation and the evidence path from the report.

- `critical` and `high` → always one root cause per question.
- `medium`, `low`, `info` → first, one question per severity that has two or more root causes to ask: decide them all at once, or one by one. Options: Fix all · Accept risk for all · Investigate all · One by one. A false positive is a judgement on each finding — it is not offered in bulk. A bulk accept takes one reason for the whole severity.
- A root cause with a `revalidate` member → always its own question, never in bulk, with the previous decision, its reason and why it came back: accept/false positive → the code it depends on changed since the decision; fix → the code changed and the finding persists, so the fix did not resolve it; investigate → still pending; a decision already marked resolved → the audit finds the finding again.
- **Accept risk / False positive → ask for the reason** in plain text (one message for every reason of the batch). Mandatory: no reason, no decision — ask again. Never write one on the developer's behalf. A reason for `fix` or `investigate` is optional.
- **Split** — the developer asks to decide a root cause finding by finding (through the free-text option, or at any point) → one question per member `new`/`revalidate` of it: ID, phase, verdict and the inventory summary, same four options.
- The developer wants to read `REPORT.md` first, or stops midway → write nothing. Re-running this command reuses the report (§3 resume) and asks again. Only when the developer explicitly asks to leave the rest for later do the remaining members get `investigate`.

**Write `triage/answers.tsv`** — no header, one line per decided fkey, `<fkey><TAB><decision><TAB><reason>`; reason `-` when none. Reasons are free text on one line: replace tabs and line breaks with spaces. Rewrite the whole file on every run, with Bash `printf` — one `printf` per line, several in one Bash call, values single-quoted (a `'` inside a reason becomes `'\''`):

```bash
: > .spec/security/triage/answers.tsv
printf '%s\t%s\t%s\n' '<fkey>' '<decision>' '<reason>' >> .spec/security/triage/answers.tsv
awk -F'\t' 'NF != 3' .spec/security/triage/answers.tsv    # must print nothing
```

**Record:**

```bash
bash "${CLAUDE_PLUGIN_ROOT}/scripts/check-triage.sh" decisions .spec/security
```

The script requires a line for every `new`/`revalidate` fkey, rejects unknown, `resolved` or duplicated fkeys, a decision outside the vocabulary and an empty reason for accept or false positive; it requires `REPORT.md` to pass the report gate (each decision records its root cause from it), upserts `DECISIONS.tsv` atomically and marks the resolved findings `resolved`.

- Exit `1` → the `ERRO:` lines name the problem. An answers problem → correct `answers.tsv` and run again; a missing decision or reason is asked to the developer, never invented. `fix` refused because the finding is in no root cause → ask the developer for `investigate` (or another decision) for it. A report problem → back to §3.
- Exit `2` → stop and report the output.

### 5 — Fix plan: delegate to `security-fixplan`

Whether there is anything to plan is the gate's call — never read `DECISIONS.tsv` yourself. Its set F is every `fix` decision still `open` whose finding is in the current inventory.

1. **An earlier `FIXES.md` exists** → run the fixes gate (below) on it. Exit `0` → it is green against the current decisions and report: keep it (`reused`) and go to §6. Anything else → `mv .spec/security/FIXES.md .spec/security/FIXES.md.prev` and say so: an outdated plan would apply fixes nobody decided anymore, or miss new ones.
2. **Probe, without `FIXES.md`** — run the fixes gate:
   - exit `0` with `fkeys=0` → no open fix: nothing to plan, skip to §6;
   - exit `2` with `fkeys` ≥ 1 (`FIXES.md` missing) → delegate;
   - anything else → stop and report the output verbatim.

Carry every `aviso` line of the gate to §6 verbatim: an open fix whose finding is not in this inventory — its phase is `stale` or `missing` now — stays out of `FIXES.md` until that phase is audited again.

**Input**: `lang`, `.spec/security/REPORT.md`, `.spec/security/DECISIONS.tsv`, `.spec/security/triage/inventory.tsv`, the project context paths that exist. A re-delegation adds `gate` (the gate output).

**Verify on disk**: `test -f .spec/security/FIXES.md && head -1 .spec/security/FIXES.md | grep -q '^# Fixes: '`. A failure → re-delegate once; still failing → stop and report. `precondition_failed:` → stop and report it verbatim.

**Gate:**

```bash
bash "${CLAUDE_PLUGIN_ROOT}/scripts/check-triage.sh" fixes .spec/security
```

The gate validates the stamp against the current `DECISIONS.tsv`, that every open fix sits in exactly one phase and nothing else does, one phase per root cause titled from the report, exactly one `Achados:` line per phase, the numbering and the severity order, the ralph dialect (no other `## ` heading; every checkbox a top-level `- [ ] **Task:**` — ralph counts each checkbox as a task), the regression test as the first task of every phase, citing every PoC of its findings, the `**Arquivos:**` line of every task, and a correction task in every phase. It re-runs the report gate too: `REPORT.md` must stay green.

- Exit `1` → re-delegate `security-fixplan` with the gate output verbatim as `gate` (long → `.spec/security/.handoff/fixes-gate.txt`). At most **2** correction cycles.
- Still red → stop and report, and tell the developer not to run it: a red `FIXES.md` is never handed to ralph, and you never patch it yourself.

### 6 — Closing check and summary

```bash
{ git status --porcelain=v1 --untracked-files=all -- . ':(exclude).spec/security'
  git diff HEAD -- . ':(exclude).spec/security' 2>/dev/null | sha256sum
} | diff .spec/security/.handoff/triage-app-tree.before - && echo "application tree unchanged"
```

A difference → say so first and loudly, with the files involved: something in this run touched the application. Revert nothing — the developer decides.

Emit one table of root causes:

| RC | Severity | Confidence | Title | Decision | FIXES phase |
|---|---|---|---|---|---|

`Decision`: `fix`, `accept`, `false-positive`, `investigate`, `fix (pending)` for a root cause not asked because its fix is still pending, or `split` with the counts per decision.

Then the artifacts:

| Artifact | Status |
|---|---|
| `.spec/security/triage/inventory.tsv` | `written` |
| `.spec/security/REPORT.md` | `created` / `updated` / `reused` |
| `.spec/security/DECISIONS.tsv` | `created` / `updated` |
| `.spec/security/FIXES.md` | `created` / `reused` / `not generated` (`FIXES.md.prev` when an old one was set aside) |

Closing lines: the `SUMMARY` line of each gate that ran; coverage (`audited` of `phases`, and `stale`/`missing` when not zero, with the collect `aviso` lines); dependency advisories by reach (or "dependency audit not run"); inherited decisions and resolved findings; the fixes gate `aviso` lines, verbatim — open fixes of findings whose phase was not audited in this run stay out of `FIXES.md` until that phase is audited again. Then the handoff — the loop that closes the findings:

```bash
ralph.sh .spec/security/FIXES.md --engine claude --dashboard
# applies the fixes: implementation profile, one commit per phase, regression test first
bash .spec/security/sandbox/sandbox.sh up && ralph.sh --profile security --engine claude --dashboard
# incremental re-audit: only phases whose code changed are analyzed again; a fixed PoC stops reproducing
/security:triage
# fixed findings come back under "Resolvidos"
```

No `FIXES.md` → only the last two lines apply, after the code changes. Warn: a fix that changes dependencies (a lockfile) or migrations makes the sandbox outdated — rebuild it with `/security:sandbox` before the re-audit. `ralph.sh` needs a clean working tree.

## Handoff budget

- Router → agent prompt: operational prose ≤ 1500 chars. Large content (inventory, report, gate output, decisions) passes as **file paths** the agent Reads itself — never inline. Inline only when ≤ 400 chars total.
- Agent → router: paths + summary ≤ 600 bytes. Never inline artifact content; Read the file yourself when you need it. The one exception is `security-triage`, which returns the whole `REPORT.md` between its markers (Claude Code does not let it write the file).
- Keep the same prompt prefix across invocations of each agent; dynamic content (`mode`, `gate`) goes at the end (cache reuse).

## Rules

- **Thin router** — no REPORT/FIXES template content in this file; the agents own the shapes, the gate script owns the contract.
- **Delegate plugin-namespaced** (`bc-harness:security-triage`, `bc-harness:security-fixplan`), never bare.
- **The developer decides, at CP3 only.** Never decide a finding, never propose a default decision, never write a reason on the developer's behalf. Agents never ask the developer anything; questions come from you.
- **Bookkeeping is mechanical.** `inventory.tsv` and `DECISIONS.tsv` are written only by `check-triage.sh`. You write only `triage/answers.tsv`, files under `.handoff/`, and `REPORT.md` exactly as `security-triage` returned it; and you rename an outdated `FIXES.md` to `FIXES.md.prev`.
- **Never write application code.** The pipeline writes only under `.spec/security/`. Fixes are applied by `ralph.sh`, never by this command.
- **Never execute a proof of concept** and never start, reset or exec into the sandbox — triage reads what the audit produced. Only `ralph.sh` runs PoCs, only inside the approved sandbox.
- **Never run anything against a deployed environment.** No connection to production, staging or any remote host.
- **No git writes** — stage 1 already keeps `.spec/security/` out of git.
- **No secrets** — never read `.env` or equivalents.
- **The gate decides, not an agent's summary.** A green summary with a red gate is a red artifact.
