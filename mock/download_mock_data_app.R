library(shiny)
library(glue)
library(httr2)
library(processx)
library(here)
library(later)

source(here("shiny_app", "R", "time_utils.R"), local = TRUE)
source(here("shiny_app", "R", "oauth.R"),      local = TRUE)
source(here("mock", "download_mock_data.R"), local = TRUE)

# Logs in with Google, starts an ngrok tunnel for the OAuth redirect, then calls download_mock_data(). The tunnel is
# stopped once the download finishes (success or failure) and on app shutdown.
#
# Requires ngrok on PATH with an authtoken configured, and REDIRECT_URI (.Renviron) pointing at the ngrok domain -
# see README's "ngrok Setup for Local OAuth Testing". here() needs a project-root marker (.Rproj, .git, or an
# empty .here file).
#
# Usage:
#   shiny::runApp(here::here("mock", "download_mock_data_app.R"), port = 8100, launch.browser = TRUE)

CLIENT_ID     <- Sys.getenv("CLIENT_ID")
CLIENT_SECRET <- Sys.getenv("CLIENT_SECRET")
REDIRECT_URI  <- Sys.getenv("REDIRECT_URI")
SCOPE         <- Sys.getenv("SCOPE")
AUTH_URL      <- "https://accounts.google.com/o/oauth2/v2/auth"
TOKEN_URL     <- "https://oauth2.googleapis.com/token"
USER_TZ       <- "America/Vancouver"

APP_CONFIG      <- "dev-online"
MOCK_OUTPUT_DIR <- here("mock", "data")
NGROK_PORT      <- 8100


#' Extract The ngrok Domain From REDIRECT_URI
#'    e.g. "https://foo.ngrok-free.dev/" -> "foo.ngrok-free.dev"
#'
#' @param redirect_uri - character, the app's REDIRECT_URI env var
#'
#' @return character
extract_ngrok_domain <- function(redirect_uri) {
    domain <- sub("^https?://", "", redirect_uri)
    sub("/$", "", domain)
}


#' Start An ngrok Tunnel
#'    Launches `ngrok http --domain=<domain> <port>` and polls ngrok's local API (127.0.0.1:4040) until the tunnel
#'    is up or timeout_secs elapses.
#'
#' @param domain - character, the ngrok static domain (no scheme)
#' @param port - integer, local port to tunnel
#' @param timeout_secs - numeric, max seconds to wait, default 15
#'
#' @return processx::process
start_ngrok_tunnel <- function(domain, port, timeout_secs = 15) {
    ngrok_process <- process$new(
        "ngrok",
        c("http", glue("--domain={domain}"), as.character(port)),
        stdout = "|",
        stderr = "|"
    )
    
    deadline <- (Sys.time() + timeout_secs)
    repeat {
        if (!ngrok_process$is_alive()) {
            stop(glue(
                "ngrok exited immediately - check the domain and authtoken. stderr: ",
                "{paste(ngrok_process$read_all_error_lines(), collapse = ' ')}"
            ), call. = FALSE)
        }
        
        tunnel_up <- tryCatch({
            resp <- request("http://127.0.0.1:4040/api/tunnels") |> req_perform()
            NROW(resp_body_json(resp)$tunnels) > 0
        }, error = function(e) FALSE)
        
        if (tunnel_up) {
            break
        }
        if (Sys.time() > deadline) {
            stop("Timed out waiting for the ngrok tunnel to come up.", call. = FALSE)
        }
        Sys.sleep(0.5)
    }
    
    ngrok_process
}


#' Stop An ngrok Tunnel
#'
#' @param ngrok_process - processx::process or NULL, as returned by start_ngrok_tunnel()
#'
#' @return NULL
stop_ngrok_tunnel <- function(ngrok_process) {
    if (!is.null(ngrok_process) && ngrok_process$is_alive()) {
        ngrok_process$kill()
    }
    NULL
}


ngrok_start_error <- NULL
ngrok_process <- tryCatch(
    start_ngrok_tunnel(extract_ngrok_domain(REDIRECT_URI), NGROK_PORT),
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