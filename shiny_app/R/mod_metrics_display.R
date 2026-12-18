library(shiny)
library(bslib)
library(dplyr)
library(lubridate)
library(glue)
library(purrr)
library(plotly)
library(reactable)
library(later)
library(cookies)

# Pure calc_*()/build_*()/format_*() helpers and display constants (EXERCISE_TYPE_GROUPS, HEART_RATE_ZONE_ORDER,
# HEART_RATE_ZONES_TO_EXCLUDE, PLOT_AXIS_FONT_SIZE, SHOWCASE_MARGIN_*, DATE_RANGE_MODES) live in R/metrics_helpers.R.

# Allowed values for the `time_frame` module parameter.
METRICS_TIME_FRAMES <- c("week", "month", "year", "custom")

# Default lookback window for the "custom" time frame's date range picker, used until a range is picked and saved in
# the CUSTOM_RANGE_COOKIE cookie.
CUSTOM_DEFAULT_MONTHS_BACK <- 3
CUSTOM_RANGE_COOKIE        <- "custom_range"

# How far before the selected period's start the weight fetch stage reaches back, so the value box can fall back to
# the most recently logged weight when the period itself has no reading - weight might be logged sporadically, so a
# period can easily have zero rows on its own.
WEIGHT_LOOKBACK_PAD_DAYS <- 730

NAV_BUTTON_STYLE <- "padding: 2px 8px; margin-left: 6px;"

# Order metrics are fetched in - see "Progressive loading" section below. Built inside moduleServer() (as
# `load_stages`, not a top-level constant) rather than here, since each stage's closure captures this instance's
# `cache_session` parameter.


#' Load The Custom Tab's Date Range
#'    The range last picked in the Custom tab, restored from its cookie, or the default range if the cookie is
#'    missing or invalid. Isolated so a caller's renderUI() doesn't re-render every time any cookie changes.
#'
#' @return Date vector of length 2 (start, end), local dates
load_custom_range <- function() {
    saved_range <- parse_custom_range_cookie(isolate(get_cookie(CUSTOM_RANGE_COOKIE)))
    saved_range %||% c((local_today() %m-% months(CUSTOM_DEFAULT_MONTHS_BACK)), local_today())
}


#' Metrics Display Module - UI
#'    Nav controls (prev/next/today) are shown for both "calendar" and "lookback" date_range_mode - in either mode
#'    they page by shift_period(), so lookback mode pages a trailing window back/forward through history rather than
#'    only ever showing the window ending today. Only "custom" swaps them for its own date range picker.
#'
#' @param id - the module namespace id
#' @param time_frame - one of "week", "month", "year", "custom"
#'
#' @return shiny.tag.list
metrics_display_ui <- function(id, time_frame) {
    ns <- NS(id)
    
    range_controls <- if (identical(time_frame, "custom")) {
        custom_range <- load_custom_range()
        dateRangeInput(
            ns("custom_range"),
            label = NULL,
            start = custom_range[1],
            end   = custom_range[2]
        )
    } else {
        div(style = "text-align: right; white-space: nowrap;",
            actionButton(ns("nav_prev"),  label = NULL, icon = icon("chevron-left"),  style = NAV_BUTTON_STYLE),
            actionButton(ns("nav_next"),  label = NULL, icon = icon("chevron-right"), style = NAV_BUTTON_STYLE),
            actionButton(ns("nav_today"), label = NULL, icon = icon("calendar-day"),   style = NAV_BUTTON_STYLE)
        )
    }
    
    tagList(
        div(style = "display: flex; align-items: center; justify-content: space-between; flex-wrap: nowrap; margin: 0.4em 0;",
            uiOutput(ns("date_range")),
            range_controls
        ),
        layout_column_wrap(
            width         = "350px",
            heights_equal = "row",
            uiOutput(ns("steps")),
            uiOutput(ns("exercise")),
            uiOutput(ns("activity")),
            uiOutput(ns("resting_heart_rate")),
            uiOutput(ns("heart_rate_zones")),
            uiOutput(ns("calories_burned")),
            uiOutput(ns("sleep")),
            uiOutput(ns("weight"))
        ),
        tags$h5("Exercise by Type", style = "margin-top: 1em;"),
        reactableOutput(ns("exercise_table"))
    )
}


#' Metrics Display Module - Server
#'    Metrics are fetched one at a time (see "Progressive loading" section) so value boxes render as their own data
#'    arrives instead of every box staying in a spinner until the slowest metric returns. Fetching only runs while
#'    this instance's tab is the active one.
#'
#' @param id - the module namespace id
#' @param time_frame - one of "week", "month", "year", "custom"
#' @param access_token - reactive expression returning the Google Health API OAuth2 access token (character)
#' @param active_tab - reactive expression returning the currently selected tab's time_frame value (character)
#' @param date_range_mode - reactive expression returning "calendar" or "lookback" (character), app-wide setting;
#'   ignored for the "custom" time frame, whose range always comes from its own date picker
#' @param week_start_day - reactive expression returning the app-wide week start day setting (character, e.g.
#'   "Sunday", "Monday"); only relevant when time_frame is "week" and date_range_mode is "calendar"
#' @param steps_goal - reactive expression returning the app-wide daily steps goal (numeric or NULL)
#' @param exercise_goal - reactive expression returning the app-wide daily exercise minutes goal (numeric or NULL)
#' @param weight_goal - reactive expression returning the app-wide target weight in lbs (numeric or NULL)
#' @param cache_session - environment from new_cache_session(), created once in app.R and shared by reference across
#'   all four metrics_display_server() instances for one session
#'
#' @return NULL
metrics_display_server <- function(id, time_frame, access_token, active_tab, date_range_mode, week_start_day,
                                    steps_goal, exercise_goal, weight_goal, cache_session) {
    stopifnot(time_frame %in% METRICS_TIME_FRAMES)

    moduleServer(id, function(input, output, session) {

        # ---- State variables ----
        # The *_result fields hold each stage's fetched list(ok, data, ...) once it's run - see "Progressive loading"
        # below.
        internal <- reactiveValues(
            end_date                = local_today(),
            start_date              = NULL,
            load_stage              = 1,  # index into load_stages
            steps_result            = NULL,
            exercise_result         = NULL,
            resting_hr_result       = NULL,
            heart_rate_zones_result = NULL,
            calories_burned_result  = NULL,
            sleep_result            = NULL,
            weight_result           = NULL
        )

        #' Fetch A Metric Through The Cache
        #'
        #' @param metric_name - character, a name in CACHE_METRICS
        #' @param access_token - character, Google Health API OAuth2 access token
        #' @param start_date - Date, inclusive
        #' @param end_date - Date, inclusive
        #'
        #' @return tibble - see get_cached_metric()
        fetch_cached <- function(metric_name, access_token, start_date, end_date) {
            get_cached_metric(metric_name, cache_session, access_token, start_date, end_date)
        }

        # See the top-of-file note on why this is built here. Order controls fetch order - see "Progressive loading"
        # below. Each entry pairs the internal$*_result field it fills with the fetch to run
        # for it; the progressive-loading observer and reset_load_stage() both iterate this list by name rather than
        # hardcoding a stage-by-stage dispatch, so adding a metric is one new entry here. exercise, activity, and
        # exercise_table all key off exercise_data() so they render together with the exercise stage.
        load_stages <- list(
            list(field = "steps_result", fetch = function(access_token, start_date, end_date) {
                list(data = fetch_cached("steps", access_token, start_date, end_date))
            }),
            list(field = "exercise_result", fetch = function(access_token, start_date, end_date) {
                list(data = fetch_cached("exercise", access_token, start_date, end_date))
            }),
            list(field = "resting_hr_result", fetch = function(access_token, start_date, end_date) {
                list(data = fetch_cached("resting_heart_rate", access_token, start_date, end_date))
            }),
            # Zone minutes and zone bpm definitions render together in one box, so they share a stage/fetch rather
            # than forcing an extra round trip.
            list(field = "heart_rate_zones_result", fetch = function(access_token, start_date, end_date) {
                list(data      = fetch_cached("time_in_heart_rate_zones", access_token, start_date, end_date),
                     zone_defs = fetch_cached("heart_rate_zone_definitions", access_token, start_date, end_date))
            }),
            # Calories eaten comes from the food-log app's own table, not the cache, and never fails the stage - see
            # get_daily_calories_eaten_or_empty().
            list(field = "calories_burned_result", fetch = function(access_token, start_date, end_date) {
                list(data  = fetch_cached("total_calories", access_token, start_date, end_date),
                     eaten = get_daily_calories_eaten_or_empty(start_date, end_date))
            }),
            list(field = "sleep_result", fetch = function(access_token, start_date, end_date) {
                list(data = fetch_cached("sleep_sessions", access_token, start_date, end_date))
            }),
            # Padded lookback for the fallback value - see WEIGHT_LOOKBACK_PAD_DAYS.
            list(field = "weight_result", fetch = function(access_token, start_date, end_date) {
                list(data = fetch_cached("weight", access_token, start_date - days(WEIGHT_LOOKBACK_PAD_DAYS),
                                         end_date))
            })
        )

        #' Warn Once Per Session When The Cache Is Unavailable
        #'    The fetch itself falls back to Google (see get_cached_metric()), so data still loads.
        #'
        #' @return NULL
        notify_cache_failure <- function() {
            cache_failed <- !is.null(cache_session$failure_message)

            if (cache_failed && !cache_session$alert_shown) {
                cache_session$alert_shown <- TRUE
                message(glue("[cache] {cache_session$failure_message}"))
                showNotification("The data cache is unavailable; loading directly from Google Health (slower).",
                                 type = "warning", duration = NULL)
            }

            NULL
        }

        #' Reset Progressive Load State
        #'    Called whenever the selected date range changes.
        #'
        #' @return NULL
        reset_load_stage <- function() {
            internal$load_stage <- 1
            for (stage_def in load_stages) {
                internal[[stage_def$field]] <- NULL
            }

            NULL
        }

        #' Resolve A Plot's Axis Font Size From Its Own Rendered Width
        #'    Reads the given plot output's live width from Shiny's built-in clientData (populated for any bound
        #'    output, including plotlyOutput) rather than raw window width, since a plot's tick labels/title are only
        #'    visible at all when its value box is full screen - that output's own container width is exactly how
        #'    much room it actually has.
        #'
        #' @param output_id - character, the plot output's unnamespaced id, e.g. "steps_plot"
        #'
        #' @return numeric - see resolve_axis_font_size()
        plot_axis_font_size <- function(output_id) {
            resolve_axis_font_size(session$clientData[[paste0("output_", output_id, "_width")]])
        }

        # Starts from the same saved-or-default range metrics_display_ui() rendered the picker with, so the first
        # fetch already uses the restored range.
        observeEvent(TRUE, {
            if (identical(time_frame, "custom")) {
                custom_range        <- load_custom_range()
                internal$start_date <- custom_range[1]
                internal$end_date   <- custom_range[2]
            }
        }, once = TRUE)
        
        if (identical(time_frame, "custom")) {
            # The picker reports its initial (already applied) range too, and again whenever the page content is
            # re-rendered - only an actual change resets the load and is saved.
            observeEvent(input$custom_range, {
                req(input$custom_range)
                req(!anyNA(input$custom_range))

                new_start_date <- input$custom_range[1]
                new_end_date   <- input$custom_range[2]
                range_changed  <- !isTRUE(new_start_date == internal$start_date) ||
                    !isTRUE(new_end_date == internal$end_date)
                req(range_changed)

                internal$start_date <- new_start_date
                internal$end_date   <- new_end_date
                reset_load_stage()

                if (new_start_date <= new_end_date) {
                    set_cookie(CUSTOM_RANGE_COOKIE, format_custom_range_cookie(new_start_date, new_end_date),
                               expiration = 365)
                }

                NULL
            })
        } else {
            # Switching between calendar/lookback mode (or first load) resets to today's range in the new mode -
            # calc_start_date() itself branches on date_range_mode(), so no mode check is needed here.
            observeEvent(date_range_mode(), {
                internal$end_date   <- local_today()
                internal$start_date <- calc_start_date(internal$end_date, time_frame, date_range_mode(), week_start_day())
                reset_load_stage()
            })

            # week_start_day only affects "week"'s calendar-mode boundary (see calc_start_date()), so only the
            # "week" module needs to react to it.
            if (identical(time_frame, "week")) {
                observeEvent(week_start_day(), {
                    internal$end_date   <- local_today()
                    internal$start_date <- calc_start_date(internal$end_date, time_frame, date_range_mode(), week_start_day())
                    reset_load_stage()
                })
            }

            # shift_period()/calc_end_date() don't reference date_range_mode() - a lookback window's start was itself
            # computed via shift_period() (see calc_start_date()), so paging it by the same shift_period() call keeps
            # windows contiguous, exactly as calendar mode's calendar-aligned windows do.
            observeEvent(input$nav_prev, {
                new_start_date       <- shift_period(internal$start_date, time_frame, -1)
                internal$start_date  <- new_start_date
                internal$end_date    <- calc_end_date(new_start_date, time_frame)
                reset_load_stage()
            })
            
            observeEvent(input$nav_next, {
                new_start_date       <- shift_period(internal$start_date, time_frame, 1)
                internal$start_date  <- new_start_date
                internal$end_date    <- calc_end_date(new_start_date, time_frame)
                reset_load_stage()
            })
            
            observeEvent(input$nav_today, {
                internal$end_date   <- local_today()
                internal$start_date <- calc_start_date(internal$end_date, time_frame, date_range_mode(), week_start_day())
                reset_load_stage()
            })
        }
        
        output$date_range <- renderUI({
            req(internal$start_date, internal$end_date)
            
            # Week always shows the full Mon-Sun range, even mid-week - lookback mode has no such fixed period, so it
            # always shows the actual selected range instead.
            display_end_date <- if (identical(time_frame, "week") && identical(date_range_mode(), "calendar")) {
                calc_full_period_end(internal$start_date, time_frame)
            } else {
                internal$end_date
            }
            
            label <- format_date_range(
                start_date      = internal$start_date,
                end_date        = display_end_date,
                time_frame      = time_frame,
                date_range_mode = date_range_mode()
            )
            
            tagList(
                div(label$primary),
                if (!is.null(label$year)) {
                    div(style = "font-size: 0.75em; color: #888;", label$year)
                }
            )
        })
        
        # ---- Progressive loading ----
        # A single observer keyed on internal$load_stage fetches exactly one metric per stage and stores the result
        # into the matching internal$*_result state variable - the reactives below just read that state, so they
        # depend only on their own metric's result, not on every stage transition. Deferring the stage bump to
        # later(delay = 0) means the box that just finished is actually sent to the browser before the next
        # (blocking) API call starts - that's what makes boxes render one at a time. session$onFlushed() looked like
        # the natural fit here, but its invalidation gets processed within the same synchronous flush pass rather
        # than yielding back to the event loop, so nothing was actually reaching the browser between stages;
        # later(delay = 0) genuinely defers to the next event loop tick. The callback only writes internal$load_stage
        # using the `stage` value already captured in this closure - it never reads a reactive value - so it needs no
        # isolate().
        #
        # Gated on active_tab() so only the visible tab fetches data - Shiny only suspends *outputs* while hidden,
        # not observers, so without this every tab would fetch at once regardless of which one is showing. The
        # already-fetched check means switching back to a tab that finished loading earlier doesn't re-fetch it; a
        # tab left mid-sequence when the user switches away simply resumes at its paused stage when revisited.
        observe({
            req(identical(active_tab(), time_frame))

            stage     <- internal$load_stage
            stage_def <- load_stages[[stage]]

            req(is.null(internal[[stage_def$field]]))

            req(access_token())
            req(internal$start_date, internal$end_date)

            internal[[stage_def$field]] <- tryCatch(
                c(list(ok = TRUE), stage_def$fetch(access_token(), internal$start_date, internal$end_date)),
                error = function(e) list(ok = FALSE, error = e)
            )

            notify_cache_failure()

            if (stage < length(load_stages)) {
                later(function() {
                    internal$load_stage <- stage + 1
                }, delay = 0)
            }
        })
        
        steps_data <- reactive({
            result <- internal$steps_result
            req(result)
            if (!result$ok) {
                stop(result$error)
            }
            result$data
        })
        
        exercise_data <- reactive({
            result <- internal$exercise_result
            req(result)
            if (!result$ok) {
                stop(result$error)
            }
            result$data
        })
        
        resting_hr_data <- reactive({
            result <- internal$resting_hr_result
            req(result)
            if (!result$ok) {
                stop(result$error)
            }
            result$data
        })
        
        heart_rate_zones_data <- reactive({
            result <- internal$heart_rate_zones_result
            req(result)
            if (!result$ok) {
                stop(result$error)
            }
            result$data
        })

        hr_zone_definitions_data <- reactive({
            result <- internal$heart_rate_zones_result
            req(result)
            if (!result$ok) {
                stop(result$error)
            }
            result$zone_defs
        })

        calories_burned_data <- reactive({
            result <- internal$calories_burned_result
            req(result)
            if (!result$ok) {
                stop(result$error)
            }
            result$data
        })

        # One row per day with food-log entries - empty when the food log is unavailable.
        calories_eaten_data <- reactive({
            result <- internal$calories_burned_result
            req(result)
            if (!result$ok) {
                stop(result$error)
            }
            result$eaten
        })

        sleep_data <- reactive({
            result <- internal$sleep_result
            req(result)
            if (!result$ok) {
                stop(result$error)
            }
            result$data
        })

        # Padded-lookback result (WEIGHT_LOOKBACK_PAD_DAYS before the period start through the period end), not just
        # the selected period - see the "Weight" output block below for how it's split into in-period vs. fallback.
        weight_data <- reactive({
            result <- internal$weight_result
            req(result)
            if (!result$ok) {
                stop(result$error)
            }
            result$data
        })

        # ---- Period end helper ----
        # Shared by every showcase plot output - the full (uncapped) period end for week/month/year in calendar mode,
        # or the selected end date itself for "custom" and lookback mode (both of which already end at their actual
        # selected/rolling end date, never a projected future date).
        current_period_end <- reactive({
            req(internal$start_date, internal$end_date)

            if (identical(time_frame, "custom") || identical(date_range_mode(), "lookback")) {
                internal$end_date
            } else {
                calc_full_period_end(internal$start_date, time_frame)
            }
        })

        # ---- Plot granularity helpers ----
        # Shared by every showcase plot output - see resolve_plot_granularity(). month_grid_mode always resolves to
        # "custom" for the "custom" time frame (never calendar-aligned to Jan 1, and date_range_mode is ignored for
        # "custom" everywhere else too - see this module's docstring) rather than threading the app-wide
        # date_range_mode() setting through for a time frame it doesn't apply to. "custom" is a distinct value from
        # "lookback" here - see calc_year_view_months() - since custom's user-picked start date should keep a
        # leading partial month rather than dropping it the way the Year tab's rolling lookback window does.
        plot_granularity <- reactive({
            req(internal$start_date)
            resolve_plot_granularity(time_frame, internal$start_date, current_period_end())
        })

        month_grid_mode <- reactive({
            if (identical(time_frame, "custom")) "custom" else date_range_mode()
        })

        # ---- Steps ----
        # The box and its showcase plot are separate outputs so that toggling full screen (which only the plot output
        # reacts to) updates the plot's own div in place rather than replacing the card element bslib is tracking as
        # full screen. Reading the full-screen input inside the box's renderUI itself would cause the card to be rebuilt
        # and immediately drop out of full screen.
        output$steps <- renderUI({
            if (is.null(internal$steps_result)) {
                return(build_loading_value_box(session$ns("steps_box"), "Steps"))
            }
            
            df <- steps_data()
            
            total_steps <- sum(df$steps, na.rm = TRUE)
            avg_steps   <- round(mean(df$steps, na.rm = TRUE))
            
            value_box(
                id              = session$ns("steps_box"),
                title           = "Steps",
                value           = HTML(glue(
                    '{format(avg_steps, big.mark = ",")}<span class="valuebox-subtext"> per day</span>'
                )),
                glue("{format(total_steps, big.mark = ',')} total"),
                showcase        = plotlyOutput(session$ns("steps_plot"), height = "100%"),
                showcase_layout = showcase_left_center(width                  = SHOWCASE_WIDTH,
                                                       width_full_screen      = SHOWCASE_WIDTH_FULL_SCREEN,
                                                       max_height             = "150px",
                                                       max_height_full_screen = 0.5),
                full_screen     = TRUE
            )
        })
        
        output$steps_plot <- renderPlotly({
            df <- steps_data()
            req(df)
            req(internal$start_date)
            
            build_steps_plot(df, plot_granularity(), month_grid_mode(), internal$start_date, current_period_end(),
                             week_start_day(), steps_goal(), full_screen = isTRUE(input$steps_box_full_screen),
                             axis_font_size = plot_axis_font_size("steps_plot"))
        })
        
        # ---- Exercise ----
        output$exercise <- renderUI({
            if (is.null(internal$exercise_result)) {
                return(build_loading_value_box(session$ns("exercise_box"), "Exercise"))
            }

            df <- exercise_data()
            req(internal$start_date, internal$end_date)

            days_in_range <- as.integer(internal$end_date - internal$start_date) + 1
            total_minutes <- sum(df$active_duration_min, na.rm = TRUE)
            avg_minutes   <- round(total_minutes / days_in_range)

            hours   <- avg_minutes %/% 60
            minutes <- avg_minutes %% 60

            avg_duration <- if (hours > 0) {
                glue("{hours} h {minutes} m")
            } else {
                glue("{minutes} m")
            }

            value_box(
                id              = session$ns("exercise_box"),
                title           = "Exercise",
                value           = HTML(glue('{avg_duration}<span class="valuebox-subtext"> per day</span>')),
                showcase        = plotlyOutput(session$ns("exercise_plot"), height = "100%"),
                showcase_layout = showcase_left_center(width                  = SHOWCASE_WIDTH,
                                                       width_full_screen      = SHOWCASE_WIDTH_FULL_SCREEN,
                                                       max_height             = "150px",
                                                       max_height_full_screen = 0.5),
                full_screen     = TRUE
            )
        })

        output$exercise_plot <- renderPlotly({
            df <- exercise_data()
            req(df)
            req(internal$start_date, internal$end_date)

            build_exercise_plot(df, internal$start_date, internal$end_date, current_period_end(), plot_granularity(),
                                     month_grid_mode(), week_start_day(), exercise_goal(),
                                     full_screen = isTRUE(input$exercise_box_full_screen),
                                     axis_font_size = plot_axis_font_size("exercise_plot"))
        })

        # ---- Activity ----
        output$activity <- renderUI({
            if (is.null(internal$exercise_result)) {
                return(build_loading_value_box(session$ns("activity_box"), "Activity"))
            }

            df <- exercise_data()
            req(internal$start_date, internal$end_date)

            summary <- build_activity_summary(df, internal$start_date, internal$end_date, time_frame)

            body_lines <- list(HTML(paste(summary$group_lines, collapse = "<br>")))

            do.call(value_box, c(
                list(id    = session$ns("activity_box"),
                     title = "Activity",
                     value = HTML(glue(
                         '{summary$active_days}<span class="valuebox-subtext"> active days/week</span>'
                     ))),
                body_lines,
                list(showcase = icon("person-running"))
            ))
        })

        # ---- Resting heart rate ----
        output$resting_heart_rate <- renderUI({
            if (is.null(internal$resting_hr_result)) {
                return(build_loading_value_box(session$ns("resting_heart_rate_box"), "Resting Heart Rate"))
            }
            
            df <- resting_hr_data()
            req(internal$start_date)
            
            if (NROW(df) == 0) {
                return(build_no_data_value_box(session$ns("resting_heart_rate_box"), "Resting Heart Rate"))
            }
            
            avg_bpm <- round(mean(df$resting_heart_rate_bpm, na.rm = TRUE))
            
            latest_reading <- df |>
                filter(!is.na(resting_heart_rate_bpm)) |>
                arrange(desc(date)) |>
                slice(1)
            
            value_box(
                id              = session$ns("resting_heart_rate_box"),
                title           = "Resting Heart Rate",
                value           = HTML(glue(
                    '{avg_bpm}<span class="valuebox-subtext"> bpm avg</span>'
                )),
                if (NROW(latest_reading) > 0) {
                    glue("{latest_reading$resting_heart_rate_bpm} bpm latest")
                },
                showcase        = plotlyOutput(session$ns("resting_heart_rate_plot"), height = "100%"),
                showcase_layout = showcase_left_center(width                  = SHOWCASE_WIDTH,
                                                       width_full_screen      = SHOWCASE_WIDTH_FULL_SCREEN,
                                                       max_height             = "150px",
                                                       max_height_full_screen = 0.5),
                full_screen     = TRUE
            )
        })
        
        output$resting_heart_rate_plot <- renderPlotly({
            df <- resting_hr_data()
            req(df)
            req(NROW(df) > 0)
            
            build_resting_heart_rate_plot(df, plot_granularity(), month_grid_mode(), internal$start_date,
                                          current_period_end(), week_start_day(),
                                          full_screen = isTRUE(input$resting_heart_rate_box_full_screen),
                                          axis_font_size = plot_axis_font_size("resting_heart_rate_plot"))
        })
        
        # ---- Heart rate zones ----
        output$heart_rate_zones <- renderUI({
            if (is.null(internal$heart_rate_zones_result)) {
                return(build_loading_value_box(session$ns("heart_rate_zones_box"), "Heart Rate Zones"))
            }

            df <- heart_rate_zones_data()
            req(internal$start_date, internal$end_date)

            lines <- if (NROW(df) > 0) {
                build_hr_zone_summary_lines(df, internal$start_date, internal$end_date)
            } else {
                character(0)
            }

            if (length(lines) == 0) {
                return(build_no_data_value_box(session$ns("heart_rate_zones_box"), "Heart Rate Zones"))
            }

            body_lines <- list(HTML(paste(lines[-1], collapse = "<br>")))

            do.call(value_box, c(
                list(id    = session$ns("heart_rate_zones_box"),
                     title = HTML('Heart Rate Zones<br><span class="valuebox-title-subtext">per day</span>'),
                     value = HTML(lines[1])),
                body_lines,
                list(showcase        = plotlyOutput(session$ns("heart_rate_zones_plot"), height = "100%"),
                     showcase_layout = showcase_left_center(width                  = SHOWCASE_WIDTH,
                                                            width_full_screen      = SHOWCASE_WIDTH_FULL_SCREEN,
                                                            max_height             = "150px",
                                                            max_height_full_screen = 0.6),
                     full_screen     = TRUE)
            ))
        })

        output$heart_rate_zones_plot <- renderPlotly({
            df <- heart_rate_zones_data()
            req(df)
            req(NROW(df) > 0)

            build_heart_rate_zones_plot(df, hr_zone_definitions_data(), plot_granularity(), month_grid_mode(),
                                        internal$start_date, current_period_end(), week_start_day(),
                                        full_screen = isTRUE(input$heart_rate_zones_box_full_screen),
                                        axis_font_size = plot_axis_font_size("heart_rate_zones_plot"))
        })

        # ---- Calories ----
        # Burned (Google Health) is the box's main value; eaten (food log) is a second line, left out when no day in
        # the range has entries.
        output$calories_burned <- renderUI({
            if (is.null(internal$calories_burned_result)) {
                return(build_loading_value_box(session$ns("calories_burned_box"), "Calories"))
            }

            burned_df <- calories_burned_data()
            eaten_df  <- calories_eaten_data()
            req(internal$start_date)

            burned_days <- sum(!is.na(burned_df$total_calories_kcal))
            eaten_days  <- NROW(eaten_df)

            if ((burned_days == 0) && (eaten_days == 0)) {
                return(build_no_data_value_box(session$ns("calories_burned_box"), "Calories"))
            }

            avg_burned_label <- if (burned_days > 0) {
                format(round(mean(burned_df$total_calories_kcal, na.rm = TRUE)), big.mark = ",")
            } else {
                "-"
            }

            value_box(
                id              = session$ns("calories_burned_box"),
                title           = "Calories",
                value           = HTML(glue(
                    '{avg_burned_label}<span class="valuebox-subtext"> kcal/day</span>'
                )),
                if (eaten_days > 0) {
                    glue("{format(round(mean(eaten_df$calories_eaten_kcal)), big.mark = ',')} kcal/day eaten")
                },
                showcase        = plotlyOutput(session$ns("calories_burned_plot"), height = "100%"),
                showcase_layout = showcase_left_center(width                  = SHOWCASE_WIDTH,
                                                       width_full_screen      = SHOWCASE_WIDTH_FULL_SCREEN,
                                                       max_height             = "150px",
                                                       max_height_full_screen = 0.5),
                full_screen     = TRUE
            )
        })

        output$calories_burned_plot <- renderPlotly({
            burned_df <- calories_burned_data()
            eaten_df  <- calories_eaten_data()
            req((NROW(burned_df) > 0) || (NROW(eaten_df) > 0))

            build_calories_plot(burned_df, eaten_df, plot_granularity(), month_grid_mode(), internal$start_date,
                                current_period_end(), week_start_day(),
                                full_screen = isTRUE(input$calories_burned_box_full_screen),
                                axis_font_size = plot_axis_font_size("calories_burned_plot"))
        })

        # ---- Sleep ----
        output$sleep <- renderUI({
            if (is.null(internal$sleep_result)) {
                return(build_loading_value_box(session$ns("sleep_box"), "Sleep"))
            }

            df <- sleep_data()
            req(internal$start_date, internal$end_date)

            if (NROW(df) == 0) {
                return(build_no_data_value_box(session$ns("sleep_box"), "Sleep"))
            }

            summary <- build_sleep_summary(df)

            value_box(
                id              = session$ns("sleep_box"),
                title           = "Sleep",
                value           = HTML(glue(
                    '{summary$avg_total_sleep}<span class="valuebox-subtext"> avg sleep/night</span>'
                )),
                if (length(summary$body_lines) > 0) {
                    HTML(paste(summary$body_lines, collapse = "<br>"))
                },
                showcase        = plotlyOutput(session$ns("sleep_plot"), height = "100%"),
                showcase_layout = showcase_left_center(width                  = SHOWCASE_WIDTH,
                                                       width_full_screen      = SHOWCASE_WIDTH_FULL_SCREEN,
                                                       max_height             = "150px",
                                                       max_height_full_screen = 0.5),
                full_screen     = TRUE
            )
        })

        output$sleep_plot <- renderPlotly({
            df <- sleep_data()
            req(df)
            req(NROW(df) > 0)

            build_sleep_plot(df, plot_granularity(), month_grid_mode(), internal$start_date, current_period_end(),
                             week_start_day(), full_screen = isTRUE(input$sleep_box_full_screen),
                             axis_font_size = plot_axis_font_size("sleep_plot"))
        })

        # ---- Weight ----
        # weight_data() covers a padded lookback window, not just the selected period (see WEIGHT_LOOKBACK_PAD_DAYS)
        # - if the period itself (period_df) has no reading, the box falls back to the most recent reading found in
        # the padded window instead of a bare "no data" box. The plot, unlike the box, only ever shows period_df -
        # never the padding.
        output$weight <- renderUI({
            if (is.null(internal$weight_result)) {
                return(build_loading_value_box(session$ns("weight_box"), "Weight"))
            }

            df <- weight_data()
            req(internal$start_date, internal$end_date)

            period_df <- df |>
                filter(date >= internal$start_date, date <= internal$end_date)

            if (NROW(period_df) == 0) {
                if (NROW(df) == 0) {
                    return(build_no_data_value_box(session$ns("weight_box"), "Weight"))
                }

                latest <- df |>
                    arrange(desc(sample_time_utc)) |>
                    slice(1)

                return(value_box(
                    id       = session$ns("weight_box"),
                    title    = "Weight",
                    value    = HTML(glue(
                        '{round(latest$weight_lbs, 1)}<span class="valuebox-subtext"> lbs</span>'
                    )),
                    glue("No reading this period - latest {format(latest$date, '%b %d, %Y')}"),
                    showcase = icon("weight-scale")
                ))
            }

            avg_weight     <- round(mean(period_df$weight_lbs, na.rm = TRUE), 1)
            latest_reading <- period_df |>
                arrange(desc(sample_time_utc)) |>
                slice(1)

            value_box(
                id              = session$ns("weight_box"),
                title           = "Weight",
                value           = HTML(glue(
                    '{avg_weight}<span class="valuebox-subtext"> lbs avg</span>'
                )),
                glue("{round(latest_reading$weight_lbs, 1)} lbs latest"),
                showcase        = plotlyOutput(session$ns("weight_plot"), height = "100%"),
                showcase_layout = showcase_left_center(width                  = SHOWCASE_WIDTH,
                                                       width_full_screen      = SHOWCASE_WIDTH_FULL_SCREEN,
                                                       max_height             = "150px",
                                                       max_height_full_screen = 0.5),
                full_screen     = TRUE
            )
        })

        output$weight_plot <- renderPlotly({
            df <- weight_data() |>
                filter(date >= internal$start_date, date <= internal$end_date)
            req(NROW(df) > 0)

            build_weight_plot(df, plot_granularity(), month_grid_mode(), internal$start_date, current_period_end(),
                              week_start_day(), weight_goal(), full_screen = isTRUE(input$weight_box_full_screen),
                              axis_font_size = plot_axis_font_size("weight_plot"))
        })

        output$exercise_table <- renderReactable({
            df <- exercise_data()
            req(df)
            
            build_exercise_table(df)
        })
        
        NULL
    })
}
