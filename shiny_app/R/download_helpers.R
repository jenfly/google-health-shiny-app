library(shiny)
library(glue)

#' Build A CSV Download Handler
#'    Fetches data via fetch_fn over the current date range, writing the result to CSV. Wraps the fetch in tryCatch so a
#'    failure shows a notification and halts the download instead of writing an empty or broken file.
#'
#' @param fetch_fn - function(access_token, start_date, end_date) - a get_daily_*()/get_exercise_data() data-fetching
#'   function
#' @param filename - character, the downloaded file's name
#' @param label - character, used in the progress and error messages
#' @param access_token - function() - returns the current OAuth2 access token (character), evaluated when the download
#'   starts
#' @param date_range - function() - returns the selected length-2 Date vector, evaluated when the download starts
#'
#' @return shiny download handler, as returned by downloadHandler()
make_download_handler <- function(fetch_fn, filename, label, access_token, date_range) {
    downloadHandler(
        filename = function() {
            filename
        },
        content = function(file) {
            req(date_range())
            
            data_df <- withProgress(
                message = glue("Fetching {label}..."),
                value   = 0.3,
                {
                    tryCatch(
                        fetch_fn(
                            access_token = access_token(),
                            start_date   = date_range()[1],
                            end_date     = date_range()[2]
                        ),
                        error = function(e) {
                            showNotification(
                                glue("Failed to fetch {label}: {conditionMessage(e)}"),
                                type     = "error",
                                duration = NULL
                            )
                            NULL
                        }
                    )
                }
            )
            
            req(data_df)
            write.csv(data_df, file, row.names = FALSE)
        }
    )
}
