library(here)
library(dplyr)
library(tibble)
library(lubridate)
library(glue)

# Standalone checks for shiny_app/R/supabase_cache.R: no network, Supabase and Google are replaced with in-memory
# fakes. Run from anywhere with: Rscript tests/test_supabase_cache.R

APP_CONFIG    <- "dev-online"
USER_TIMEZONE <- "America/Vancouver"

source(here("shiny_app", "R", "time_utils.R"))
source(here("shiny_app", "R", "google_health_api.R"))
source(here("shiny_app", "R", "supabase_client.R"))
source(here("shiny_app", "R", "supabase_cache.R"))

TODAY <- as.Date("2026-10-16")
local_today <- function() TODAY

failures <- 0
expect <- function(label, condition) {
    passed <- isTRUE(condition)
    if (!passed) {
        failures <<- failures + 1
    }
    message(glue("{if (passed) 'PASS' else 'FAIL'}  {label}"))
}

d <- as.Date

# Date vectors can be integer- or double-backed depending on R version and how they were built, so compare by value.
same_dates <- function(actual, expected) {
    inherits(actual, "Date") && isTRUE(all.equal(as.numeric(actual), as.numeric(expected)))
}

# ---- compute_fetch_intervals ----

intervals_for <- function(from, through, start, end, tail_synced = FALSE) {
    compute_fetch_intervals(d(from), d(through), d(start), d(end), TODAY, 3, tail_synced)
}
as_text <- function(intervals) {
    vapply(intervals, function(i) glue("{i$start}..{i$end}"), character(1))
}

expect("cold cache fetches the requested range",
       identical(as_text(intervals_for(NA, NA, "2026-10-01", "2026-10-16")), "2026-10-01..2026-10-16"))
expect("warm cache, request away from the tail: nothing to fetch",
       length(intervals_for("2025-01-01", "2026-10-15", "2026-01-01", "2026-01-31")) == 0)
expect("request reaching the tail re-fetches the buffer through today",
       identical(as_text(intervals_for("2025-01-01", "2026-10-15", "2026-10-01", "2026-10-16")), "2026-10-13..2026-10-16"))
expect("tail already synced this session: nothing to fetch",
       length(intervals_for("2025-01-01", "2026-10-15", "2026-10-01", "2026-10-16", tail_synced = TRUE)) == 0)
expect("request starting before the cache fetches up to the cached start",
       identical(as_text(intervals_for("2025-01-01", "2026-10-15", "2024-12-01", "2025-02-01")), "2024-12-01..2024-12-31"))
expect("request wholly before the cache bridges to the cached start",
       identical(as_text(intervals_for("2025-01-01", "2026-10-15", "2024-06-01", "2024-06-30")), "2024-06-01..2024-12-31"))
expect("earlier gap and tail are both returned, in order",
       identical(as_text(intervals_for("2025-01-01", "2026-10-15", "2024-12-01", "2026-10-16")),
                 c("2024-12-01..2024-12-31", "2026-10-13..2026-10-16")))
expect("tail never starts before the cached start",
       identical(as_text(intervals_for("2026-10-15", "2026-10-15", "2026-10-15", "2026-10-16")), "2026-10-15..2026-10-16"))
expect("request after stale coverage is bridged by the tail",
       identical(as_text(intervals_for("2025-01-01", "2026-06-01", "2026-09-01", "2026-09-30")), "2026-05-30..2026-10-16"))

# ---- Fakes ----

fake_db           <- list()
fake_db_failing   <- FALSE
fake_db_calls     <- 0
fetch_log         <- list()
data_version      <- 0
google_failing    <- FALSE

fake_filter_value <- function(expression) sub("^[^.]+\\.[^.]+\\.", "", expression)

supabase_select <- function(table, column_types, order_columns, filter_expressions = character()) {
    fake_db_calls <<- fake_db_calls + 1
    if (fake_db_failing) {
        stop_supabase_error("fake Supabase is down")
    }
    
    rows <- fake_db[[table]] %||% parse_supabase_columns(list(), column_types)
    for (expression in filter_expressions) {
        value <- fake_filter_value(expression)
        if (grepl("^date\\.gte\\.", expression)) {
            rows <- filter(rows, date >= d(value))
        } else if (grepl("^date\\.lte\\.", expression)) {
            rows <- filter(rows, date <= d(value))
        } else if (grepl("^metric\\.eq\\.", expression)) {
            rows <- filter(rows, metric == value)
        }
    }
    
    rows |>
        arrange(across(all_of(order_columns))) |>
        select(all_of(names(column_types)))
}

supabase_upsert <- function(table, rows, key_columns) {
    fake_db_calls <<- fake_db_calls + 1
    if (fake_db_failing) {
        stop_supabase_error("fake Supabase is down")
    }
    
    null_keys <- vapply(key_columns, function(column) anyNA(rows[[column]]), logical(1))
    if (any(null_keys)) {
        stop_supabase_error(glue("null value in key column {names(null_keys)[null_keys][1]} violates not-null constraint"))
    }
    
    existing <- fake_db[[table]]
    if (!is.null(existing)) {
        existing <- anti_join(existing, rows, by = key_columns)
    }
    fake_db[[table]] <<- bind_rows(existing, rows)
    
    invisible(NROW(rows))
}

fake_steps_fetch <- function(access_token, start_date, end_date) {
    fetch_log[[length(fetch_log) + 1]] <<- list(metric = "steps", start = start_date, end = end_date)
    if (google_failing) {
        stop("fake Google is down")
    }
    
    dates <- seq(start_date, end_date, by = "day")
    tibble(date = dates, steps = as.integer((as.numeric(dates) %% 1000) + data_version))
}

fake_zones_fetch <- function(access_token, start_date, end_date) {
    fetch_log[[length(fetch_log) + 1]] <<- list(metric = "time_in_heart_rate_zones", start = start_date, end = end_date)
    dates <- seq(start_date, end_date, by = "day")
    tibble(date            = rep(dates, each = 2),
           heart_rate_zone = rep(c("LIGHT", "PEAK"), times = length(dates)),
           minutes         = rep(c(10, 2), times = length(dates)) + data_version)
}

fake_sleep_fetch <- function(access_token, start_date, end_date) {
    fetch_log[[length(fetch_log) + 1]] <<- list(metric = "sleep_sessions", start = start_date, end = end_date)
    dates <- seq(start_date, end_date, by = "day")
    starts <- as.POSIXct(dates, tz = "UTC") + 3600
    staged <- tibble(date = rep(dates, each = 2), start_time_utc = rep(starts, each = 2),
                     end_time_utc = rep(starts + 28800, each = 2), sleep_stage = rep(c("LIGHT", "REM"), times = length(dates)),
                     stage_minutes = 100, minutes_asleep = 400, minutes_awake = 30, minutes_in_sleep_period = 430,
                     minutes_to_fall_asleep = 5, minutes_after_wake_up = 5, nap = FALSE)
    unstaged <- tibble(date = dates, start_time_utc = starts + 43200, end_time_utc = starts + 50400,
                       sleep_stage = NA_character_, stage_minutes = NA_real_, minutes_asleep = 171, minutes_awake = 13,
                       minutes_in_sleep_period = 184, minutes_to_fall_asleep = 0, minutes_after_wake_up = 0, nap = TRUE)
    bind_rows(staged, unstaged) |> arrange(date, start_time_utc)
}

CACHE_METRICS$steps$fetch                    <- fake_steps_fetch
CACHE_METRICS$sleep_sessions$fetch           <- fake_sleep_fetch
CACHE_METRICS$time_in_heart_rate_zones$fetch <- fake_zones_fetch

reset_world <- function() {
    fake_db         <<- list()
    fake_db_failing <<- FALSE
    fake_db_calls   <<- 0
    fetch_log       <<- list()
    data_version    <<- 0
    google_failing  <<- FALSE
    APP_CONFIG      <<- "dev-online"
}

fetched_ranges <- function() {
    vapply(fetch_log, function(f) glue("{f$start}..{f$end}"), character(1))
}

get_steps <- function(session, start, end) {
    get_cached_metric("steps", session, "token", start, end)
}

# ---- Engine ----

reset_world()
session <- new_cache_session()
first_result <- get_steps(session, "2026-10-01", "2026-10-16")
expect("cold: one Google call for the requested range", identical(fetched_ranges(), "2026-10-01..2026-10-16"))
expect("cold: result covers every day including today", same_dates(first_result$date, seq(d("2026-10-01"), TODAY, by = "day")))
expect("cold: stored rows stop at yesterday", max(fake_db$google_health_steps$date) == d("2026-10-15"))
expect("cold: coverage is [first day, yesterday]",
       with(fake_db[[COVERAGE_TABLE]], (covered_from == d("2026-10-01")) && (covered_through == d("2026-10-15"))))
expect("cold: result classes match the fetcher", identical(sapply(first_result, class), sapply(fake_steps_fetch("t", TODAY, TODAY), class)))

calls_before <- length(fetch_log)
second_result <- get_steps(session, "2026-10-01", "2026-10-16")
expect("same session, same range: no Google call", length(fetch_log) == calls_before)
expect("same session, same range: identical result", identical(first_result, second_result))

data_version <- 5
new_session  <- new_cache_session()
refreshed    <- get_steps(new_session, "2026-10-01", "2026-10-16")
expect("new session: only the buffered tail is fetched", identical(tail(fetched_ranges(), 1), "2026-10-13..2026-10-16"))
expect("new session: late-arriving values overwrite cached days",
       (refreshed$steps[refreshed$date == d("2026-10-14")] == (as.numeric(d("2026-10-14")) %% 1000) + 5) &&
       (refreshed$steps[refreshed$date == d("2026-10-05")] == (as.numeric(d("2026-10-05")) %% 1000)))
expect("new session: coverage unchanged", fake_db[[COVERAGE_TABLE]]$covered_through == d("2026-10-15"))

past_view <- get_cached_metric("steps", new_cache_session(), "token", "2026-10-01", "2026-10-08")
expect("paging to a past range away from the tail makes no Google call", identical(tail(fetched_ranges(), 1), "2026-10-13..2026-10-16"))
expect("past range returns exactly its days", same_dates(past_view$date, seq(d("2026-10-01"), d("2026-10-08"), by = "day")))

n_calls <- length(fetch_log)
earlier <- get_steps(new_cache_session(), "2026-09-01", "2026-09-30")
expect("earlier request fetches only the missing days", identical(tail(fetched_ranges(), 1), "2026-09-01..2026-09-30"))
expect("earlier request extends coverage backwards",
       with(fake_db[[COVERAGE_TABLE]], (covered_from == d("2026-09-01")) && (covered_through == d("2026-10-15"))))

get_steps(new_cache_session(), "2026-08-01", "2026-08-15")
expect("request wholly before coverage bridges the gap", identical(tail(fetched_ranges(), 1), "2026-08-01..2026-08-31"))
expect("bridged coverage stays contiguous", fake_db[[COVERAGE_TABLE]]$covered_from == d("2026-08-01"))
expect("every day Aug 1 - Oct 15 is stored exactly once",
       same_dates(sort(fake_db$google_health_steps$date), seq(d("2026-08-01"), d("2026-10-15"), by = "day")))

future_end <- get_steps(new_cache_session(), "2026-10-10", "2026-10-20")
expect("end date after today is trimmed to today", max(future_end$date) == TODAY)

reset_world()
zones_session <- new_cache_session()
zones <- get_cached_metric("time_in_heart_rate_zones", zones_session, "token", "2026-10-10", "2026-10-16")
expect("multi-row metric: two rows per day", (NROW(zones) == 14) && all(count(zones, date)$n == 2))
data_version <- 1
zones_again <- get_cached_metric("time_in_heart_rate_zones", new_cache_session(), "token", "2026-10-10", "2026-10-16")
expect("multi-row metric: re-fetch replaces rows without duplicating", NROW(fake_db$google_health_time_in_heart_rate_zones) == 12)
expect("multi-row metric: refreshed minutes are served", all(zones_again$minutes[zones_again$date == d("2026-10-14")] == c(11, 3)))

# ---- Session spanning midnight ----

reset_world()
overnight_session <- new_cache_session()
get_steps(overnight_session, "2026-10-10", "2026-10-16")
TODAY <- d("2026-10-17")
fetch_log <- list()
next_day  <- get_steps(overnight_session, "2026-10-10", "2026-10-17")
expect("new day in the same session re-syncs the tail through the new today",
       identical(fetched_ranges(), "2026-10-13..2026-10-17"))
expect("new day: the previous day is now stored and coverage advanced",
       (max(fake_db$google_health_steps$date) == d("2026-10-16")) && (fake_db[[COVERAGE_TABLE]]$covered_through == d("2026-10-16")))
expect("new day: result runs through the new today", same_dates(next_day$date, seq(d("2026-10-10"), TODAY, by = "day")))
expect("new day: only the new today's rows are held in the session",
       all(overnight_session$today_rows$steps$date == TODAY))
TODAY <- d("2026-10-16")

# ---- Key columns that can be NA ----

reset_world()
sleep_session <- new_cache_session()
sleep_cold    <- get_cached_metric("sleep_sessions", sleep_session, "token", "2026-10-10", "2026-10-14")
expect("NA sleep_stage does not fail the upsert", !sleep_session$supabase_disabled && is.null(sleep_session$failure_message))
expect("NA sleep_stage is stored under its placeholder",
       all(c("LIGHT", "REM", "UNSTAGED") %in% fake_db$google_health_sleep_sessions$sleep_stage))
expect("sleep coverage advanced", fake_db[[COVERAGE_TABLE]]$covered_through == d("2026-10-14"))
sleep_warm <- get_cached_metric("sleep_sessions", new_cache_session(), "token", "2026-10-10", "2026-10-12")
expect("NA sleep_stage is restored on read", (sum(is.na(sleep_warm$sleep_stage)) == 3) && !("UNSTAGED" %in% sleep_warm$sleep_stage))
expect("cached sleep matches the live fetch",
       isTRUE(all.equal(sleep_warm, fake_sleep_fetch("t", d("2026-10-10"), d("2026-10-12")), check.attributes = FALSE)))

# ---- Failure handling ----

reset_world()
get_steps(new_cache_session(), "2026-10-01", "2026-10-16")
coverage_before <- fake_db[[COVERAGE_TABLE]]
fake_db_failing <- TRUE
fetch_log       <- list()
failing_session <- new_cache_session()
fallback        <- get_steps(failing_session, "2026-09-01", "2026-10-16")
expect("Supabase failure: full range fetched live", identical(fetched_ranges(), "2026-09-01..2026-10-16"))
expect("Supabase failure: result is complete", same_dates(fallback$date, seq(d("2026-09-01"), TODAY, by = "day")))
expect("Supabase failure: failure recorded and cache disabled",
       failing_session$supabase_disabled && grepl("fake Supabase is down", failing_session$failure_message))

fake_db_calls <- 0
get_steps(failing_session, "2026-09-01", "2026-10-16")
expect("after a failure Supabase is not tried again this session", fake_db_calls == 0)
expect("failure never changes stored coverage", identical(fake_db[[COVERAGE_TABLE]], coverage_before))

reset_world()
google_failing <- TRUE
google_error   <- tryCatch(get_steps(new_cache_session(), "2026-10-01", "2026-10-16"), error = function(e) e)
expect("Google errors propagate unchanged", (conditionMessage(google_error) == "fake Google is down") &&
       !inherits(google_error, "supabase_error"))
expect("Google failure does not advance coverage", is.null(fake_db[[COVERAGE_TABLE]]))

reset_world()
APP_CONFIG    <- "dev-offline"
offline       <- get_steps(new_cache_session(), "2026-10-01", "2026-10-16")
expect("dev-offline calls the fetcher directly and never touches Supabase", (fake_db_calls == 0) && (NROW(offline) == 16))

stopifnot(failures == 0)
message("All checks passed")
