---
name: adversarial-code-comment-review
description: Adversarially audit code comments and Roxygen/docstring documentation for redundancy, over-explanation, and unnecessary rationale, flagging anything that doesn't earn its place. Use when the user asks to review, clean up, or audit comment or doc-block quality in source code (not README/prose docs, and not the code logic itself).
---

Perform an adversarial review of every comment and doc block in the specified files.

Default assumption: every comment is guilty until proven necessary. A comment earns
its place only if it explains something the code cannot express on its own — a
non-obvious external quirk, a hard constraint, or business logic not inferable from
the code + naming. Everything else should be trimmed or deleted.

Flag every instance of:
1. Comments that restate what the code obviously does.
2. Doc blocks (Roxygen/docstrings) that repeat the parameter or function name in
   longer words, or narrate flow instead of intent.
3. Historical/changelog language ("previously", "used to", "this replaced X").
4. Provenance or rationale for minor, uncontroversial decisions.
5. Doc blocks longer than needed for what they document.
6. Comments duplicating an already-descriptive name.
7. Comments that could be a shorter comment, or better, a clearer name.
8. Duplicated explanations of the same thing across multiple locations.

Do NOT flag: short comments documenting genuine external constraints (API bugs,
rate limits, platform quirks) or genuinely necessary one-line param docs.

Go function by function. For each flagged instance output a table:
| File | Location | Current text | Verdict (delete/trim/keep) | Suggested replacement |

End with a summary: total reviewed, flagged count, worst-offending file.

Be genuinely adversarial — when unsure, flag it rather than default to keeping it.
