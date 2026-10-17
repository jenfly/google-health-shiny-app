library(dplyr)
library(purrr)
library(tibble)
library(lubridate)
library(glue)

# Requires APP_CONFIG to be defined in the global environment, and R/time_utils.R, R/google_health_api.R and
# R/supabase_client.R to be sourced first.

# Days before `covered_through` that are re-fetched, since a device can sync late and revise recent days.
LATE_SYNC_BUFFER_DAYS <- 3

COVERAGE_TABLE        <- "google_health_cache_coverage"
COVERAGE_COLUMN_TYPES <- c(metric = "character", covered_from = "date", covered_through = "date")

# One entry per cached metric. The name is the table suffix and the `metric` value in the coverage table. Column types
# and order match what each fetcher returns. `null_key_placeholders` (optional) maps a key column that can be NA in the
# fetcher's output to the value stored in its place, since primary key columns cannot be null.
CACHE_METRICS <- list(
    steps = list(
        fetch        = get_daily_steps,
        key_columns  = "date",
        column_types = c(date = "date", steps = "integer")
    ),
    exercise = list(
        fetch        = get_exercise_data,
        key_columns  = c("date", "start_time_utc"),
        column_types = c(date                = "date",
                         start_time_utc      = "timestamp",
                         exercise_type       = "character",
                         active_duration_min = "numeric",
                         steps               = "integer",
                         avg_heart_rate_bpm  = "integer")
    ),
    resting_heart_rate = list(
        fetch        = get_daily_resting_heart_rate,
        key_columns  = "date",
        column_types = c(date                   = "date",
                         resting_heart_rate_bpm = "integer",
                         calculation_method     = "character")
    ),
    time_in_heart_rate_zones = list(
        fetch        = get_daily_time_in_heart_rate_zones,
        key_columns  = c("date", "heart_rate_zone"),
        column_types = c(date = "date", heart_rate_zone = "character", minutes = "numeric")
    ),
    total_calories = list(
        fetch        = get_daily_total_calories,
        key_columns  = "date",
        column_types = c(date = "date", total_calories_kcal = "numeric")
    ),
    heart_rate_zone_definitions = list(
        fetch        = get_daily_heart_rate_zone_definitions,
        key_columns  = c("date", "heart_rate_zone"),
        column_types = c(date            = "date",
                         heart_rate_zone = "character",
                         min_bpm         = "integer",
                         max_bpm         = "integer")
    ),
    sleep_sessions = list(
        fetch                 = get_sleep_data,
        key_columns           = c("date", "start_time_utc", "sleep_stage"),
        # Sessions with no stage breakdown (e.g. CLASSIC-type sleep) have an NA sleep_stage.
        null_key_placeholders = c(sleep_stage = "UNSTAGED"),
        column_types          = c(date                    = "date",
                                  start_time_utc          = "timestamp",
                                  end_time_utc            = "timestamp",
                                  sleep_stage             = "character",
                                  stage_minutes           = "numeric",
                                  minutes_asleep          = "numeric",
                                  minutes_awake           = "numeric",
                                  minutes_in_sleep_period = "numeric",
                                  minutes_to_fall_asleep  = "numeric",
                                  minutes_after_wake_up   = "numeric",
                                  nap                     = "logical")
    ),
    weight = list(
        fetch        = get_weight_data,
        key_columns  = "sample_time_utc",
        column_types = c(date            = "date",
                         sample_time_utc = "timestamp",
                         weight_lbs      = "numeric",
                         notes           = "character")
    )
)


#' Create A Cache Session
#'    Per-session state shared by reference across every metrics_display_server() instance. `coverage`,
#'    `tail_synced` (the date the tail was last re-fetched) and `today_rows` are keyed by metric name.
#'    `failure_message` holds the first Supabase failure of the session, and `alert_shown` records whether the app
#'    has surfaced it.
#'
#' @return environment
new_cache_session <- function() {
    cache_session <- new.env()
    
    cache_session$coverage          <- list()
    cache_session$tail_synced       <- list()
    cache_session$today_rows        <- list()
    cache_session$supabase_disabled <- FALSE
    cache_session$failure_message   <- NULL
    cache_session$alert_shown       <- FALSE
    
    cache_session
}


#' Get A Metric's Supabase Table Name
#'
#' @param metric_name - character, a name in CACHE_METRICS
#'
#' @return character
cache_table_name <- function(metric_name) {
    glue("google_health_{metric_name}")
}


#' Replace NA Key Values With Their Stored Placeholders
#'
#' @param rows - tibble of fetcher output
#' @param placeholders - named character vector, key column to stored value; NULL for none
#'
#' @return tibble
encode_null_keys <- function(rows, placeholders) {
    for (column_name in names(placeholders)) {
        rows[[column_name]] <- coalesce(rows[[column_name]], placeholders[[column_name]])
    }
    
    rows
}


#' Restore NA Key Values From Their Stored Placeholders
#'
#' @param rows - tibble read from Supabase
#' @param placeholders - named character vector, key column to stored value; NULL for none
#'
#' @return tibble
decode_null_keys <- function(rows, placeholders) {
    for (column_name in names(placeholders)) {
        rows[[column_name]] <- na_if(rows[[column_name]], placeholders[[column_name]])
    }
    
    rows
}


#' Compute The Date Intervals To Fetch From Google
#'    The cached range is a single contiguous interval. An earlier interval is fetched when the request starts before
#'    it, running up to the cached start so no gap is left even if the request ends before the cache begins. A tail
#'    interval re-fetches the last `buffer_days` cached days through today when the request reaches that tail and it
#'    has not been synced this session.
#'
#' @param covered_from - Date, first cached date, NA if nothing is cached
#' @param covered_through - Date, last cached date, NA if nothing is cached
#' @param start_date - Date, requested start, inclusive
#' @param end_date - Date, requested end, inclusive, at most today
#' @param today - Date, the current local date
#' @param buffer_days - integer, number of trailing cached days to re-fetch
#' @param tail_synced - logical, whether the tail was already re-fetched today in this session
#'
#' @return list - intervals in chronological order, each a list with `start` and `end` Dates; empty if nothing is needed
compute_fetch_intervals <- function(covered_from, covered_through, start_date, end_date, today, buffer_days,
                                    tail_synced) {
    if (is.na(covered_through)) {
        return(list(list(start = start_date, end = end_date)))
    }
    
    tail_start <- max(covered_through - (buffer_days - 1), covered_from)
    
    earlier_interval <- if (start_date < covered_from) {
        list(start = start_date, end = covered_from - 1)
    } else {
        NULL
    }
    
    tail_interval <- if ((end_date >= tail_start) && !tail_synced) {
        list(start = tail_start, end = today)
    } else {
        NULL
    }
    
    compact(list(earlier_interval, tail_interval))
}


#' Load A Metric's Cached Coverage
#'    Read from the coverage table on first use in a session, then served from `cache_session`.
#'
#' @param metric_name - character, a name in CACHE_METRICS
#' @param cache_session - environment from new_cache_session()
#'
#' @return list - `covered_from` and `covered_through` Dates, NA when nothing is cached
load_coverage <- function(metric_name, cache_session) {
    if (is.null(cache_session$coverage[[metric_name]])) {
        stored_coverage <- supabase_select(COVERAGE_TABLE, COVERAGE_COLUMN_TYPES, "metric",
                                           glue("metric.eq.{metric_name}"))
        
        coverage <- list(covered_from = as.Date(NA), covered_through = as.Date(NA))
        if (NROW(stored_coverage) > 0) {
            coverage <- list(covered_from    = stored_coverage$covered_from[1],
                             covered_through = stored_coverage$covered_through[1])
        }
        
        cache_session$coverage[[metric_name]] <- coverage
    }
    
    cache_session$coverage[[metric_name]]
}


#' Extend A Metric's Cached Coverage
#'    Writes the coverage table first and updates the session copy only once that succeeds.
#'
#' @param metric_name - character, a name in CACHE_METRICS
#' @param cache_session - environment from new_cache_session()
#' @param span_start - Date, first date newly stored
#' @param span_end - Date, last date newly stored
extend_coverage <- function(metric_name, cache_session, span_start, span_end) {
    current_coverage <- cache_session$coverage[[metric_name]]
    
    updated_coverage <- list(
        covered_from    = min(c(current_coverage$covered_from, span_start), na.rm = TRUE),
        covered_through = max(c(current_coverage$covered_through, span_end), na.rm = TRUE)
    )
    
    supabase_upsert(COVERAGE_TABLE,
                    tibble(metric          = metric_name,
                           covered_from    = updated_coverage$covered_from,
                           covered_through = updated_coverage$covered_through,
                           updated_at      = Sys.time()),
                    key_columns = "metric")
    
    cache_session$coverage[[metric_name]] <- updated_coverage
}


#' Fetch One Interval From Google And Store It
#'    Rows before today are upserted and extend coverage. Today's rows, which may still be changing, are kept only in
#'    `cache_session`.
#'
#' @param metric_name - character, a name in CACHE_METRICS
#' @param interval - list with `start` and `end` Dates
#' @param cache_session - environment from new_cache_session()
#' @param access_token - character, Google Health API OAuth2 access token
#' @param today - Date, the current local date
sync_interval <- function(metric_name, interval, cache_session, access_token, today) {
    metric <- CACHE_METRICS[[metric_name]]
    
    fetched_rows <- metric$fetch(access_token = access_token, start_date = interval$start, end_date = interval$end)
    
    supabase_upsert(cache_table_name(metric_name),
                    encode_null_keys(filter(fetched_rows, date < today), metric$null_key_placeholders),
                    key_columns = metric$key_columns)
    
    last_stored_date <- min(interval$end, today - 1)
    if (interval$start <= last_stored_date) {
        extend_coverage(metric_name, cache_session, interval$start, last_stored_date)
    }
    
    if (interval$end >= today) {
        cache_session$today_rows[[metric_name]] <- filter(fetched_rows, date >= today)
        cache_session$tail_synced[[metric_name]] <- today
    }
}


#' Read A Date Range From The Cache
#'    Cached rows come from Supabase; today's rows, when the range includes today, come from `cache_session`.
#'
#' @param metric_name - character, a name in CACHE_METRICS
#' @param cache_session - environment from new_cache_session()
#' @param start_date - Date, inclusive
#' @param end_date - Date, inclusive, at most today
#' @param today - Date, the current local date
#'
#' @return tibble - same columns and classes as the metric's fetcher
read_cached_range <- function(metric_name, cache_session, start_date, end_date, today) {
    metric           <- CACHE_METRICS[[metric_name]]
    last_stored_date <- min(end_date, today - 1)
    
    stored_rows <- parse_supabase_columns(list(), metric$column_types)
    if (start_date <= last_stored_date) {
        stored_rows <- supabase_select(cache_table_name(metric_name),
                                       metric$column_types,
                                       metric$key_columns,
                                       build_date_range_filters(start_date, last_stored_date)) |>
            decode_null_keys(metric$null_key_placeholders)
    }
    
    today_rows <- NULL
    if (end_date >= today) {
        today_rows <- cache_session$today_rows[[metric_name]]
    }
    
    bind_rows(stored_rows, today_rows)
}


#' Get A Metric Over A Date Range Through The Cache
#'    Fetches from Google only the intervals the cache lacks (see compute_fetch_intervals()), stores them in Supabase,
#'    then serves the whole range from Supabase. If Supabase fails, the first failure is recorded in
#'    `cache_session$failure_message`, Supabase is skipped for the rest of the session, and the full range is fetched
#'    live from Google. Google errors are not handled here. In dev-offline mode the fetcher is called directly.
#'
#' @param metric_name - character, a name in CACHE_METRICS
#' @param cache_session - environment from new_cache_session()
#' @param access_token - character, Google Health API OAuth2 access token
#' @param start_date - Date or "YYYY-MM-DD" string, inclusive
#' @param end_date - Date or "YYYY-MM-DD" string, inclusive; anything after today is dropped
#'
#' @return tibble - same columns and classes as the metric's fetcher
get_cached_metric <- function(metric_name, cache_session, access_token, start_date, end_date) {
    stopifnot(metric_name %in% names(CACHE_METRICS))
    
    metric     <- CACHE_METRICS[[metric_name]]
    start_date <- as_date(start_date)
    end_date   <- as_date(end_date)
    
    fetch_live <- function() {
        metric$fetch(access_token = access_token, start_date = start_date, end_date = end_date)
    }
    
    cache_bypassed <- (identical(APP_CONFIG, "dev-offline") || cache_session$supabase_disabled)
    if (cache_bypassed) {
        return(fetch_live())
    }
    
    tryCatch(
        {
            today        <- local_today()
            request_end  <- min(end_date, today)
            coverage     <- load_coverage(metric_name, cache_session)
            intervals    <- compute_fetch_intervals(coverage$covered_from,
                                                    coverage$covered_through,
                                                    start_date,
                                                    request_end,
                                                    today,
                                                    LATE_SYNC_BUFFER_DAYS,
                                                    isTRUE(cache_session$tail_synced[[metric_name]] == today))
            
            for (interval in intervals) {
                sync_interval(metric_name, interval, cache_session, access_token, today)
            }
            
            read_cached_range(metric_name, cache_session, start_date, request_end, today)
        },
        supabase_error = function(e) {
            cache_session$supabase_disabled <- TRUE
            cache_session$failure_message   <- conditionMessage(e)
            fetch_live()
        }
    )
}
