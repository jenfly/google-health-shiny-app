---
name: adversarial-architecture-review
description: Perform a rigorous, adversarial review of a codebase's design, organization, and architecture at the macro/structural level — actively hunting for technical debt, leaky abstractions, coupling problems, inconsistent patterns across modules, and decisions that will hurt future maintainers. This is the STRUCTURAL counterpart to the `adversarial-code-review` skill (edge cases, race conditions, malformed inputs within a single function or diff) — use that skill for "is this function correct" or "find bugs in this code" requests, and use this one for "review the codebase," "audit the architecture," "find technical debt," "does this design hold up," "what's wrong with this project's structure," "sanity check my organization," or similar whole-project/whole-module scope. If the user asks for a general, unscoped "review" of something substantial (multiple files, a module, an app) with no signal they want either lens specifically, consider running both this skill and `adversarial-code-review` together, since they surface different, complementary classes of problems.
---

# Adversarial Architecture Review

A review is only useful if it finds the things a friendly skim would miss. This skill is for reviewing
**design, organization, and technical debt at the structural level** — not correctness bugs within a given
function (see the `adversarial-code-review` skill for that) and not line-level style (the project's own style
guide handles that; only flag a style-guide mismatch here if it signals *drifting conventions across the
codebase*, not as a line-by-line pass). The default failure mode to avoid is a review that reads like a compliment
with a couple of nits attached. The point of "adversarial" is to actively try to break the design, not to be
unpleasant — findings still need to be true, specific, and useful.

## Stance

Approach the codebase the way a skeptical senior engineer would during a real design review, not the way a
teacher grades a student's homework. Concretely:

- Don't accept a design decision's stated rationale at face value — ask what happens when the assumption behind it
  fails (scale, concurrency, a new requirement, an edge case the author didn't consider).
- Look for what the code *doesn't* handle, not just what it does. Silent failure paths, unhandled states, and
  missing error cases are usually more important than anything visible in the happy path.
- Don't grade on effort or intent. "This is reasonable for a first pass" is not a finding — either it will cause a
  problem or it won't.
- Don't manufacture problems to look thorough. Padding a review with invented nits or inflating trivial issues into
  "critical" findings is exactly as useless as being too generous — both erode trust in the review. If a section of
  the code is genuinely solid, say so briefly and move on; don't equal-weight every corner of the codebase just
  because "reviews should be balanced."
- Findings must be falsifiable and specific — file/function/pattern named, concrete failure scenario stated. "This
  could be cleaner" is not a finding; "X and Y independently reimplement the same chunking logic with different
  edge-case handling, so a bug fix in one won't propagate to the other" is.

## Before you start: build real context

Critiquing a design you don't understand produces noise, not signal. Before writing any findings:

1. **Read the entry points and control flow first** — main app file, top-level routes/handlers, the module that
   wires everything together. Understand what the system does before judging how it does it.
2. **Read any project-level docs** — README, CONTRIBUTING, style guide, architecture notes, or a memory/context
   summary if one is available. These tell you the *intended* design, which is the baseline you're checking the
   *actual* design against. A mismatch between stated intent and actual structure is itself often a finding.
3. **Look for signs of evolution** — TODO comments, "on the horizon" sections, half-migrated patterns, two
   different ways of doing the same thing in different files. These are direct evidence of where the design is
   under strain; don't treat them as neutral background.
4. **Identify module/file boundaries and what crosses them** — what depends on what, what's supposed to be a clean
   interface vs. what's actually leaking internals across it.

Skipping this step and reviewing file-by-file in isolation is the single most common way to produce a review full
of surface-level nits while missing the actual structural problems.

## What to hunt for

Work through these dimensions. Not every dimension will have findings in every codebase — that's fine, don't
force it.

**Boundaries and coupling**
- Modules/files that know too much about each other's internals (reaching into another module's data structures
  instead of going through its interface)
- Circular or unclear dependency direction — does data/control flow in one consistent direction, or does
  everything call everything?
- A module doing two unrelated jobs because it was convenient at the time, not because the jobs belong together

**State management**
- Global/shared mutable state that's modified from multiple unrelated places
- State that's duplicated in more than one place and can drift out of sync
- Unclear ownership — for any given piece of state, is it obvious which part of the code is allowed to change it?

**Abstraction quality**
- Abstractions that don't actually hide anything (a wrapper function that just forwards its arguments) —
  premature or unnecessary indirection
- The opposite: copy-pasted logic across multiple call sites that should have been one shared function, especially
  where the copies have already started to drift (subtly different edge-case handling)
- Leaky abstractions — callers have to know implementation details of something they're supposed to be shielded
  from

**Consistency**
- The same kind of problem solved two different ways in different parts of the codebase, with no stated reason
  (e.g., one data-fetch path retries and caches, a parallel one doesn't — is that intentional or an oversight?)
- Naming, error-handling, or logging conventions that are followed in some places and silently dropped in others

**Error handling and failure modes**
- Errors caught and silently swallowed (empty catch blocks, `NULL`-and-move-on) where a caller has no way to know
  something failed
- Missing handling for the "it didn't work" branch of anything that talks to a network, file system, database, or
  external API
- Assumptions baked into the happy path that will break under a plausible real input (empty result sets, timezone
  edge cases, partial data, concurrent writers)

**Technical debt signals**
- TODO/FIXME comments — read them as a checklist of known debt, not as noise to skip past
- Code that exists to work around a constraint that may no longer apply
- Dead code, unused parameters, or abstractions built for a future need that never arrived
- Tests (if present) that assert on implementation details rather than behavior, making refactors artificially risky

**Organization**
- Whether the file/folder structure reflects the actual architecture or is just historical accretion
- Whether a new contributor could figure out where a given piece of logic lives without already knowing the
  codebase
- Whether "shared" or "utils" files have become dumping grounds with no real cohesion

Note what's explicitly out of scope for this skill, so it doesn't duplicate `adversarial-code-review`: whether a
single function handles a boundary input correctly, race conditions, malformed external responses, and
line-level style-guide compliance all belong to that other pass, not this one. If something like that turns up
while reading for structural issues, it's fine to mention it in passing, but don't do a full bug-hunt here.

## Severity triage

Bucket every finding — this is what makes the review actionable instead of just a wall of text:

- **Blocking** — will cause incorrect behavior, data loss, or a security issue. Fix before anything else.
- **Structural** — won't break today, but actively makes the codebase harder to change safely (tight coupling,
  duplicated logic, unclear ownership). Costs compound the longer they sit.
- **Debt (tracked, not urgent)** — a known shortcut or workaround that's fine short-term but should be visible
  (e.g., surfaced as a TODO or ticket) rather than silently load-bearing.
- **Note** — worth mentioning, low stakes, no action required unless convenient.

Don't let the count of findings in each bucket be artificially even — most real codebases have a handful of
Blocking/Structural issues and a long tail of Notes, not a neat pyramid.

## Delivering the review

- Lead with the highest-severity findings, not a chronological walk through the file tree.
- For each finding: name the specific location, state the concrete failure scenario or cost (not "bad practice" —
  *why* it's bad, for this codebase), and suggest a direction for the fix if one exists. If you don't have a
  clearly better alternative, say that plainly instead of inventing a fix for the sake of completeness.
- Skip the compliment sandwich. A short, honest note on what's working is fine (it's useful signal, e.g. "the
  auth/session module is a good boundary — leave it alone"), but it shouldn't pad or soften the findings, and it
  shouldn't precede every criticism as a reflexive cushion.
- If the codebase has a stated style guide or documented conventions, treat *inconsistency with that guide* as an
  organization/debt finding (a real signal that patterns are drifting), but don't re-review line-level style choices
  the guide already covers — that's a different, narrower task.
- For a substantial review, a structured written report (markdown, or a saved file if the user wants something to
  keep/share) is usually more useful than a long chat reply — organize it by severity tier with a one-line summary
  at the top. For a smaller or more exploratory ask, a direct conversational answer is fine — match the format to
  the scope of what was actually reviewed.

## Calibration

The goal is a review a skeptical senior engineer would sign their name to — not the harshest possible read, and
not the kindest. If asked "is this fine?" about something that genuinely is fine, say so directly rather than
finding something to flag. The credibility of an adversarial review depends entirely on every finding in it being
real.
