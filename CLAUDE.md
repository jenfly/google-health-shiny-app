# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this is

A personal Shiny dashboard that pulls fitness data (steps, exercise, heart rate, calories) from the Google Health
API, including Fitbit-sourced data, and shows it across week/month/year/custom views. See `README.md` for full OAuth
setup, ngrok setup, and offline mock-data setup instructions.

## Running the app

The app has three modes, controlled by the `APP_CONFIG` env var (read from an `.Renviron` file):

- `dev-offline` (default if unset) — no auth or network calls; reads from local mock CSVs. Fastest loop for UI work.
- `dev-online` — real Google OAuth + live API calls, tunneled through ngrok for a stable redirect URI.
- `deployed` — production, deployed to shinyapps.io.

```r
# Offline (no .Renviron needed beyond APP_CONFIG=dev-offline and MOCK_LOCATION)
shiny::runApp("shiny_app", launch.browser = TRUE)

# Online dev (needs a project-root .Renviron with APP_CONFIG=dev-online, GOOGLE_HEALTH_REDIRECT_URI pointing at the
# ngrok tunnel, plus GOOGLE_HEALTH_CLIENT_ID/GOOGLE_HEALTH_CLIENT_SECRET/GOOGLE_HEALTH_SCOPE/SESSION_ENCRYPTION_KEY)
# — fixed port required so ngrok has something to point at
shiny::runApp("shiny_app", port = 8100, launch.browser = TRUE)
```

`.claude/launch.json` runs the app the same way on port 8100. There is no linter or package manifest (no
`renv.lock`/`DESCRIPTION`) in this repo — dependencies are plain `library()` calls at the top of each file. The only
automated checks are standalone scripts in `tests/` (e.g. `Rscript tests/test_supabase_cache.R`); everything else is
verified manually (run the app, check the UI).

There's a second, throwaway Shiny app at `mock/download_mock_data_app.R`, used only to regenerate the mock CSVs in
`mock/data/`: it logs in with Google, starts its own ngrok tunnel, fetches a year of real data via the same
`R/google_health_api.R` fetchers, and writes it to `mock/data/*.csv`. Run via
`shiny::runApp(here::here("mock", "download_mock_data_app.R"), port = 8100, launch.browser = TRUE)`.

## Architecture

**Sourcing, not packaging.** `shiny_app/app.R` sources every file in `shiny_app/R/` directly (`source(...,
local = TRUE)`) — there's no package structure, so add new files to app.R's `source()` block at the top, in
dependency order (later files assume earlier ones are loaded).

**Config is global variables, not passed arguments.** `app.R` reads `APP_CONFIG`, `USER_TIMEZONE`, the Supabase env
vars (`SUPABASE_URL`, `SUPABASE_SECRET_KEY`, `FOOD_LOG_USER_ID`), and the OAuth env vars into bare global variables at the top of the file. Files sourced afterward (`R/google_health_api.R`,
`R/oauth.R`, `R/time_utils.R`) reference these as globals rather than receiving them as parameters — each file's
top-of-file comment documents which globals it expects to already exist. Keep this pattern for new fetchers/helpers
rather than threading config through function parameters.

**The `APP_CONFIG == "dev-offline"` branch lives inside each fetcher.** Every `get_daily_*()`/`get_exercise_data()`
function in `R/google_health_api.R` checks `APP_CONFIG` itself and delegates to a matching `read_mock_*()` in
`R/mock_data.R` when offline, rather than the offline/online switch happening at a higher level. Both branches
return the exact same tibble shape, so `mod_metrics_display.R` never needs to know which mode it's in. When adding a
new Google Health data type, add both a live fetcher and its offline mock-CSV counterpart together, matching column
names/types exactly (see the `*_columns_template` tibbles used to guarantee consistent empty-result shape).

**Supabase cache (`R/supabase_client.R`, `R/supabase_cache.R`).** Every metric stage in `mod_metrics_display.R` fetches
through `get_cached_metric()` instead of calling the `get_*()` fetchers directly. It keeps one contiguous cached date
range per metric (the `google_health_cache_coverage` table), fetches only the missing earlier days and a 3-day late-sync
tail from Google, upserts everything before today into the per-metric `google_health_*` tables, and serves the requested
range from Supabase. The coverage table, not the min/max of the stored rows, is the source of truth for what is cached,
and it advances only after a fetch and upsert succeed. Upserts overwrite whole rows by key. Today's rows are held only
in `cache_session`, a per-session environment created in `app.R` and shared by all four module instances. The tail
re-fetch runs at most once per metric per day within a session. Any Supabase failure falls back to a live fetch,
disables the cache for the rest of the session, and sets `cache_session$failure_message` (the module shows one warning).
`dev-offline` bypasses the cache. To cache a new metric, add a `CACHE_METRICS` entry (fetcher, key columns, column
types) and a matching table, then call `get_cached_metric()` from its stage (and add its table to
`supabase/schema.sql`). A key column that can be NA in fetcher output (`sleep_stage` for sessions with no stage
breakdown) needs a `null_key_placeholders` entry, since primary key columns can't be null. `R/supabase_client.R` is the
PostgREST layer (paginated select, chunked upsert, delete) and raises `supabase_error` on any failure. README's
"Supabase Cache" section documents setup, the backfill (load a long range in the Custom tab), and known limitations.

**Auth flow (`R/oauth.R`, `R/session_crypto.R`, `app.R`):** standard OAuth2 code exchange, but the refresh token is
persisted client-side as an AES-256-CBC-encrypted cookie (`R/session_crypto.R`) rather than server-side session
storage — there's no backing datastore. `app.R`'s `write_session_cookie()` re-reads the cookie after a `later()`
delay to detect silent write failures (blocked/third-party cookie restrictions) that `set_cookie()` itself wouldn't
surface. Access tokens are never persisted — only the refresh token is, and a fresh access token is derived from it
on every session restore.

**Progressive loading (`mod_metrics_display.R`):** each of the 6 metric boxes (steps, exercise, activity, resting
heart rate, heart-rate zones, calories) fetches independently and renders as soon as its own data arrives,
rather than the whole card grid staying in spinners until the slowest metric returns. This is a single `observe()`
keyed on an `internal$load_stage` state field walking through `LOAD_STAGE_*` constants in order, storing each
stage's `list(ok, data, ...)` result and advancing the stage via `later(delay = 0)` (needed to actually yield the
event loop between stages — see the long comment above that observer for why `session$onFlushed()` doesn't work
here). Fetching is gated on `active_tab()` so a hidden tab doesn't fetch — Shiny only auto-suspends *outputs* when
hidden, not observers. Follow this same stage-append pattern when adding a new metric box rather than fetching
everything eagerly.

**Calories eaten (`R/food_log.R`).** The Calories box's stage also reads calories eaten from the food-log app's
`entries` table in the same Supabase project, directly with `supabase_select()` (not through the cache), filtered on
`FOOD_LOG_USER_ID` because the secret key bypasses RLS. It goes through `get_daily_calories_eaten_or_empty()`, which
turns any failure (or an unset user id) into an empty result, so burned still shows and the cache's failure state is
never touched. `log_date` is already a local date: parse it with `as.Date()`, never through a timezone. A day with no
entries has no row (a gap, never 0). In `dev-offline` it reads an optional `calories_eaten.csv` from the mock folder.

**Module instantiation is one module per time frame, not parameterized by a reactive.** `app.R` calls
`metrics_display_server()` four times (`"week_metrics"`, `"month_metrics"`, `"year_metrics"`, `"custom_metrics"`),
once per `nav_panel` tab, each a separate module instance with its own `time_frame` baked in at call time — not one
module instance that reacts to a `time_frame` reactive. App-wide settings (date range mode, week start day,
steps/exercise goals) are lifted to `app.R`'s server as `reactiveVal`s and passed into every instance; each instance
keeps its own per-tab state (selected date range, load stage, fetched results) internally. The Custom tab's range
is saved in a `custom_range` cookie; `load_custom_range()` reads it (or the default) for both the picker's initial
value and the first fetch, so a restored range is fetched once, not after the default.

**Pure helpers vs. stateful module code.** `R/metrics_helpers.R` holds only pure `calc_*()`/`build_*()`/`format_*()`
functions and display constants (`EXERCISE_TYPE_GROUPS`, `HEART_RATE_ZONE_ORDER`, `HEART_RATE_ZONE_COLORS`, `PLOT_AXIS_FONT_SIZE`,
`DATE_RANGE_MODES`, etc.) — no reactivity, no `session`. `mod_metrics_display.R` is the only file with Shiny
reactive/module code for the metrics display. When adding a new plot or calculation, put the pure logic in
`metrics_helpers.R` and only the `render*`/`output$*` wiring in the module.

**Date range math (`calc_start_date`/`calc_end_date`/`shift_period`/`calc_full_period_end` in
`metrics_helpers.R`):** every time frame supports two `date_range_mode`s — "calendar" (aligned to calendar
week/month/year boundaries) and "lookback" (a rolling N-day/month/year window ending today). Both prev/next paging
and the mode switch route through these same functions so windows stay contiguous; don't compute date arithmetic
ad hoc elsewhere.

**Google Health API transport (`R/google_health_api.R`):** two shared low-level transports —
`fetch_rollup_points()` (POST `dailyRollUp`, chunked by each data type's own day cap) and
`fetch_paginated_points()` (GET `list`/`reconcile`, page-token loop with retry/backoff honoring `Retry-After`, plus
a non-advancing-cursor guard). Each data type has different day-range caps and only supports a subset of
rollup/list/reconcile — read the Roxygen docs on each `get_daily_*()` function before changing chunk sizes, they
document real, observed API quirks (e.g. `exercise`'s unreliable `civil_start_time` for Fitbit data, or
`daily-heart-rate-zones`'s `reconcile` pagination bug and its `page_size` workaround).

## Style

See the `r-style-guide` skill (`.claude/r-style-guide/SKILL.md`) for this repo's naming, doc-comment, layout, and
idiom conventions for R, plus the JS/CSS conventions in `shiny_app/www/`.

## Known open items

`TODO.md` lists acknowledged rough edges (fullscreen plot transition glitch,
missing sleep/weight metrics, inconsistent naming between internal IDs and displayed labels, env var naming). Check
it before assuming an oddity is unintentional.
