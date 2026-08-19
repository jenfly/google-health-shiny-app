library(httr2)

# Requires GOOGLE_HEALTH_CLIENT_ID, GOOGLE_HEALTH_CLIENT_SECRET, GOOGLE_HEALTH_REDIRECT_URI, GOOGLE_HEALTH_SCOPE,
# GOOGLE_HEALTH_AUTH_URL, and GOOGLE_HEALTH_TOKEN_URL to be defined in the global environment.

#' Build Google OAuth2 Authorization URL
#'
#' @return character - the full authorization URL to redirect the user to
build_auth_url <- function() {
    params <- list(
        client_id = GOOGLE_HEALTH_CLIENT_ID,
        redirect_uri = GOOGLE_HEALTH_REDIRECT_URI,
        response_type = "code",
        scope = GOOGLE_HEALTH_SCOPE,
        access_type = "offline",
        prompt = "consent"
    )
    query <- paste(
        mapply(function(k, v) paste0(k, "=", utils::URLencode(v, reserved = TRUE)),
               names(params), params),
        collapse = "&"
    )
    paste0(GOOGLE_HEALTH_AUTH_URL, "?", query)
}


#' Exchange An OAuth2 Authorization Code For Tokens
#'
#' @param code - character, the `code` query param from the redirect
#'
#' @return list - parsed token response body (access_token, refresh_token, etc)
exchange_code <- function(code) {
    resp <- request(GOOGLE_HEALTH_TOKEN_URL) |>
        req_body_form(
            code = code,
            client_id = GOOGLE_HEALTH_CLIENT_ID,
            client_secret = GOOGLE_HEALTH_CLIENT_SECRET,
            redirect_uri = GOOGLE_HEALTH_REDIRECT_URI,
            grant_type = "authorization_code"
        ) |>
        req_perform()
    resp_body_json(resp)
}


#' Refresh An OAuth2 Access Token
#'
#' @param refresh_token_value - character, the stored OAuth2 refresh token
#'
#' @return list or NULL - parsed token response body, or NULL on failure
refresh_token <- function(refresh_token_value) {
    resp <- request(GOOGLE_HEALTH_TOKEN_URL) |>
        req_body_form(
            client_id = GOOGLE_HEALTH_CLIENT_ID,
            client_secret = GOOGLE_HEALTH_CLIENT_SECRET,
            refresh_token = refresh_token_value,
            grant_type = "refresh_token"
        ) |>
        req_error(is_error = function(resp) FALSE) |>
        req_perform()
    
    if (resp_status(resp) >= 400) return(NULL)
    new_token <- resp_body_json(resp)
    # `$` partial-matches list names - "refresh_token" would otherwise match a field like "refresh_token_expires_in"
    # when the real key is absent. `[[` with exact = TRUE avoids that.
    if (is.null(new_token[["refresh_token", exact = TRUE]])) {
        new_token$refresh_token <- refresh_token_value
    }
    new_token
}
