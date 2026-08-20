library(httr2)
library(purrr)
library(dplyr)
library(tibble)
library(lubridate)
library(glue)

# Requires APP_CONFIG and USER_TZ to be defined in the global environment, and R/mock_data.R to be sourced first for
# offline mode.

# `%||%` isn't in base R pre-4.4; define a fallback if needed.
if (!exists("%||%")) {
    `%||%` <- function(a, b) if (is.null(a)) b else a
}

GRAMS_PER_LB <- 453.592

# ---- Transport helpers ----

#' Fetch Daily Rollup Data Points From The Google Health API
#'    Shared transport for data types that only support `dailyRollUp` (steps, time-in-heart-rate-zone, total-calories,
#'    etc). Splits [start_date, end_date] into <=chunk_days chunks, POSTs each with windowSizeDays = 1, and returns the
#'    combined, unparsed `rollupDataPoints` across all chunks.
#'
#' @param access_token - character, OAuth2 bearer token
#' @param data_type - character, the data type URL segment (e.g. "steps")
#' @param start_date - Date, inclusive
#' @param end_date - Date, inclusive
#' @param chunk_days - integer, max days per request, default 90
#'
#' @return list - raw rollupDataPoints across all chunks
fetch_rollup_points <- function(access_token, data_type, start_date, end_date, chunk_days = 90) {
    chunk_starts <- seq(start_date, end_date, by = chunk_days)
    chunks <- lapply(chunk_starts, function(chunk_start) {
        chunk_end <- min(chunk_start + chunk_days - 1, end_date)
        list(start = chunk_start, end = chunk_end)
    })
    
    url <- glue("https://health.googleapis.com/v4/users/me/dataTypes/{data_type}/dataPoints:dailyRollUp")
    
    fetch_chunk <- function(chunk) {
        body <- list(
            range = list(
                start = list(
                    date = list(
                        year  = as.integer(format(chunk$start, "%Y")),
                        month = as.integer(format(chunk$start, "%m")),
                        day   = as.integer(format(chunk$start, "%d"))
                    ),
                    time = list(hours = 0, minutes = 0, seconds = 0, nanos = 0)
                ),
                end = list(
                    date = list(
                        year  = as.integer(format(chunk$end, "%Y")),
                        month = as.integer(format(chunk$end, "%m")),
                        day   = as.integer(format(chunk$end, "%d"))
                    ),
                    time = list(hours = 23, minutes = 59, seconds = 59, nanos = 0)
                )
            ),
            windowSizeDays = 1
        )
        
        req <- request(url) |>
            req_method("POST") |>
            req_auth_bearer_token(access_token) |>
            req_headers(Accept = "application/json") |>
            req_body_json(body) |>
            req_error(body = \(resp) resp_body_string(resp)) |>
            req_retry(max_tries = 3, backoff = ~ 2)
        
        resp   <- req_perform(req)
        parsed <- resp_body_json(resp)
        
        parsed$rollupDataPoints %||% list()
    }
    
    map(chunks, fetch_chunk) |>
        flatten()
}


#' Fetch Paginated Data Points From The Google Health API
#'    Shared transport for data types queried via `list` or `reconcile`. Pages through page_token until exhausted,
#'    retrying on 429/5xx with backoff honoring Retry-After. Guards against a non-advancing pageToken (observed on
#'    `reconcile` for daily-heart-rate-zones) by stopping with a warning instead of looping forever, and hard-stops
#'    after `max_pages` as a further safety net.
#'
#' @param access_token - character, OAuth2 bearer token
#' @param url - character, the full dataPoints list/reconcile endpoint URL
#' @param filter_expr - character, the `filter` query parameter
#' @param page_size - integer, data points per page
#' @param max_pages - integer, hard cap on pages fetched, default 200
#' @param log_label - character or NULL, if set, logs each page via message()
#'
#' @return list - raw dataPoints across all pages
fetch_paginated_points <- function(access_token, url, filter_expr, page_size, max_pages = 200, log_label = NULL) {
    all_points      <- list()
    page_token      <- NULL
    prev_page_token <- NULL
    page_count      <- 0
    
    repeat {
        page_count <- page_count + 1
        if (page_count > max_pages) {
            stop(glue(
                "fetch_paginated_points: exceeded {max_pages} pages for filter ",
                "'{filter_expr}' without reaching the end of results - stopping ",
                "to avoid an infinite loop."
            ), call. = FALSE)
        }
        
        req <- request(url) |>
            req_auth_bearer_token(access_token) |>
            req_headers(Accept = "application/json") |>
            req_url_query(
                filter    = filter_expr,
                pageSize  = page_size,
                pageToken = page_token
            ) |>
            req_error(body = \(resp) resp_body_string(resp)) |>
            req_retry(
                max_tries    = 5,
                is_transient = \(resp) resp_status(resp) == 429 || resp_status(resp) >= 500,
                backoff      = \(n) min(60, 2^n + runif(1, 0, 1)),
                after        = \(resp) {
                    # httr2 requires a number or NA here, not NULL - NA falls through to the exponential `backoff`
                    # above when the response has no Retry-After header.
                    retry_after <- resp_header(resp, "Retry-After")
                    if (is.null(retry_after)) NA else suppressWarnings(as.numeric(retry_after))
                }
            )
        
        resp <- req_perform(req)
        body <- resp_body_json(resp)
        
        if (!is.null(log_label)) {
            message(glue(
                "{log_label}: page {page_count}, {length(body$dataPoints)} points this page, ",
                "{length(all_points) + length(body$dataPoints)} points total so far"
            ))
        }
        
        all_points <- c(all_points, body$dataPoints)
        
        prev_page_token <- page_token
        page_token       <- body$nextPageToken
        
        if (is.null(page_token)) break
        
        # Defensive guard against a non-advancing cursor - some gRPC-transcoded REST APIs can echo back an unchanged
        # token on an empty trailing page instead of NULL.
        if (identical(page_token, prev_page_token)) {
            warning(glue(
                "fetch_paginated_points: nextPageToken did not change between ",
                "pages for filter '{filter_expr}' - stopping pagination early ",
                "to avoid an infinite loop."
            ), call. = FALSE)
            break
        }
    }
    
    all_points
}

# ---- Data type fetchers ----

#' Get Daily Step Counts From The Google Health API Over A Date Range
#'
#' @param access_token OAuth2 access token (character) with the googlehealth.activity_and_fitness read scope.
#' @param start_date Date or "YYYY-MM-DD" string, inclusive.
#' @param end_date   Date or "YYYY-MM-DD" string, inclusive.
#' @param chunk_days Max days per request. Defaults to 90, the API's cap.
#'
#' @return A tibble with columns `date` (Date) and `steps` (integer), one row per day in [start_date, end_date].
get_daily_steps <- function(access_token, start_date, end_date, chunk_days = 90) {
    start_date <- as.Date(start_date)
    end_date <- as.Date(end_date)
    
    if (end_date < start_date) {
        stop("end_date must be on or after start_date")
    }
    
    if (identical(APP_CONFIG, "dev-offline")) {
        return(read_mock_steps(start_date, end_date))
    }
    
    points <- fetch_rollup_points(access_token, "steps", start_date, end_date, chunk_days)
    
    # civilStartTime.date is offset-naive {year, month, day} and already reflects the user's local calendar day - build
    # the Date directly, don't parse it as UTC.
    results <- map_dfr(points, function(point) {
        date_parts <- point$civilStartTime$date
        tibble(
            date  = as.Date(sprintf("%04d-%02d-%02d", date_parts$year, date_parts$month, date_parts$day)),
            steps = as.integer(point$steps$countSum %||% 0)
        )
    })
    
    all_days <- tibble(date = seq(start_date, end_date, by = "day"))
    all_days |>
        left_join(results, by = "date") |>
        mutate(steps = coalesce(steps, 0L)) |>
        arrange(date)
}


#' Get Exercise Sessions From The Google Health API
#'    Queries the `exercise` data type over a date range, chunking by the 90-day range cap and paginating by the
#'    25-per-page cap. Retries on 429/5xx with backoff, honoring `Retry-After`; does not retry 401.
#'
#'    The `exercise` filter only supports `civil_start_time`, and Fitbit-sourced sessions report a "0s" UTC offset there
#'    regardless of actual timezone. The query window is padded a day on each side to compensate, and each session's
#'    date is instead computed from its physical `startTime` converted to `USER_TZ`.
#'
#' @param access_token OAuth2 bearer token string with the `activity_and_fitness` scope.
#' @param start_date Date or `"YYYY-MM-DD"` string, inclusive, local to `USER_TZ`.
#' @param end_date Date or `"YYYY-MM-DD"` string, inclusive, local to `USER_TZ`.
#' @param page_size Integer. Data points per page. Default 25, the API max.
#' @param max_range_days Integer. Days per chunk. Default 90, the API max.
#'
#' @return A tibble with one row per exercise session: `date`, `start_time_utc`, `exercise_type`, `active_duration_min`,
#'   `steps`, `avg_heart_rate_bpm`.
#'
#' @seealso
#' \url{https://developers.google.com/health/data-types},
#' \url{https://developers.google.com/health/reference/rest/v4/users.dataTypes.dataPoints},
#' \url{https://developers.google.com/health/reference/rest/v4/users.dataTypes.dataPoints/list}
get_exercise_data <- function(access_token, start_date, end_date, page_size = 25, max_range_days = 90) {
    
    stopifnot(page_size <= 25)          # hard API max for `exercise`
    stopifnot(max_range_days <= 90)     # hard API max query range for `exercise`
    
    start_date <- as_date(start_date)
    end_date   <- as_date(end_date)
    
    if (end_date < start_date) {
        stop("end_date must be on or after start_date")
    }
    
    if (identical(APP_CONFIG, "dev-offline")) {
        return(read_mock_exercise(start_date, end_date))
    }
    
    # 401 isn't retried - refresh the token before calling this function, or catch httr2_http_401 around the call site
    # and refresh-and-retry.
    chunk_starts <- seq(start_date, end_date, by = max_range_days)
    chunks <- lapply(chunk_starts, function(chunk_start) {
        list(start = chunk_start, end = min(chunk_start + max_range_days - 1, end_date))
    })
    
    url <- "https://health.googleapis.com/v4/users/me/dataTypes/exercise/dataPoints"
    
    raw_points <- map(chunks, function(chunk) {
        chunk_start_utc <- with_tz(
            ymd_hms(paste(format(chunk$start, "%Y-%m-%d"), "00:00:00"), tz = USER_TZ),
            tzone = "UTC"
        )
        chunk_end_utc <- with_tz(
            ymd_hms(paste(format(chunk$end, "%Y-%m-%d"), "00:00:00"), tz = USER_TZ),
            tzone = "UTC"
        )
        
        # Padded a day on each side per the civil_start_time caveat above.
        filter_expr <- sprintf(
            'exercise.interval.civil_start_time >= "%s" AND exercise.interval.civil_start_time < "%s"',
            format(chunk_start_utc - days(1), "%Y-%m-%dT%H:%M:%S"),
            format(chunk_end_utc + days(1),   "%Y-%m-%dT%H:%M:%S")
        )
        
        fetch_paginated_points(access_token, url, filter_expr, page_size)
    }) |>
        flatten()
    
    parse_duration_seconds <- function(dur_str) {
        # Duration fields come back as e.g. "1234.5s"
        if (is.null(dur_str)) return(NA_real_)
        as.numeric(sub("s$", "", dur_str))
    }
    
    parse_point <- function(point) {
        exercise_point <- point$exercise
        if (is.null(exercise_point)) return(NULL)

        session_start_utc <- ymd_hms(exercise_point$interval$startTime, tz = "UTC")
        session_date <- as_date(with_tz(session_start_utc, tzone = USER_TZ))

        tibble(
            date                 = session_date,
            start_time_utc       = session_start_utc,
            exercise_type        = exercise_point$exerciseType %||% NA_character_,
            active_duration_min  = parse_duration_seconds(exercise_point$activeDuration) / 60,
            steps                = as.integer(exercise_point$metricsSummary$steps %||% NA),
            avg_heart_rate_bpm   = as.integer(exercise_point$metricsSummary$averageHeartRateBeatsPerMinute %||% NA)
        )
    }
    
    # Zero-row template ensures consistent columns/types even with no results.
    exercise_columns_template <- tibble(
        date                 = as.Date(character()),
        start_time_utc       = as.POSIXct(character(), tz = "UTC"),
        exercise_type        = character(),
        active_duration_min  = numeric(),
        steps                = integer(),
        avg_heart_rate_bpm   = integer()
    )
    
    parsed_rows <- map(raw_points, parse_point) |>
        compact()
    
    bind_rows(exercise_columns_template, parsed_rows) |>
        # Drop duplicates from overlapping chunk windows; sessions are identified by start time + type.
        distinct(start_time_utc, exercise_type, .keep_all = TRUE) |>
        # Trim to the requested range using the local `date` column.
        filter((date >= start_date) & (date <= end_date)) |>
        arrange(start_time_utc)
}


#' Get Sleep Sessions From The Google Health API
#'    Queries the `sleep` data type over a date range, chunking by the 90-day range cap and paginating by the
#'    25-per-page cap - same caps `exercise` uses, per the `daily-heart-rate-zones` doc's note that the 25-per-page
#'    cap applies only to `exercise` and `sleep`.
#'
#'    Unlike `exercise` (filterable on `interval.civil_start_time`), `sleep`'s `interval` (also a
#'    `SessionTimeInterval`) only supports filtering on `end_time`/`civil_end_time` - `start_time` and
#'    `civil_start_time` are both rejected with `INVALID_DATA_POINT_FILTER_DATA_TYPE_MEMBER` (confirmed against
#'    live data; not documented anywhere as a sleep-specific restriction). Filters on `end_time` (an absolute UTC
#'    instant, not a local one) padded a day on each side, comfortably wider than any real sleep session's
#'    start-to-end span.
#'
#'    `date` is also computed from `end_time` (wake-up time), not `start_time` (bedtime) - confirmed against real
#'    fetched data that dating by bedtime lets two different nights land on the same calendar date (one with a
#'    just-after-midnight bedtime, one with a just-before-midnight bedtime) while the day between them gets none.
#'    Wake-up time doesn't have that clustering problem, and matches how Fitbit/Apple Health both report "last
#'    night's sleep" under the morning you woke up.
#'
#'    A session with no `stagesSummary` entries (e.g. `CLASSIC`-type sleep with no stage breakdown) still emits one
#'    row, with `sleep_stage`/`stage_minutes` as NA - dropping it entirely would silently remove that night from any
#'    session-level aggregation (avg total sleep, efficiency) done downstream, not just from the stage breakdown.
#'
#' @param access_token OAuth2 bearer token string with the `sleep` scope.
#' @param start_date Date or `"YYYY-MM-DD"` string, inclusive, local to `USER_TZ`.
#' @param end_date Date or `"YYYY-MM-DD"` string, inclusive, local to `USER_TZ`.
#' @param page_size Integer. Data points per page. Default 25, the API max.
#' @param max_range_days Integer. Days per chunk. Default 90, the API max.
#'
#' @return A tibble with one row per sleep session x stage present: `date`, `start_time_utc`, `end_time_utc`,
#'   `sleep_stage`, `stage_minutes`, `minutes_asleep`, `minutes_awake`, `minutes_in_sleep_period`,
#'   `minutes_to_fall_asleep`, `minutes_after_wake_up`, `nap`. `sleep_stage`/`stage_minutes` are NA for a session
#'   with no stage breakdown; the other columns are session-level values repeated across that session's stage rows.
#'
#' @seealso
#' \url{https://developers.google.com/health/data-types},
#' \url{https://developers.google.com/health/reference/rest/v4/users.dataTypes.dataPoints#sleep},
#' \url{https://developers.google.com/health/reference/rest/v4/users.dataTypes.dataPoints/list}
get_sleep_data <- function(access_token, start_date, end_date, page_size = 25, max_range_days = 90) {

    stopifnot(page_size <= 25)          # hard API max for `sleep`
    stopifnot(max_range_days <= 90)     # hard API max query range for `sleep`

    start_date <- as_date(start_date)
    end_date   <- as_date(end_date)

    if (end_date < start_date) {
        stop("end_date must be on or after start_date")
    }

    if (identical(APP_CONFIG, "dev-offline")) {
        return(read_mock_sleep(start_date, end_date))
    }

    chunk_starts <- seq(start_date, end_date, by = max_range_days)
    chunks <- lapply(chunk_starts, function(chunk_start) {
        list(start = chunk_start, end = min(chunk_start + max_range_days - 1, end_date))
    })

    url <- "https://health.googleapis.com/v4/users/me/dataTypes/sleep/dataPoints"

    raw_points <- map(chunks, function(chunk) {
        chunk_start_utc <- with_tz(
            ymd_hms(paste(format(chunk$start, "%Y-%m-%d"), "00:00:00"), tz = USER_TZ),
            tzone = "UTC"
        )
        chunk_end_utc <- with_tz(
            ymd_hms(paste(format(chunk$end, "%Y-%m-%d"), "00:00:00"), tz = USER_TZ),
            tzone = "UTC"
        )

        # Padded a day on each side - see the "end_time" note above.
        filter_expr <- sprintf(
            'sleep.interval.end_time >= "%s" AND sleep.interval.end_time < "%s"',
            format(chunk_start_utc - days(1), "%Y-%m-%dT%H:%M:%SZ"),
            format(chunk_end_utc + days(1),   "%Y-%m-%dT%H:%M:%SZ")
        )

        fetch_paginated_points(access_token, url, filter_expr, page_size)
    }) |>
        flatten()

    parse_point <- function(point) {
        sleep_point <- point$sleep
        if (is.null(sleep_point)) return(NULL)

        session_start_utc <- ymd_hms(sleep_point$interval$startTime, tz = "UTC")
        session_end_utc   <- ymd_hms(sleep_point$interval$endTime, tz = "UTC")
        # Dated by wake-up time, not bedtime - unlike exercise (which happens entirely within one day), a sleep
        # session spans midnight, and bedtimes cluster close to it. Dating by start time let two different nights
        # land on the same calendar date (one with a just-after-midnight bedtime, one with a just-before-midnight
        # bedtime) while the day between them got none - confirmed against real fetched data, not just reasoned
        # about. Wake-up time doesn't have that clustering problem, and matches how Fitbit/Apple Health both
        # report "last night's sleep" under the morning you woke up.
        session_date      <- as_date(with_tz(session_end_utc, tzone = USER_TZ))

        summary <- sleep_point$summary
        stages  <- summary$stagesSummary

        build_row <- function(sleep_stage = NA_character_, stage_minutes = NA_real_) {
            tibble(
                date                    = session_date,
                start_time_utc          = session_start_utc,
                end_time_utc            = session_end_utc,
                sleep_stage             = sleep_stage,
                stage_minutes           = stage_minutes,
                minutes_asleep          = as.numeric(summary$minutesAsleep %||% NA),
                minutes_awake           = as.numeric(summary$minutesAwake %||% NA),
                minutes_in_sleep_period = as.numeric(summary$minutesInSleepPeriod %||% NA),
                minutes_to_fall_asleep  = as.numeric(summary$minutesToFallAsleep %||% NA),
                minutes_after_wake_up   = as.numeric(summary$minutesAfterWakeUp %||% NA),
                nap                     = isTRUE(sleep_point$metadata$nap)
            )
        }

        if (is.null(stages) || length(stages) == 0) {
            return(build_row())
        }

        map_dfr(stages, function(stage) build_row(stage$type, as.numeric(stage$minutes)))
    }

    # Zero-row template ensures consistent columns/types even with no results.
    sleep_columns_template <- tibble(
        date                    = as.Date(character()),
        start_time_utc          = as.POSIXct(character(), tz = "UTC"),
        end_time_utc            = as.POSIXct(character(), tz = "UTC"),
        sleep_stage             = character(),
        stage_minutes           = numeric(),
        minutes_asleep          = numeric(),
        minutes_awake           = numeric(),
        minutes_in_sleep_period = numeric(),
        minutes_to_fall_asleep  = numeric(),
        minutes_after_wake_up   = numeric(),
        nap                     = logical()
    )

    parsed_rows <- map(raw_points, parse_point) |>
        compact()

    bind_rows(sleep_columns_template, parsed_rows) |>
        # Drop duplicates from overlapping chunk windows; NA sleep_stage groups with NA sleep_stage, so a stageless
        # session dedupes correctly too.
        distinct(start_time_utc, sleep_stage, .keep_all = TRUE) |>
        filter((date >= start_date) & (date <= end_date)) |>
        arrange(start_time_utc)
}


#' Get Daily Resting Heart Rate From The Google Health API Over A Date Range
#'    `daily-resting-heart-rate` is a Daily-kind data type - it only supports `list`/`reconcile`, not `dailyRollUp`, so
#'    this pages through the `list` endpoint instead. Missing days are left as NA, not coalesced to 0 - no reading is
#'    not the same as a 0 bpm reading.
#'
#' @param access_token OAuth2 access token (character) with the googlehealth.health_metrics_and_measurements read scope.
#' @param start_date Date or "YYYY-MM-DD" string, inclusive.
#' @param end_date Date or "YYYY-MM-DD" string, inclusive.
#' @param page_size Integer. Data points per page. Default 25.
#' @param chunk_days Integer. Days per query chunk. Default 90.
#'
#' @return A tibble with columns `date` (Date), `resting_heart_rate_bpm` (integer), and `calculation_method`
#'   (character), one row per day with a recorded value in [start_date, end_date].
#'
#' @seealso
#' \url{https://developers.google.com/health/reference/rest/v4/users.dataTypes.dataPoints#DailyRestingHeartRate},
#' \url{https://developers.google.com/health/reference/rest/v4/users.dataTypes.dataPoints/list}
get_daily_resting_heart_rate <- function(access_token, start_date, end_date, page_size = 25, chunk_days = 90) {
    start_date <- as_date(start_date)
    end_date   <- as_date(end_date)
    
    if (end_date < start_date) {
        stop("end_date must be on or after start_date")
    }
    
    if (identical(APP_CONFIG, "dev-offline")) {
        return(read_mock_resting_heart_rate(start_date, end_date))
    }
    
    chunk_starts <- seq(start_date, end_date, by = chunk_days)
    chunks <- lapply(chunk_starts, function(chunk_start) {
        list(start = chunk_start, end = min(chunk_start + chunk_days - 1, end_date))
    })

    url <- "https://health.googleapis.com/v4/users/me/dataTypes/daily-resting-heart-rate/dataPoints"
    
    raw_points <- map(chunks, function(chunk) {
        filter_expr <- sprintf(
            'daily_resting_heart_rate.date >= "%s" AND daily_resting_heart_rate.date < "%s"',
            format(chunk$start, "%Y-%m-%d"),
            format(chunk$end + days(1), "%Y-%m-%d")
        )
        
        fetch_paginated_points(access_token, url, filter_expr, page_size)
    }) |>
        flatten()
    
    parse_point <- function(point) {
        resting_hr_point <- point$dailyRestingHeartRate
        if (is.null(resting_hr_point)) return(NULL)

        date_parts <- resting_hr_point$date
        tibble(
            date                   = as_date(sprintf("%04d-%02d-%02d", date_parts$year, date_parts$month, date_parts$day)),
            resting_heart_rate_bpm = as.integer(resting_hr_point$beatsPerMinute),
            calculation_method     = resting_hr_point$dailyRestingHeartRateMetadata$calculationMethod %||% NA_character_
        )
    }
    
    resting_hr_columns_template <- tibble(
        date                   = as.Date(character()),
        resting_heart_rate_bpm = integer(),
        calculation_method     = character()
    )
    
    parsed_rows <- map(raw_points, parse_point) |>
        compact()
    
    bind_rows(resting_hr_columns_template, parsed_rows) |>
        distinct(date, .keep_all = TRUE) |>
        arrange(date)
}


#' Get Weight Samples From The Google Health API Over A Date Range
#'    `weight` is a Sample-based (Instant-kind) data type - it supports `list` but not `dailyRollUp`/`reconcile`, so
#'    this pages through the `list` endpoint like `exercise`/`sleep` do. Its caps are different from those two,
#'    though: the documented max page size for `weight` is 10000 (default 1440 if unspecified), not the hard
#'    25-per-page cap that's specific to `exercise`/`sleep` - so this does not enforce that cap here. There's also no
#'    documented max query range per request, unlike `total-calories`'s 14-day cap; `chunk_days` here is just a
#'    reasonable default, not an API-enforced limit.
#'
#'    Filters on `weight.sample_time.physical_time` (an absolute UTC instant - `civilTime` in the response is
#'    output-only, not a filter input). No Fitbit-specific quirk comparable to exercise's `civil_start_time` bug is
#'    documented for this field, so chunk windows aren't padded here the way `get_exercise_data()`'s are - revisit
#'    if Fitbit-sourced weight entries turn out to need it.
#'
#'    Missing days/weeks are left as genuinely absent rows, not coalesced to 0 or interpolated - weight is logged
#'    sporadically (sometimes every 1-2 weeks or less), so most date ranges will have few or zero rows.
#'
#' @param access_token OAuth2 access token (character) with the googlehealth.health_metrics_and_measurements read scope.
#' @param start_date Date or "YYYY-MM-DD" string, inclusive.
#' @param end_date Date or "YYYY-MM-DD" string, inclusive.
#' @param page_size Integer. Data points per page. Default 1000 - see cap note above.
#' @param chunk_days Integer. Days per query chunk. Default 365 - see cap note above.
#'
#' @return A tibble with columns `date` (Date), `sample_time_utc` (POSIXct), `weight_lbs` (numeric), and `notes`
#'   (character, NA if absent), one row per weight sample in [start_date, end_date].
#'
#' @seealso
#' \url{https://developers.google.com/health/reference/rest/v4/users.dataTypes.dataPoints#weight},
#' \url{https://developers.google.com/health/reference/rest/v4/users.dataTypes.dataPoints/list}
get_weight_data <- function(access_token, start_date, end_date, page_size = 1000, chunk_days = 365) {
    stopifnot(page_size <= 10000)   # documented API max for `weight`

    start_date <- as_date(start_date)
    end_date   <- as_date(end_date)

    if (end_date < start_date) {
        stop("end_date must be on or after start_date")
    }

    if (identical(APP_CONFIG, "dev-offline")) {
        return(read_mock_weight(start_date, end_date))
    }

    chunk_starts <- seq(start_date, end_date, by = chunk_days)
    chunks <- lapply(chunk_starts, function(chunk_start) {
        list(start = chunk_start, end = min(chunk_start + chunk_days - 1, end_date))
    })

    url <- "https://health.googleapis.com/v4/users/me/dataTypes/weight/dataPoints"

    raw_points <- map(chunks, function(chunk) {
        chunk_start_utc <- with_tz(
            ymd_hms(paste(format(chunk$start, "%Y-%m-%d"), "00:00:00"), tz = USER_TZ),
            tzone = "UTC"
        )
        chunk_end_utc <- with_tz(
            ymd_hms(paste(format(chunk$end + days(1), "%Y-%m-%d"), "00:00:00"), tz = USER_TZ),
            tzone = "UTC"
        )

        filter_expr <- sprintf(
            'weight.sample_time.physical_time >= "%s" AND weight.sample_time.physical_time < "%s"',
            format(chunk_start_utc, "%Y-%m-%dT%H:%M:%SZ"),
            format(chunk_end_utc,   "%Y-%m-%dT%H:%M:%SZ")
        )

        fetch_paginated_points(access_token, url, filter_expr, page_size)
    }) |>
        flatten()

    parse_point <- function(point) {
        weight_point <- point$weight
        if (is.null(weight_point)) return(NULL)

        sample_time_utc <- ymd_hms(weight_point$sampleTime$physicalTime, tz = "UTC")

        tibble(
            date            = as_date(with_tz(sample_time_utc, tzone = USER_TZ)),
            sample_time_utc = sample_time_utc,
            weight_lbs      = as.numeric(weight_point$weightGrams) / GRAMS_PER_LB,
            notes           = weight_point$notes %||% NA_character_
        )
    }

    # Zero-row template ensures consistent columns/types even with no results.
    weight_columns_template <- tibble(
        date            = as.Date(character()),
        sample_time_utc = as.POSIXct(character(), tz = "UTC"),
        weight_lbs      = numeric(),
        notes           = character()
    )

    parsed_rows <- map(raw_points, parse_point) |>
        compact()

    bind_rows(weight_columns_template, parsed_rows) |>
        distinct(sample_time_utc, .keep_all = TRUE) |>
        filter((date >= start_date) & (date <= end_date)) |>
        arrange(sample_time_utc)
}


#' Get Weight Samples From The Google Health API, Cached Across Repeated Calls
#'    Wraps get_weight_data() with a simple contiguous-range cache. mod_metrics_display.R's four tab instances
#'    (week/month/year/custom) each independently request their own padded lookback window for the "latest known
#'    weight" value-box fallback (see WEIGHT_LOOKBACK_PAD_DAYS) - those windows overlap heavily, so without this,
#'    visiting all four tabs re-fetches largely the same 2+ years of weight history four times. `weight_cache` is a
#'    plain (non-reactive) environment shared by reference across all four instances for one session - created once
#'    in app.R and passed into every metrics_display_server() call, not a reactive value.
#'
#'    The cache tracks a single contiguous [weight_cache$start, weight_cache$end] interval. A request fully inside
#'    that interval is served entirely from the cached data with no API call. Otherwise only the missing portion -
#'    from the request's own start_date/end_date out to the cache's current boundary - is fetched and merged in,
#'    which also closes any gap correctly if the request doesn't overlap the existing interval at all (e.g. paging a
#'    Year view many years further back than anything fetched so far in this session).
#'
#' @param weight_cache Environment with `data` (tibble or NULL), `start` (Date or NULL), `end` (Date or NULL).
#' @param access_token OAuth2 access token (character), passed through to get_weight_data() on a cache miss.
#' @param start_date Date, inclusive.
#' @param end_date Date, inclusive.
#'
#' @return A tibble matching get_weight_data()'s output, trimmed to rows with `date` in [start_date, end_date].
get_weight_data_cached <- function(weight_cache, access_token, start_date, end_date) {
    if (is.null(weight_cache$data)) {
        weight_cache$data  <- get_weight_data(access_token, start_date, end_date)
        weight_cache$start <- start_date
        weight_cache$end   <- end_date
    } else {
        if (start_date < weight_cache$start) {
            older <- get_weight_data(access_token, start_date, weight_cache$start - days(1))
            weight_cache$data <- bind_rows(older, weight_cache$data) |>
                distinct(sample_time_utc, .keep_all = TRUE) |>
                arrange(sample_time_utc)
            weight_cache$start <- start_date
        }

        if (end_date > weight_cache$end) {
            newer <- get_weight_data(access_token, weight_cache$end + days(1), end_date)
            weight_cache$data <- bind_rows(weight_cache$data, newer) |>
                distinct(sample_time_utc, .keep_all = TRUE) |>
                arrange(sample_time_utc)
            weight_cache$end <- end_date
        }
    }

    weight_cache$data |>
        filter((date >= start_date) & (date <= end_date))
}


#' Get Daily Time In Heart Rate Zones From The Google Health API Over A Date Range
#'    `time-in-heart-rate-zone` only supports rollup/dailyRollUp (no `list`), so this always aggregates server-side.
#'    Returned in long format - one row per date x zone - so missing zone/day combinations can be filled in
#'    downstream as needed.
#'
#' @param access_token OAuth2 access token (character) with the googlehealth.activity_and_fitness read scope.
#' @param start_date Date or "YYYY-MM-DD" string, inclusive.
#' @param end_date   Date or "YYYY-MM-DD" string, inclusive.
#' @param chunk_days Max days per request. Defaults to 90, the API's cap.
#'
#' @return A tibble with columns `date` (Date), `heart_rate_zone` (character), and `minutes` (numeric), one row per
#'   date/zone combination present in the response.
#'
#' @seealso
#' \url{https://developers.google.com/health/reference/rest/v4/TimeInHeartRateZoneRollupValue},
#' \url{https://developers.google.com/health/reference/rest/v4/users.dataTypes.dataPoints/dailyRollUp}
get_daily_time_in_heart_rate_zones <- function(access_token, start_date, end_date, chunk_days = 90) {
    start_date <- as_date(start_date)
    end_date   <- as_date(end_date)
    
    if (end_date < start_date) {
        stop("end_date must be on or after start_date")
    }
    
    if (identical(APP_CONFIG, "dev-offline")) {
        return(read_mock_time_in_heart_rate_zones(start_date, end_date))
    }
    
    points <- fetch_rollup_points(access_token, "time-in-heart-rate-zone", start_date, end_date, chunk_days)
    
    map_dfr(points, function(point) {
        date_parts <- point$civilStartTime$date
        date  <- as_date(sprintf("%04d-%02d-%02d", date_parts$year, date_parts$month, date_parts$day))
        zones <- point$timeInHeartRateZone$timeInHeartRateZones

        if (is.null(zones) || length(zones) == 0) {
            return(tibble(date = date, heart_rate_zone = character(), minutes = numeric()))
        }

        map_dfr(zones, function(zone) {
            tibble(
                date            = date,
                heart_rate_zone = zone$heartRateZone,
                minutes         = as.numeric(sub("s$", "", zone$duration)) / 60
            )
        })
    }) |>
        arrange(date, heart_rate_zone)
}


#' Get Daily Total Calories Burned From The Google Health API Over A Date Range
#'    `total-calories` is a read-only derived data type (active energy + basal metabolic rate). Its `dailyRollUp` range
#'    cap is 14 days, not the 90-day cap most other rollup types allow. Missing days are left as NA, not coalesced to 0
#'    - unlike steps, a 0 kcal day isn't a plausible reading (basal metabolism alone accrues calories), so 0 would
#'    misrepresent missing data as a real measurement.
#'
#' @param access_token OAuth2 access token (character) with the googlehealth.activity_and_fitness read scope.
#' @param start_date Date or "YYYY-MM-DD" string, inclusive.
#' @param end_date   Date or "YYYY-MM-DD" string, inclusive.
#' @param chunk_days Max days per request. Defaults to 14, the API's cap for this data type.
#'
#' @return A tibble with columns `date` (Date) and `total_calories_kcal` (numeric), one row per day in [start_date,
#'   end_date].
#'
#' @seealso
#' \url{https://developers.google.com/health/data-types/calories},
#' \url{https://developers.google.com/health/reference/rest/v4/TotalCaloriesRollupValue}
get_daily_total_calories <- function(access_token, start_date, end_date, chunk_days = 14) {
    stopifnot(chunk_days <= 14)  # hard API max query range for `total-calories`
    
    start_date <- as.Date(start_date)
    end_date   <- as.Date(end_date)
    
    if (end_date < start_date) {
        stop("end_date must be on or after start_date")
    }
    
    if (identical(APP_CONFIG, "dev-offline")) {
        return(read_mock_total_calories(start_date, end_date))
    }
    
    points <- fetch_rollup_points(access_token, "total-calories", start_date, end_date, chunk_days)
    
    results <- map_dfr(points, function(point) {
        date_parts <- point$civilStartTime$date
        tibble(
            date                 = as.Date(sprintf("%04d-%02d-%02d", date_parts$year, date_parts$month, date_parts$day)),
            total_calories_kcal = as.numeric(point$totalCalories$kcalSum %||% NA)
        )
    })
    
    all_days <- tibble(date = seq(start_date, end_date, by = "day"))
    all_days |>
        left_join(results, by = "date") |>
        arrange(date)
}


#' Get Daily Heart Rate Zone Definitions From The Google Health API Over A Date Range
#'    `daily-heart-rate-zones` only supports `reconcile` (a GET method, not `list`/`dailyRollUp`). It returns each day's
#'    zone bpm thresholds, computed from that day's Karvonen calculation - not a single static profile setting, so
#'    thresholds can drift over time.
#'
#'    IMPORTANT: the `reconcile` filter on `.date` only supports GREATER_THAN_EQUALS and LESS_THAN comparators - not
#'    LESS_THAN_EQUALS - so the upper bound must be the day after `chunk_end`, exclusive.
#'
#'    IMPORTANT: `reconcile` on this data type has been observed returning a non-advancing `nextPageToken` past the
#'    second page (each chunk silently truncated to 50 points across every chunk tested, regardless of date range or
#'    actual data volume) - a pagination bug in this endpoint, not in this function. The default `page_size` is set high
#'    enough that a single 90-day chunk (at most 90 points, one per day) never needs a second page, sidestepping the bug
#'    entirely. The 25-per-page cap documented by Google applies only to `exercise` and `sleep`; other data types,
#'    including this one, allow up to 10000.
#'
#'    Each page fetched is still logged via message() (chunk range, page number, point counts), and pagination
#'    hard-stops after 200 pages per chunk or a non-advancing pageToken, as a safety net in case a future date range or
#'    chunk_days value does trigger paging.
#'
#' @param access_token OAuth2 access token (character) with the googlehealth.health_metrics_and_measurements read scope.
#' @param start_date Date or "YYYY-MM-DD" string, inclusive.
#' @param end_date Date or "YYYY-MM-DD" string, inclusive.
#' @param page_size Integer. Data points per page. Default 1000 - see IMPORTANT note above; keep above chunk_days to
#'   avoid paging.
#' @param chunk_days Integer. Days per query chunk. Default 90.
#'
#' @return A tibble with columns `date` (Date), `heart_rate_zone` (character, one of "LIGHT", "MODERATE", "VIGOROUS",
#'   "PEAK"), `min_bpm` (integer), and `max_bpm` (integer), one row per date/zone combination present in the response.
#'
#' @seealso
#' \url{https://developers.google.com/health/reference/rest/v4/users.dataTypes.dataPoints#DailyHeartRateZones},
#' \url{https://developers.google.com/health/reference/rest/v4/users.dataTypes.dataPoints/reconcile}
get_daily_heart_rate_zone_definitions <- function(access_token, start_date, end_date, page_size = 1000, chunk_days = 90) {
    start_date <- as_date(start_date)
    end_date   <- as_date(end_date)
    
    if (end_date < start_date) {
        stop("end_date must be on or after start_date")
    }
    
    if (identical(APP_CONFIG, "dev-offline")) {
        return(read_mock_heart_rate_zone_definitions(start_date, end_date))
    }
    
    chunk_starts <- seq(start_date, end_date, by = chunk_days)
    chunks <- lapply(chunk_starts, function(chunk_start) {
        list(start = chunk_start, end = min(chunk_start + chunk_days - 1, end_date))
    })

    url <- "https://health.googleapis.com/v4/users/me/dataTypes/daily-heart-rate-zones/dataPoints:reconcile"
    
    raw_points <- map(chunks, function(chunk) {
        filter_expr <- sprintf(
            'daily_heart_rate_zones.date >= "%s" AND daily_heart_rate_zones.date < "%s"',
            format(chunk$start, "%Y-%m-%d"),
            format(chunk$end + days(1), "%Y-%m-%d")
        )
        
        fetch_paginated_points(
            access_token,
            url,
            filter_expr,
            page_size,
            log_label = glue("get_daily_heart_rate_zone_definitions: chunk {chunk$start}-{chunk$end}")
        )
    }) |>
        flatten()
    
    parse_point <- function(point) {
        zone_def_point <- point$dailyHeartRateZones
        if (is.null(zone_def_point)) return(NULL)

        date_parts <- zone_def_point$date
        date  <- as_date(sprintf("%04d-%02d-%02d", date_parts$year, date_parts$month, date_parts$day))
        zones <- zone_def_point$heartRateZones

        if (is.null(zones) || length(zones) == 0) {
            return(tibble(date = date, heart_rate_zone = character(), min_bpm = integer(), max_bpm = integer()))
        }

        map_dfr(zones, function(zone) {
            tibble(
                date            = date,
                heart_rate_zone = zone$heartRateZoneType,
                min_bpm         = as.integer(zone$minBeatsPerMinute),
                max_bpm         = as.integer(zone$maxBeatsPerMinute)
            )
        })
    }
    
    zone_def_columns_template <- tibble(
        date            = as.Date(character()),
        heart_rate_zone = character(),
        min_bpm         = integer(),
        max_bpm         = integer()
    )
    
    parsed_rows <- map(raw_points, parse_point) |>
        compact()
    
    bind_rows(zone_def_columns_template, parsed_rows) |>
        distinct(date, heart_rate_zone, .keep_all = TRUE) |>
        arrange(date, heart_rate_zone)
}
