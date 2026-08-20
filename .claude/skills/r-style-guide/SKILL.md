---
name: r-style-guide
description: This repo's actual R (and supporting JS/CSS) style conventions, derived from the existing codebase rather than a generic style guide. Use whenever writing new R code, editing existing R/JS/CSS files, or reviewing a diff for style consistency in this project.
---

This is a description of the conventions this codebase follows. Match new/edited code to these patterns rather
than defaulting to tidyverse style or your own preferences.

## Assignment and naming

- `<-` for assignment, always. `=` is reserved for named function arguments (`value_box(id = ..., title = ...)`)
  and default parameter values — never for assignment.
- Functions and variables: `snake_case` (`calc_start_date`, `access_token`, `resolve_week_start_day`).
- Favor readability over brevity — a clear multi-word name beats a cryptic short one. A name should say what a
  thing is or does without needing a comment; if you'd otherwise add a comment explaining a variable or function,
  fold that meaning into its name instead. Don't abbreviate to save keystrokes (`exercise_minutes` not `ex_min`,
  `calc_start_date` not `calc_sd`). Existing short names tied to an external API field (e.g. `civil_start_time`)
  are the exception, since they mirror the API's own vocabulary rather than being an invented abbreviation.
- Keep names consistent across the codebase for the same concept — don't alternate between e.g. `time_frame` and
  `period` for the same thing. This applies to R variable/function names and to UI-facing labels alike.
- Constants and app-wide/global config: `SCREAMING_SNAKE_CASE` (`APP_CONFIG`, `HEART_RATE_ZONE_ORDER`, `LOAD_STAGES`,
  `NAV_BUTTON_STYLE`), defined at the top of the file, one per line, often with a comment above explaining what it
  controls.
- Booleans get a plain descriptive name, not a forced `is_`/`has_` prefix: `show_settings`, `stage_already_fetched`,
  `tunnel_up`, `year_differs`.
- Double-quoted strings throughout R code (`"dev-offline"`, `"steps"`) — not single-quoted.

## Function documentation

Every non-trivial function gets a Roxygen-flavored doc comment, even though this is a sourced app with no package
structure and nothing is ever actually exported. The house format is:

```r
#' Verb-First Title Case Summary
#'    Optional description line(s), indented 4 spaces after `#'`, explaining behavior or rationale that isn't
#'    obvious from the signature alone. Omit entirely for genuinely self-explanatory functions.
#'
#' @param start_date - Date, inclusive
#' @param time_frame - one of "week", "month", "year"
#'
#' @return tibble - one row per day in [start_date, end_date]
calc_something <- function(start_date, time_frame) { ... }
```

Notable deviations from stock Roxygen:
- `@param name - type, description` — a dash after the name, then type, then description. Not bare
  `@param name description`.
- Blank `#'` line between the title/description block and the `@param` block, and again before `@return`.
- The one-line title is a verb-first, title-cased summary of what the function does (`Calculate Time Frame Start
  Date`, `Fetch Daily Rollup Data Points From The Google Health API`), not a restatement of the function name.
- Keep the doc block itself brief: a one-line intent, plus `@param`/`@return` entries only where the parameter or
  return value isn't already self-evident from its name and type. If a function needs more explanation than that,
  prefer extracting a well-named helper over writing a longer doc block.
- Two blank lines separate a doc block from the previous function (the same rule as between any two top-level
  function definitions — see Layout below); zero blank lines between the doc block and the function it documents,
  as in the template above.

## Comments

- Section comments break up long files: `# ---- Section Name ----` (e.g. `# ---- UI ----` / `# ---- Server ----` in
  `app.R`; `# ---- Transport helpers ----` / `# ---- Data type fetchers ----` in `google_health_api.R`; per-metric
  sections like `# ---- Steps ----` in `mod_metrics_display.R`).
- Comments explain **why**, never **what** — a non-obvious external constraint (API quirk, browser/Shiny/Plotly
  interaction), a hard invariant, or the reasoning behind a non-default choice. Never a comment that just restates
  the line below it in words. This repo already has an `adversarial-code-comment-review` skill enforcing exactly
  this bar — hold new comments to the same standard.
- Prefer a self-documenting name over a comment in the first place — see the naming bullets above. A comment is
  for what a good name *can't* carry (the external quirk, the invariant, the non-default reasoning), not a
  substitute for one.
- State what's true now — never changelog-style ("previously did X", "this replaced Y", rationale for a change
  that's now just how things are).
- One line beats a paragraph. If a comment needs more than that to make its point, that's usually a sign the logic
  itself should be pulled into a named helper instead of explained in place.
- File-level header comment (right after the `library()` calls) states what globals or prior `source()`d files the
  file depends on, e.g. `# Requires APP_CONFIG and USER_TIMEZONE to be defined in the global environment, and
  R/mock_data.R to be sourced first for offline mode.`

## Layout and whitespace

- 4-space indentation, no tabs, applied consistently across the whole repo.
- Two blank lines between top-level function definitions. One blank line inside a function to separate logical
  steps.
- **Deliberate vertical alignment** of `=` and `<-` is a strong, consistent signature of this codebase — apply it
  and re-align whenever a diff changes the longest name/key in a block:

  ```r
  token           <- reactiveVal(NULL)
  date_range_mode <- reactiveVal("calendar")
  week_start_day  <- reactiveVal("Sunday")
  ```

  ```r
  value_box(
      id              = session$ns("steps_box"),
      title           = "Steps",
      showcase        = plotlyOutput(session$ns("steps_plot"), height = "100%"),
      showcase_layout = showcase_left_center(width = 0.5, ...),
      full_screen     = TRUE
  )
  ```
- Multi-line calls: one named argument per line, closing paren on its own line, rather than packing several
  arguments per line.

## Idioms

- Prefer native pipe `|>`
- `identical(x, "some_string")` instead of `x == "some_string"` for exact scalar/string comparisons throughout
  (`identical(APP_CONFIG, "dev-offline")`, `identical(time_frame, "week")`) — avoids NA/recycling surprises. Plain
  `==` is used for genuine numeric comparisons.
- `glue()` for interpolated strings (log messages, notifications, dynamic labels). `sprintf()` shows up only for
  fixed-width numeric formatting (`sprintf("%04d-%02d-%02d", d$year, d$month, d$day)`) and in `mock_data.R`'s
  repeated error-message templates — prefer `glue()` for anything else.
- `switch(time_frame, week = ..., month = ..., year = ..., stop(glue("Unknown time_frame: {time_frame}")))` is the
  standard pattern for time-frame branching: always give `switch()` an explicit `stop()` fallback rather than
  letting it silently return `NULL` on an unmatched case.
- Guard clauses / early `return()` at the top of a function for invalid input or a not-yet-ready state, before the
  main body.
- `stopifnot()` for hard, load-bearing invariants (usually a documented external API cap), always with an inline
  comment saying why: `stopifnot(page_size <= 25)  # hard API max for `exercise``.
- Fetch/result pattern: wrap a fallible operation in `tryCatch()` and store a small structured result rather than
  letting the value and its error state live separately:
  ```r
  tryCatch(
      list(ok = TRUE, data = get_daily_steps(...)),
      error = function(e) list(ok = FALSE, error = e)
  )
  ```
- Functions whose job is a side effect (writing a cookie, an observer body) end with an explicit `NULL` as the
  last line, rather than letting the last statement's return value fall through implicitly.
- Avoid `<<-`. The one place it's used (`ngrok_start_error <<-` in the throwaway mock-data app) is a documented,
  narrow exception inside a `tryCatch` error callback, not a pattern to extend.
- `library(...)` calls: one package per line at the very top of the file, before any `source()` calls or code.
- Avoid the bitwise (vector) `|`/`&` operators in general control-flow logic — prefer `||`/`&&` for scalar
  conditionals (`if`, `while`). The documented exception is combining logic inside dplyr verbs like `filter()`,
  where vectorized `&`/`|` across a column is the correct and required form (`filter((date >= start_date) & (date
  <= end_date))` in `mock_data.R`, `google_health_api.R`) — `&&`/`||` don't vectorize and are wrong there.

## JavaScript (`shiny_app/www/app.js`)

- 4-space indent, semicolons, single-quoted strings.
- `var` declarations, matching the vintage of the jQuery/Shiny runtime this code runs inside — not `let`/`const`.
- jQuery (`$(...)`) for ordinary DOM/event work; native `addEventListener` only where jQuery genuinely can't do the
  job (documented example: a custom event name containing a literal dot, which jQuery's `.on()` would otherwise
  parse as a namespace separator).
- Same "why, not what" comment philosophy as the R code — every block here has a comment explaining the specific
  browser/Shiny/Plotly/Bootstrap timing quirk it's working around, not a description of the code itself.

## CSS (`shiny_app/www/styles.css`)

- kebab-case class names, generally scoped/prefixed to the component they style (`.valuebox-subtext`,
  `.bslib-grid`).
- 4-space indent inside rule blocks.
- A rule shared by multiple selectors lists each selector on its own line.
- Responsive overrides live in a `@media` block at the end of the file, not inlined next to the base rule.
