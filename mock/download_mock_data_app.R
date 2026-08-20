library(shiny)
library(glue)
library(here)
library(later)

source(here("shiny_app", "R", "time_utils.R"), local = TRUE)
source(here("shiny_app", "R", "oauth.R"),      local = TRUE)
source(here("shiny_app", "R", "ngrok.R"),      local = TRUE)
source(here("mock", "download_mock_data.R"), local = TRUE)

# Logs in with Google, starts an ngrok tunnel for the OAuth redirect, then calls download_mock_data(). The tunnel is
# stopped once the download finishes (success or failure) and on app shutdown.
#
# Requires ngrok on PATH with an authtoken configured, and GOOGLE_HEALTH_REDIRECT_URI (.Renviron) pointing at the
# ngrok domain - see README's "ngrok Setup for Local OAuth Testing". here() needs a project-root marker (.Rproj,
# .git, or an empty .here file).
#
# NGROK_PORT (.Renviron, defaults to 8100) must match the port runApp() is started on.
#
# Usage:
#   shiny::runApp(here::here("mock", "download_mock_data_app.R"), port = 8100, launch.browser = TRUE)

GOOGLE_HEALTH_CLIENT_ID     <- Sys.getenv("GOOGLE_HEALTH_CLIENT_ID")
GOOGLE_HEALTH_CLIENT_SECRET <- Sys.getenv("GOOGLE_HEALTH_CLIENT_SECRET")
GOOGLE_HEALTH_REDIRECT_URI  <- Sys.getenv("GOOGLE_HEALTH_REDIRECT_URI")
GOOGLE_HEALTH_SCOPE         <- Sys.getenv("GOOGLE_HEALTH_SCOPE")
GOOGLE_HEALTH_AUTH_URL      <- "https://accounts.google.com/o/oauth2/v2/auth"
GOOGLE_HEALTH_TOKEN_URL     <- "https://oauth2.googleapis.com/token"
USER_TIMEZONE               <- Sys.getenv("USER_TIMEZONE", unset = "America/Vancouver")

APP_CONFIG      <- "dev-online"
MOCK_OUTPUT_DIR <- here("mock", "data")
NGROK_PORT      <- Sys.getenv("NGROK_PORT", unset = "8100")

ngrok_start_error <- NULL
ngrok_process <- tryCatch(
    start_ngrok_tunnel(extract_ngrok_domain(GOOGLE_HEALTH_REDIRECT_URI), NGROK_PORT),
    error = function(e) {
        ngrok_start_error <<- conditionMessage(e)
        NULL
    }
)

onStop(function() {
    stop_ngrok_tunnel(ngrok_process)
})

ui <- fluidPage(
    titlePanel("Download Mock Data"),
    uiOutput("status")
)

server <- function(input, output, session) {
    status <- reactiveVal(if (is.null(ngrok_start_error)) "login" else "error")
    
    observe({
        query <- parseQueryString(session$clientData$url_search)
        if (is.null(query$code) || !identical(status(), "login")) {
            return(NULL)
        }
        
        status("downloading")
        code <- query$code
        
        # later(delay = 0) yields so "downloading" reaches the browser before the blocking exchange + download below.
        later(function() {
            withReactiveDomain(session, isolate({
                tryCatch({
                    tok <- exchange_code(code)
                    download_mock_data(access_token = tok$access_token, output_dir = MOCK_OUTPUT_DIR)
                }, error = function(e) {
                    message(glue("Download failed: {conditionMessage(e)}"))
                }, finally = {
                    stop_ngrok_tunnel(ngrok_process)
                })
            }))
        }, delay = 0)
    })
    
    output$status <- renderUI({
        switch(status(),
               login       = tags$a(href = build_auth_url(), "Log in with Google", class = "btn btn-primary"),
               downloading = tags$p(glue("Downloading data into '{MOCK_OUTPUT_DIR}'... check the R console for progress.")),
               error       = tags$p(style = "color: red;", ngrok_start_error)
        )
    })
}

shinyApp(ui, server)