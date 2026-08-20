library(dplyr)
library(tibble)
library(lubridate)

# Called from R/google_health_api.R's get_daily_*()/get_exercise_data() functions when APP_CONFIG == "dev-offline".

#' Read And Validate A Mock Data CSV
#'    Shared skeleton for the read_mock_*() functions below: locates the CSV under MOCK_LOCATION, checks it exists,
#'    reads it, verifies required_cols are present, then applies coerce_fn to fix column types before selecting down
#'    to required_cols. Each read_mock_*() wraps this with its own date-filtering/ordering (and, where the live API
#'    path can return sparse data, a zero-row column template) matching its corresponding live fetcher's output
#'    shape.
#'
#' @param filename - character, CSV filename under MOCK_LOCATION
#' @param label - character, human-readable data type name used in error messages, e.g. "steps"
#' @param required_cols - character vector, columns the CSV must contain
#' @param coerce_fn - function(tibble) -> tibble, applies column type coercions (via mutate())
#'
#' @return tibble, coerced and selected to required_cols
read_mock_csv <- function(filename, label, required_cols, coerce_fn) {
    mock_path <- file.path(MOCK_LOCATION, filename)

    if (!file.exists(mock_path)) {
        stop(sprintf(
            "APP_CONFIG=dev-offline but mock data file not found at '%s'. ",
            mock_path
        ), call. = FALSE)
    }

    mock_data <- tryCatch(
        read.csv(mock_path, stringsAsFactors = FALSE),
        error = function(e) {
            stop(sprintf(
                "Failed to read mock %s file '%s': %s",
                label, mock_path, conditionMessage(e)
            ), call. = FALSE)
        }
    )

    if (!all(required_cols %in% names(mock_data))) {
        stop(sprintf(
            "Mock %s file '%s' must contain columns %s; found: %s",
            label, mock_path,
            paste(required_cols, collapse = ", "),
            paste(names(mock_data), collapse = ", ")
        ), call. = FALSE)
    }

    tryCatch(
        mock_data |>
            as_tibble() |>
            coerce_fn() |>
            select(all_of(required_cols)),
        error = function(e) {
            stop(sprintf(
                "Mock %s file '%s' has malformed column values: %s",
                label, mock_path, conditionMessage(e)
            ), call. = FALSE)
        }
    )
}


#' Read Mock Daily Steps Data For Offline Mode
#'
#' @param start_date Date, inclusive.
#' @param end_date Date, inclusive.
#' @return A tibble with columns `date` (Date) and `steps` (integer), one row per day in [start_date, end_date], sourced
#'   from the mock CSV.
read_mock_steps <- function(start_date, end_date) {
    mock_data <- read_mock_csv(
        "daily_steps.csv", "steps",
        required_cols = c("date", "steps"),
        coerce_fn     = function(df) {
            df |> mutate(date = as.Date(date), steps = as.integer(steps))
        }
    )

    # Fill missing days with 0, matching the live API path.
    all_days <- tibble(date = seq(start_date, end_date, by = "day"))
    all_days |>
        left_join(mock_data, by = "date") |>
        mutate(steps = coalesce(steps, 0L)) |>
        arrange(date)
}


#' Read Mock Exercise Session Data For Offline Mode
#'
#' @param start_date Date, inclusive.
#' @param end_date Date, inclusive.
#'
#' @return A tibble matching get_exercise_data()'s output, trimmed to sessions with `date` in [start_date, end_date].
read_mock_exercise <- function(start_date, end_date) {
    mock_data <- read_mock_csv(
        "exercise_sessions.csv", "exercise",
        required_cols = c("date", "start_time_utc", "exercise_type", "active_duration_min", "steps",
                          "avg_heart_rate_bpm"),
        coerce_fn     = function(df) {
            df |>
                mutate(
                    date                 = as_date(date),
                    # No offset in the CSV text - parse explicitly as UTC.
                    start_time_utc       = ymd_hms(start_time_utc, tz = "UTC"),
                    exercise_type        = as.character(exercise_type),
                    active_duration_min  = as.numeric(active_duration_min),
                    steps                = as.integer(steps),
                    avg_heart_rate_bpm   = as.integer(avg_heart_rate_bpm)
                )
        }
    )

    # Zero-row template ensures consistent columns/types.
    exercise_columns_template <- tibble(
        date                 = as.Date(character()),
        start_time_utc       = as.POSIXct(character(), tz = "UTC"),
        exercise_type        = character(),
        active_duration_min  = numeric(),
        steps                = integer(),
        avg_heart_rate_bpm   = integer()
    )

    bind_rows(exercise_columns_template, mock_data) |>
        filter((date >= start_date) & (date <= end_date)) |>
        arrange(start_time_utc)
}


#' Read Mock Sleep Session Data For Offline Mode
#'
#' @param start_date Date, inclusive.
#' @param end_date Date, inclusive.
#'
#' @return A tibble matching get_sleep_data()'s output, trimmed to sessions with `date` in [start_date, end_date].
read_mock_sleep <- function(start_date, end_date) {
    mock_data <- read_mock_csv(
        "sleep_sessions.csv", "sleep",
        required_cols = c("date", "start_time_utc", "end_time_utc", "sleep_stage", "stage_minutes",
                          "minutes_asleep", "minutes_awake", "minutes_in_sleep_period", "minutes_to_fall_asleep",
                          "minutes_after_wake_up", "nap"),
        coerce_fn     = function(df) {
            df |>
                mutate(
                    date                    = as_date(date),
                    # No offset in the CSV text - parse explicitly as UTC.
                    start_time_utc          = ymd_hms(start_time_utc, tz = "UTC"),
                    end_time_utc            = ymd_hms(end_time_utc, tz = "UTC"),
                    sleep_stage             = as.character(sleep_stage),
                    stage_minutes           = as.numeric(stage_minutes),
                    minutes_asleep          = as.numeric(minutes_asleep),
                    minutes_awake           = as.numeric(minutes_awake),
                    minutes_in_sleep_period = as.numeric(minutes_in_sleep_period),
                    minutes_to_fall_asleep  = as.numeric(minutes_to_fall_asleep),
                    minutes_after_wake_up   = as.numeric(minutes_after_wake_up),
                    nap                     = as.logical(nap)
                )
        }
    )

    # Zero-row template ensures consistent columns/types.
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

    bind_rows(sleep_columns_template, mock_data) |>
        filter((date >= start_date) & (date <= end_date)) |>
        arrange(start_time_utc)
}


#' Read Mock Daily Resting Heart Rate Data For Offline Mode
#'
#' @param start_date Date, inclusive.
#' @param end_date Date, inclusive.
#'
#' @return A tibble matching get_daily_resting_heart_rate()'s output, trimmed to rows with `date` in [start_date,
#'   end_date].
read_mock_resting_heart_rate <- function(start_date, end_date) {
    mock_data <- read_mock_csv(
        "resting_heart_rate.csv", "resting heart rate",
        required_cols = c("date", "resting_heart_rate_bpm", "calculation_method"),
        coerce_fn     = function(df) {
            df |>
                mutate(
                    date                   = as_date(date),
                    resting_heart_rate_bpm = as.integer(resting_heart_rate_bpm),
                    calculation_method     = as.character(calculation_method)
                )
        }
    )

    mock_data |>
        filter((date >= start_date) & (date <= end_date)) |>
        arrange(date)
}


#' Read Mock Weight Data For Offline Mode
#'
#' @param start_date Date, inclusive.
#' @param end_date Date, inclusive.
#'
#' @return A tibble matching get_weight_data()'s output, trimmed to rows with `date` in [start_date, end_date].
read_mock_weight <- function(start_date, end_date) {
    mock_data <- read_mock_csv(
        "weight.csv", "weight",
        required_cols = c("date", "sample_time_utc", "weight_lbs", "notes"),
        coerce_fn     = function(df) {
            df |>
                mutate(
                    date            = as_date(date),
                    sample_time_utc = ymd_hms(sample_time_utc, tz = "UTC"),
                    weight_lbs      = as.numeric(weight_lbs),
                    notes           = as.character(notes)
                )
        }
    )

    mock_data |>
        filter((date >= start_date) & (date <= end_date)) |>
        arrange(sample_time_utc)
}


#' Read Mock Daily Time In Heart Rate Zones Data For Offline Mode
#'
#' @param start_date Date, inclusive.
#' @param end_date Date, inclusive.
#'
#' @return A tibble matching get_daily_time_in_heart_rate_zones()'s output, trimmed to rows with `date` in [start_date,
#'   end_date].
read_mock_time_in_heart_rate_zones <- function(start_date, end_date) {
    mock_data <- read_mock_csv(
        "time_in_heart_rate_zones.csv", "time in heart rate zones",
        required_cols = c("date", "heart_rate_zone", "minutes"),
        coerce_fn     = function(df) {
            df |>
                mutate(
                    date            = as_date(date),
                    heart_rate_zone = as.character(heart_rate_zone),
                    minutes         = as.numeric(minutes)
                )
        }
    )

    mock_data |>
        filter((date >= start_date) & (date <= end_date)) |>
        arrange(date, heart_rate_zone)
}


#' Read Mock Daily Total Calories Data For Offline Mode
#'
#' @param start_date Date, inclusive.
#' @param end_date Date, inclusive.
#'
#' @return A tibble matching get_daily_total_calories()'s output, trimmed to rows with `date` in [start_date, end_date].
read_mock_total_calories <- function(start_date, end_date) {
    mock_data <- read_mock_csv(
        "total_calories.csv", "total calories",
        required_cols = c("date", "total_calories_kcal"),
        coerce_fn     = function(df) {
            df |>
                mutate(
                    date                 = as.Date(date),
                    total_calories_kcal = as.numeric(total_calories_kcal)
                )
        }
    )

    mock_data |>
        filter((date >= start_date) & (date <= end_date)) |>
        arrange(date)
}


#' Read Mock Daily Heart Rate Zone Definitions Data For Offline Mode
#'
#' @param start_date Date, inclusive.
#' @param end_date Date, inclusive.
#'
#' @return A tibble matching get_daily_heart_rate_zone_definitions()'s output, trimmed to rows with `date` in
#'   [start_date, end_date].
read_mock_heart_rate_zone_definitions <- function(start_date, end_date) {
    mock_data <- read_mock_csv(
        "heart_rate_zone_definitions.csv", "heart rate zone definitions",
        required_cols = c("date", "heart_rate_zone", "min_bpm", "max_bpm"),
        coerce_fn     = function(df) {
            df |>
                mutate(
                    date            = as_date(date),
                    heart_rate_zone = as.character(heart_rate_zone),
                    min_bpm         = as.integer(min_bpm),
                    max_bpm         = as.integer(max_bpm)
                )
        }
    )

    mock_data |>
        filter((date >= start_date) & (date <= end_date)) |>
        arrange(date, heart_rate_zone)
}
