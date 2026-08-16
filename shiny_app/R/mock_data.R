library(dplyr)
library(tibble)
library(lubridate)

# Called from R/google_health_api.R's get_daily_*()/get_exercise_data() functions when APP_CONFIG == "dev-offline".

#' Read Mock Daily Steps Data For Offline Mode
#'
#' @param start_date Date, inclusive.
#' @param end_date Date, inclusive.
#' @return A tibble with columns `date` (Date) and `steps` (integer), one row per day in [start_date, end_date], sourced
#'   from the mock CSV.
read_mock_steps <- function(start_date, end_date) {
    mock_path <- file.path(MOCK_LOCATION, "daily_steps.csv")
    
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
                "Failed to read mock steps file '%s': %s",
                mock_path, conditionMessage(e)
            ), call. = FALSE)
        }
    )
    
    if (!all(c("date", "steps") %in% names(mock_data))) {
        stop(sprintf(
            "Mock steps file '%s' must contain 'date' and 'steps' columns; found: %s",
            mock_path, paste(names(mock_data), collapse = ", ")
        ), call. = FALSE)
    }
    
    mock_data <- tryCatch(
        mock_data |>
            mutate(
                date = as.Date(date),
                steps = as.integer(steps)
            ),
        error = function(e) {
            stop(sprintf(
                "Mock steps file '%s' has malformed 'date' or 'steps' values: %s",
                mock_path, conditionMessage(e)
            ), call. = FALSE)
        }
    )
    
    # Fill missing days with 0, matching the live API path.
    all_days <- tibble(date = seq(start_date, end_date, by = "day"))
    all_days |>
        left_join(mock_data |> select(date, steps), by = "date") |>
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
    mock_path <- file.path(MOCK_LOCATION, "exercise_sessions.csv")
    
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
                "Failed to read mock exercise file '%s': %s",
                mock_path, conditionMessage(e)
            ), call. = FALSE)
        }
    )
    
    required_cols <- c("date", "start_time_utc", "exercise_type", "active_duration_min", "steps", "avg_heart_rate_bpm")
    if (!all(required_cols %in% names(mock_data))) {
        stop(sprintf(
            "Mock exercise file '%s' must contain columns %s; found: %s",
            mock_path,
            paste(required_cols, collapse = ", "),
            paste(names(mock_data), collapse = ", ")
        ), call. = FALSE)
    }
    
    mock_data <- tryCatch(
        mock_data |>
            as_tibble() |>
            mutate(
                date                 = as_date(date),
                # No offset in the CSV text - parse explicitly as UTC.
                start_time_utc       = ymd_hms(start_time_utc, tz = "UTC"),
                exercise_type        = as.character(exercise_type),
                active_duration_min  = as.numeric(active_duration_min),
                steps                = as.integer(steps),
                avg_heart_rate_bpm   = as.integer(avg_heart_rate_bpm)
            ) |>
            select(all_of(required_cols)),
        error = function(e) {
            stop(sprintf(
                "Mock exercise file '%s' has malformed column values: %s",
                mock_path, conditionMessage(e)
            ), call. = FALSE)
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


#' Read Mock Daily Resting Heart Rate Data For Offline Mode
#'
#' @param start_date Date, inclusive.
#' @param end_date Date, inclusive.
#'
#' @return A tibble matching get_daily_resting_heart_rate()'s output, trimmed to rows with `date` in [start_date,
#'   end_date].
read_mock_resting_heart_rate <- function(start_date, end_date) {
    mock_path <- file.path(MOCK_LOCATION, "resting_heart_rate.csv")
    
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
                "Failed to read mock resting heart rate file '%s': %s",
                mock_path, conditionMessage(e)
            ), call. = FALSE)
        }
    )
    
    required_cols <- c("date", "resting_heart_rate_bpm", "calculation_method")
    if (!all(required_cols %in% names(mock_data))) {
        stop(sprintf(
            "Mock resting heart rate file '%s' must contain columns %s; found: %s",
            mock_path,
            paste(required_cols, collapse = ", "),
            paste(names(mock_data), collapse = ", ")
        ), call. = FALSE)
    }
    
    mock_data <- tryCatch(
        mock_data |>
            as_tibble() |>
            mutate(
                date                   = as_date(date),
                resting_heart_rate_bpm = as.integer(resting_heart_rate_bpm),
                calculation_method     = as.character(calculation_method)
            ) |>
            select(all_of(required_cols)),
        error = function(e) {
            stop(sprintf(
                "Mock resting heart rate file '%s' has malformed column values: %s",
                mock_path, conditionMessage(e)
            ), call. = FALSE)
        }
    )
    
    mock_data |>
        filter((date >= start_date) & (date <= end_date)) |>
        arrange(date)
}


#' Read Mock Daily Time In Heart Rate Zones Data For Offline Mode
#'
#' @param start_date Date, inclusive.
#' @param end_date Date, inclusive.
#'
#' @return A tibble matching get_daily_time_in_heart_rate_zones()'s output, trimmed to rows with `date` in [start_date,
#'   end_date].
read_mock_time_in_heart_rate_zones <- function(start_date, end_date) {
    mock_path <- file.path(MOCK_LOCATION, "time_in_heart_rate_zones.csv")
    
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
                "Failed to read mock time in heart rate zones file '%s': %s",
                mock_path, conditionMessage(e)
            ), call. = FALSE)
        }
    )
    
    required_cols <- c("date", "heart_rate_zone", "minutes")
    if (!all(required_cols %in% names(mock_data))) {
        stop(sprintf(
            "Mock time in heart rate zones file '%s' must contain columns %s; found: %s",
            mock_path,
            paste(required_cols, collapse = ", "),
            paste(names(mock_data), collapse = ", ")
        ), call. = FALSE)
    }
    
    mock_data <- tryCatch(
        mock_data |>
            as_tibble() |>
            mutate(
                date            = as_date(date),
                heart_rate_zone = as.character(heart_rate_zone),
                minutes         = as.numeric(minutes)
            ) |>
            select(all_of(required_cols)),
        error = function(e) {
            stop(sprintf(
                "Mock time in heart rate zones file '%s' has malformed column values: %s",
                mock_path, conditionMessage(e)
            ), call. = FALSE)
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
    mock_path <- file.path(MOCK_LOCATION, "total_calories.csv")
    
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
                "Failed to read mock total calories file '%s': %s",
                mock_path, conditionMessage(e)
            ), call. = FALSE)
        }
    )
    
    required_cols <- c("date", "total_calories_kcal")
    if (!all(required_cols %in% names(mock_data))) {
        stop(sprintf(
            "Mock total calories file '%s' must contain columns %s; found: %s",
            mock_path,
            paste(required_cols, collapse = ", "),
            paste(names(mock_data), collapse = ", ")
        ), call. = FALSE)
    }
    
    mock_data <- tryCatch(
        mock_data |>
            as_tibble() |>
            mutate(
                date                 = as.Date(date),
                total_calories_kcal = as.numeric(total_calories_kcal)
            ) |>
            select(all_of(required_cols)),
        error = function(e) {
            stop(sprintf(
                "Mock total calories file '%s' has malformed column values: %s",
                mock_path, conditionMessage(e)
            ), call. = FALSE)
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
    mock_path <- file.path(MOCK_LOCATION, "heart_rate_zone_definitions.csv")
    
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
                "Failed to read mock heart rate zone definitions file '%s': %s",
                mock_path, conditionMessage(e)
            ), call. = FALSE)
        }
    )
    
    required_cols <- c("date", "heart_rate_zone", "min_bpm", "max_bpm")
    if (!all(required_cols %in% names(mock_data))) {
        stop(sprintf(
            "Mock heart rate zone definitions file '%s' must contain columns %s; found: %s",
            mock_path,
            paste(required_cols, collapse = ", "),
            paste(names(mock_data), collapse = ", ")
        ), call. = FALSE)
    }
    
    mock_data <- tryCatch(
        mock_data |>
            as_tibble() |>
            mutate(
                date            = as_date(date),
                heart_rate_zone = as.character(heart_rate_zone),
                min_bpm         = as.integer(min_bpm),
                max_bpm         = as.integer(max_bpm)
            ) |>
            select(all_of(required_cols)),
        error = function(e) {
            stop(sprintf(
                "Mock heart rate zone definitions file '%s' has malformed column values: %s",
                mock_path, conditionMessage(e)
            ), call. = FALSE)
        }
    )
    
    mock_data |>
        filter((date >= start_date) & (date <= end_date)) |>
        arrange(date, heart_rate_zone)
}
