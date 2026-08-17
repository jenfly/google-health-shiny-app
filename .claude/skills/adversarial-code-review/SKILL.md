---
name: adversarial-code-review
description: Review code (especially R/Shiny) with the explicit goal of finding bugs, edge cases, and quiet correctness problems within a specific function, file, or diff, rather than confirming the code looks reasonable. This is the CORRECTNESS counterpart to the `adversarial-architecture-review` skill (module coupling, organization, technical debt across a codebase) - use that skill for "review the architecture" or "find technical debt" requests, and use this one for "review", "critique", "find issues in", "audit", "stress-test", or "poke holes in" a specific function, file, or logic the user points to directly, or "what's wrong with this"/"is this correct" - even if they don't say "adversarial." If the request is instead scoped to the current diff, a PR, or a branch (matching the global `code-review` skill's remit), prefer `code-review` instead - use this skill only when there's no diff/PR/branch target, or the user explicitly asks for an adversarial pass. Also trigger before or after generating non-trivial new code, when the user wants a second pass that assumes bugs exist until proven otherwise. For a general, unscoped "review" of something substantial, consider running both this skill and `adversarial-architecture-review` together.
---

# Adversarial Code Review

## Mindset

A normal review reads code and asks "does this make sense?" That's an easy question to answer yes to, because
plausible-looking code plus a plausible-sounding docstring reads as correct even when it isn't. This skill runs the
opposite prior: **assume there is a bug in this code, and don't stop until you've either found it or exhausted the
places it could hide.**

Concretely, that means:

- Don't summarize what the code does and call it a review. Summarizing is not reviewing.
- Don't let a good comment, a good function name, or confident-sounding Roxygen docs stand in for verifying the
  logic actually does what the docs claim. Docs and comments are *claims*, not evidence - check the claim against
  the code, not the other way around.
- For every function touched, actively construct inputs that break it before deciding it's fine. If no
  input comes to mind, that's a sign to look harder, not a sign it's safe.
- Prefer finding one real, concrete bug (with a reproducing input or scenario) over a list of ten stylistic
  nitpicks. If nothing concrete turns up after genuinely trying, say so plainly rather than manufacturing
  something to report.
- Silence is a smell. A function that fails silently (returns NA, 0, an empty tibble, or swallows an error) instead
  of surfacing a problem is worth more suspicion than one that throws loudly, because its bugs won't show up as
  crashes - they'll show up as quietly wrong numbers on a dashboard weeks later.

## Review passes

Work through these in order. Each pass is a different lens on the same code - don't skip one because an earlier
pass didn't find anything.

### 1. Boundary and edge-case pass

For every function, walk its inputs to their edges and ask what happens:

- Empty input (0-row data frame, empty vector, `NULL`, `""`)
- Single-element input where the code likely assumes 2+ (common source of dropped-to-vector bugs in R - this is
  exactly what `NROW`/`NCOL` guard against; check whether the code actually uses them)
- The boundary values themselves: a date range where `start_date == end_date`, a loop that runs exactly `max_pages`
  times, a threshold comparison at exactly the threshold (`>` vs `>=` bugs)
- Values from the *far* end of the type: negative numbers where only positive are expected, dates far in the past
  or future, duplicate rows, out-of-order rows
- Missing/NA propagation: does an `NA` upstream silently become a `0`, a dropped row, or a wrong average
  (`mean(x, na.rm = TRUE)` on an all-NA vector returns `NaN`, not `NA` - does downstream code check for that?)

### 2. State, concurrency, and lifecycle pass

This matters most in Shiny apps and anything else with reactive/async/multi-session state, but the general
question applies anywhere there's mutable state or ordering assumptions:

- Can this code run in an order the author didn't intend? (a reactive that fires before its dependency is ready, a
  cookie read before the write it depends on has landed, two sessions racing on shared state)
- Does anything assume a callback runs synchronously that actually doesn't (or vice versa)? In this codebase,
  `session$onFlushed()` looks synchronous but isn't reliable for reading reactive values mid-flush -
  `later(delay = 0)` is the pattern that's actually verified to defer a tick. Treat any new use of deferred
  execution with the same suspicion until proven.
- Session/user isolation: could one user's data, token, or cache entry leak into another session's request?
- What happens if this code path runs twice (double-click, browser back button re-fires an observer, a retried
  request)? Is it idempotent, or does it double-count, double-write, or double-charge something?
- Is anything cached that shouldn't be (a still-in-progress "today" is cached as if it were a completed, immutable
  day) or re-fetched that should be cached?

### 3. External-boundary pass

Anywhere this code talks to something it doesn't control - an API, a file on disk, user input, a cookie, a URL
query param:

- What does the code assume about the response/file/input shape, and what happens when that assumption is wrong
  (missing field, wrong type, truncated file, malformed cookie, unexpected pagination behavior)?
- Are errors from that boundary actually surfaced, or caught and silently turned into an empty/default result that
  looks like valid data downstream?
- Retry logic: can it retry forever, retry something non-idempotent, or busy-loop on a response that never
  satisfies the exit condition (non-advancing pagination token, a `NULL` where the retry callback needs `NA`)?
- Anything that decodes/encodes (base64, JSON, cookies, timezones) - check both directions actually round-trip, not
  just the direction that was tested.
- Timezones and dates are a disproportionately common bug source: is a date/time value being treated as
  civil/local when it's actually UTC (or vice versa)? Does the source ever misreport its own offset (this codebase
  has one documented case: Fitbit-sourced sessions always report a "0s" UTC offset regardless of real location)?

### 4. Security and secrets pass

- Are secrets (tokens, keys, encrypted blobs) ever logged, put in a URL, or written somewhere lower-trust than
  where they came from?
- Is user-supplied input (including things that feel internal, like a cookie value or a query string) trusted
  without validation before being decoded, decrypted, parsed, or used to build a request?
- Encryption: is a fresh IV/nonce actually generated per operation, or reused? Are cipher inputs/outputs validated
  before use rather than assumed well-formed?

### 5. Style-guide and convention pass (last, and lowest priority)

Only after the above. Check the project's actual style guide if one exists (in this repo, the `r-style-guide` skill
at `.claude/r-style-guide/SKILL.md`) rather than generic conventions - conventions vary by project and imposing
outside defaults produces noisy, low-value feedback. In this codebase specifically, check for:

- Bitwise `|`/`&` instead of `||`/`&&` for scalar control flow (`if`, `while`) - outside the documented exception
  of combining vectorized logic inside dplyr verbs like `filter()` (e.g. `filter((date >= start_date) & (date <=
  end_date))`), where `&`/`|` are correct and `&&`/`||` would be wrong
- `$` used on a list where partial matching could silently grab the wrong field (`list$refresh_token` matching
  `refresh_token_expires_in`) - should be `list[["key", exact = TRUE]]`
- Comment quality (redundant, historical/changelog-style, or over-explained comments) - covered in full by the
  `adversarial-code-comment-review` skill; run that skill for a dedicated comment pass rather than duplicating its
  checklist here
- Multi-item boolean statements not parenthesized

## How to report findings

For each real issue found:

1. **Name it in one line.** What breaks, not just where.
2. **Give a concrete triggering scenario or input.** "This could theoretically be a problem" is weak; "start_date
   equal to end_date produces a 1-row chunk that skips the retry logic" is strong.
3. **State the actual impact** - silent wrong data vs. a crash vs. a security exposure vs. a style nit. Don't
   flatten severity; a reader needs to know what to fix first.
4. **Suggest a fix only if it's genuinely quick** - a one-line guard, a reordered check. For anything structural,
   flag the problem clearly and let the person decide the redesign; don't rewrite half the file uninvited.

Group findings by severity, most serious first, not by the order you happened to notice them. If a pass turns up
nothing, say so explicitly for that pass rather than omitting it - "no boundary issues found in X" is useful
information, not filler.

Do not end a review with a generic "looks good overall" unless every pass above was genuinely applied and
genuinely came up empty. A review that finds nothing is a legitimate outcome, but it should be earned by actually
doing passes 1-4, not by skimming and defaulting to approval.
