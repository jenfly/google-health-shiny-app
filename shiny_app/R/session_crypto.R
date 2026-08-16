library(openssl)

# Refresh token is stored client-side in an encrypted cookie.
#
# Generate a key once with:
#   openssl::rand_bytes(32) |> openssl::base64_encode()
# and set it as the SESSION_ENCRYPTION_KEY environment variable in .Renviron. Never commit the key to source control.
# Rotating it logs everyone out.

#' Get Session Encryption Key
#'    Reads and decodes the AES key from the SESSION_ENCRYPTION_KEY env var.
#'
#' @return raw vector - 32-byte AES key
get_encryption_key <- function() {
    key_b64 <- Sys.getenv("SESSION_ENCRYPTION_KEY", unset = "")
    if (identical(key_b64, "")) {
        stop("SESSION_ENCRYPTION_KEY environment variable is not set.", call. = FALSE)
    }
    base64_decode(key_b64)
}


#' Base64url Encode
#'    Standard base64 made cookie-safe: '+' -> '-', '/' -> '_', and '=' padding stripped (recomputed on decode). Plain
#'    base64's '+'/'=' characters get corrupted by the form-style decoding Shiny's initial Cookie header parsing applies
#'    on a fresh page load.
#'
#' @param raw_bytes - raw vector
#'
#' @return character
base64url_encode <- function(raw_bytes) {
    encoded <- base64_encode(raw_bytes)
    encoded <- chartr("+/", "-_", encoded)
    sub("=+$", "", encoded)
}


#' Base64url Decode
#'
#' @param str - character, base64url-encoded string with no padding
#'
#' @return raw vector
base64url_decode <- function(str) {
    str <- chartr("-_", "+/", str)
    str <- paste0(str, strrep("=", (4 - nchar(str) %% 4) %% 4))
    base64_decode(str)
}


#' Encrypt Refresh Token For Cookie Storage
#'    Encrypts with AES-256-CBC using a random IV, then concatenates iv || ciphertext into a single base64url blob (no
#'    delimiter needed).
#'
#' @param refresh_token_value - character, the OAuth2 refresh token
#'
#' @return character or NULL - base64url-encoded "iv || ciphertext" blob, or NULL if refresh_token_value isn't a valid
#'   non-empty single string
encrypt_refresh_token <- function(refresh_token_value) {
    if (!is.character(refresh_token_value) || (length(refresh_token_value) != 1) || is.na(refresh_token_value)) {
        return(NULL)
    }
    
    key        <- get_encryption_key()
    iv         <- rand_bytes(16)
    ciphertext <- aes_cbc_encrypt(charToRaw(refresh_token_value), key = key, iv = iv)
    
    base64url_encode(c(iv, ciphertext))
}


#' Decrypt Refresh Token From Cookie Value
#'    Reverses encrypt_refresh_token(). The IV is always the first 16 bytes of the decoded blob, the remainder is
#'    ciphertext. Returns NULL on any failure.
#'
#' @param cookie_value - character, the base64url-encoded cookie value
#'
#' @return character or NULL - the decrypted refresh token, or NULL on failure
decrypt_refresh_token <- function(cookie_value) {
    tryCatch({
        blob <- base64url_decode(cookie_value)
        if (length(blob) <= 16) {
            return(NULL)
        }
        
        key        <- get_encryption_key()
        iv         <- blob[1:16]
        ciphertext <- blob[17:length(blob)]
        
        rawToChar(aes_cbc_decrypt(ciphertext, key = key, iv = iv))
    }, error = function(e) {
        NULL
    })
}
