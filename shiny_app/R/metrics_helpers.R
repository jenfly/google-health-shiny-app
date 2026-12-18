library(lubridate)
library(glue)
library(dplyr)
library(tidyr)
library(plotly)
library(reactable)
library(stringr)
library(purrr)
library(tibble)
library(bslib)

# Requires R/time_utils.R to be sourced first (local_today()). Used by mod_metrics_display.R's
# metrics_display_ui()/metrics_display_server().

# Allowed values for the app-wide date_range_mode setting (app.R) - see calc_start_date() for semantics.
DATE_RANGE_MODES <- c("calendar", "lookback")

# Allowed values for the app-wide week_start_day setting (app.R) - see resolve_week_start_day().
WEEK_START_DAYS <- c("Sunday", "Monday")

# Custom tab plot granularity thresholds - see resolve_plot_granularity(). Ranges up to
# CUSTOM_GRANULARITY_DAY_MAX_DAYS long show daily points; up to CUSTOM_GRANULARITY_WEEK_MAX_DAYS, weekly averages;
# beyond that, monthly averages (the same aggregation the "year" time frame already uses).
CUSTOM_GRANULARITY_DAY_MAX_DAYS  <- 35
CUSTOM_GRANULARITY_WEEK_MAX_DAYS <- 180

# Joins the start and end dates in the `custom_range` cookie - see format_custom_range_cookie().
CUSTOM_RANGE_COOKIE_SEPARATOR <- "_"

# Exercise type groupings for the "Activity" value box's summary lines, in display order. Reorder, add, or remove
# entries here to change the box's lines. The showcase plot stacks by individual raw exercise_type instead - see
# build_exercise_plot().
# https://developers.google.com/health/reference/rest/v4/users.dataTypes.dataPoints#Exercise.ExerciseType
EXERCISE_TYPE_GROUPS <- list(
    "walking"         = c("WALKING"),
    "yoga/stretching" = c("YOGA", "YOGA_BIKRAM", "YOGA_HATHA", "YOGA_POWER", "YOGA_VINYASA", "STRETCHING"),
    "elliptical"      = c("ELLIPTICAL")
)

# Optional display order for the "Heart Rate Zones" value box summary lines, e.g. c("PEAK", "VIGOROUS", "MODERATE",
# "LIGHT") - these are the confirmed HeartRateZoneType values as of this writing. Zones not listed fall back to being
# sorted by descending total time after the listed zones. Set to NULL to sort all zones by descending total time.
HEART_RATE_ZONE_ORDER <- c("MODERATE", "VIGOROUS", "PEAK")

# Heart rate zones excluded from the "Heart Rate Zones" plot and summary.
HEART_RATE_ZONES_TO_EXCLUDE <- c("LIGHT")

# Axis tick label font size on narrow (mobile) viewports, and the breakpoint that separates "narrow" from "wide" -
# reuses the same width Bootstrap's `md` breakpoint (and www/styles.css's one @media rule) already uses, so "mobile"
# means the same thing everywhere in the app. Widths at or above the breakpoint use PLOT_AXIS_FONT_SIZE_DESKTOP
# instead - see resolve_axis_font_size().
PLOT_AXIS_FONT_SIZE         <- 10
PLOT_AXIS_FONT_SIZE_DESKTOP <- 13
PLOT_FONT_BREAKPOINT_PX     <- 768

# The showcase title's font size is always this many points larger than that plot's resolved axis font size, at
# either breakpoint - see showcase_chrome().
PLOT_TITLE_FONT_DELTA <- 3

# Margins for showcase plots. Full screen gets room for the modebar, title, and tick labels; small (non-full-screen)
# view hides all of that, so its margin stays tight instead of leaving the reserved chrome space empty.
SHOWCASE_MARGIN_FULL_SCREEN <- list(t = 60, r = 20, b = 40, l = 50)
SHOWCASE_MARGIN_SMALL       <- list(t = 4,  r = 4,  b = 4,  l = 4)

SHOWCASE_WIDTH             <- 0.5
SHOWCASE_WIDTH_FULL_SCREEN <- "100%"

# Explicit width (in ms, since these traces use a date-typed x-axis) for daily-cadence bar traces. Plotly infers bar
# width from the spacing between data points, which collapses to a hairline when only one point is present (e.g.
# viewing a week that starts today) - an explicit width sidesteps that regardless of point count.
BAR_WIDTH_MS_DAY <- (0.7 * 24 * 60 * 60 * 1000)

# Muted accent colors, one per showcase plot series.
PLOT_COLOR_STEPS              <- "#6C8EAD"
PLOT_COLOR_STEPS_GOAL         <- "#C17767"
PLOT_COLOR_EXERCISE_GOAL      <- "#B08D57"
PLOT_COLOR_RESTING_HEART_RATE <- "#B97375"
PLOT_COLOR_CALORIES_BURNED    <- "#5E8C82"
PLOT_COLOR_CALORIES_EATEN     <- "#C98B5A"
PLOT_COLOR_WEIGHT             <- "#7C9473"
PLOT_COLOR_WEIGHT_GOAL        <- "#8E6C88"

# Maps HEART_RATE_ZONE_ORDER values to colors, light to dark by intensity. Zones absent from this map fall back to
# plotly's default color cycling.
HEART_RATE_ZONE_COLORS <- c(
    MODERATE = "#D4A373",
    VIGOROUS = "#BC6C55",
    PEAK     = "#8B4049"
)

# Muted color palette for individual exercise_type segments in the "Exercise" showcase plot - see
# build_exercise_plot(). Spread across distinct hues (rather than variations on one or two hues) so adjacent
# stack segments stay visually distinguishable while still reading as muted, not vivid. Recycled if more exercise
# types are present than colors listed, since the set of types present in a given date range isn't known ahead of
# time.
EXERCISE_TYPE_COLORS <- c(
    "#6E977C",
    "#8C6849",
    "#6E8CA0",
    "#C1785F",
    "#9B6B9E",
    "#C2A45A",
    "#5B8C87",
    "#C97B94"
)

# Optional display order for the "Sleep" value box's showcase plot stages, covering both sleep vocabularies Google
# Health reports: "classic" sleep (AWAKE, RESTLESS, ASLEEP) or "stages" sleep (AWAKE, LIGHT, REM, DEEP) - a given
# session only ever reports one vocabulary, so the two never actually compete for stack order. Stages not listed
# fall back to being sorted alphabetically after the listed ones. Set to NULL to sort all stages alphabetically.
SLEEP_STAGE_ORDER <- c("AWAKE", "RESTLESS", "LIGHT", "REM", "DEEP", "ASLEEP")

# Maps SLEEP_STAGE_ORDER values to colors, light to dark roughly following sleep depth. Deliberately distinct hues
# from HEART_RATE_ZONE_COLORS (rather than reusing that palette) so "deep sleep" and "peak heart rate" don't read as
# visually related when the two boxes sit side by side. Stages absent from this map fall back to plotly's default
# color cycling.
SLEEP_STAGE_COLORS <- c(
    AWAKE    = "#D9B36A",
    RESTLESS = "#B98A8A",
    LIGHT    = "#7C93B8",
    REM      = "#8570A8",
    DEEP     = "#3F4E7A",
    ASLEEP   = "#6B84A6"
)


#' Resolve Week Start Day To lubridate's Integer Convention
#'    Case-insensitive match against full or abbreviated day names (e.g. "Sunday", "Sun"). Falls back to Sunday with a
#'    console warning if day_name is empty or doesn't match a valid day.
#'
#' @param day_name - character, day of the week
#'
#' @return integer - lubridate week_start value (1 = Monday, ..., 7 = Sunday)
resolve_week_start_day <- function(day_name) {
    day_lookup <- c(
        MON = 1, MONDAY    = 1,
        TUE = 2, TUESDAY   = 2,
        WED = 3, WEDNESDAY = 3,
        THU = 4, THURSDAY  = 4,
        FRI = 5, FRIDAY    = 5,
        SAT = 6, SATURDAY  = 6,
        SUN = 7, SUNDAY    = 7
    )
    
    matched <- day_lookup[str_to_upper(day_name)]

    if (is.na(matched)) {
        warning(glue("week_start_day '{day_name}' is not a valid day of the week - defaulting to Sunday"))
        return(7)
    }
    
    unname(matched)
}


#' Calculate Time Frame Start Date
#'    In "calendar" mode, snaps to the calendar boundary containing end_date (week start day comes from
#'    week_start_day - see resolve_week_start_day()). In "lookback" mode, returns a trailing period of the same length
#'    ending at end_date instead - computed via shift_period() rather than a fixed day count, so nav_prev/nav_next
#'    (which also use shift_period()) page by exactly this same length and stay contiguous window to window.
#'
#' @param end_date - Date, the end of the time frame
#' @param time_frame - one of "week", "month", "year"
#' @param date_range_mode - one of "calendar", "lookback"
#' @param week_start_day - character, day of the week (e.g. "Sunday", "Monday") - only relevant when time_frame is
#'   "week" and date_range_mode is "calendar"
#'
#' @return Date
calc_start_date <- function(end_date, time_frame, date_range_mode, week_start_day) {
    if (identical(date_range_mode, "lookback")) {
        return(shift_period(end_date, time_frame, -1) + days(1))
    }

    switch(time_frame,
           week  = floor_date(end_date, unit = "week", week_start = resolve_week_start_day(week_start_day)),
           month = floor_date(end_date, unit = "month"),
           year  = floor_date(end_date, unit = "year"),
           stop(glue("Unknown time_frame: {time_frame}"))
    )
}


#' Calculate Full Time Frame Period End Date
#'    Returns the uncapped end of the period (may be in the future).
#'
#' @param start_date - Date, the start of the time frame
#' @param time_frame - one of "week", "month", "year"
#'
#' @return Date
calc_full_period_end <- function(start_date, time_frame) {
    switch(time_frame,
           week  = start_date + days(6),
           month = (start_date %m+% months(1)) - days(1),
           year  = (start_date %m+% years(1)) - days(1),
           stop(glue("Unknown time_frame: {time_frame}"))
    )
}


#' Calculate Time Frame End Date
#'    Returns the inclusive end of the period, capped at today.
#'
#' @param start_date - Date, the start of the time frame
#' @param time_frame - one of "week", "month", "year"
#'
#' @return Date
calc_end_date <- function(start_date, time_frame) {
    min(calc_full_period_end(start_date, time_frame), local_today())
}


#' Shift Date By One Time Frame Period
#'
#' @param date - Date to shift
#' @param time_frame - one of "week", "month", "year"
#' @param direction - integer, 1 to move forward, -1 to move backward
#'
#' @return Date
shift_period <- function(date, time_frame, direction) {
    switch(time_frame,
           week  = date + days(7 * direction),
           month = date %m+% months(direction),
           year  = date %m+% years(direction),
           stop(glue("Unknown time_frame: {time_frame}"))
    )
}


#' Resolve Custom Tab Plot Granularity
#'    "week"/"month" time frames always plot daily points; "year" always aggregates to monthly averages (see
#'    build_year_month_x_axis()). "custom" is the only time frame whose granularity depends on how wide the
#'    selected range is, since it can span anywhere from a few days to several years - see
#'    CUSTOM_GRANULARITY_DAY_MAX_DAYS/CUSTOM_GRANULARITY_WEEK_MAX_DAYS.
#'
#' @param time_frame - one of "week", "month", "year", "custom"
#' @param period_start - Date, the full period's start
#' @param period_end - Date, the full period's uncapped end
#'
#' @return character - "day", "week", or "month"
resolve_plot_granularity <- function(time_frame, period_start, period_end) {
    if (identical(time_frame, "year")) return("month")
    if (!identical(time_frame, "custom")) return("day")

    days_in_range <- as.integer(period_end - period_start) + 1
    if (days_in_range <= CUSTOM_GRANULARITY_DAY_MAX_DAYS) {
        "day"
    } else if (days_in_range <= CUSTOM_GRANULARITY_WEEK_MAX_DAYS) {
        "week"
    } else {
        "month"
    }
}


#' Calculate Year View Month Grid
#'    The full calendar months shown in a "month"-granularity showcase plot. In "calendar" mode, always all 12 months
#'    of the year starting at `period_start`, future months included as gaps. In "lookback" mode (the Year tab's
#'    rolling-12-month window), `period_start` may fall mid-month - that leading partial month is discarded, so the
#'    grid starts at the next full month, matching a "trailing 12 full months" view. In "custom" mode (the Custom
#'    tab's month-granularity view - see resolve_plot_granularity()), the opposite: `period_start` is a user-picked
#'    date with no reason to discard whatever data precedes the next month boundary, so the leading partial month is
#'    kept instead. Both "lookback" and "custom" run through `period_end`'s month, kept even when that trailing month
#'    is itself partial.
#'
#' @param period_start - Date, the period's start (first of month for "calendar", may be mid-month otherwise)
#' @param period_end - Date, the period's end (only used in "lookback"/"custom" modes)
#' @param date_range_mode - one of "calendar", "lookback", "custom"
#'
#' @return Date vector - first-of-month dates, ascending
calc_year_view_months <- function(period_start, period_end, date_range_mode) {
    if (identical(date_range_mode, "calendar")) {
        return(seq(period_start, by = "month", length.out = 12))
    }

    first_month      <- floor_date(period_start, unit = "month")
    first_full_month <- if (identical(date_range_mode, "custom") || identical(first_month, period_start)) {
        first_month
    } else {
        first_month %m+% months(1)
    }
    seq(first_full_month, floor_date(period_end, unit = "month"), by = "month")
}


#' Format Year View Month Labels
#'    Lookback/custom mode's month grid can span more than 12 calendar months (or cross a year boundary at all),
#'    which would repeat a bare month abbreviation - appending the year keeps every label unique. Calendar mode is
#'    always exactly 12 distinct months in one year, so a bare abbreviation is unambiguous.
#'
#' @param months - Date vector, first-of-month dates
#' @param date_range_mode - one of "calendar", "lookback", "custom"
#'
#' @return character vector
format_year_view_month_labels <- function(months, date_range_mode) {
    if (identical(date_range_mode, "calendar")) {
        format(months, "%b")
    } else {
        format(months, "%b '%y")
    }
}


#' Format Actual Date Range As A Label
#'    Shows the literal selected dates rather than a calendar-period name (e.g. "Jul 15 - Aug 14" instead of
#'    "August"). Shared by the "custom" time frame and, in lookback mode, "month"/"year" - both need the real dates
#'    since their range isn't calendar-aligned.
#'
#' @param start_date - Date
#' @param end_date - Date
#'
#' @return character
format_actual_date_range_label <- function(start_date, end_date) {
    start_year   <- format(start_date, "%Y")
    end_year     <- format(end_date, "%Y")
    current_year <- format(local_today(), "%Y")
    
    start_part <- glue("{format(start_date, '%b')} {as.integer(format(start_date, '%d'))}")
    end_part   <- glue("{format(end_date, '%b')} {as.integer(format(end_date, '%d'))}")
    
    if (start_year == end_year) {
        if (start_year == current_year) {
            glue("{start_part} - {end_part}")
        } else {
            glue("{start_part} - {end_part}, {end_year}")
        }
    } else {
        glue("{start_part}, {start_year} - {end_part}, {end_year}")
    }
}


#' Format Displayed Date Range Label
#'    Builds the primary range label plus, for calendar-mode week/month, a secondary year label when the range's year
#'    differs from the session start year. In lookback mode, "month" and "year" show the actual selected dates (via
#'    format_actual_date_range_label()) instead of a bare month/year name, since the window isn't calendar-aligned and
#'    a bare "August" or "2026" would misrepresent it; the secondary year line is suppressed in that case since the
#'    dates already carry their own year info.
#'
#' @param start_date - Date, start of the displayed range
#' @param end_date - Date, end of the displayed range
#' @param time_frame - one of "week", "month", "year", "custom"
#' @param date_range_mode - one of "calendar", "lookback" (only relevant when time_frame is "month" or "year")
#'
#' @return list with `primary` (character) and `year` (character or NULL)
format_date_range <- function(start_date, end_date, time_frame, date_range_mode = "calendar") {
    show_actual_dates <- (identical(date_range_mode, "lookback") && (time_frame %in% c("month", "year")))
    
    primary <- if (show_actual_dates) {
        format_actual_date_range_label(start_date, end_date)
    } else {
        switch(time_frame,
               week = {
                   start_month <- format(start_date, "%b")
                   end_month   <- format(end_date, "%b")
                   start_day   <- as.integer(format(start_date, "%d"))
                   end_day     <- as.integer(format(end_date, "%d"))
                   
                   if (start_month == end_month) {
                       glue("{start_month} {start_day} - {end_day}")
                   } else {
                       glue("{start_month} {start_day} - {end_month} {end_day}")
                   }
               },
               month  = format(end_date, "%B"),
               year   = format(end_date, "%Y"),
               custom = format_actual_date_range_label(start_date, end_date),
               stop(glue("Unknown time_frame: {time_frame}"))
        )
    }
    
    year_differs <- (format(end_date, "%Y") != format(local_today(), "%Y"))
    show_year    <- (!show_actual_dates && (time_frame %in% c("week", "month")) && year_differs)
    
    list(
        primary = primary,
        year    = if (show_year) format(end_date, "%Y") else NULL
    )
}


#' Format A Custom Date Range As A Cookie Value
#'
#' @param start_date - Date
#' @param end_date - Date
#'
#' @return character - "YYYY-MM-DD_YYYY-MM-DD"
format_custom_range_cookie <- function(start_date, end_date) {
    paste(format(start_date, "%Y-%m-%d"), format(end_date, "%Y-%m-%d"), sep = CUSTOM_RANGE_COOKIE_SEPARATOR)
}


#' Parse A Saved Custom Date Range Cookie
#'    Dates are parsed as plain local calendar dates, with no timezone conversion.
#'
#' @param cookie_value - character or NULL, as written by format_custom_range_cookie()
#'
#' @return Date vector of length 2 (start, end), or NULL if the value is missing, unparseable, or has start after end
parse_custom_range_cookie <- function(cookie_value) {
    if (!is.character(cookie_value) || (length(cookie_value) != 1) || is.na(cookie_value)) {
        return(NULL)
    }

    parts <- strsplit(cookie_value, CUSTOM_RANGE_COOKIE_SEPARATOR, fixed = TRUE)[[1]]
    if ((length(parts) != 2) || !all(grepl("^[0-9]{4}-[0-9]{2}-[0-9]{2}$", parts))) {
        return(NULL)
    }

    dates <- as.Date(parts, format = "%Y-%m-%d")
    if (anyNA(dates) || (dates[1] > dates[2])) {
        return(NULL)
    }

    dates
}


#' Resolve Axis Font Size From A Plot's Rendered Width
#'    Widths below PLOT_FONT_BREAKPOINT_PX (including unknown/NULL/NA - e.g. before the browser's first size report
#'    arrives) get the mobile default; at or above it, the larger desktop size.
#'
#' @param plot_width_px - numeric or NULL/NA, the plot output's current rendered width in pixels
#'
#' @return numeric - PLOT_AXIS_FONT_SIZE or PLOT_AXIS_FONT_SIZE_DESKTOP
resolve_axis_font_size <- function(plot_width_px) {
    if (is.null(plot_width_px) || is.na(plot_width_px) || (plot_width_px < PLOT_FONT_BREAKPOINT_PX)) {
        PLOT_AXIS_FONT_SIZE
    } else {
        PLOT_AXIS_FONT_SIZE_DESKTOP
    }
}


#' Build Showcase Plot Chrome Layout Extras
#'    Title, margin, dragmode, and hovermode shared by all showcase build_*_plot() functions. Full screen gets a real
#'    title, generous margins, and interactive zoom/hover; small view blanks all of that (paired with fixedrange on
#'    each axis) so the space is actually reclaimed, not just hidden.
#'
#'    The title is anchored to the plotting area (`yref = "paper"`) rather than plotly's default container-relative
#'    position, which sits in the same top strip as the modebar and gets hidden behind it - anchoring to "paper"
#'    instead places the title inside the reserved top margin, below the modebar. Its font size is always
#'    axis_font_size + PLOT_TITLE_FONT_DELTA, so the title reads a bit larger than the axes at any screen size.
#'
#' @param full_screen - logical, whether the value box is currently full screen
#' @param plot_title - character, the plot's title text
#' @param axis_font_size - numeric, this plot's resolved axis font size - see resolve_axis_font_size()
#'
#' @return list with `title`, `margin`, `dragmode`, and `hovermode` layout components
showcase_chrome <- function(full_screen, plot_title, axis_font_size) {
    list(
        title     = list(text = if (full_screen) plot_title else "",
                         font = list(size = axis_font_size + PLOT_TITLE_FONT_DELTA),
                         yref = "paper", y = 1, yanchor = "bottom", pad = list(b = 10)),
        margin    = if (full_screen) SHOWCASE_MARGIN_FULL_SCREEN else SHOWCASE_MARGIN_SMALL,
        dragmode  = if (full_screen) "zoom" else FALSE,
        hovermode = if (full_screen) "closest" else FALSE
    )
}


#' Build Showcase Plot Daily X Axis
#'    Shared by every showcase plot's "week"/"month"/"custom" (non-year) view. Padded 12h on each side so edge bars
#'    aren't clipped.
#'
#' @param period_start - Date, the full period's start
#' @param period_end - Date, the full period's uncapped end
#' @param full_screen - logical, whether the value box is currently full screen
#' @param axis_font_size - numeric, this plot's resolved axis font size - see resolve_axis_font_size()
#'
#' @return list - a plotly xaxis spec
build_daily_x_axis <- function(period_start, period_end, full_screen, axis_font_size) {
    list(title          = "",
        range          = c(format(as.POSIXct(period_start, tz = "UTC") - hours(12), "%Y-%m-%d %H:%M:%S"),
                           format(as.POSIXct(period_end,   tz = "UTC") + hours(12), "%Y-%m-%d %H:%M:%S")),
        showticklabels = full_screen,
        tickfont       = list(size = axis_font_size),
        fixedrange     = !full_screen)
}


#' Build Showcase Plot Year-View Month X Axis
#'    Shared by every showcase plot's "year" view. Numeric axis with a pinned range - a category axis would drop
#'    ticks for months with no data point (e.g. a future month, left as NA by the caller). Position in
#'    full_months_grid (not month()) drives the axis so lookback's non-Jan-Dec month order still maps correctly onto
#'    its own tick labels.
#'
#' @param full_months_grid - tibble with column `month`, as returned by calc_year_view_months()
#' @param date_range_mode - one of "calendar", "lookback"
#' @param full_screen - logical, whether the value box is currently full screen
#' @param axis_font_size - numeric, this plot's resolved axis font size - see resolve_axis_font_size()
#'
#' @return list - a plotly xaxis spec
build_year_month_x_axis <- function(full_months_grid, date_range_mode, full_screen, axis_font_size) {
    list(title          = "",
        tickmode       = "array",
        tickvals       = seq_along(full_months_grid$month),
        ticktext       = format_year_view_month_labels(full_months_grid$month, date_range_mode),
        range          = c(0.5, length(full_months_grid$month) + 0.5),
        showticklabels = full_screen,
        tickfont       = list(size = axis_font_size),
        fixedrange     = !full_screen)
}


#' Calculate Custom Tab Week Grid
#'    The full weeks shown in a "custom"-range showcase plot at "week" granularity - analogous to
#'    calc_year_view_months(), but custom ranges are never calendar-aligned, so there's only one (lookback-style)
#'    variant: the grid starts at the week containing period_start and runs through the week containing period_end.
#'
#' @param period_start - Date, the period's start
#' @param period_end - Date, the period's end
#' @param week_start_day - character, day of the week (e.g. "Sunday", "Monday") - see resolve_week_start_day()
#'
#' @return Date vector - week-start dates, ascending
calc_week_view_weeks <- function(period_start, period_end, week_start_day) {
    week_start <- resolve_week_start_day(week_start_day)
    first_week <- floor_date(period_start, unit = "week", week_start = week_start)
    last_week  <- floor_date(period_end, unit = "week", week_start = week_start)
    seq(first_week, last_week, by = "week")
}


#' Format Custom Tab Week Grid Labels
#'    Appends the year whenever the grid spans more than one calendar year, mirroring
#'    format_year_view_month_labels()'s lookback treatment - a bare "Jan 5" would otherwise be ambiguous across years
#'    for a multi-year custom range.
#'
#' @param weeks - Date vector, week-start dates
#'
#' @return character vector
format_week_view_labels <- function(weeks) {
    if (length(unique(format(weeks, "%Y"))) > 1) {
        format(weeks, "%b %d '%y")
    } else {
        format(weeks, "%b %d")
    }
}


#' Build Showcase Plot Custom-Tab Week X Axis
#'    Shared by every showcase plot's "week"-granularity custom view - analogous to build_year_month_x_axis().
#'
#' @param weeks_grid - Date vector, as returned by calc_week_view_weeks()
#' @param full_screen - logical, whether the value box is currently full screen
#' @param axis_font_size - numeric, this plot's resolved axis font size - see resolve_axis_font_size()
#'
#' @return list - a plotly xaxis spec
build_week_x_axis <- function(weeks_grid, full_screen, axis_font_size) {
    list(title          = "",
        tickmode       = "array",
        tickvals       = seq_along(weeks_grid),
        ticktext       = format_week_view_labels(weeks_grid),
        range          = c(0.5, length(weeks_grid) + 0.5),
        showticklabels = full_screen,
        tickfont       = list(size = axis_font_size),
        fixedrange     = !full_screen)
}


#' Build Showcase Plot Y Axis
#'    Shared by every showcase plot, year view and non-year view alike. `y_axis_title` is blank by default, matching
#'    every plot except sleep's - only shown full screen, alongside the tick labels.
#'
#' @param full_screen - logical, whether the value box is currently full screen
#' @param axis_font_size - numeric, this plot's resolved axis font size - see resolve_axis_font_size()
#' @param y_axis_title - character, optional axis title, default ""
#'
#' @return list - a plotly yaxis spec
showcase_yaxis <- function(full_screen, axis_font_size, y_axis_title = "") {
    list(title = if (full_screen) y_axis_title else "", showticklabels = full_screen,
        tickfont = list(size = axis_font_size), fixedrange = !full_screen)
}


#' Build A "No Data" Placeholder Value Box
#'    Used for a data type that hasn't synced for the selected period yet (e.g. API lag on today's reading), so the box
#'    stays visible with an explanatory message instead of disappearing entirely.
#'
#' @param id - character, the value box's namespaced input id
#' @param title - character, the value box's title
#'
#' @return bslib value_box
build_no_data_value_box <- function(id, title) {
    value_box(
        id    = id,
        title = title,
        value = "No data",
        "Not yet available for this period"
    )
}


#' Build A Loading Placeholder Value Box
#'    Shown while a box's stage hasn't been fetched yet - see mod_metrics_display.R's "Progressive loading" section.
#'    Rendered directly (rather than relying on shinycssloaders' automatic busy-detection) so each box's loading state
#'    is driven solely by whether its own data has arrived, not by whatever else happens to be computing on the page.
#'
#' @param id - character, the value box's namespaced input id
#' @param title - character, the value box's title
#'
#' @return bslib value_box
build_loading_value_box <- function(id, title) {
    value_box(
        id    = id,
        title = title,
        value = div(class = "spinner-border spinner-border-sm text-secondary", role = "status")
    )
}


#' Humanize Raw API Enum Label
#'    Used for both heart rate zones (e.g. "VIGOROUS") and exercise types (e.g. "YOGA_BIKRAM").
#'
#' @param label - character vector, raw enum value(s)
#'
#' @return character vector - e.g. "Vigorous", "Yoga Bikram"
humanize_label <- function(label) {
    label |>
        str_to_lower() |>
        str_replace_all("_", " ") |>
        str_to_title()
}


#' Bucket A Single-Series Metric By Plot Granularity
#'    Shared aggregation/gridding logic behind every single-series showcase plot (steps, resting heart rate, weight,
#'    calories burned): at "week"/"month" granularity, averages `value_col` into calendar buckets and left-joins
#'    onto a full period grid so an empty bucket (e.g. a future month) renders as a gap instead of being silently
#'    dropped; at "day" granularity, `df` passes through unchanged. The average is computed over whatever rows `df`
#'    already contains, so a caller that wants missing days zero-filled (e.g. build_steps_plot()) must zero-fill
#'    `df` itself before calling this - this helper doesn't decide that for its caller.
#'
#' @param df - tibble with columns `date` and `value_col`
#' @param value_col - character, the column in `df` to average/plot
#' @param granularity - one of "day", "week", "month" - see resolve_plot_granularity()
#' @param date_range_mode - one of "calendar", "lookback", "custom" (only relevant when granularity is "month") -
#'   see calc_year_view_months()
#' @param period_start - Date, the full period's start
#' @param period_end - Date, the full period's uncapped end
#' @param week_start_day - character, day of the week (e.g. "Sunday", "Monday") - only relevant when granularity is
#'   "week"
#' @param full_screen - logical, whether the value box is currently full screen
#' @param axis_font_size - numeric, this plot's resolved axis font size - see resolve_axis_font_size()
#' @param month_title - character, plot title to use at "month" granularity
#' @param week_title - character, plot title to use at "week" granularity
#' @param day_title - character, plot title to use at "day" granularity
#'
#' @return list with `plot_data` (tibble, includes a `value` column), `x_vals`, `plot_title`, and `x_axis` (a
#'   plotly xaxis spec)
bucket_single_series <- function(df, value_col, granularity, date_range_mode, period_start, period_end,
                                 week_start_day, full_screen, axis_font_size, month_title, week_title, day_title) {
    if (identical(granularity, "month")) {
        monthly <- df |>
            mutate(month = floor_date(date, unit = "month")) |>
            group_by(month) |>
            summarise(value = mean(.data[[value_col]], na.rm = TRUE), .groups = "drop")

        full_months_grid <- tibble(month = calc_year_view_months(period_start, period_end, date_range_mode))

        plot_data <- full_months_grid |>
            left_join(monthly, by = "month") |>
            arrange(month)

        list(
            plot_data  = plot_data,
            x_vals     = match(plot_data$month, full_months_grid$month),
            plot_title = month_title,
            x_axis     = build_year_month_x_axis(full_months_grid, date_range_mode, full_screen, axis_font_size)
        )
    } else if (identical(granularity, "week")) {
        weekly <- df |>
            mutate(week = floor_date(date, unit = "week", week_start = resolve_week_start_day(week_start_day))) |>
            group_by(week) |>
            summarise(value = mean(.data[[value_col]], na.rm = TRUE), .groups = "drop")

        weeks_grid <- calc_week_view_weeks(period_start, period_end, week_start_day)

        plot_data <- tibble(week = weeks_grid) |>
            left_join(weekly, by = "week") |>
            arrange(week)

        list(
            plot_data  = plot_data,
            x_vals     = match(plot_data$week, weeks_grid),
            plot_title = week_title,
            x_axis     = build_week_x_axis(weeks_grid, full_screen, axis_font_size)
        )
    } else {
        plot_data <- df |>
            arrange(date) |>
            mutate(value = .data[[value_col]])

        list(
            plot_data  = plot_data,
            x_vals     = plot_data$date,
            plot_title = day_title,
            x_axis     = build_daily_x_axis(period_start, period_end, full_screen, axis_font_size)
        )
    }
}


#' Build Steps Bar Plot
#'    Daily steps at "day" granularity, or avg steps per day by week/month at "week"/"month" granularity - see
#'    resolve_plot_granularity(). Includes a reference line at steps_goal steps/day, omitted if steps_goal is NULL or
#'    NA.
#'
#' @param df - tibble with columns `date` and `steps`
#' @param granularity - one of "day", "week", "month" - see resolve_plot_granularity()
#' @param date_range_mode - one of "calendar", "lookback", "custom" (only relevant when granularity is "month") -
#'   see calc_year_view_months()
#' @param period_start - Date, the full period's start
#' @param period_end - Date, the full period's uncapped end
#' @param week_start_day - character, day of the week (e.g. "Sunday", "Monday") - only relevant when granularity is
#'   "week"
#' @param steps_goal - numeric or NULL, daily steps goal for the reference line
#' @param full_screen - logical, whether the value box is currently full screen
#' @param axis_font_size - numeric, this plot's resolved axis font size - see resolve_axis_font_size()
#'
#' @return plotly object
build_steps_plot <- function(df, granularity, date_range_mode, period_start, period_end, week_start_day, steps_goal,
                             full_screen = FALSE, axis_font_size = PLOT_AXIS_FONT_SIZE) {
    bucketed <- bucket_single_series(df, "steps", granularity, date_range_mode, period_start, period_end,
                                     week_start_day, full_screen, axis_font_size,
                                     month_title = "Avg Steps per Day", week_title = "Avg Steps per Day",
                                     day_title   = "Steps")

    chrome    <- showcase_chrome(full_screen, bucketed$plot_title, axis_font_size)
    bar_width <- if (identical(granularity, "day")) BAR_WIDTH_MS_DAY else NULL

    goal_shapes <- if (!is.null(steps_goal) && !is.na(steps_goal)) {
        list(
            list(
                type = "line",
                xref = "paper",
                x0   = 0,
                x1   = 1,
                yref = "y",
                y0   = steps_goal,
                y1   = steps_goal,
                line = list(color = PLOT_COLOR_STEPS_GOAL, width = 1)
            )
        )
    } else {
        list()
    }

    plot_ly(x = bucketed$x_vals, y = bucketed$plot_data$value) |>
        add_trace(
            type   = "bar",
            name   = "Steps",
            width  = bar_width,
            marker = list(color = PLOT_COLOR_STEPS)
        ) |>
        layout(
            title     = chrome$title,
            xaxis     = bucketed$x_axis,
            yaxis     = showcase_yaxis(full_screen, axis_font_size),
            margin    = chrome$margin,
            dragmode  = chrome$dragmode,
            hovermode = chrome$hovermode,
            shapes    = goal_shapes
        )
}


#' Build Resting Heart Rate Line Plot
#'    Daily resting heart rate at "day" granularity, shown as a line, or averages by week/month at "week"/"month"
#'    granularity - see resolve_plot_granularity(). Days/buckets with no reading are left as gaps rather than
#'    zeroed, since a missing reading isn't a 0 bpm reading.
#'
#' @param df - tibble with columns `date` and `resting_heart_rate_bpm`
#' @param granularity - one of "day", "week", "month" - see resolve_plot_granularity()
#' @param date_range_mode - one of "calendar", "lookback", "custom" (only relevant when granularity is "month") -
#'   see calc_year_view_months()
#' @param period_start - Date, the full period's start
#' @param period_end - Date, the full period's uncapped end
#' @param week_start_day - character, day of the week (e.g. "Sunday", "Monday") - only relevant when granularity is
#'   "week"
#' @param full_screen - logical, whether the value box is currently full screen
#' @param axis_font_size - numeric, this plot's resolved axis font size - see resolve_axis_font_size()
#'
#' @return plotly object
build_resting_heart_rate_plot <- function(df, granularity, date_range_mode, period_start, period_end, week_start_day,
                                          full_screen = FALSE, axis_font_size = PLOT_AXIS_FONT_SIZE) {
    bucketed <- bucket_single_series(df, "resting_heart_rate_bpm", granularity, date_range_mode, period_start,
                                     period_end, week_start_day, full_screen, axis_font_size,
                                     month_title = "Avg Resting Heart Rate", week_title = "Avg Resting Heart Rate",
                                     day_title   = "Resting Heart Rate")

    chrome <- showcase_chrome(full_screen, bucketed$plot_title, axis_font_size)

    plot_ly(
        x    = bucketed$x_vals,
        y    = bucketed$plot_data$value,
        type = "scatter",
        mode = "lines+markers",
        name = "Resting Heart Rate",
        line   = list(color = PLOT_COLOR_RESTING_HEART_RATE),
        marker = list(color = PLOT_COLOR_RESTING_HEART_RATE, size = 5)
    ) |>
        layout(
            title     = chrome$title,
            xaxis     = bucketed$x_axis,
            yaxis     = showcase_yaxis(full_screen, axis_font_size),
            margin    = chrome$margin,
            dragmode  = chrome$dragmode,
            hovermode = chrome$hovermode
        )
}


#' Build Weight Line Plot
#'    Weight might be logged sporadically, so like build_resting_heart_rate_plot(), this never zero-fills or
#'    interpolates missing days/buckets - only rows actually present in `df` (or, at "week"/"month" granularity,
#'    buckets with at least one reading) are plotted, against a pinned full-period x-axis so isolated points still
#'    land in the right place across gaps. The line uses connectgaps = TRUE so it bridges straight across those gaps
#'    instead of breaking, rather than implying a 0 lbs reading the way zero-filling would. Draws an optional
#'    horizontal reference line at weight_goal lbs, omitted if weight_goal is NULL or NA. Weights (daily readings
#'    and averages alike) are rounded to 1 decimal, the same precision as the Weight value box.
#'
#' @param df - tibble with columns `date` and `weight_lbs`, already trimmed to the selected period
#' @param granularity - one of "day", "week", "month" - see resolve_plot_granularity()
#' @param date_range_mode - one of "calendar", "lookback", "custom" (only relevant when granularity is "month") -
#'   see calc_year_view_months()
#' @param period_start - Date, the full period's start
#' @param period_end - Date, the full period's uncapped end
#' @param week_start_day - character, day of the week (e.g. "Sunday", "Monday") - only relevant when granularity is
#'   "week"
#' @param weight_goal - numeric or NULL, target weight (lbs) for the reference line
#' @param full_screen - logical, whether the value box is currently full screen
#' @param axis_font_size - numeric, this plot's resolved axis font size - see resolve_axis_font_size()
#'
#' @return plotly object
build_weight_plot <- function(df, granularity, date_range_mode, period_start, period_end, week_start_day, weight_goal,
                              full_screen = FALSE, axis_font_size = PLOT_AXIS_FONT_SIZE) {
    bucketed <- bucket_single_series(df, "weight_lbs", granularity, date_range_mode, period_start, period_end,
                                     week_start_day, full_screen, axis_font_size,
                                     month_title = "Avg Weight", week_title = "Avg Weight", day_title = "Weight")

    weight_values <- round(bucketed$plot_data$value, 1)
    chrome        <- showcase_chrome(full_screen, bucketed$plot_title, axis_font_size)

    goal_shapes <- if (!is.null(weight_goal) && !is.na(weight_goal)) {
        list(
            list(
                type = "line",
                xref = "paper",
                x0   = 0,
                x1   = 1,
                yref = "y",
                y0   = weight_goal,
                y1   = weight_goal,
                line = list(color = PLOT_COLOR_WEIGHT_GOAL, width = 1)
            )
        )
    } else {
        list()
    }

    # Pad the y-axis range so the goal line never lands exactly on the plot's edge - e.g. if every reading this
    # period is above goal, the goal line would otherwise sit right on top of the x-axis.
    y_vals <- weight_values
    if (!is.null(weight_goal) && !is.na(weight_goal)) {
        y_vals <- c(y_vals, weight_goal)
    }
    y_range <- range(y_vals, na.rm = TRUE)
    y_pad   <- max(diff(y_range) * 0.1, 1)
    y_axis  <- c(showcase_yaxis(full_screen, axis_font_size),
                list(range = c(y_range[1] - y_pad, y_range[2] + y_pad), hoverformat = ".1f"))

    plot_ly(
        x    = bucketed$x_vals,
        y    = weight_values,
        type = "scatter",
        mode = "lines+markers",
        name = "Weight",
        connectgaps = TRUE,
        line   = list(color = PLOT_COLOR_WEIGHT),
        marker = list(color = PLOT_COLOR_WEIGHT, size = 5)
    ) |>
        layout(
            title     = chrome$title,
            xaxis     = bucketed$x_axis,
            yaxis     = y_axis,
            shapes    = goal_shapes,
            margin    = chrome$margin,
            dragmode  = chrome$dragmode,
            hovermode = chrome$hovermode
        )
}


#' Build Heart Rate Zones Stacked Bar Plot
#'    Daily minutes per zone, stacked, for "week"/"month"/"custom", or monthly averages per zone for "year". Bar
#'    hover text includes that day's (or, for "year", that month's averaged) bpm boundaries, since Karvonen-derived
#'    thresholds can drift day to day - if `zone_defs` has no matching row, the boundary text is omitted rather than
#'    showing NA.
#'
#' @param df - tibble with columns `date`, `heart_rate_zone`, `minutes`
#' @param zone_defs - tibble with columns `date`, `heart_rate_zone`, `min_bpm`, `max_bpm`
#' @param granularity - one of "day", "week", "month" - see resolve_plot_granularity()
#' @param date_range_mode - one of "calendar", "lookback", "custom" (only relevant when granularity is "month") -
#'   see calc_year_view_months()
#' @param period_start - Date, the full period's start
#' @param period_end - Date, the full period's uncapped end
#' @param week_start_day - character, day of the week (e.g. "Sunday", "Monday") - only relevant when granularity is
#'   "week"
#' @param full_screen - logical, whether the value box is currently full screen
#' @param axis_font_size - numeric, this plot's resolved axis font size - see resolve_axis_font_size()
#'
#' @return plotly object
build_heart_rate_zones_plot <- function(df, zone_defs, granularity, date_range_mode, period_start, period_end,
                                        week_start_day, full_screen = FALSE, axis_font_size = PLOT_AXIS_FONT_SIZE) {
    df <- df |>
        filter(!(heart_rate_zone %in% HEART_RATE_ZONES_TO_EXCLUDE))
    
    zone_defs <- zone_defs |>
        filter(!(heart_rate_zone %in% HEART_RATE_ZONES_TO_EXCLUDE))
    
    zones <- unique(df$heart_rate_zone)
    
    zone_order <- if (is.null(HEART_RATE_ZONE_ORDER)) {
        sort(zones)
    } else {
        c(HEART_RATE_ZONE_ORDER[HEART_RATE_ZONE_ORDER %in% zones], sort(zones[!(zones %in% HEART_RATE_ZONE_ORDER)]))
    }
    
    full_grid <- expand_grid(
        date            = seq(period_start, min(period_end, local_today()), by = "day"),
        heart_rate_zone = zones
    )
    
    daily_minutes <- full_grid |>
        left_join(df, by = c("date", "heart_rate_zone")) |>
        mutate(minutes = coalesce(minutes, 0)) |>
        left_join(zone_defs, by = c("date", "heart_rate_zone")) |>
        arrange(date)
    
    if (identical(granularity, "month")) {
        monthly_minutes <- daily_minutes |>
            mutate(month = floor_date(date, unit = "month")) |>
            group_by(month, heart_rate_zone) |>
            summarise(minutes = mean(minutes, na.rm = TRUE),
                      min_bpm = round(mean(min_bpm, na.rm = TRUE)),
                      max_bpm = round(mean(max_bpm, na.rm = TRUE)),
                      .groups = "drop")

        full_months_grid <- tibble(month = calc_year_view_months(period_start, period_end, date_range_mode))

        plot_data <- expand_grid(month = full_months_grid$month, heart_rate_zone = zones) |>
            left_join(monthly_minutes, by = c("month", "heart_rate_zone")) |>
            mutate(minutes     = coalesce(minutes, 0),
                   bpm_range   = ifelse((is.na(min_bpm) | is.na(max_bpm)), "",
                                        glue("<br>{min_bpm}-{max_bpm} bpm avg")),
                   hover_text  = glue("{format(month, '%b %Y')}<br>{humanize_label(heart_rate_zone)}: ",
                                      "{round(minutes)} min{bpm_range}")) |>
            arrange(month)

        x_vals     <- match(plot_data$month, full_months_grid$month)
        plot_title <- "Avg Heart Rate Zones per Day"
        bar_width  <- NULL
        x_axis     <- build_year_month_x_axis(full_months_grid, date_range_mode, full_screen, axis_font_size)
    } else if (identical(granularity, "week")) {
        weekly_minutes <- daily_minutes |>
            mutate(week = floor_date(date, unit = "week", week_start = resolve_week_start_day(week_start_day))) |>
            group_by(week, heart_rate_zone) |>
            summarise(minutes = mean(minutes, na.rm = TRUE),
                      min_bpm = round(mean(min_bpm, na.rm = TRUE)),
                      max_bpm = round(mean(max_bpm, na.rm = TRUE)),
                      .groups = "drop")

        weeks_grid <- calc_week_view_weeks(period_start, period_end, week_start_day)

        plot_data <- expand_grid(week = weeks_grid, heart_rate_zone = zones) |>
            left_join(weekly_minutes, by = c("week", "heart_rate_zone")) |>
            mutate(minutes     = coalesce(minutes, 0),
                   bpm_range   = ifelse((is.na(min_bpm) | is.na(max_bpm)), "",
                                        glue("<br>{min_bpm}-{max_bpm} bpm avg")),
                   hover_text  = glue("Week of {format(week, '%b %d, %Y')}<br>{humanize_label(heart_rate_zone)}: ",
                                      "{round(minutes)} min{bpm_range}")) |>
            arrange(week)

        x_vals     <- match(plot_data$week, weeks_grid)
        plot_title <- "Avg Heart Rate Zones per Day"
        bar_width  <- NULL
        x_axis     <- build_week_x_axis(weeks_grid, full_screen, axis_font_size)
    } else {
        plot_data <- daily_minutes |>
            mutate(bpm_range  = ifelse((is.na(min_bpm) | is.na(max_bpm)), "", glue("<br>{min_bpm}-{max_bpm} bpm")),
                   hover_text = glue("{format(date, '%b %d, %Y')}<br>{humanize_label(heart_rate_zone)}: ",
                                     "{round(minutes)} min{bpm_range}"))

        x_vals     <- plot_data$date
        plot_title <- "Heart Rate Zones"
        bar_width  <- BAR_WIDTH_MS_DAY
        x_axis     <- build_daily_x_axis(period_start, period_end, full_screen, axis_font_size)
    }

    chrome <- showcase_chrome(full_screen, plot_title, axis_font_size)

    plot_data <- plot_data |>
        mutate(heart_rate_zone = factor(heart_rate_zone, levels = zone_order))

    plot_ly(
        data   = plot_data,
        x      = x_vals,
        color  = ~heart_rate_zone,
        colors = HEART_RATE_ZONE_COLORS
    ) |>
        add_trace(
            y             = ~minutes,
            type          = "bar",
            width         = bar_width,
            text          = ~hover_text,
            textposition  = "none",
            hovertemplate = "%{text}<extra></extra>"
        ) |>
        layout(
            title      = chrome$title,
            xaxis      = x_axis,
            yaxis      = showcase_yaxis(full_screen, axis_font_size),
            margin     = chrome$margin,
            dragmode   = chrome$dragmode,
            hovermode  = chrome$hovermode,
            barmode    = "stack",
            showlegend = full_screen,
            legend     = list(orientation = "h", xanchor = "center", x = 0.5, y = -0.15, yanchor = "top")
        )
}


#' Build Calories Burned And Eaten Line Plot
#'    Daily calories burned and eaten at "day" granularity, or avg kcal per day by week/month at "week"/"month"
#'    granularity - see resolve_plot_granularity(). Both series go through the same bucketing, so they share the x
#'    axis. Missing days/buckets render as gaps rather than 0: burned's fetcher already returns NA for them (see
#'    get_daily_total_calories()), and eaten has no row for an unlogged day, so it is put on a full daily grid here
#'    to break the line there too. Week/month averages are taken only over days that have a value.
#'
#' @param burned_df - tibble with columns `date` and `total_calories_kcal`
#' @param eaten_df - tibble with columns `date` and `calories_eaten_kcal`, one row per logged day (may be empty)
#' @param granularity - one of "day", "week", "month" - see resolve_plot_granularity()
#' @param date_range_mode - one of "calendar", "lookback", "custom" (only relevant when granularity is "month") -
#'   see calc_year_view_months()
#' @param period_start - Date, the full period's start
#' @param period_end - Date, the full period's uncapped end
#' @param week_start_day - character, day of the week (e.g. "Sunday", "Monday") - only relevant when granularity is
#'   "week"
#' @param full_screen - logical, whether the value box is currently full screen
#' @param axis_font_size - numeric, this plot's resolved axis font size - see resolve_axis_font_size()
#'
#' @return plotly object
build_calories_plot <- function(burned_df, eaten_df, granularity, date_range_mode, period_start, period_end,
                                week_start_day, full_screen = FALSE, axis_font_size = PLOT_AXIS_FONT_SIZE) {
    bucket_calories <- function(df, value_col) {
        bucket_single_series(df, value_col, granularity, date_range_mode, period_start, period_end, week_start_day,
                             full_screen, axis_font_size,
                             month_title = "Avg Calories per Day",
                             week_title  = "Avg Calories per Day",
                             day_title   = "Calories")
    }

    if (identical(granularity, "day")) {
        eaten_df <- tibble(date = seq(period_start, period_end, by = "day")) |>
            left_join(eaten_df, by = "date")
    }

    burned <- bucket_calories(burned_df, "total_calories_kcal")
    eaten  <- bucket_calories(eaten_df, "calories_eaten_kcal")
    chrome <- showcase_chrome(full_screen, burned$plot_title, axis_font_size)

    plot_ly() |>
        add_trace(
            x             = burned$x_vals,
            y             = burned$plot_data$value,
            type          = "scatter",
            mode          = "lines+markers",
            name          = "Burned",
            line          = list(color = PLOT_COLOR_CALORIES_BURNED),
            marker        = list(color = PLOT_COLOR_CALORIES_BURNED, size = 5),
            hovertemplate = "Burned: %{y:,.0f} kcal<extra></extra>"
        ) |>
        add_trace(
            x             = eaten$x_vals,
            y             = eaten$plot_data$value,
            type          = "scatter",
            mode          = "lines+markers",
            name          = "Eaten",
            line          = list(color = PLOT_COLOR_CALORIES_EATEN),
            marker        = list(color = PLOT_COLOR_CALORIES_EATEN, size = 5),
            hovertemplate = "Eaten: %{y:,.0f} kcal<extra></extra>"
        ) |>
        layout(
            title      = chrome$title,
            xaxis      = burned$x_axis,
            yaxis      = showcase_yaxis(full_screen, axis_font_size),
            margin     = chrome$margin,
            dragmode   = chrome$dragmode,
            hovermode  = chrome$hovermode,
            showlegend = full_screen,
            legend     = list(orientation = "h", xanchor = "center", x = 0.5, y = -0.15, yanchor = "top")
        )
}


#' Build Sleep Stages Stacked Bar Plot
#'    Daily hours per sleep stage, stacked, for "week"/"month"/"custom", or monthly averages per stage for "year".
#'    AWAKE is excluded from the stack (this is a time-asleep breakdown, not a time-in-bed one). A night with no
#'    recorded session is left as a gap rather than 0 - unlike heart rate zones (where 0 minutes in a zone is a real
#'    reading), no session isn't "0 hours asleep," so unlike build_heart_rate_zones_plot() there's no
#'    full-day-grid/coalesce(0) fill here - only dates that actually have a session appear, and year-view monthly
#'    averages are taken only over the nights that have data that month. Rows with no stage breakdown (`sleep_stage`
#'    is NA - e.g. "classic"-type sleep with no stages) are excluded here since there's nothing to stack, but still
#'    count toward build_sleep_summary()'s total-sleep average.
#'
#'    Unified hover (full screen only, like build_exercise_plot()) shows every stage's hours at that x position plus
#'    an invisible "Total" trace for total sleep (`minutes_asleep`, not the sum of displayed stages - those two only
#'    coincide when no RESTLESS time is present, since RESTLESS is excluded from `minutes_asleep` but would still be
#'    stacked here alongside LIGHT/REM/DEEP/ASLEEP).
#'
#' @param df - tibble with columns `date`, `start_time_utc`, `sleep_stage`, `stage_minutes`, `minutes_asleep`
#' @param granularity - one of "day", "week", "month" - see resolve_plot_granularity()
#' @param date_range_mode - one of "calendar", "lookback", "custom" (only relevant when granularity is "month") -
#'   see calc_year_view_months()
#' @param period_start - Date, the full period's start
#' @param period_end - Date, the full period's uncapped end
#' @param week_start_day - character, day of the week (e.g. "Sunday", "Monday") - only relevant when granularity is
#'   "week"
#' @param full_screen - logical, whether the value box is currently full screen
#' @param axis_font_size - numeric, this plot's resolved axis font size - see resolve_axis_font_size()
#'
#' @return plotly object
build_sleep_plot <- function(df, granularity, date_range_mode, period_start, period_end, week_start_day,
                             full_screen = FALSE, axis_font_size = PLOT_AXIS_FONT_SIZE) {
    daily_hours <- df |>
        filter(!is.na(sleep_stage) & (sleep_stage != "AWAKE")) |>
        group_by(date, sleep_stage) |>
        summarise(hours = sum(stage_minutes, na.rm = TRUE) / 60, .groups = "drop")

    # One row per session - stage rows would otherwise repeat minutes_asleep and overcount the daily total.
    daily_total <- df |>
        distinct(start_time_utc, .keep_all = TRUE) |>
        group_by(date) |>
        summarise(total_hours = sum(minutes_asleep, na.rm = TRUE) / 60, .groups = "drop")

    stages <- unique(daily_hours$sleep_stage)

    stage_order <- if (is.null(SLEEP_STAGE_ORDER)) {
        sort(stages)
    } else {
        c(SLEEP_STAGE_ORDER[SLEEP_STAGE_ORDER %in% stages], sort(stages[!(stages %in% SLEEP_STAGE_ORDER)]))
    }
    stages <- stage_order

    if (identical(granularity, "month")) {
        plot_data <- daily_hours |>
            mutate(month = floor_date(date, unit = "month")) |>
            group_by(month, sleep_stage) |>
            summarise(hours = mean(hours, na.rm = TRUE), .groups = "drop") |>
            arrange(month)

        total_data <- daily_total |>
            mutate(month = floor_date(date, unit = "month")) |>
            group_by(month) |>
            summarise(total_hours = mean(total_hours, na.rm = TRUE), .groups = "drop") |>
            arrange(month)

        full_months_grid <- tibble(month = calc_year_view_months(period_start, period_end, date_range_mode))

        x_vals     <- match(plot_data$month, full_months_grid$month)
        total_x    <- match(total_data$month, full_months_grid$month)
        plot_title <- "Avg Sleep Stages per Day"
        bar_width  <- NULL
        x_axis     <- build_year_month_x_axis(full_months_grid, date_range_mode, full_screen, axis_font_size)
    } else if (identical(granularity, "week")) {
        week_start <- resolve_week_start_day(week_start_day)

        plot_data <- daily_hours |>
            mutate(week = floor_date(date, unit = "week", week_start = week_start)) |>
            group_by(week, sleep_stage) |>
            summarise(hours = mean(hours, na.rm = TRUE), .groups = "drop") |>
            arrange(week)

        total_data <- daily_total |>
            mutate(week = floor_date(date, unit = "week", week_start = week_start)) |>
            group_by(week) |>
            summarise(total_hours = mean(total_hours, na.rm = TRUE), .groups = "drop") |>
            arrange(week)

        weeks_grid <- calc_week_view_weeks(period_start, period_end, week_start_day)

        x_vals     <- match(plot_data$week, weeks_grid)
        total_x    <- match(total_data$week, weeks_grid)
        plot_title <- "Avg Sleep Stages per Day"
        bar_width  <- NULL
        x_axis     <- build_week_x_axis(weeks_grid, full_screen, axis_font_size)
    } else {
        plot_data  <- daily_hours |> arrange(date)
        total_data <- daily_total |> arrange(date)

        x_vals     <- plot_data$date
        total_x    <- total_data$date
        plot_title <- "Sleep Stages"
        bar_width  <- BAR_WIDTH_MS_DAY
        x_axis     <- build_daily_x_axis(period_start, period_end, full_screen, axis_font_size)
    }

    chrome    <- showcase_chrome(full_screen, plot_title, axis_font_size)
    hovermode <- if (full_screen) "x unified" else FALSE

    stage_labels <- humanize_label(stages)
    plot_data$x_val <- x_vals

    base_plot <- plot_ly() |>
        add_trace(
            data          = total_data,
            x             = total_x,
            y             = ~total_hours,
            type          = "scatter",
            mode          = "markers",
            marker        = list(opacity = 0),
            name          = "Total",
            showlegend    = FALSE,
            hovertemplate = "Total sleep: %{y:.1f} h<extra></extra>"
        )

    # One explicit add_trace() per stage, with its color set directly via marker$color - see build_exercise_plot()'s
    # comment on why the color/colors aesthetic isn't used here.
    stacked_plot <- reduce(seq_along(stages), function(acc, i) {
        stage_label <- stage_labels[i]
        stage_data  <- plot_data |> filter(sleep_stage == stages[i])

        acc |>
            add_trace(
                data          = stage_data,
                x             = ~x_val,
                y             = ~hours,
                type          = "bar",
                name          = stage_label,
                marker        = list(color = SLEEP_STAGE_COLORS[[stages[i]]]),
                width         = bar_width,
                hovertemplate = glue("{stage_label}: %{{y:.1f}} h<extra></extra>")
            )
    }, .init = base_plot)

    stacked_plot |>
        layout(
            title      = chrome$title,
            xaxis      = x_axis,
            yaxis      = showcase_yaxis(full_screen, axis_font_size, y_axis_title = "Hours"),
            margin     = chrome$margin,
            dragmode   = chrome$dragmode,
            hovermode  = hovermode,
            barmode    = "stack",
            showlegend = full_screen,
            legend     = list(orientation = "h", xanchor = "center", x = 0.5, y = -0.15, yanchor = "top")
        )
}


#' Build Time In Heart Rate Zones Summary Lines
#'    One line per zone present in `df` (after excluding HEART_RATE_ZONES_TO_EXCLUDE), showing average time per day over the
#'    range, ordered per HEART_RATE_ZONE_ORDER.
#'
#' @param df - tibble with columns `heart_rate_zone` and `minutes`
#' @param start_date - Date, inclusive start of the range
#' @param end_date - Date, inclusive end of the range
#'
#' @return character vector - one formatted line per zone
build_hr_zone_summary_lines <- function(df, start_date, end_date) {
    zone_totals <- df |>
        filter(!(heart_rate_zone %in% HEART_RATE_ZONES_TO_EXCLUDE)) |>
        group_by(heart_rate_zone) |>
        summarise(total_minutes = sum(minutes, na.rm = TRUE), .groups = "drop")
    
    if (is.null(HEART_RATE_ZONE_ORDER)) {
        zone_totals <- zone_totals |>
            arrange(desc(total_minutes))
    } else {
        ordered_zones   <- HEART_RATE_ZONE_ORDER[HEART_RATE_ZONE_ORDER %in% zone_totals$heart_rate_zone]
        unordered_zones <- zone_totals |>
            filter(!(heart_rate_zone %in% ordered_zones)) |>
            arrange(desc(total_minutes)) |>
            pull(heart_rate_zone)
        
        zone_totals <- zone_totals |>
            mutate(heart_rate_zone = factor(heart_rate_zone, levels = c(ordered_zones, unordered_zones))) |>
            arrange(heart_rate_zone) |>
            mutate(heart_rate_zone = as.character(heart_rate_zone))
    }
    
    days_in_range   <- as.integer(end_date - start_date) + 1
    display_minutes <- (zone_totals$total_minutes / days_in_range)
    
    hours   <- display_minutes %/% 60
    minutes <- round(display_minutes %% 60)
    
    zone_label <- humanize_label(zone_totals$heart_rate_zone)
    
    duration_label <- ifelse(
        hours > 0,
        glue("{hours} h {minutes} m"),
        glue("{minutes} m")
    )

    zone_label[1] <- glue('<span class="valuebox-subtext-lg">{zone_label[1]}</span>')

    as.character(glue("{duration_label} {zone_label}"))
}


#' Build Sleep Summary Values
#'    Headline is average total sleep per night, counting only nights with a recorded session - a night with no
#'    session isn't a 0-minute night, the same reasoning get_daily_total_calories() documents for not coalescing
#'    missing days to 0. The "avg deep sleep" body line is omitted entirely (not shown as 0) if no DEEP-stage data
#'    exists anywhere in range, since "classic"-type sleep (e.g. some Fitbit devices) has no stage breakdown at all -
#'    matching build_hr_zone_summary_lines()'s "one line per thing actually present" pattern rather than assuming a
#'    fixed line count. Sleep efficiency doesn't depend on stage granularity, so its line is always shown as long as
#'    any session exists.
#'
#' @param df - tibble of sleep sessions with columns `date`, `start_time_utc`, `sleep_stage`, `stage_minutes`,
#'   `minutes_asleep`, `minutes_in_sleep_period`
#'
#' @return list with `avg_total_sleep` (character, the headline figure) and `body_lines` (character vector, 1-2
#'   lines)
build_sleep_summary <- function(df) {
    format_duration <- function(total_minutes) {
        hours   <- total_minutes %/% 60
        minutes <- round(total_minutes %% 60)
        if (hours > 0) glue("{hours} h {minutes} m") else glue("{minutes} m")
    }

    # One row per session - stage rows would otherwise repeat minutes_asleep/minutes_in_sleep_period and overcount.
    sessions <- df |>
        distinct(start_time_utc, .keep_all = TRUE)

    daily_asleep <- sessions |>
        group_by(date) |>
        summarise(total_minutes = sum(minutes_asleep, na.rm = TRUE), .groups = "drop")
    avg_total_sleep <- as.character(format_duration(mean(daily_asleep$total_minutes, na.rm = TRUE)))

    body_lines <- character(0)

    daily_deep <- df |>
        filter(sleep_stage == "DEEP") |>
        group_by(date) |>
        summarise(total_minutes = sum(stage_minutes, na.rm = TRUE), .groups = "drop")
    if (NROW(daily_deep) > 0) {
        avg_deep    <- format_duration(mean(daily_deep$total_minutes, na.rm = TRUE))
        body_lines  <- c(body_lines, glue("{avg_deep} avg deep sleep"))
    }

    avg_efficiency <- mean(sessions$minutes_asleep / sessions$minutes_in_sleep_period, na.rm = TRUE)
    if (!is.nan(avg_efficiency)) {
        body_lines <- c(body_lines, glue("{round(avg_efficiency * 100)}% avg sleep efficiency"))
    }

    list(avg_total_sleep = avg_total_sleep, body_lines = as.character(body_lines))
}


#' Build Exercise Summary Table
#'    Aggregates exercise sessions by exercise type. `days` counts distinct dates, not sessions.
#'
#' @param df - tibble of exercise sessions with columns `date`, `exercise_type`, `active_duration_min`, `steps`,
#'   `avg_heart_rate_bpm`
#'
#' @return reactable htmlwidget
build_exercise_table <- function(df) {
    summary_data <- df |>
        group_by(exercise_type) |>
        summarise(
            days           = n_distinct(date),
            total_minutes  = sum(active_duration_min, na.rm = TRUE),
            total_steps    = sum(steps, na.rm = TRUE),
            avg_heart_rate = mean(avg_heart_rate_bpm, na.rm = TRUE),
            .groups = "drop"
        ) |>
        mutate(avg_minutes_per_active_day = (total_minutes / days)) |>
        arrange(desc(total_minutes)) |>
        mutate(exercise_type = str_to_title(exercise_type))
    
    reactable(
        summary_data,
        columns = list(
            exercise_type              = colDef(name = "Exercise Type"),
            days                       = colDef(name = "Days"),
            total_minutes              = colDef(name = "Total Minutes",      format = colFormat(digits = 0)),
            avg_minutes_per_active_day = colDef(name = "Avg Min/Active Day", format = colFormat(digits = 1)),
            total_steps                = colDef(name = "Total Steps",        format = colFormat(separators = TRUE)),
            avg_heart_rate             = colDef(name = "Avg HR (bpm)",       format = colFormat(digits = 0))
        ),
        defaultSorted    = "total_minutes",
        defaultSortOrder = "desc",
        striped          = TRUE,
        highlight        = TRUE,
        compact          = TRUE,
        pagination       = FALSE
    )
}


#' Calculate Distinct Exercise Days For An Exercise Type Group
#'
#' @param df - tibble of exercise sessions with columns `date` and `exercise_type`
#' @param types - character vector of exercise_type values to include
#'
#' @return integer - count of distinct exercise days
calc_matching_days <- function(df, types) {
    df |>
        filter(exercise_type %in% types) |>
        distinct(date) |>
        NROW()
}


#' Calculate Average Days Per Week For An Exercise Type Group
#'
#' @param df - tibble of exercise sessions with columns `date` and `exercise_type`
#' @param types - character vector of exercise_type values to include
#' @param start_date - Date, inclusive start of the range
#' @param end_date - Date, inclusive end of the range
#'
#' @return numeric - average distinct exercise days per 7-day week
calc_avg_days_per_week <- function(df, types, start_date, end_date) {
    matching_days  <- calc_matching_days(df, types)
    days_in_range  <- as.integer(end_date - start_date) + 1
    weeks_in_range <- (days_in_range / 7)
    
    (matching_days / weeks_in_range)
}


#' Calculate Average Active Days Per Week (Any Exercise Type)
#'
#' @param df - tibble of exercise sessions with column `date`
#' @param start_date - Date, inclusive start of the range
#' @param end_date - Date, inclusive end of the range
#'
#' @return numeric - average distinct exercise days per 7-day week, across any exercise type
calc_avg_active_days_per_week <- function(df, start_date, end_date) {
    active_days    <- n_distinct(df$date)
    days_in_range  <- as.integer(end_date - start_date) + 1
    weeks_in_range <- (days_in_range / 7)
    
    (active_days / weeks_in_range)
}


#' Build Activity Summary Values
#'    Active-days rate across any exercise type, plus one line per EXERCISE_TYPE_GROUPS entry. For "week", these are
#'    that week's raw day counts rather than averages. For other time frames, rates are averaged per 7-day week and
#'    shown to 1 decimal place.
#'
#' @param df - tibble of exercise sessions with columns `date` and `exercise_type`
#' @param start_date - Date, inclusive start of the range
#' @param end_date - Date, inclusive end of the range
#' @param time_frame - one of "week", "month", "year", "custom"
#'
#' @return list with `active_days` (character, the headline figure) and `group_lines` (character vector, one line
#'   per EXERCISE_TYPE_GROUPS entry)
build_activity_summary <- function(df, start_date, end_date, time_frame) {
    if (identical(time_frame, "week")) {
        active_days  <- as.character(n_distinct(df$date))
        group_counts <- map_int(EXERCISE_TYPE_GROUPS, ~ calc_matching_days(df, .x))
        group_lines  <- glue("{group_counts} {names(EXERCISE_TYPE_GROUPS)}")
    } else {
        active_days <- sprintf("%.1f", calc_avg_active_days_per_week(df, start_date, end_date))
        group_rates <- map_dbl(EXERCISE_TYPE_GROUPS, ~ calc_avg_days_per_week(df, .x, start_date, end_date))
        group_lines <- glue("{sprintf('%.1f', group_rates)} {names(EXERCISE_TYPE_GROUPS)}")
    }
    
    list(active_days = active_days, group_lines = as.character(group_lines))
}


#' Build Exercise Duration By Exercise Type Bar Plot
#'    Segments are unmerged - "YOGA" and "STRETCHING" each get their own segment even though EXERCISE_TYPE_GROUPS
#'    combines them for the value box summary lines. Includes a reference line at exercise_goal minutes/day, omitted
#'    if exercise_goal is NULL or NA.
#'
#' @param df - tibble of exercise sessions with columns `date`, `exercise_type`, `active_duration_min`
#' @param start_date - Date, inclusive start of the selected range
#' @param end_date - Date, inclusive end of the selected range, capped at today
#' @param period_end - Date, the full period's uncapped end
#' @param granularity - one of "day", "week", "month" - see resolve_plot_granularity()
#' @param date_range_mode - one of "calendar", "lookback", "custom" (only relevant when granularity is "month") -
#'   see calc_year_view_months()
#' @param week_start_day - character, day of the week (e.g. "Sunday", "Monday") - only relevant when granularity is
#'   "week"
#' @param exercise_goal - numeric or NULL, daily exercise minutes goal for the reference line
#' @param full_screen - logical, whether the value box is currently full screen
#' @param axis_font_size - numeric, this plot's resolved axis font size - see resolve_axis_font_size()
#'
#' @return plotly object
build_exercise_plot <- function(df, start_date, end_date, period_end, granularity, date_range_mode, week_start_day,
                                exercise_goal, full_screen = FALSE, axis_font_size = PLOT_AXIS_FONT_SIZE) {
    daily_minutes <- df |>
        group_by(date, exercise_type) |>
        summarise(minutes = sum(active_duration_min, na.rm = TRUE), .groups = "drop")

    known_type_order <- unlist(EXERCISE_TYPE_GROUPS, use.names = FALSE)
    types_in_data     <- unique(daily_minutes$exercise_type)
    ordered_known     <- known_type_order[known_type_order %in% types_in_data]
    ordered_other     <- sort(types_in_data[!(types_in_data %in% known_type_order)])
    types_present     <- c(ordered_known, ordered_other)

    if (identical(granularity, "month")) {
        full_year_grid <- expand_grid(date = seq(start_date, end_date, by = "day"), exercise_type = types_present)
        
        daily_filled <- full_year_grid |>
            left_join(daily_minutes, by = c("date", "exercise_type")) |>
            mutate(minutes = coalesce(minutes, 0))
        
        monthly_minutes <- daily_filled |>
            mutate(month = floor_date(date, unit = "month")) |>
            group_by(month, exercise_type) |>
            summarise(minutes = mean(minutes, na.rm = TRUE), .groups = "drop")
        
        full_months_grid <- tibble(month = calc_year_view_months(start_date, period_end, date_range_mode))

        # A month absent from monthly_minutes hasn't happened yet (daily_filled only spans start_date..end_date,
        # the real elapsed range) - left as NA, matching every other showcase plot's treatment of a future/no-data
        # period, rather than coalescing to a misleading 0 minutes of activity.
        plot_data <- expand_grid(month = full_months_grid$month, exercise_type = types_present) |>
            left_join(monthly_minutes, by = c("month", "exercise_type")) |>
            arrange(month)

        x_vals     <- match(plot_data$month, full_months_grid$month)
        plot_title <- "Avg Exercise Minutes per Day"
        bar_width  <- NULL
        x_axis     <- build_year_month_x_axis(full_months_grid, date_range_mode, full_screen, axis_font_size)

        total_data <- plot_data |>
            group_by(month) |>
            summarise(total_minutes = if (all(is.na(minutes))) NA_real_ else sum(minutes, na.rm = TRUE),
                      .groups = "drop") |>
            arrange(month)
        total_x <- match(total_data$month, full_months_grid$month)
    } else if (identical(granularity, "week")) {
        full_range_grid <- expand_grid(date = seq(start_date, end_date, by = "day"), exercise_type = types_present)

        daily_filled <- full_range_grid |>
            left_join(daily_minutes, by = c("date", "exercise_type")) |>
            mutate(minutes = coalesce(minutes, 0))

        weekly_minutes <- daily_filled |>
            mutate(week = floor_date(date, unit = "week", week_start = resolve_week_start_day(week_start_day))) |>
            group_by(week, exercise_type) |>
            summarise(minutes = mean(minutes, na.rm = TRUE), .groups = "drop")

        weeks_grid <- calc_week_view_weeks(start_date, period_end, week_start_day)

        # A week absent from weekly_minutes hasn't happened yet - see the "year" branch's identical comment above.
        plot_data <- expand_grid(week = weeks_grid, exercise_type = types_present) |>
            left_join(weekly_minutes, by = c("week", "exercise_type")) |>
            arrange(week)

        x_vals     <- match(plot_data$week, weeks_grid)
        plot_title <- "Avg Exercise Minutes per Day"
        bar_width  <- NULL
        x_axis     <- build_week_x_axis(weeks_grid, full_screen, axis_font_size)

        total_data <- plot_data |>
            group_by(week) |>
            summarise(total_minutes = if (all(is.na(minutes))) NA_real_ else sum(minutes, na.rm = TRUE),
                      .groups = "drop") |>
            arrange(week)
        total_x <- match(total_data$week, weeks_grid)
    } else {
        full_days_grid <- tibble(date = seq(start_date, end_date, by = "day"))

        plot_data <- expand_grid(date = full_days_grid$date, exercise_type = types_present) |>
            left_join(daily_minutes, by = c("date", "exercise_type")) |>
            mutate(minutes = coalesce(minutes, 0)) |>
            arrange(date)

        x_vals     <- plot_data$date
        plot_title <- "Exercise Minutes"
        bar_width  <- BAR_WIDTH_MS_DAY
        x_axis     <- build_daily_x_axis(start_date, period_end, full_screen, axis_font_size)

        total_data <- plot_data |>
            group_by(date) |>
            summarise(total_minutes = sum(minutes, na.rm = TRUE), .groups = "drop") |>
            arrange(date)
        total_x <- total_data$date
    }
    
    chrome    <- showcase_chrome(full_screen, plot_title, axis_font_size)
    hovermode <- if (full_screen) "x unified" else FALSE
    
    type_labels  <- humanize_label(types_present)
    colors_named <- setNames(
        rep_len(EXERCISE_TYPE_COLORS, length(types_present)),
        type_labels
    )
    
    plot_data$x_val <- x_vals
    
    goal_shapes <- if (!is.null(exercise_goal) && !is.na(exercise_goal)) {
        list(
            list(
                type = "line",
                xref = "paper",
                x0   = 0,
                x1   = 1,
                yref = "y",
                y0   = exercise_goal,
                y1   = exercise_goal,
                line = list(color = PLOT_COLOR_EXERCISE_GOAL, width = 1)
            )
        )
    } else {
        list()
    }
    
    base_plot <- plot_ly() |>
        add_trace(
            data          = total_data,
            x             = total_x,
            y             = ~total_minutes,
            type          = "scatter",
            mode          = "markers",
            marker        = list(opacity = 0),
            name          = "Total",
            showlegend    = FALSE,
            hovertemplate = "Total: %{y:.0f} min<extra></extra>"
        )
    
    # One explicit add_trace() per exercise type, with its color set directly via marker$color, rather than a single
    # trace using the color/colors aesthetic - R's plotly package doesn't reliably honor a named discrete color
    # vector there and silently falls back to its own default qualitative palette instead.
    stacked_plot <- reduce(seq_along(types_present), function(acc, i) {
        type_label <- type_labels[i]
        type_data  <- plot_data |> filter(exercise_type == types_present[i])
        
        acc |>
            add_trace(
                data          = type_data,
                x             = ~x_val,
                y             = ~minutes,
                type          = "bar",
                name          = type_label,
                marker        = list(color = colors_named[[type_label]]),
                width         = bar_width,
                hovertemplate = glue("{type_label}: %{{y:.0f}} min<extra></extra>")
            )
    }, .init = base_plot)
    
    stacked_plot |>
        layout(
            title      = chrome$title,
            xaxis      = x_axis,
            yaxis      = showcase_yaxis(full_screen, axis_font_size),
            margin     = chrome$margin,
            dragmode   = chrome$dragmode,
            hovermode  = hovermode,
            barmode    = "stack",
            showlegend = full_screen,
            legend     = list(orientation = "h", xanchor = "center", x = 0.5, y = -0.15, yanchor = "top"),
            shapes     = goal_shapes
        )
}
