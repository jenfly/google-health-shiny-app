library(here)
library(dplyr)
library(tibble)
library(lubridate)
library(glue)

# Standalone checks for calories eaten (shiny_app/R/food_log.R), the Calories and Weight plots, and the custom range
# cookie helpers. No network: supabase_select() is replaced with a fake. Run from anywhere with:
# Rscript tests/test_food_log.R

APP_CONFIG       <- "dev-online"
USER_TIMEZONE    <- "America/Vancouver"
MOCK_LOCATION    <- tempfile("mock_")
FOOD_LOG_USER_ID <- "11111111-2222-3333-4444-555555555555"

source(here("shiny_app", "R", "time_utils.R"))
source(here("shiny_app", "R", "mock_data.R"))
source(here("shiny_app", "R", "supabase_client.R"))
source(here("shiny_app", "R", "food_log.R"))
source(here("shiny_app", "R", "metrics_helpers.R"))

failures <- 0
expect <- function(label, condition) {
    passed <- isTRUE(condition)
    if (!passed) {
        failures <<- failures + 1
    }
    message(glue("{if (passed) 'PASS' else 'FAIL'}  {label}"))
}

d <- as.Date

# ---- Fake Supabase ----
select_calls <- list()
fake_rows    <- tibble(log_date = d(c("2026-12-01", "2026-12-01", "2026-12-03")), calories = c(400, 650.5, 1200))
fake_error   <- FALSE

supabase_select <- function(table, column_types, order_columns, filter_expressions = character()) {
    select_calls[[length(select_calls) + 1]] <<- list(table = table, column_types = column_types,
                                                       filters = filter_expressions)
    if (fake_error) {
        stop_supabase_error("Supabase select from entries failed: HTTP 500")
    }
    fake_rows
}

# ---- get_daily_calories_eaten() ----
eaten <- get_daily_calories_eaten(d("2026-12-01"), d("2026-12-07"))
call  <- select_calls[[1]]

expect("reads the entries table", identical(call$table, "entries"))
expect("filters on the user id", glue("user_id.eq.{FOOD_LOG_USER_ID}") %in% call$filters)
expect("filters on the local start date", "log_date.gte.2026-12-01" %in% call$filters)
expect("filters on the local end date", "log_date.lte.2026-12-07" %in% call$filters)
expect("skips soft-deleted entries", "deleted_at.is.null" %in% call$filters)
expect("log_date is parsed as a plain date", identical(call$column_types[["log_date"]], "date"))
expect("sums calories per day", identical(eaten$calories_eaten_kcal, c(1050.5, 1200)))
expect("unlogged days have no row", identical(eaten$date, d(c("2026-12-01", "2026-12-03"))))
expect("returns date and calories_eaten_kcal", identical(names(eaten), c("date", "calories_eaten_kcal")))

select_calls <- list()
fake_rows    <- tibble(log_date = as.Date(character()), calories = numeric())
eaten        <- get_daily_calories_eaten(d("2026-12-01"), d("2026-12-07"))
expect("no entries gives zero rows", NROW(eaten) == 0)
expect("no entries keeps the column types", is.Date(eaten$date) && is.numeric(eaten$calories_eaten_kcal))

select_calls <- list()
fake_error   <- TRUE
eaten        <- suppressMessages(get_daily_calories_eaten_or_empty(d("2026-12-01"), d("2026-12-07")))
expect("a failed read gives an empty result", NROW(eaten) == 0)
expect("a failed read is attempted once", length(select_calls) == 1)
fake_error <- FALSE

select_calls     <- list()
FOOD_LOG_USER_ID <- ""
eaten            <- get_daily_calories_eaten(d("2026-12-01"), d("2026-12-07"))
expect("unset FOOD_LOG_USER_ID makes no call", length(select_calls) == 0)
expect("unset FOOD_LOG_USER_ID gives an empty result", NROW(eaten) == 0)
FOOD_LOG_USER_ID <- "11111111-2222-3333-4444-555555555555"

select_calls <- list()
APP_CONFIG   <- "dev-offline"
eaten        <- get_daily_calories_eaten(d("2026-12-01"), d("2026-12-07"))
expect("dev-offline makes no call", length(select_calls) == 0)
expect("dev-offline without a mock CSV is empty", NROW(eaten) == 0)

dir.create(MOCK_LOCATION)
write.csv(data.frame(date = c("2026-11-30", "2026-12-02", "2026-12-05"), calories_eaten_kcal = c(1800, 2100, 1900)),
          file.path(MOCK_LOCATION, "calories_eaten.csv"), row.names = FALSE)
eaten <- get_daily_calories_eaten(d("2026-12-01"), d("2026-12-07"))
expect("dev-offline reads the mock CSV within the range", identical(eaten$date, d(c("2026-12-02", "2026-12-05"))))
APP_CONFIG <- "dev-online"

# ---- build_calories_plot() ----
burned_df <- tibble(date = seq(d("2026-12-01"), d("2026-12-07"), by = "day"),
                    total_calories_kcal = c(2200, 2300, NA, 2250, 2400, 2100, 2350))
eaten_df  <- tibble(date = d(c("2026-12-01", "2026-12-02", "2026-12-05")), calories_eaten_kcal = c(1800, 2100, 1900))

built  <- plotly_build(build_calories_plot(burned_df, eaten_df, "day", "calendar", d("2026-12-01"), d("2026-12-07"),
                                           "Sunday", full_screen = TRUE))$x
traces <- built$data
expect("two traces, Burned then Eaten", identical(vapply(traces, \(t) t$name, ""), c("Burned", "Eaten")))
# plotly_build() drops NA points but keeps one NA wherever a run was dropped, which is what breaks the line.
expect("eaten points are the logged days", identical(traces[[2]]$x[!is.na(traces[[2]]$y)], eaten_df$date))
expect("unlogged eaten days break the line", identical(as.numeric(traces[[2]]$y), c(1800, 2100, NA, 1900)))
expect("legend shows full screen", isTRUE(built$layout$showlegend))
expect("day title covers both lines", identical(built$layout$title$text, "Calories"))

built  <- plotly_build(build_calories_plot(burned_df, eaten_df, "week", "custom", d("2026-11-01"), d("2026-12-07"),
                                           "Sunday", full_screen = TRUE))$x
traces <- built$data
expect("week buckets share the x axis", identical(as.integer(traces[[1]]$x), c(5L, 6L)) &&
           identical(as.integer(traces[[2]]$x), 5L))
expect("week averages only logged days", isTRUE(all.equal(as.numeric(traces[[2]]$y), mean(c(1800, 2100, 1900)))))
expect("week title covers both lines", identical(built$layout$title$text, "Avg Calories per Day"))

built <- plotly_build(build_calories_plot(burned_df, eaten_df[0, ], "month", "custom", d("2026-06-01"),
                                          d("2026-12-07"), "Sunday"))$x
expect("no entries still plots burned", any(!is.na(built$data[[1]]$y)) && !any(is.finite(unlist(built$data[[2]]$y))))

# ---- build_weight_plot() ----
weight_df <- tibble(date = d(c("2026-12-01", "2026-12-02", "2026-12-04")), weight_lbs = c(171.23456, 170.98765, 170.5))
for (granularity in c("day", "week", "month")) {
    built <- plotly_build(build_weight_plot(weight_df, granularity, "custom", d("2026-10-01"), d("2026-12-07"),
                                            "Sunday", weight_goal = 165.25, full_screen = TRUE))$x
    y     <- built$data[[1]]$y
    expect(glue("weight rounded to 1 decimal at {granularity}"), isTRUE(all.equal(y[!is.na(y)], round(y[!is.na(y)], 1))))
    expect(glue("weight hover is 1 decimal at {granularity}"), identical(built$layout$yaxis$hoverformat, ".1f"))
}

# ---- Custom range cookie ----
expect("cookie round trip",
       identical(parse_custom_range_cookie(format_custom_range_cookie(d("2026-09-05"), d("2026-12-17"))),
                 d(c("2026-09-05", "2026-12-17"))))
expect("missing cookie is NULL", is.null(parse_custom_range_cookie(NULL)))
expect("garbage cookie is NULL", is.null(parse_custom_range_cookie("not-a-range")))
expect("impossible date is NULL", is.null(parse_custom_range_cookie("2026-02-30_2026-03-01")))
expect("trailing junk is NULL", is.null(parse_custom_range_cookie("2026-01-01x_2026-02-01")))
expect("start after end is NULL", is.null(parse_custom_range_cookie("2026-12-01_2026-11-01")))
expect("one-day range is valid", identical(parse_custom_range_cookie("2026-12-01_2026-12-01"), d(c("2026-12-01", "2026-12-01"))))

message(glue("\n{failures} failure(s)"))
quit(status = if (failures > 0) 1 else 0)
