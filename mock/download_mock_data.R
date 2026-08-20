library(httr2)
library(purrr)
library(dplyr)
library(tibble)
library(lubridate)
library(glue)
library(here)

source(here("shiny_app", "R", "time_utils.R"),        local = TRUE)
source(here("shiny_app", "R", "mock_data.R"),         local = TRUE)
source(here("shiny_app", "R", "google_health_api.R"), local = TRUE)

# Matches app.R's Download dropdown. See download_mock_data_app.R for the Shiny app that supplies the access token.

MOCK_DOWNLOADS <- list(
    list(fetch_fn = get_daily_steps,                      filename = "daily_steps.csv",                 label = "steps"),
    list(fetch_fn = get_exercise_data,                     filename = "exercise_sessions.csv",           label = "exercise sessions"),
    list(fetch_fn = get_daily_resting_heart_rate,          filename = "resting_heart_rate.csv",          label = "resting heart rate"),
    list(fetch_fn = get_daily_time_in_heart_rate_zones,    filename = "time_in_heart_rate_zones.csv",    label = "time in heart rate zones"),
    list(fetch_fn = get_daily_total_calories,              filename = "total_calories.csv",              label = "total calories"),
    list(fetch_fn = get_daily_heart_rate_zone_definitions, filename = "heart_rate_zone_definitions.csv", label = "heart rate zone definitions"),
    list(fetch_fn = get_sleep_data,                        filename = "sleep_sessions.csv",              label = "sleep sessions"),
    list(fetch_fn = get_weight_data,                       filename = "weight.csv",                      label = "weight")
)


#' Download All Mock Data Files
#'    Fetches every data type over the app's default download date range and writes each to output_dir.
#'
#' @param access_token - character, a live Google Health API OAuth2 access token
#' @param output_dir - character, directory to write the CSVs into, created if missing
#'
#' @return tibble with columns `label`, `ok`, `rows` - one row per data type
download_mock_data <- function(access_token, output_dir = here("mock", "data")) {
    if (!dir.exists(output_dir)) {
        dir.create(output_dir, recursive = TRUE)
    }
    
    start_date <- default_download_start_date()
    end_date   <- local_today()
    
    message(glue("Downloading {start_date} to {end_date} into '{output_dir}/'"))
    
    results <- map_dfr(MOCK_DOWNLOADS, function(item) {
        message(glue("Fetching {item$label}..."))
        
        data_df <- tryCatch(
            item$fetch_fn(access_token = access_token, start_date = start_date, end_date = end_date),
            error = function(e) e
        )
        
        if (inherits(data_df, "error")) {
            message(glue("Failed to fetch {item$label}: {conditionMessage(data_df)}"))
            return(tibble(label = item$label, ok = FALSE, rows = NA_integer_))
        }
        
        out_path <- file.path(output_dir, item$filename)
        write.csv(data_df, out_path, row.names = FALSE)
        message(glue("Wrote {out_path} ({NROW(data_df)} rows)"))
        
        tibble(label = item$label, ok = TRUE, rows = NROW(data_df))
    })
    
    message(glue("Done - {sum(results$ok)}/{NROW(results)} files downloaded successfully."))
    
    results
}