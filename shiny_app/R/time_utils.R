library(lubridate)

# Requires USER_TZ (character, IANA timezone) to be defined in the global environment before local_today() is called.

#' Get Current Local Date
#'    Canonical "today" for the app - use this instead of Sys.Date() or as.Date(Sys.time()), neither of which reliably
#'    honor a target timezone.
#'
#' @return Date
local_today <- function() {
    as.Date(format(Sys.time(), tz = USER_TZ, "%Y-%m-%d"))
}


#' Default Start Date For The Download Date Range Picker
#'
#' @return Date
default_download_start_date <- function() {
    floor_date(local_today(), unit = "year") - years(1)
}
