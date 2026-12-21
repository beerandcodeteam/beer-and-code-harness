# Beer and Code Harness (`bc-harness`)

> 🇧🇷 [Documentação em português](README.pt-BR.md)

A [Claude Code](https://claude.com/claude-code) plugin with commands, agents, and scripts that take a project from idea to implementation in a structured way: formal specification, phased planning, and autonomous execution with mechanical validation — while keeping a human in control at every decision point.

The harness is **stack-agnostic**: language, framework, commands, and conventions are defined by the project's own documents (`AGENTS.md`, `CLAUDE.md`, the `.spec/` chain), never by the harness.

## Workflow overview

```
 IDEA                                              CODE
   │                                                 ▲
   ▼                                                 │
 /init:project-description  ──┐                      │
 /init:user-stories           │  init chain          │
 /init:database-schema        │  (.spec/init/)       │
 /init:project-phases       ──┘                      │
   │                                                 │
   │            /plan "<feature description>"        │
   │            (.spec/features/<slug>/)             │
   ▼                                                 │
 project-phases.md  or  PHASES.md ────────► scripts/ralph.sh
                                            (autonomous execution
                                             with 4 gates)

 /ai-context ─► AGENTS.md + docs/agents/*  (documents the ALREADY implemented
                                            code; feeds /plan and ralph)
```

Three independent pipelines that fit together:

1. **`/init`** — from zero to a project build plan (description → user stories → schema → phases).
2. **`/plan`** — from a feature description to a formal SPEC + phased plan, ready for execution.
3. **`ralph.sh`** — executes any phase document autonomously, one fresh agent session per phase, with mechanical gates and one commit per completed phase.

Cross-cutting: **`/ai-context`** keeps the context tree (`AGENTS.md`, `CLAUDE.md`, `docs/agents/*.md`) in sync with the real code.

In progress: a **security audit** pipeline. **`/security:recon`** maps the request lifecycle and inventories every entry point into a `ralph.sh`-executable document; **`/security:sandbox`** builds the isolated environment where proofs of concept will run. **`ralph.sh --profile security`** audits each item in a fresh session, with proofs of concept run by ralph inside the sandbox, and on later runs re-analyzes only what changed. **`/security:triage`** consolidates the findings by root cause, records the developer's decisions, and writes `FIXES.md`, which `ralph.sh` applies like any phase document — the next audit run and triage report the fixed findings as resolved.

## Installation

This repository is a Claude Code plugin (`.claude-plugin/plugin.json`) and also its own marketplace (`.claude-plugin/marketplace.json`, named `beer-and-code`). Installation takes two steps inside Claude Code — add the marketplace, then install the plugin from it:

```
/plugin marketplace add beerandcodeteam/beer-and-code-harness
/plugin install bc-harness@beer-and-code
```

Restart Claude Code (or run `/reload-plugins`) if the commands don't show up right away.

Other ways to add the marketplace:

```
/plugin marketplace add https://github.com/beerandcodeteam/beer-and-code-harness.git   # full git URL
/plugin marketplace add /path/to/beer-and-code-harness                                 # local clone (plugin development)
```

From the terminal, outside a session: `claude plugin marketplace add beerandcodeteam/beer-and-code-harness` then `claude plugin install bc-harness@beer-and-code`.

To update to the latest version:

```
/plugin marketplace update beer-and-code
```

`/plugin` with no arguments opens the interactive manager (installed plugins, marketplaces, enable/disable).

Commands are namespaced: `/bc-harness:init`, `/bc-harness:plan`, etc. (abbreviated without the namespace throughout this document).

`ralph.sh` is a standalone bash script — copy or reference `scripts/ralph.sh` and run it directly in the target project's repository.

**ralph.sh prerequisites:**

- Codex engine: `npm install -g @openai/codex` + `OPENAI_API_KEY`
- Claude engine: `npm install -g @anthropic-ai/claude-code` + `ANTHROPIC_API_KEY`
- Kiro engine: Kiro CLI (`kiro-cli`) logged in (`kiro-cli login`) + `jq`
- Root of a git repository with a **clean** working tree

### Kiro CLI

The harness also runs on Kiro CLI. From a clone of this repository, generate the install:

```bash
scripts/kiro-install.sh                          # into ~/.kiro (every project)
scripts/kiro-install.sh --target <project>/.kiro # one project only
```

Then, in the project:

```
kiro-cli chat --agent bc-harness
/bc-init  |  /bc-plan <description>  |  /bc-ai-context
```

The installer generates everything from the same sources as the plugin, with no versioned copy:

| Claude Code | Kiro CLI |
|---|---|
| `/init`, `/init:<step>`, `/plan`, `/ai-context` | skills `/bc-init`, `/bc-init-<step>`, `/bc-plan`, `/bc-ai-context` |
| agents `bc-harness:<name>` | custom agents `bc-<name>` — the prompt is the body of `agents/*.md`, embedded in the JSON |
| `sail-guard` hook | shell `preToolUse` hook on the `bc-harness` entry agent and on every agent with shell |

- Each skill is the command plus a preamble that maps Claude Code features: delegating to an agent becomes Kiro's `subagent` tool; `AskUserQuestion` becomes a plain-text question with numbered options; `/bc-init` chains the next step by reading its skill.
- Subagents (v2 engine) may read and write files without prompting; shell asks for approval (in Kiro's approval menu) and goes through sail-guard. The entry agent only pre-approves reads — everything else follows Kiro's normal approvals.
- **Don't commit what the installer generates** (not even with `--target <project>/.kiro`): the files carry absolute paths to your clone. Each dev runs the installer on their own machine.
- **Updated the harness? Re-run the installer.** A skill is a copy of the command (Kiro only substitutes `$ARGUMENTS` inside the `SKILL.md` itself) and the agents carry a copy of the prompt. Reinstalling replaces only what the installer generated: your own skills and agents, even with a `bc-` prefix, are never touched. `--uninstall` removes it.
- Agents use Kiro CLI's universal format (the same one `/upgrade-agent` produces), read by both engines; tested on 2.28. **v2 engine** (default): full pipeline tested. **v3 engine** (early release, `kiro-cli --v3`): agents, sail-guard and subagents tested; a full `/bc-plan` was not run. On v3, Kiro checks every subagent tool call against the parent session's policy, so subagent writes ask for approval — answer `(f)` once per session. Loading a skill also asks for approval, and v3 does not substitute `$ARGUMENTS` in the body: the model fills it in.
- To run the phases on Kiro: `scripts/ralph.sh --engine kiro` (see [Kiro engine](#kiro-engine)), which pins the v2 engine.

## Commands

### `/init` — init chain router

Shows the state of the `.spec/init/` artifacts (present / absent / stale) and **invokes the next command in the chain** (one hop per run — re-run `/init` to advance). Writes nothing itself; all authoring lives in the invoked `init:*` command.

The chain, in order:

| # | Artifact | Command | Inputs |
|---|---|---|---|
| 1 | `.spec/init/project-description.md` | `/init:project-description` | — (head of chain) |
| 2 | `.spec/init/user-stories.md` | `/init:user-stories` | project-description |
| 3 | `.spec/init/database-schema.md` | `/init:database-schema` | description + stories |
| 4 | `.spec/init/project-phases.md` | `/init:project-phases` | description + stories + schema |
| — | `.spec/init/design/` | manual (optional) | — |

Every generated artifact carries a **stamp** of its inputs on line 3 (`file@sha256:<12 chars>`). If an input changes later, `/init` detects it and reports the downstream artifact as *stale* — re-running the corresponding command is upsert-safe: it interviews only about the deltas and refreshes the stamp.

- **`/init:project-description`** — interviews the developer, discovers the stack, and produces a structured project description.
- **`/init:user-stories`** — derives structured, testable user stories from the description.
- **`/init:database-schema`** — derives a suggested database schema in DBML.
- **`/init:project-phases`** — plans the build into numbered, agent-ready phases with tasks, acceptance criteria, and feature tests. **This is `ralph.sh`'s default input.** Reads `.spec/init/design/` when present (screen/component refs).

### `/plan` — feature planning pipeline

```
/plan "<feature description or path to a description file>"
```

Produces, under `.spec/features/<slug>/`:

| Artifact | Content |
|---|---|
| `SPEC.md` | Formal specification in GEARS syntax, with RIGID/FLEXIBLE sections, AS IS / TO BE diagrams, and binary acceptance criteria |
| `PLAN.md` | Architecture-aware task decomposition with dependency phases, risks, and validation criteria |
| `PHASES.md` | The PLAN rendered in the format executable by `ralph.sh` |
| `openapi.yaml` / `service.proto` / `asyncapi.yaml` | Formal contracts, when the SPEC declares an API surface (conditional) |

Key characteristics:

- **No issue tracker** — the confirmed description + ACs are the source of truth. No Jira.
- **Complexity tier** (`light` / `standard` / `complete`) classified from objective signals (requirement count, multi-repo, contracts, messaging); adjusts SPEC depth, whether the clarifier is mandatory, and contract emission.
- **Human checkpoints** at every step: confirmation of the normalized input, SPEC approval, ambiguity resolution, decomposition sign-off.
- **Two-phase clarifier** — the agent analyzes the SPEC and returns prioritized questions; the router presents them to the developer and re-invokes the agent with the answers, which updates the SPEC in-place.
- **Architecture gate** — requires `AGENTS.md` / `docs/agents/` (or warns and flags `architecture_reference_status: missing`). The pipeline never plans silently without architecture context.
- **Never writes application code.** The close-out points at the execution handoff:

```bash
./ralph.sh .spec/features/<slug>/PHASES.md
```

### `/ai-context` — canonical context tree

```
/ai-context [path] [+id] [-id] [--adopt]
```

Generates or refreshes 10 artifacts from the **implemented code** (never reads `.spec/`):

| Artifact | Content |
|---|---|
| `AGENTS.md` | 6 sections: commands, conventions, behavioral rules, setup, references, docs index |
| `CLAUDE.md` | ≤ 400-byte redirect to AGENTS.md |
| `docs/agents/project_overview.md` | Purpose, consumers, macro flow |
| `docs/agents/architecture.md` | Style, layout, layer responsibilities |
| `docs/agents/tech_stack.md` | Language, framework, runtime, test tooling |
| `docs/agents/coding_guidelines.md` | ≥ 3 observed patterns + enforcement |
| `docs/agents/domain_rules.md` | Business rules as implemented |
| `docs/agents/api_contracts.md` | Endpoints, payloads, message formats |
| `docs/agents/data_model.md` | Entities, storage, migrations |
| `docs/agents/dependencies.md` | External services, internal libs, shared infra |

Core rules:

- **Idempotent** — safe upsert; re-running updates only what drifted.
- **Documents reality (AS IS)** — code, manifests, CI, and configs are the only sources; never invents, never prescribes.
- **Ownership contract** — every generated file carries a banner on line 3. A file without the banner (hand-written) is never clobbered; `--adopt` folds its concrete rules into the generated tree and takes ownership.
- **Preserves third-party blocks** — `<tag>...</tag>` regions (e.g. Laravel Boost) are re-appended verbatim on regeneration.
- `+id` / `-id` filters generate only a subset (e.g. `/ai-context +AGENTS +architecture`).

### `/security:recon` — security audit, stage 1: map the surface

```
/security:recon [optional context]
```

Maps the application before any auditing happens — it never looks for vulnerabilities. Produces, under `.spec/security/` (kept out of git through `.git/info/exclude`):

| Artifact | Content |
|---|---|
| `LIFECYCLE.md` | Where requests enter and every path they can take: entrypoints, pipeline stages in execution order, trust boundaries, roles, global mechanisms (mapped to the OWASP Top 10:2025) |
| `enumerate.sh` | Read-only script that lists every entry point, one per line, into `.enum/<kind>.txt` |
| `deps-audit.sh` | Read-only dependency audit of the lockfiles (`composer audit`, `npm audit`, or the stack's equivalent; `osv-scanner` as fallback) into `audit/deps/` — the audit loop runs it before every run |
| `SURFACE.md` | The inventory, in the `ralph.sh` dialect — one `## Phase` per audit item: `[G]` global mechanisms, `[A]` access groups (routes, GraphQL operations, component actions, jobs, consumers, schedules, console commands), `[F]` multi-step flows |
| `ACCESS.md` | Role × entry authorization matrix — the answer key that lets the audit tell a defect from a rule |

Key characteristics:

- **Inventory, not analysis** — every entry states facts only (handler, guards, input names, tags). Each item is audited later, alone, in its own session.
- **Completeness is mechanical** — the router runs `enumerate.sh` itself and `scripts/check-surface.sh` compares its output with the inventory line by line; every divergence must be justified inside the file.
- **Tier is computed, never judged** — derived from each entry's tags (`critical` → `low`). Phases are ordered by tier, so an interrupted audit has already covered the riskiest items.
- **Human checkpoint (CP1)** — the developer confirms roles and entry kinds, then answers only the authorization questions the code cannot answer: a cell inferred from a *missing* check is never assumed to be the rule. Unanswered cells stay `?`.
- **Dependencies are audited, not remembered** — `deps-audit.sh` checks the lockfiles against advisory databases, and the dependency mechanism gets one fixed inventory item whose job is to decide, advisory by advisory, whether the vulnerable code is reachable in this application. Re-running `/security:recon` on an inventory made before this existed offers to add only that (`deps-audit.sh` + the item), without regenerating anything else.
- **Local working copy only** — never touches a deployed environment.

### `/security:sandbox` — security audit, stage 2: isolated sandbox

```
/security:sandbox
```

Builds and validates the disposable environment where proofs of concept will run. Requires the stage-1 artifacts and Docker Compose (the only isolation backend in this version). Produces, under `.spec/security/`:

| Artifact | Content |
|---|---|
| `SANDBOX.md` | The recipe the developer reviews: services, what replaced each external dependency, personas, reset strategy, isolation, limits |
| `sandbox/sandbox.sh` | The machine contract: `up`, `health`, `reset`, `fingerprint`, `exec`, `status`, `down` |
| `sandbox/compose.yaml` | Its own Compose project — never shares containers, networks, volumes, or databases with the dev environment |
| `sandbox/.env.sandbox`, `sandbox/personas.env` | Fake application env and synthetic credentials (two actors per human role, to test access to someone else's resource) |

Key characteristics:

- **Isolation is mechanical, not a promise** — every network is `internal` (no way out), nothing is published to the host, the application source is mounted read-only. `scripts/check-sandbox.sh --live` proves it against the running containers: Docker metadata, an egress probe with a positive control, and a reset proof (mutate → fingerprint changes → reset → fingerprint is back).
- **No real secrets, no real data** — `.env` is never read by an agent; the gate itself compares values and fails if a sandbox credential equals a real one, printing only the key name. Synthetic data only; external services are replaced by fakes inside the sandbox.
- **Human checkpoint (CP2)** — the developer approves the sandbox once. The approval is a hash of the sandbox files: any later change makes it stale and the audit loop refuses to run until it is approved again.

### `/security:triage` — security audit, stage 4: triage and fix plan

```
/security:triage [optional context]
```

Turns the audit's verdicts into decisions, and the decisions into work. Requires `SURFACE.md` and at least one audited phase in `.spec/security/audit/results/`. Runs no proof of concept and changes no application code. Produces, under `.spec/security/`:

| Artifact | Content |
|---|---|
| `triage/inventory.tsv` | Every finding of the audited phases (`CONFIRMED`, `SUSPECT`, `REJECTED`) plus the decided ones that disappeared, each with its state — written by `scripts/check-triage.sh collect` |
| `REPORT.md` | Findings consolidated by root cause: severity from impact × exploitability, confidence, OWASP, cause, impact, exploitation, evidence, suggested fix; a dependency section (each advisory: reachable or not, why, and its root cause); inherited decisions; resolved findings; what the sandbox could not prove; a manual checklist for what lives outside the repository |
| `DECISIONS.tsv` | One decision per finding — `fix`, `accept`, `false-positive`, `investigate` — with its reason, date, the hash of the code it was made against, and its status (`open`/`resolved`). Written only by the script, from the answers given at CP3 |
| `FIXES.md` | One `ralph.sh` phase per root cause to fix: the regression test derived from the proof of concept first, then the minimal correction at the root cause |

Key characteristics:

- **Stable finding key** — check IDs are positional and change when `/security:recon` runs again; a finding is keyed by its check's content (`ckey`, a hash of the entry key or of the item's text) plus its OWASP categories. Decisions survive a regenerated inventory.
- **Root cause, not symptom** — the same missing control at thirty entry points is one item to decide and one fix.
- **Human checkpoint (CP3)** — only root causes with new or returning findings are asked: Fix, Accept risk, False positive, or Investigate. Accept risk and false positive require a reason. Critical and high are asked one by one; medium and below can be decided per severity in bulk; a root cause can be split to decide finding by finding.
- **Decisions are remembered, not trusted forever** — each one records the hash of the code it depended on:

| State | Meaning | Asked at CP3 |
|---|---|---|
| `new` | no decision yet | yes |
| `revalidate` | accepted or false positive, and the code changed since; fix decided, the code changed and the finding persists; under investigation; or resolved earlier and found again | yes, with the previous decision |
| `pending-fix` | fix decided, code unchanged — not applied yet | no — stays in `FIXES.md` |
| `carried` | accepted or false positive, code unchanged | no — listed as inherited |
| `resolved` | had a decision, and the audit no longer finds it | no — listed as resolved |

- **Mechanical gates** — `scripts/check-triage.sh` (`collect`, `report`, `decisions`, `fixes`) validates every artifact: every finding in exactly one root cause, confidence recomputed, evidence cited, inherited and resolved lists exact; every decided fix in exactly one phase, regression test first, every PoC cited. A red artifact goes back to the agent that wrote it (at most 2 cycles) and never reaches the developer or ralph.
- **The full cycle** — until the findings come back resolved:

```
/security:triage                                                  # REPORT.md + CP3 + FIXES.md
./ralph.sh .spec/security/FIXES.md --engine claude --dashboard    # applies the fixes, one commit per phase
bash .spec/security/sandbox/sandbox.sh up
./ralph.sh --profile security --engine claude --dashboard         # incremental re-audit: only what changed
/security:triage                                                  # fixed findings come back as resolved
```

A fix that changes dependencies (a lockfile) or migrations makes the sandbox outdated — rebuild it with `/security:sandbox` before the re-audit. An open fix whose phase is not audited in the current run (`stale` or `missing`) stays out of `FIXES.md`, with a gate warning, until that phase is audited again.

## `scripts/ralph.sh` — execution orchestrator

Reads a phase document, splits it on the `## Phase N: <title>` heading, and feeds each phase to a **fresh** Codex CLI, Claude Code, or Kiro CLI session, with no human interaction from start to finish.

```bash
./scripts/ralph.sh [options] [path-to-file]
```

With no argument, the input resolves in this order: `.spec/init/project-phases.md` → `.spec/project-phases.md` (pre-init layout, with a warning). A feature `PHASES.md` is also valid input.

> **Autonomy and permissions note**: ralph is an unattended orchestrator by design. With the Claude engine, implementation sessions run with `--dangerously-skip-permissions` (Kiro engine: `--trust-all-tools`) — the agent can edit files and run commands in the repository without prompting. Run it only in repositories you trust, ideally in a disposable branch or isolated environment (container/VM). Every phase lands as a separate commit, so `git revert`/`git reset` always gets you back. The verification session (gate 3) is restricted to read-only tools (`Read,Glob,Grep`; on Kiro, `read,grep,glob`).

### Invariants

1. Every phase **and** every fix cycle runs in a fresh session with a self-contained prompt. Sessions are never reused.
2. Zero questions — fully autonomous execution.
3. A phase is only "complete" when it passes the **4 mechanical gates**, never by the engine's exit code.
4. API usage limit → waits for the reset and re-runs the **same** phase, without consuming a fix cycle.
5. **One commit per completed phase** (`feat(phase-N): <title>`).

### The 4 gates

| Gate | Question | How it decides |
|---|---|---|
| 0 | Did the engine actually finish? | claude: `is_error` in the result JSON; kiro: the stream's `runFinished`/`runError`; codex: exit code |
| 1 | Did the session write code? | Tree signature before/after. **A signal, not a verdict** — an already-implemented phase makes the engine (correctly) write nothing; the signal feeds the fix-cycle cause |
| 2 | Does the test suite pass? | Run **by ralph itself**, outside the agent session — the agent cannot "fake green" |
| 3 | Is each task actually in the code? | Independent read-only verifier session that emits `TASK <n>: DONE/INCOMPLETE` per task. Runs on every phase by default (`RALPH_VERIFY=always`); on the claude engine it uses a cheap model (`sonnet`); on kiro, Kiro's default or `RALPH_VERIFY_MODEL`. When gate 2 ran, the prompt carries the command and that cycle's suite log, so "tests pass" criteria can be judged |

Any red gate → **fix cycle**: a fresh session receives the full phase + the real failure cause (never a generic "tests failed"). Default: 3 cycles per phase.

Green gates with a clean tree → the phase was already implemented at HEAD: marked done, no commit.

### Test command detection (gate 2)

First rule that resolves wins: `--test-cmd` → `RALPH_TEST_CMD` → manifest detection (Laravel Sail → `composer test` → `php artisan test` → `npm test` → `pytest` → `go test ./...` → `cargo test`) → nothing resolved = gate 2 skipped with a loud warning (gate 3 holds the line alone).

Laravel Sail projects: the suite runs **inside the container** (`vendor/bin/sail test`); stopped containers abort at preflight — every gate 2 would fail and burn fix cycles for nothing.

### Options and variables

| Option | Effect |
|---|---|
| `--engine codex\|claude\|kiro` | Implementation engine (default: `codex`) |
| `--from N` | Starts at phase N (implementation profile: clears progress for phases ≥ N) |
| `--to N` | Stops after phase N — with `--from`, runs a slice (e.g. `--from 34 --to 54`) |
| `--keep-going` | Continues after a phase fails (creates a `wip(phase-N)` commit; default: stop) |
| `--max-cycles N` | Fix cycles per phase (default: 3) |
| `--test-cmd "<cmd>"` | Project test command (gate 2) |
| `--no-verify` | Disables gate 3 |
| `--profile impl\|security` | `impl` (default) implements phases; `security` audits `SURFACE.md` (see below) |
| `--full` | Security profile: ignores the store of analyzed checks and re-analyzes every phase (see incremental re-audit) |
| `--dashboard` | Live panel in the terminal (see below) |

| Variable | Effect |
|---|---|
| `RALPH_TEST_CMD` | Test command (gate 2) |
| `RALPH_VERIFY` | Gate 3: `always` (default) \| `auto` (saves tokens: only when gate 2's verdict isn't enough) \| `off` |
| `RALPH_VERIFY_MODEL` | Verifier model (claude default: `sonnet`; codex and kiro: the CLI default) |
| `RALPH_MAX_CYCLES` | Fix cycles per phase (default: 3) |
| `RALPH_MAX_LIMIT_WAITS` | Consecutive usage-limit waits, per phase (default: 20) |
| `RALPH_LIMIT_WAIT_DEFAULT` | Fallback wait in seconds (default: 1800) |
| `RALPH_LIMIT_BUFFER` | Extra seconds after the reset (default: 60) |
| `RALPH_PROFILE` | Same as `--profile` |
| `RALPH_POC_TIMEOUT` | Seconds per proof of concept in the security profile (default: 180) |
| `RALPH_DEPS_TIMEOUT` | Seconds for `deps-audit.sh` in the security profile preflight (default: 600) |
| `RALPH_KIRO_ISOLATE` | Kiro engine: `1` (default) isolates the session from the global `~/.kiro`; `0` uses the real `~/.kiro` |

During each session, ralph exports `RALPH_ENGINE`, `RALPH_PHASE_TITLE`, `RALPH_PHASE_NUM`, `RALPH_PHASE_TOTAL`, `RALPH_PHASE_ATTEMPT`, and `RALPH_PHASE_MAX_ATTEMPTS` — useful for notification hooks (e.g. n8n).

### Kiro engine

`--engine kiro` runs each session with `kiro-cli chat --no-interactive` and the Kiro engine **pinned to v2** (`--agent-engine v2`; v3 changes the stream schema). Differences from claude:

- **Isolation from the global `~/.kiro`.** Kiro injects the user's global steering, skills, and knowledge bases into every session — including other projects' — and an agent config does not prevent it. ralph runs each session in a **mirrored HOME**: a symlink to every entry of the real HOME except `~/.kiro`, plus two agents of its own (`ralph-impl` and `ralph-verify`, the latter with no write or shell) and a copy of `settings/cli.json`, so the configured default model still applies. Git, docker, composer, ssh, and npm keep seeing the real configuration. The mirror is deleted on exit. `RALPH_KIRO_ISOLATE=0` turns it off: the session runs in the real HOME with Kiro's default agent.
- **Translated stream.** Kiro's `--output-format stream-json` emits ACP events with text split into fragments (`"R"` + `"ALPH-TASK "` + `"1 START"`). ralph reassembles the text and translates the events with `jq` into the format the panel and gate 0 already read. The phase log holds the translation; the raw stream is kept in `.phases/logs/<phase>.cycle-N.acp.jsonl`.
- **Sail-guard.** When ralph runs from inside the harness, `scripts/sail-guard.sh` is wired as a `preToolUse` hook of the implementation agent: Kiro sends the hook the same JSON Claude Code does.
- **Credits.** Kiro's quota is monthly: exhausted credits **abort** the run immediately instead of waiting for a reset. Throttling that escapes Kiro's internal retries uses the standard wait.
- **Verifier.** No default model, since Kiro's catalog IDs change: it uses Kiro's default or your `chat.defaultModel`. To save credits, `RALPH_VERIFY_MODEL=claude-haiku-5.5`.

### State and progress

Internal work lives in `.phases/` (registered in `.git/info/exclude`, without touching the project's `.gitignore`): split phases, prompts, logs, manifest, and `.progress`. Progress survives across runs, but only for the **same input** (sha256 stamp) — a changed phase document resets progress.

Exit code: `0` = all phases green; `1` = some phase failed or aborted.

### Security profile (`--profile security`) — security audit, stage 3

```bash
bash .spec/security/sandbox/sandbox.sh up      # the sandbox must be running
./ralph.sh --profile security --engine claude --dashboard
```

Same loop (split, progress, usage-limit waits, dashboard), different work: each `## Phase` of `.spec/security/SURFACE.md` is one audit item. **Never commits.** Output goes to `.spec/security/audit/` (out of git): `findings/phase-NN.md`, `poc/<ID>.sh`, `evidence/<ID>.cycle-C.log`, `results/phase-NN.tsv` (ID, verdict, evidence, note, check key, OWASP, severity hint, dependency hash, PoC), and `store/`, the analyzed checks kept for the next run (below).

Preflight refuses to run unless the sandbox approval (CP2) still matches the sandbox files (same hash as `check-sandbox.sh`) and `sandbox.sh health` answers.

**Dependency audit.** Preflight then runs `.spec/security/deps-audit.sh` on the host (it needs the network to reach the advisory databases; the sandbox has none), into `.spec/security/audit/deps/`, and refuses to go on if the script changed anything in the project. A missing script or tool is a warning, not an abort. The phase holding the dependency-advisory item receives that output: its job is reachability — is the vulnerable version the installed one, is the affected component used, does the condition apply — one `advisory:` line per advisory, with a proof of concept when the sandbox can show it. A changed output (a new advisory, a lockfile update) makes that phase be analyzed again.

**CI hints (optional).** SARIF files placed in `.spec/security/ci/` (Semgrep, gitleaks… downloaded from CI) are indexed in preflight (needs `jq`), and each phase prompt gets the hits for the files it cites — as untrusted hints, never as verdicts. Hints are not dependencies of the store. Reference CI workflow: [`docs/security-ci.md`](docs/security-ci.md).

| Gate | Question | How it decides |
|---|---|---|
| 0 | Did the engine finish? | Same as the implementation profile |
| 1 | Is the analysis complete and did it stay in its lane? | Exactly one `CHECK <ID>: CLEAN\|FINDING\|NA` per item of the phase; `CLEAN`/`FINDING` cite `path:line`. Any edit outside `.spec/security/audit/` **aborts the whole run** (even with `--keep-going`) and is left for a human |
| 2 | Does the proof of concept reproduce? | Run **by ralph**, never the agent: sandbox reset, then the PoC inside the sandbox's `runner` container (internal network). `exit 0` = CONFIRMED, `exit 3` = SUSPECT, anything else = broken PoC → fix cycle. Final reset after the phase |
| 3 | Does the evidence prove the claim? | Independent read-only verifier (claude default: `sonnet`). Rejecting a `CLEAN`/`NA` → fix cycle; rejecting a finding → verdict `REJECTED`, sent to triage |

Final verdict per item: `CLEAN`, `NA`, `CONFIRMED`, `SUSPECT`, `REJECTED`. Findings are the product, not failures: they don't make the exit code 1.

Isolation is mechanical: the analysis session runs **without** `--dangerously-skip-permissions` and without a shell (claude: `Read,Glob,Grep,Write,Edit`, `Bash` denied; codex: `--sandbox workspace-write`). It reads code and writes findings and PoCs; only ralph executes PoCs, and only inside the sandbox. The prompt carries the OWASP Top 10:2025 taxonomy and a checklist per entry tag.

#### Incremental re-audit

Every phase that closes green is archived by content in `.spec/security/audit/store/<ckey>/` — one entry per check, keyed by the same stable check key the triage uses: its findings block, verdict, PoC and evidence, its row of the access matrix, and the sha256 of every file the analysis depended on. On the next run a phase is **reused** — no engine session; findings, PoCs and results are materialized again under the current IDs, and the panel shows the phase done with gates `skip` — when, for every check of the phase: the store has it, the analysis prompt version is the same, its access-matrix row is unchanged, and every dependency still has the same hash. Otherwise the whole phase is analyzed again.

- **Dependencies of a phase** — the files cited in its body (backtick spans that are existing files, `:line` cut off), the files of the findings' `where:` lines, and, with the claude engine, every file the analysis sessions read. `.spec/`, `.phases/` and `.git/` are excluded; a deleted file counts as changed.
- **"Done" means reusable** — in this profile progress is the store, not `.phases/.progress`: running `FIXES.md` through the implementation profile wipes `.phases/`, and the next audit still skips everything the fixes did not touch.
- `--full` ignores the store and analyzes every phase (still archiving); `--from`/`--to` only bound the slice of the run: inside it, the store still applies, so an audit can be done in pieces and a slice can be stopped and resumed without re-analyzing what already finished. The final report and the panel count the reused phases.
- Results written by the previous version (4-column `results/phase-NN.tsv`) are migrated into the store on the first run, when their IDs still match the inventory; the rest is analyzed again.
- **Limitation** — invalidation only sees the files the session read or cited. A change in code it never opened — a global middleware, a framework upgrade, a config file — does not invalidate the phase, and the codex engine records no reads at all, only citations. After a broad change, run with `--full`. Documentation (`*.md`, including `AGENTS.md`/`CLAUDE.md`, which every session reads) and `.env` files never count as dependencies. The exception under `.spec/` is the dependency audit output (`audit/deps/`), which is a dependency of the phase that analyzes it.

## `scripts/ralph-watch.sh` — live panel

ralph publishes run state to `.phases/state/` **always**, with or without `--dashboard`. `ralph-watch.sh` reads that state and draws the panel:

```bash
./scripts/ralph.sh --engine claude --dashboard   # panel in the same terminal
./scripts/ralph-watch.sh /path/to/repo           # panel from another terminal
```

```
┌─────────────────── PROGRESSO ───────────────────┐ ┌──────────────── TRABALHO ATUAL ─────────────────┐
│ Fases  1/2      [███████████░░░░░░░░░░░░]  50%  │ │ Fase:      2 · Interface observável             │
│ Tasks  1/2      [███████████░░░░░░░░░░░░]  50%  │ │ Ciclo:     1/3    Gate: G2                      │
└─────────────────────────────────────────────────┘ └─────────────────────────────────────────────────┘
┌──────┬────────────────────────────────────────────┬────────────────┬───────────┬─────────────────────┐
│ F2   │ Interface observável                       │ ▶ Em execução  │ 1         │ G0 ✓ G1 ✓ G2 ⋯ G3 · │
│ T1   │   ↳ renderizar títulos longos              │ ✓ Concluída    │ –         │ –                   │
│ T2   │   ↳ cobrir falhas de rede com retry        │ ▶ Em execução  │ –         │ –                   │
└──────┴────────────────────────────────────────────┴────────────────┴───────────┴─────────────────────┘
```

### Where per-task progress comes from

A phase is **one** agent session, so ralph could not know where the session is — unless the session says so. On the claude and kiro engines it does:

The session runs with `--output-format stream-json`, which emits events line by line **while** it works (on kiro, the ACP stream is translated first — see [Kiro engine](#kiro-engine)). ralph reads that stream and rewrites progress into `.phases/state/live.tsv`, from four sources, in this order of precedence:

1. **Text markers** (primary source). The prompt tells the agent to write, as a standalone line, `RALPH-TASK <n> START` before starting item *n* and `RALPH-TASK <n> DONE` once it is ready. It is plain text: it **depends on no tool at all** — which is what matters, because in a headless session (`claude -p`) task-list tools simply do not exist, even when the agent tries to load them via `ToolSearch`.
2. **The agent's task list**, when the session has one (`TaskCreate`/`TaskUpdate` or `TodoWrite`): its `in_progress`/`completed` transitions become progress.
3. **Observational fallback** — with no marker and no list, ralph infers from what the agent edits. A `/plan` plan declares `Arquivos:` on every item, and it is that match (edited path ↔ file declared by the task) that provides the granularity; without the declaration it falls back to the task's own text. On entering a task the earlier ones count as done — the agent works in order, and not every task has a file of its own.
4. **Sign of life**: as soon as the session opens, task 1 shows as running — never a whole phase frozen at "Pendente".

At the end of the phase, **gate 3 has the last word**: the verifier's `TASK <n>: DONE/INCOMPLETE` verdict overrides marker, list and inference alike. A task marked done but not in the code shows up as `! Incompleta`.

So: during the phase the panel shows the agent's intent; at the end of the phase it shows the verified truth.

On the **codex** engine there is no equivalent stream — granularity stays per phase, and tasks show as pending until gate 3's verdict.

### Large plans: pinned top, scrolling table

With dozens of tasks the table no longer fits on screen. The panel then keeps **the top pinned** (identification, bars, current work) and scrolls the phase/task table inside a window sized to the terminal — with a scrollbar on the right edge and a footer stating what fell outside:

```
  ▲ 23 above · ▼ 9 below · following the current phase · ↑↓ PgUp/PgDn scroll · f follows the phase
```

The running line — phase and task — is **highlighted end to end**, so it can be spotted at a glance in a full table.

By default the window **follows the current phase**: it shows the whole phase block when it fits, and centers the running task when it doesn't. The keys below take over at any time and also work under `--dashboard`, with the panel embedded in ralph:

| Key | Effect |
|---|---|
| `↑` `↓` or `k` `j` | Scrolls one line |
| `PgUp` `PgDn`, `b` or space | Scrolls one page |
| `Home`/`g` and `End`/`G` | First and last line |
| `f` | Goes back to following the current phase |
| `q` | Quits the panel (standalone mode only; does not stop ralph) |

| Watch option | Effect |
|---|---|
| `--once` | Draws one frame and exits (useful in scripts/CI); full dump, no clipping |
| `--interval N` | Seconds between frames (default: 1) |
| `--no-color` | Disables ANSI |
| `--color` | Forces ANSI even without a terminal (tests, files) |
| `RALPH_WATCH_COLS` | Pins the width, for terminals that don't report it |
| `RALPH_WATCH_LINES` | Pins the height; with `--once` it also enables the scrolling window |

With `--dashboard`, ralph's log lines go to `.phases/logs/ralph.log` (the panel owns the screen) and the final report prints to the terminal on exit. Without `ralph-watch.sh` next to `ralph.sh`, `--dashboard` warns and falls back to log mode — `ralph.sh` stays copyable on its own into another repository.

In the security profile, tasks are the audit checks: a check with a finding shows as `⚑ Achado` and counts as processed, and the PROGRESSO block shows the running findings count (`Achados:`) instead of the test command, plus how many phases were reused from the store.


### Input format contract

Validated at preflight:

- ≥ 1 heading `## Phase N: <title>`
- No `## Phase ...` heading outside that format (a malformed heading silently disappears from the run — preflight aborts before burning tokens)
- Sub-phases as `### Phase N.M:` (do not become their own session)
- Any other `## ` heading ends the previous phase's capture

## Agents

Commands are **thin routers** — all template knowledge lives in the agents:

| Agent | Pipeline | Role |
|---|---|---|
| `specifier` | `/plan` §5 | Confirmed description + ACs → formal SPEC.md (GEARS, RIGID/FLEXIBLE) |
| `clarifier` | `/plan` §6 | Adversarial requirements QA: finds ambiguities, resolves them with the developer's answers |
| `planner` | `/plan` §7 | SPEC → PLAN.md + PHASES.md + contracts; read-only over the code |
| `ai-context-inspector` | `/ai-context` §3 | Read-only repo sweep → structured digest |
| `ai-context-core` | `/ai-context` §4 | Digest → `AGENTS.md` + `CLAUDE.md` |
| `ai-context-docs` | `/ai-context` §4 | Digest → the 8 `docs/agents/*.md` files |
| `security-recon` | `/security:recon` §4 | Request lifecycle map (`LIFECYCLE.md`) + read-only `enumerate.sh` and `deps-audit.sh`; maps, never judges |
| `security-surface` | `/security:recon` §7, §10 | Enumeration → `SURFACE.md` + `ACCESS.md`; applies the developer's CP1 answers in place; adds the dependency-advisory item to an existing inventory |
| `security-sandbox` | `/security:sandbox` | Authors the sandbox (`sandbox.sh`, `compose.yaml`, env, personas) + `SANDBOX.md` |
| `security-triage` | `/security:triage` §3 | Triage inventory → `REPORT.md`: findings grouped by root cause, severity with written criteria; never decides, never invents a finding |
| `security-fixplan` | `/security:triage` §5 | Decided fixes → `FIXES.md`: one phase per root cause, regression test from the PoC first, minimal correction; plans only |

The two `/ai-context` writers run in parallel (disjoint files, read-only digest).

## Repository structure

```
.claude-plugin/plugin.json     plugin manifest
commands/
  init.md                      /init (diagnostic router)
  init/                        /init:project-description, user-stories,
                               database-schema, project-phases
  plan.md                      /plan (planning pipeline router)
  ai-context.md                /ai-context (context tree router)
  security/recon.md            /security:recon (security audit, stage 1)
  security/sandbox.md          /security:sandbox (security audit, stage 2)
  security/triage.md           /security:triage (security audit, stage 4)
agents/                        specifier, clarifier, planner,
                               ai-context-{inspector,core,docs},
                               security-{recon,surface,sandbox,triage,fixplan}
scripts/
  ralph.sh                     phase-by-phase execution orchestrator
  ralph-watch.sh               live run panel (reads .phases/state/)
  test-ralph.sh                red/green suite for ralph with a mock engine
  kiro-install.sh              installs the harness on Kiro CLI (skills + agents)
  test-kiro-install.sh         red/green suite for the Kiro installer
  check-init-drift.sh          guards against textual drift of the rules
                               duplicated across the init commands
  check-shell.sh               bash -n + shellcheck over scripts/*.sh
  check-surface.sh             mechanical gate for the security inventory
                               (SURFACE.md + ACCESS.md vs. the enumeration)
  test-check-surface.sh        red/green suite for check-surface.sh
  check-sandbox.sh             mechanical gate for the audit sandbox
                               (static, --live, --approve)
  test-check-sandbox.sh        red/green suite for check-sandbox.sh (fake docker)
  check-triage.sh              mechanical gate for the triage (collect, report,
                               decisions, fixes)
  test-check-triage.sh         red/green suite for check-triage.sh
docs/plans/                    internal hardening plans for the harness
```

## Development

```bash
scripts/test-ralph.sh        # ralph.sh suite — fake `claude`/`codex`/`kiro-cli` binaries
                             # on PATH, zero network, zero tokens; exit 0 = green
scripts/test-ralph.sh <case> # run a single case
scripts/test-kiro-install.sh   # kiro-install.sh suite — temp target, zero network;
                               # validates the generated agents with kiro-cli when installed
scripts/test-check-surface.sh  # check-surface.sh suite — one mutation per case,
                               # run once per awk implementation found (gawk, mawk, busybox)
scripts/test-check-sandbox.sh  # check-sandbox.sh suite — fake `docker` on PATH, zero network
scripts/test-check-triage.sh   # check-triage.sh suite — synthetic fixtures, run once per awk (gawk, mawk)
scripts/check-shell.sh       # bash -n over all scripts + shellcheck when available
scripts/check-init-drift.sh  # verbatim anchors for the shared init:* rules
```

About `check-init-drift.sh`: the four `commands/init/*.md` files **intentionally inline** the same interview, language, re-run, and staleness rules — plugin commands must be self-contained at runtime (they execute inside the developer's project, where the plugin root is not reachable via `@`-includes). The cost of that duplication is silent drift; the script makes drift loud.

## Design principles

- **Thin routers, agents own the content** — commands orchestrate, verify artifacts on disk, and report; they never author SPEC/PLAN/docs.
- **Trust, but verify** — every artifact delivered by an agent is mechanically validated (existence, headings, counts) by the router.
- **Reality ≠ intent** — `/ai-context` documents only what is implemented; `.spec/` is invisible to it. The `.spec/` chain documents intent.
- **No git writes from commands** — the developer reviews with `git diff` and commits manually. The only thing that commits is `ralph.sh`, by design (one commit per validated phase).
- **No secrets** — `.env` is never read; env var names come from `.env.example` only.
- **Explicit, never blocking staleness** — sha256 stamps detect outdated inputs; the decision always belongs to the developer.

## License

[MIT](LICENSE)
