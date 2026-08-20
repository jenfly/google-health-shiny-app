# Responsive plot fonts — debugging notes

## Goal

Showcase plot title/axis fonts should scale up on wider (desktop) viewports and stay at the current size on
mobile. Implemented as `PLOT_AXIS_FONT_SIZE` (mobile, 10px) / `PLOT_AXIS_FONT_SIZE_DESKTOP` (13px) /
`PLOT_TITLE_FONT_DELTA` (title = axis + 3) in `shiny_app/R/metrics_helpers.R`, resolved via
`resolve_axis_font_size(width)` at a `PLOT_FONT_BREAKPOINT_PX` (768) threshold. That part is committed
(`e34b38e`) and not in question — the open problem is entirely about *how the plot's current width gets into R*
so `resolve_axis_font_size()` has something real to compare against the breakpoint.

## Status: unresolved. Two approaches tried, both apparently fail in the user's real environment.

## Approach 1 — `session$clientData$output_<id>_width` (committed in `e34b38e`)

`mod_metrics_display.R` had a `plot_axis_font_size(output_id)` helper reading
`session$clientData[[paste0("output_", output_id, "_width")]]`, on the theory that Shiny's clientData
width/height reporting is generic to any bound output.

**Result**: user reports fonts never change regardless of viewport width — always renders at the mobile size.
Never independently confirmed via a live browser session before committing (this was the flagged risk at the
time).

## Approach 2 — `window.innerWidth` via custom `Shiny.setInputValue` (`55e306f`, reverted in `56b5104`)

Suspecting clientData width reporting doesn't actually apply to `plotlyOutput()` (it's documented/reliable
specifically for `plotOutput()`/`imageOutput()`), switched to the standard "responsive Shiny" technique:

- `www/app.js`: on `shiny:connected` and on (debounced, 250ms) `window` resize, calls
  `Shiny.setInputValue('window_width', window.innerWidth)`.
- `app.R`: `window_width <- reactive({ input$window_width })`, threaded into all 4
  `metrics_display_server()` calls the same way `date_range_mode`/`week_start_day`/etc. already are.
- `mod_metrics_display.R`: all 6 `renderPlotly()` blocks call `resolve_axis_font_size(window_width())` directly
  (removed the clientData-based helper).

**This was verified end-to-end against the actual running app** (not just in isolation) using a headless Chrome
instance driven via the Chrome DevTools Protocol, connected to a real `shiny::runApp()` process:

1. **Real WebSocket wire capture** — patched `WebSocket.prototype.send` before any page script ran, confirmed
   the browser genuinely sends `{"method":"update","data":{...,"window_width":780}}` to the Shiny server on
   connect.
2. **Fresh load, 375px (mobile)** → rendered SVG title `13px`, axis ticks `10px` (correct mobile size).
3. **Fresh load, 780px (desktop)** → rendered SVG title `16px`, axis ticks `13px` (correct desktop size).
4. **Live resize while already full-screen**, 375px → 1200px, no page reload → font updated dynamically from
   mobile to desktop size in the same session.

All three scenarios matched the intended design exactly. Despite that, **the user reports this still didn't work
live**, including after being asked to fully restart the R process (Shiny doesn't hot-reload source files, so a
stale in-memory process was the leading suspected cause — ruled out, or at least not confirmed to fix it).

Committed as `55e306f` for reference, then immediately reverted as `56b5104` at the user's request so the working
tree matches what they'd already discarded, while keeping the attempt (and its full commit message with the CDP
verification detail) inspectable via `git show 55e306f` / `git log`. To bring it back for another try:
`git revert 56b5104` (or `git cherry-pick 55e306f` onto a fresh branch).

The repo's current `HEAD` is functionally identical to before Approach 2 - i.e. back to Approach 1's
(known-broken) `session$clientData` state, still committed at `e34b38e`.

## Open discrepancy

Automated, real end-to-end testing (CDP against a live `shiny::runApp()` instance, in Chrome) shows Approach 2
working correctly in every tested scenario. The user's real-world testing shows it not working. This gap is
unexplained. Things that were **not** ruled out and are worth checking first when picking this back up:

- **Was the user testing the local dev instance or the deployed shinyapps.io app?** The deployed app has not
  been redeployed at all during this session (deployment was separately blocked by a permission classifier and
  never completed) — if testing was against the live URL, *none* of this work (not even the originally-committed
  Approach 1) would be present there, which would also present as "fonts never change" but for a completely
  different, mundane reason.
- **Browser/cache**: did the browser do a genuine hard reload (not just a refresh) to guarantee the updated
  `app.js` was actually loaded, rather than a cached copy?
- **Which browser** was used to test — all verification here was done in Chrome; Plotly's resize handling and
  bslib's `bslib.card` full-screen event could plausibly behave differently in Firefox/Safari.
- **Did the two compared window sizes actually straddle the 768px breakpoint?** Two windows that are both above
  or both below 768px would legitimately look identical — worth double-checking the actual pixel widths compared,
  not just "phone vs desktop."
- Multiple stale `R`/`Shiny` processes bound to the same port, with the browser possibly reconnecting to an old
  one.

## Suggested next step

Before writing more code: get a definitive answer on which URL/environment was actually being tested, and
whether a true hard-reload happened. If it's confirmed to be the local dev instance with a clean reload and it
still fails, the next debugging step should be observing the *actual* browser's DevTools Network/Console tab
directly (not simulated), since automated testing hasn't been able to reproduce the failure.
