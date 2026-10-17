library(httr2)
library(purrr)
library(dplyr)
library(tibble)
library(lubridate)
library(glue)

# Requires SUPABASE_URL and SUPABASE_SECRET_KEY to be defined in the global environment (empty string if unset).

# `%||%` isn't in base R pre-4.4; define a fallback if needed.
if (!exists("%||%")) {
    `%||%` <- function(a, b) if (is.null(a)) b else a
}

SUPABASE_PAGE_SIZE         <- 1000
SUPABASE_UPSERT_CHUNK_SIZE <- 500
SUPABASE_TIMEOUT_SECONDS   <- 10

# Column types accepted in `column_types`, each mapped to how a JSON value of that type is parsed into R.
SUPABASE_COLUMN_PARSERS <- list(
    character = as.character,
    integer   = as.integer,
    numeric   = as.numeric,
    logical   = as.logical,
    date      = as.Date,
    timestamp = \(x) ymd_hms(x, tz = "UTC")
)

# ---- Errors ----

#' Raise A Supabase Error
#'    Signals a condition of class `supabase_error` so callers can handle Supabase failures separately from every
#'    other error, e.g. to fall back to a live Google Health fetch.
#'
#' @param message - character, the error message
stop_supabase_error <- function(message) {
    stop(structure(
        class = c("supabase_error", "error", "condition"),
        list(message = message, call = NULL)
    ))
}


# ---- Request helpers ----

#' Build A Supabase REST Request
#'    Targets PostgREST's `/rest/v1/<path>` with the secret key in the `apikey` header (secret keys are not JWTs, so
#'    they are not sent as a Bearer token). Retries 429/5xx responses.
#'
#' @param path - character, the table name
#'
#' @return httr2_request
build_supabase_request <- function(path) {
    config_missing <- ((SUPABASE_URL == "") || (SUPABASE_SECRET_KEY == ""))
    if (config_missing) {
        stop_supabase_error("SUPABASE_URL and SUPABASE_SECRET_KEY must both be set")
    }
    
    base_url <- sub("/+$", "", SUPABASE_URL)
    
    request(glue("{base_url}/rest/v1/{path}")) |>
        req_headers(apikey = SUPABASE_SECRET_KEY, Accept = "application/json") |>
        req_timeout(SUPABASE_TIMEOUT_SECONDS) |>
        req_error(body = \(resp) resp_body_string(resp)) |>
        req_retry(
            max_tries    = 2,
            is_transient = \(resp) (resp_status(resp) == 429) || (resp_status(resp) >= 500),
            backoff      = \(n) 1
        )
}


#' Perform A Supabase Request
#'    Converts any network or HTTP failure into a `supabase_error`.
#'
#' @param req - httr2_request
#' @param action - character, short description of the operation for the error message
#'
#' @return httr2_response
perform_supabase_request <- function(req, action) {
    tryCatch(
        req_perform(req),
        error = function(e) {
            stop_supabase_error(glue("Supabase {action} failed: {conditionMessage(e)}"))
        }
    )
}


#' Combine PostgREST Filter Expressions With AND
#'
#' @param filter_expressions - character vector, each in PostgREST `column.operator.value` form, e.g.
#'   "date.gte.2025-01-01"
#'
#' @return character - the value for the `and` query parameter
build_and_filter <- function(filter_expressions) {
    glue("({paste(filter_expressions, collapse = ',')})")
}


#' Build Date Range Filter Expressions
#'
#' @param start_date - Date or "YYYY-MM-DD" string, inclusive
#' @param end_date - Date or "YYYY-MM-DD" string, inclusive
#'
#' @return character vector - filter expressions on the `date` column, for `supabase_select()`/`supabase_delete()`
build_date_range_filters <- function(start_date, end_date) {
    c(glue("date.gte.{as_date(start_date)}"),
      glue("date.lte.{as_date(end_date)}"))
}


# ---- Reads ----

#' Parse A Supabase Response Page Into Typed Columns
#'    Columns missing from the response (no rows, or an all-null column) come back as typed NA columns, so the result
#'    always has exactly the requested columns and classes.
#'
#' @param raw_rows - data.frame or list, the simplified JSON body
#' @param column_types - named character vector, column name to a name in SUPABASE_COLUMN_PARSERS
#'
#' @return tibble
parse_supabase_columns <- function(raw_rows, column_types) {
    row_count <- NROW(raw_rows)
    
    parsed_columns <- imap(column_types, function(column_type, column_name) {
        parser <- SUPABASE_COLUMN_PARSERS[[column_type]]
        if (is.null(parser)) {
            stop(glue("Unknown column type '{column_type}' for column '{column_name}'"), call. = FALSE)
        }
        
        values <- raw_rows[[column_name]] %||% rep(NA_character_, row_count)
        parser(values)
    })
    
    as_tibble(parsed_columns)
}


#' Read The Total Row Count From A Supabase Response
#'
#' @param resp - httr2_response made with `Prefer: count=exact`
#'
#' @return numeric - total rows matching the query across all pages, NA if the header is absent
read_total_row_count <- function(resp) {
    content_range <- resp_header(resp, "Content-Range")
    if (is.null(content_range)) {
        return(NA_real_)
    }
    
    suppressWarnings(as.numeric(sub(".*/", "", content_range)))
}


#' Select Rows From A Supabase Table
#'    Pages through the full result with limit/offset, stopping when the reported total is reached. The total comes
#'    from `Content-Range` rather than from a short page, so the result stays complete if the project's max-rows
#'    setting is below SUPABASE_PAGE_SIZE.
#'
#' @param table - character, the table name
#' @param column_types - named character vector, the columns to select (in this order) and their types
#' @param order_columns - character vector, columns to sort ascending by; use the primary key so pages are stable
#' @param filter_expressions - character vector, combined with AND; see build_and_filter()
#'
#' @return tibble - one column per element of `column_types`, zero rows if nothing matches
supabase_select <- function(table, column_types, order_columns, filter_expressions = character()) {
    select_columns <- paste(names(column_types), collapse = ",")
    order_clause   <- paste(glue("{order_columns}.asc"), collapse = ",")
    
    pages           <- list()
    offset          <- 0
    pages_remaining <- TRUE
    
    while (pages_remaining) {
        req <- build_supabase_request(table) |>
            req_headers(Prefer = "count=exact") |>
            req_url_query(
                select = select_columns,
                order  = order_clause,
                limit  = SUPABASE_PAGE_SIZE,
                offset = offset
            )
        
        if (length(filter_expressions) > 0) {
            req <- req_url_query(req, and = build_and_filter(filter_expressions))
        }
        
        resp         <- perform_supabase_request(req, glue("select from {table}"))
        raw_rows     <- resp_body_json(resp, simplifyVector = TRUE)
        rows_in_page <- NROW(raw_rows)
        total_rows   <- read_total_row_count(resp)
        offset       <- offset + rows_in_page
        
        pages           <- c(pages, list(parse_supabase_columns(raw_rows, column_types)))
        pages_remaining <- ((rows_in_page > 0) && (is.na(total_rows) || (offset < total_rows)))
    }
    
    bind_rows(pages)
}


# ---- Writes ----

#' Convert Rows To JSON-Safe Values For Supabase
#'    Dates become "YYYY-MM-DD" and timestamps become ISO 8601 UTC rounded to milliseconds. The fixed format keeps a
#'    timestamp key (weight's `sample_time_utc`) identical every time the same row is written.
#'
#' @param rows - data.frame, rows to write
#'
#' @return data.frame
prepare_rows_for_supabase <- function(rows) {
    rows |>
        mutate(
            across(where(is.Date), \(x) format(x, "%Y-%m-%d")),
            across(where(is.POSIXct), \(x) format(x + 0.0005, "%Y-%m-%dT%H:%M:%OS3Z", tz = "UTC"))
        )
}


#' Upsert Rows Into A Supabase Table
#'    Sent in chunks of SUPABASE_UPSERT_CHUNK_SIZE. A row matching an existing key has every other column
#'    overwritten by the incoming values. Duplicate keys within one chunk are rejected by Postgres.
#'
#' @param table - character, the table name
#' @param rows - data.frame, rows to write; column names must match the table's columns
#' @param key_columns - character vector, the table's primary key columns
#'
#' @return integer - number of rows sent, invisibly
supabase_upsert <- function(table, rows, key_columns) {
    prepared_rows <- prepare_rows_for_supabase(rows)
    row_count     <- NROW(prepared_rows)
    chunk_numbers <- ceiling(seq_len(row_count) / SUPABASE_UPSERT_CHUNK_SIZE)
    
    for (chunk_rows in split(seq_len(row_count), chunk_numbers)) {
        req <- build_supabase_request(table) |>
            req_url_query(on_conflict = paste(key_columns, collapse = ",")) |>
            req_headers(Prefer = "resolution=merge-duplicates,return=minimal") |>
            req_body_json(prepared_rows[chunk_rows, ], na = "null")
        
        perform_supabase_request(req, glue("upsert into {table}"))
    }
    
    invisible(row_count)
}


#' Delete Rows From A Supabase Table
#'    Requires at least one filter so a missing filter can never delete the whole table.
#'
#' @param table - character, the table name
#' @param filter_expressions - character vector, combined with AND; see build_and_filter()
#'
#' @return NULL, invisibly
supabase_delete <- function(table, filter_expressions) {
    if (length(filter_expressions) == 0) {
        stop_supabase_error(glue("Refusing to delete from {table} without a filter"))
    }
    
    req <- build_supabase_request(table) |>
        req_method("DELETE") |>
        req_url_query(and = build_and_filter(filter_expressions)) |>
        req_headers(Prefer = "return=minimal")
    
    perform_supabase_request(req, glue("delete from {table}"))
    
    invisible(NULL)
}
