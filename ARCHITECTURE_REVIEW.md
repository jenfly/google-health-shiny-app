# Adversarial architecture review — 2026-08-19

Structural/design review of the codebase (not a correctness/bug pass — see the `adversarial-code-review` skill
for that). Reviewed: `app.R`, all of `shiny_app/R/`, `mock/*.R`, `README.md`, `TODO.md`, `RESPONSIVE_FONTS_DEBUG.md`.

## What's solid

The pure-helpers/stateful-module boundary CLAUDE.md documents is actually followed — `metrics_helpers.R` has zero
reactivity and `mod_metrics_display.R` is the only file touching Shiny state, which is a real, maintained
boundary, not just an aspiration. The auth stack (`oauth.R`/`session_crypto.R`) is a clean, self-contained module.
The progressive-loading stage machinery is unusually well-documented for *why* it's shaped the way it is.
`google_health_api.R`'s per-data-type duplication (one function per Google Health data type) looks repetitive at
a glance but is actually justified — each type genuinely has different caps, filter fields, and API quirks, and
the Roxygen docs earn their length by recording real, observed API bugs. That's the good kind of "duplication."

## Structural

**1. `metrics_helpers.R`'s six `build_*_plot()` functions copy-paste the same ~40-line granularity-bucketing
block.** `build_steps_plot` (599–678), `build_resting_heart_rate_plot` (698–761), `build_weight_plot` (784–865),
and `build_calories_burned_plot` (1025–1085) each independently reimplement: branch on `granularity` → group by
month/floor_date + summarise(mean) → build `full_months_grid`/`weeks_grid` → left_join → compute
`x_vals`/`plot_title`/`x_axis`. The three stacked-bar variants (`build_heart_rate_zones_plot`, `build_sleep_plot`,
`build_exercise_plot`) duplicate a second, distinct-but-parallel version of the same skeleton among *themselves*.
This is the file CLAUDE.md calls out as "pure helpers, no reactivity" — and it's 1,646 lines, the large majority
of which is this one pattern repeated 7 times. Concrete cost: the file already shows drift in the pattern (e.g.
steps/calories/hr-zones zero-fill missing periods via `coalesce(0)`, weight/resting-hr/sleep leave gaps as `NA` —
currently intentional per each docstring, but nothing structurally prevents an *accidental* divergence next time
someone copies one of these 100+-line functions to add metric #9). A
`bucket_by_granularity(df, value_col, granularity, period_start, period_end, week_start_day, date_range_mode)`
helper returning `list(plot_data, x_vals, x_axis)` would collapse the 4 single-series builders to their
actually-different parts (trace type, color, goal line); the 3 stacked builders could share a second, smaller
shared grid-expansion helper.

**2. The currently-shipped axis-font mechanism is documented, by the repo's own notes, as not working.**
`RESPONSIVE_FONTS_DEBUG.md` (root) records that the `session$clientData` width approach — which is exactly what's
live today in `mod_metrics_display.R`'s `plot_axis_font_size()` (line 188) calling `resolve_axis_font_size()` —
was reported by the user as "fonts never change regardless of viewport width." A second approach was verified
working via real CDP browser testing, then explicitly reverted back to the known-broken one. This is a real,
tracked debt item, but it's tracked somewhere a future contributor won't find it: `TODO.md` (which the project's
own CLAUDE.md tells you to check "before assuming an oddity is unintentional") says nothing about it. Someone
debugging "fonts don't scale" today has no signal that this is a known, already-investigated dead end rather than
a fresh bug — which is exactly the wasted-effort scenario that already happened once. Worth a one-line pointer in
`TODO.md` to the debug doc.

## Debt (tracked, not urgent)

**3. Global OAuth/app config is duplicated verbatim between the two entry points.** `app.R` (lines 19–28) and
`mock/download_mock_data_app.R` (lines 23–33) each independently assign the same 8 globals — including the
literal, hardcoded `GOOGLE_HEALTH_AUTH_URL`/`GOOGLE_HEALTH_TOKEN_URL` strings — because `oauth.R`/`ngrok.R`/
`time_utils.R` read config as globals rather than parameters (a deliberate, CLAUDE.md-documented choice for the
main app). That choice is fine for `app.R` itself, but nothing stops the two copies from drifting, and
`TODO.md`'s own redirect-URI-rename item is exactly the kind of change that has to be hand-synced across both
files. A small `load_google_health_config()` sourced by both entry points would remove the duplication without
abandoning the "globals, not parameters" convention.

**4. `weight_cache` is the app's only cross-instance mutable environment, alongside `reactiveVal` for
everything else.** It's deliberate and well-commented (`app.R:75-78`, `google_health_api.R:635-680`), and safe
today because Shiny executes one session single-threadedly. But it establishes a second precedent for "app-wide
shared state" next to the `reactiveVal` pattern the rest of `app.R` uses — if a future metric needs the same
cross-tab caching (sleep is fetched per-tab with no caching today, for the same reason weight originally wasn't),
whoever adds it has to notice this precedent and decide by hand whether to reuse the environment pattern or
invent a third one. Not a bug, just an unlabeled fork in the road for the next contributor.

## Notes

- **`mod_metrics_display.R:208-212` and `:241-245` are byte-identical observer bodies** (`date_range_mode()`
  change and `nav_today` click both do `internal$end_date <- local_today(); internal$start_date <-
  calc_start_date(...); reset_load_stage()`). Trivial to extract into a `go_to_today()` closure; low stakes but an
  easy, safe cleanup given the file otherwise cares about not repeating itself in the load-stage list.
- **README inconsistency**: the Offline Setup section says "these eight files" (README.md:204) but then "writes
  all seven files" (README.md:222) for `download_mock_data_app.R` — stale from before `weight.csv` was added as
  the 8th file. Purely a doc fix.
- **`session_crypto.R` uses AES-256-CBC with no MAC/integrity check** on the refresh-token cookie. For this app
  the blast radius is low (worst case of tampering is a garbled token that fails `decrypt_refresh_token()` or
  gets rejected by Google), so this wouldn't block on its own, but it's worth knowing this is unauthenticated
  encryption if the cookie's contents or trust model ever expand.

No blocking findings — nothing here causes data loss or a live correctness break beyond the already-known font
issue.
