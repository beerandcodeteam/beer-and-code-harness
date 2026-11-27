---
name: grilling
description: Interview the developer in dependency-ordered rounds until a plan, decision, or idea reaches shared understanding. The harness's single interview primitive — invoked by /plan (§3a) and /init:project-description (step 2); also use when the developer asks to be grilled or to stress-test an idea.
---

<!--
Adapted from mattpocock/skills — skills/productivity/grilling/SKILL.md
Copyright (c) Matt Pocock. MIT License. https://github.com/mattpocock/skills
Harness adaptations: persisted decision log, AskUserQuestion limits, caller-owned output.
-->

# grilling

Interview the developer relentlessly until you reach a shared understanding. Map the subject as a **design tree**: every decision branches into the decisions that hang off it.

This is the harness's only interview technique. Commands that need an interview invoke this skill instead of writing their own; the calling command owns *what* is grilled and *where* the result lands.

## Rounds and the frontier

Work the tree in **rounds**. The **frontier** is every decision whose prerequisites are already settled — the questions you can ask *now* without guessing at answers you haven't heard yet. Ask the whole frontier in one round, then wait for the answers before the next round.

- A question whose answer depends on another question still open in this round belongs to a **later** round, not this one.
- Each answered round reshapes the tree: settled decisions push the frontier outward and unblock questions that depended on them. Recompute the frontier from scratch every round.
- If an answer reveals that an earlier same-round question should have changed, reopen that branch in the next round — never silently patch it.

## Round format

Number every question and give your recommended answer. Word each question so "yes" accepts the recommendation.

```
❓ **Q1** - **<question title>**: <question body — may span paragraphs and list choices>

➡️ <your recommended answer>

---

❓ **Q2** - **<question title>**: <question body>

➡️ <your recommended answer>
```

The developer answers by number ("1 yes, 2 option B, 3 no — because …"). Question numbers keep increasing across rounds (round 2 starts after the last number of round 1), so every decision has a stable id.

**AskUserQuestion** — use it only when the whole round is ≤ 4 questions and every question is a discrete choice of 2–4 options; put the recommended option first with `(Recommended)`. Otherwise send the round as plain text in the format above. Never truncate a round to fit the tool.

If the developer (or their `CLAUDE.md`) asks for one question at a time, honor it: a round becomes a single question, still frontier-ordered.

## Facts vs decisions

- **Facts are your job, never the developer's.** When a frontier question needs a fact from the environment (files, manifests, existing code, `.spec/`, `AGENTS.md`), look it up — directly when it is one or two reads, otherwise dispatch an `Explore` sub-agent with a fresh context. Never ask the developer something you could find out.
- **Don't block on research.** A running exploration is an unsettled prerequisite: only the questions downstream of it wait; ask the rest of the frontier now.
- **Decisions belong to the developer.** Put each one to them and wait. Never answer your own decision questions, never fill a gap with an invented default — an unanswered decision stays open.

## Scope signal

Question count is evidence of scope. A few dozen questions over a handful of rounds is normal. When the tree keeps growing well past that (many rounds, frontier not shrinking), stop and tell the developer the scope is likely too big — propose splitting it and grilling each piece separately.

## Decision log

Keep a running log of every settled decision while you grill. When the calling command gives you a log path, write it there (Write, then Edit per round) in this shape:

```markdown
# Grill Log: <subject>

> Status: in-progress | confirmed

## Decisions

- **Q1 — <title>:** <decision as the developer settled it>
- **Q2 — <title>:** <decision>

## Facts gathered

- <fact> — source: `<path>` or command

## Open questions

- **Qn — <title>:** <why it is still open>
```

Record decisions in the developer's terms; never upgrade a recommendation they did not accept into a decision. No log path given → keep the log in the conversation and hand it back to the caller.

## Done

The session is done when the frontier is empty — every branch visited, nothing silently assumed — **and** the developer confirms you have reached a shared understanding. Present a short summary of the decisions and ask for that confirmation explicitly. Set the log status to `confirmed` only after it.

Do not act on the result (write specs, plans, or code) before that confirmation. Grilling produces decisions, not artifacts — the calling command does the writing.
