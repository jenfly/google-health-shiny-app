library(glue)
library(httr2)
library(processx)

# Requires ngrok on PATH with an authtoken configured - see README's "ngrok Setup for Local OAuth Testing".

#' Extract The ngrok Domain From GOOGLE_HEALTH_REDIRECT_URI
#'    e.g. "https://foo.ngrok-free.dev/" -> "foo.ngrok-free.dev"
#'
#' @param redirect_uri - character, the app's GOOGLE_HEALTH_REDIRECT_URI env var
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
