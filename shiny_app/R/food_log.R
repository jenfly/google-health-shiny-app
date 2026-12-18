library(dplyr)
library(tibble)
library(glue)

# Requires APP_CONFIG, MOCK_LOCATION and FOOD_LOG_USER_ID to be defined in the global environment, and
# R/supabase_client.R to be sourced first. Reads the food-log app's `entries` table directly with the secret key, not
# through the Google Health cache (R/supabase_cache.R) - the data already lives in Supabase.

FOOD_LOG_ENTRIES_TABLE <- "entries"

# Optional in dev-offline: when this file is missing under MOCK_LOCATION, calories eaten is simply empty.
FOOD_LOG_MOCK_FILENAME <- "calories_eaten.csv"


#' Build An Empty Calories Eaten Tibble
#'
#' @return tibble with columns `date` (Date) and `calories_eaten_kcal` (numeric), zero rows
empty_calories_eaten <- function() {
    tibble(date = as.Date(character()), calories_eaten_kcal = numeric())
}


#' Read Mock Calories Eaten Data For Offline Mode
#'
#' @param start_date - Date, inclusive
#' @param end_date - Date, inclusive
#'
#' @return tibble - see get_daily_calories_eaten()
read_mock_calories_eaten <- function(start_date, end_date) {
    if (!file.exists(file.path(MOCK_LOCATION, FOOD_LOG_MOCK_FILENAME))) {
        return(empty_calories_eaten())
    }

    mock_data <- read_mock_csv(
        FOOD_LOG_MOCK_FILENAME, "calories eaten",
        required_cols = c("date", "calories_eaten_kcal"),
        coerce_fn     = function(df) {
            df |> mutate(date = as.Date(date), calories_eaten_kcal = as.numeric(calories_eaten_kcal))
        }
    )

    mock_data |>
        filter((date >= start_date) & (date <= end_date), !is.na(calories_eaten_kcal)) |>
        arrange(date)
}


#' Get Daily Calories Eaten From The Food Log
#'    Sums the calories of every live (not soft-deleted) entry per `log_date`. `log_date` is already the phone's local
#'    calendar date, so it is parsed straight from its "YYYY-MM-DD" string, never through a timezone. A day with no
#'    entries has no row - it is unlogged, not 0 kcal.
#'
#' @param start_date - Date, inclusive, a local date
#' @param end_date - Date, inclusive, a local date
#'
#' @return tibble with columns `date` (Date) and `calories_eaten_kcal` (numeric), one row per logged day, ascending.
#'   Raises a `supabase_error` if the read fails.
get_daily_calories_eaten <- function(start_date, end_date) {
    if (identical(APP_CONFIG, "dev-offline")) {
        return(read_mock_calories_eaten(start_date, end_date))
    }

    if (FOOD_LOG_USER_ID == "") {
        return(empty_calories_eaten())
    }

    entries <- supabase_select(
        FOOD_LOG_ENTRIES_TABLE,
        column_types       = c(log_date = "date", calories = "numeric"),
        order_columns      = "id",
        filter_expressions = c(glue("user_id.eq.{FOOD_LOG_USER_ID}"),
                               glue("log_date.gte.{format(start_date, '%Y-%m-%d')}"),
                               glue("log_date.lte.{format(end_date, '%Y-%m-%d')}"),
                               "deleted_at.is.null")
    )

    entries |>
        group_by(date = log_date) |>
        summarise(calories_eaten_kcal = sum(calories), .groups = "drop") |>
        arrange(date)
}


#' Get Daily Calories Eaten, Empty On Any Failure
#'    Calories eaten is an extra line on the Calories box, so a food-log failure must never take down calories burned
#'    or touch the Google Health cache's failure state - it is logged and treated as no entries.
#'
#' @param start_date - Date, inclusive
#' @param end_date - Date, inclusive
#'
#' @return tibble - see get_daily_calories_eaten()
get_daily_calories_eaten_or_empty <- function(start_date, end_date) {
    tryCatch(
        get_daily_calories_eaten(start_date, end_date),
        error = function(e) {
            message(glue("[food-log] calories eaten unavailable: {conditionMessage(e)}"))
            empty_calories_eaten()
        }
    )
}
