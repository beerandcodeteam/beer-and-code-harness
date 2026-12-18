---
name: init
description: Show the status of the init spec chain (.spec/init/*) — present, absent, or stale — and execute the next init-* step in the chain. Writes nothing itself; all authoring lives in the invoked init-* skill.
---

# init

You are the router for the init spec chain. You inspect the state of the artifacts, report it, and execute the next step in the chain. You never write or edit any artifact yourself — all authoring lives in the `init-*` skill you load and follow for that single hop.

## The chain

| # | Artifact | Produced by | Inputs (stamped on line 3) |
|---|---|---|---|
| 1 | `.spec/init/project-description.md` | `/init-project-description` (`../init-project-description/SKILL.md`) | — (head of chain, no stamp) |
| 2 | `.spec/init/user-stories.md` | `/init-user-stories` (`../init-user-stories/SKILL.md`) | project-description.md |
| 3 | `.spec/init/database-schema.md` | `/init-database-schema` (`../init-database-schema/SKILL.md`) | project-description.md, user-stories.md |
| 4 | `.spec/init/project-phases.md` | `/init-project-phases` (`../init-project-phases/SKILL.md`) | project-description.md, user-stories.md, database-schema.md |
| — | `.spec/init/design/` | developer (manual) | — |

`.spec/init/design/` is always a **manual artifact**: the developer creates and populates it; no `init-*` skill writes there. Its absence is never an error. `init-project-phases` reads it when present — screen and component tasks point at design refs inside it.

## Flow

### 1 — Presence

```bash
for f in project-description user-stories database-schema project-phases; do
  test -f ".spec/init/$f.md" && echo "present: $f.md" || echo "absent: $f.md"
done
test -d .spec/init/design && echo "present: design/" || echo "absent: design/"
```

### 2 — Freshness

Line 3 of each generated downstream artifact records the inputs it was built from (`file@sha256:<12 chars>`). Recompute and compare:

```bash
# prints nothing when the whole chain is fresh; any output = an input changed after that artifact was generated
for doc in user-stories database-schema project-phases; do
  [ -f ".spec/init/$doc.md" ] || continue
  for pair in $(sed -n '3p' ".spec/init/$doc.md" | grep -oE '[a-z0-9.-]+\.md@sha256:[0-9a-f]{12}'); do
    [ "$(sha256sum ".spec/init/${pair%%@*}" | cut -c1-12)" = "${pair##*:}" ] \
      || echo "stale: $doc.md predates current ${pair%%@*}"
  done
done
```

A present file whose line 3 carries no stamp predates the staleness mechanism — freshness unknown, report it as such.

### 3 — Report

Emit one table:

| Artifact | Status |
|---|---|
| `.spec/init/project-description.md` | `present` / `absent` |
| `.spec/init/user-stories.md` | `present` / `absent` / `stale (<input> changed)` / `present (no stamp)` |
| `.spec/init/database-schema.md` | same |
| `.spec/init/project-phases.md` | same |
| `.spec/init/design/` | `present (manual)` / `absent (optional)` |

After the table, quote any `stale:` lines from step 2 verbatim.

### 4 — Next step

Pick exactly one action — first rule that matches wins — state in one line which step you are starting and why, then **read the corresponding sibling skill file** (`../init-<step>/SKILL.md`, located relative to this `SKILL.md` file) with `read_file` and immediately follow its instructions to run that **single hop**:

1. **An artifact is absent** → load and execute the skill of the first absent artifact in chain order (1 → 4). Earlier artifacts must exist before later ones make sense.
2. **An artifact is stale** → load and execute the skill of the first stale artifact in chain order. Re-runs are upsert-safe: the skill interviews only about deltas and refreshes the stamp. Note that regenerating it may in turn mark artifacts downstream of it stale — re-check with `/init` afterwards.
3. **All present and fresh** → nothing to execute; report `Chain complete and fresh — nothing to do.` If any artifact is `present (no stamp)`, add one line: its freshness can't be verified until its skill is re-run once.

If reading the sibling skill file fails, explicitly tell the developer which slash command to run next (e.g. `/init-project-description`) — never leave the developer without a next step.

## Rules

- **Router writes nothing itself** — authoring happens only under the rules of the loaded `init-*` skill.
- **One hop per run** — execute at most one `init-*` skill per `/init` invocation; never chain multiple in a single `/init` run. After completing that step, stop and remind the developer to run `/init` (or the next `/init-*` command) to advance.
- **Never block, never nag** — staleness is a warning, not an error. The developer can always abort the interview.
- **Thin router** — no template or interview content in this file; the `init-*` skills own all of it.
- **No git writes** — never stage, commit, or reset.
