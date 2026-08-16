---
name: adversarial-readme-review
description: Adversarially audit a README for redundancy, padding, over-explanation, and unnecessary rationale, flagging anything a new user doesn't actually need. Use when the user asks to review, trim, or clean up a README or other setup/project documentation file.
---

Perform an adversarial review of the specified README.

Default assumption: every sentence is guilty until proven necessary. A line earns
its place only if a new user actually needs it to get the project running or
understand a real constraint.

Flag every instance of:
1. Over-explanation of a step already clear from the command/code shown.
2. Information repeated across sections.
3. Rationale/backstory for minor decisions that don't change what the user does.
4. Historical/changelog language ("previously", "this replaced").
5. Padding or hedging that could be a flat, short note instead.
6. Instructions using more sentences/steps than needed.
7. Implementation detail that belongs in code comments, not a README.
8. Setup context re-explained across modes/sections instead of cross-referenced.

Do NOT flag: real failure-mode warnings, legitimate step-by-step instructions
doing real work, or genuinely necessary one-line clarifications.

Go section by section. For each flagged passage output a table:
| Section | Current text | Verdict (delete/trim/merge/keep) | Suggested replacement |

End with a summary: sections reviewed, flagged count, estimated shrinkage.

Be genuinely adversarial — when unsure, flag it.
