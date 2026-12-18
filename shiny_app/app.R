library(shiny)
library(bslib)
library(cookies)
library(later)
library(glue)
library(htmltools)

source("R/time_utils.R",          local = T)
source("R/session_crypto.R",      local = T)
source("R/oauth.R",               local = T)
source("R/ngrok.R",               local = T)
source("R/mock_data.R",           local = T)
source("R/google_health_api.R",   local = T)
source("R/supabase_client.R",     local = T)
source("R/supabase_cache.R",      local = T)
source("R/food_log.R",            local = T)
source("R/download_helpers.R",    local = T)
source("R/metrics_helpers.R",     local = T)
source("R/mod_metrics_display.R", local = T)


APP_CONFIG                  <- Sys.getenv("APP_CONFIG", unset = "dev-offline")
MOCK_LOCATION               <- Sys.getenv("MOCK_LOCATION")
GOOGLE_HEALTH_CLIENT_ID     <- Sys.getenv("GOOGLE_HEALTH_CLIENT_ID")
GOOGLE_HEALTH_CLIENT_SECRET <- Sys.getenv("GOOGLE_HEALTH_CLIENT_SECRET")
GOOGLE_HEALTH_REDIRECT_URI  <- Sys.getenv("GOOGLE_HEALTH_REDIRECT_URI")
GOOGLE_HEALTH_SCOPE         <- Sys.getenv("GOOGLE_HEALTH_SCOPE")
GOOGLE_HEALTH_AUTH_URL      <- "https://accounts.google.com/o/oauth2/v2/auth"
GOOGLE_HEALTH_TOKEN_URL     <- "https://oauth2.googleapis.com/token"
SUPABASE_URL                <- Sys.getenv("SUPABASE_URL")
SUPABASE_SECRET_KEY         <- Sys.getenv("SUPABASE_SECRET_KEY")
FOOD_LOG_USER_ID            <- Sys.getenv("FOOD_LOG_USER_ID")
USER_TIMEZONE               <- Sys.getenv("USER_TIMEZONE", unset = "America/Vancouver")
NGROK_PORT                  <- Sys.getenv("NGROK_PORT", unset = "8100")

# dev-online needs a stable HTTPS tunnel for the OAuth redirect - start it here instead of requiring it to be run
# manually (see README's "ngrok Setup for Local OAuth Testing"). Run with a fixed `port` matching NGROK_PORT, e.g.
# shiny::runApp("shiny_app", port = 8100, launch.browser = TRUE).
ngrok_start_error <- NULL
ngrok_process <- NULL
if (identical(APP_CONFIG, "dev-online")) {
    ngrok_process <- tryCatch(
        start_ngrok_tunnel(extract_ngrok_domain(GOOGLE_HEALTH_REDIRECT_URI), NGROK_PORT),
        error = function(e) {
            ngrok_start_error <<- conditionMessage(e)
            NULL
        }
    )
}

onStop(function() {
    stop_ngrok_tunnel(ngrok_process)
})

# ---- UI ----
ui <- add_cookie_handlers(
    page_fillable(
        title = "Google Health Dashboard",
        theme = bs_theme(version = 5),
        tags$head(
            tags$link(rel = "stylesheet", type = "text/css", href = "styles.css"),
            tags$script(src = "app.js")
        ),
        uiOutput("header"),
        uiOutput("content")
    )
)

# ---- Server ----
server <- function(input, output, session) {
    token           <- reactiveVal(NULL)
    date_range_mode <- reactiveVal("lookback")
    week_start_day  <- reactiveVal("Sunday")
    steps_goal      <- reactiveVal(NULL)
    exercise_goal   <- reactiveVal(NULL)
    weight_goal     <- reactiveVal(NULL)

    # Plain (non-reactive) environment, not a reactiveVal - shared by reference across all four
    # metrics_display_server() instances below so the Supabase cache's per-session sync state is common to every tab.
    cache_session <- new_cache_session()
    
    # Prefixed with the session token so concurrent sessions can be told apart in the shared shinyapps.io log stream.
    auth_log <- function(text) {
        message(glue("[auth:{session$token}] {text}"))
    }
    
    #' Write Session Cookie And Verify It Landed
    #'    Sets the encrypted refresh token cookie, then re-reads it after a short delay. get_cookie() only reflects a
    #'    value the browser has actually sent back to the server, so this catches silent failures (blocked cookies,
    #'    third-party cookie restrictions, etc.) that set_cookie() itself wouldn't surface.
    #'
    #' @param refresh_token_value - character, the OAuth2 refresh token
    #'
    #' @return NULL
    write_session_cookie <- function(refresh_token_value) {
        encrypted <- encrypt_refresh_token(refresh_token_value)
        if (is.null(encrypted)) {
            auth_log("write_session_cookie: encrypt_refresh_token returned NULL, skipping cookie write")
            return(NULL)
        }
        
        set_cookie("google_health_session", encrypted, expiration = 90)
        
        later(function() {
            withReactiveDomain(session, {
                isolate({
                    saved <- get_cookie("google_health_session")
                    if (identical(saved, encrypted)) {
                        auth_log("write_session_cookie: verification after delay - match")
                    } else {
                        auth_log("write_session_cookie: verification after delay - MISMATCH/MISSING")
                        showNotification(
                            "Cookie failed to save - you'll likely be logged out on refresh.",
                            type     = "error",
                            duration = NULL
                        )
                    }
                })
            })
        }, delay = 2)
        
        NULL
    }
    
    observeEvent(get_cookie("google_health_session"), {
        cookie_value <- get_cookie("google_health_session")

        if (is.null(cookie_value)) {
            auth_log("cookie restore: no cookie found on load")
            return(NULL)
        }

        if (!is.null(token())) {
            return(NULL)
        }

        refresh_token_value <- decrypt_refresh_token(cookie_value)
        if (is.null(refresh_token_value)) {
            auth_log("cookie restore: decrypt failed")
            return(NULL)
        }

        fresh <- refresh_token(refresh_token_value)
        if (is.null(fresh)) {
            auth_log("cookie restore: refresh_token request failed")
            return(NULL)
        }

        auth_log("cookie restore: ok")
        token(fresh)

        # Re-encrypt if Google rotated the refresh token.
        if (!identical(fresh$refresh_token, refresh_token_value)) {
            auth_log("cookie restore: refresh token rotated, re-encrypting cookie")
            write_session_cookie(fresh$refresh_token)
        }
    }, once = TRUE)

    observe({
        query <- parseQueryString(session$clientData$url_search)
        if (!is.null(query$code) && is.null(token())) {
            auth_log("login redirect: code param detected, exchanging for tokens")
            exchanged_token <- tryCatch(exchange_code(query$code), error = function(e) {
                auth_log(glue("login redirect: exchange_code failed: {conditionMessage(e)}"))
                NULL
            })
            if (!is.null(exchanged_token)) {
                auth_log("login redirect: code exchange ok, setting token and cookie")
                token(exchanged_token)
                write_session_cookie(exchanged_token$refresh_token)
            }
        }
    })
    
    # Placeholder token in offline mode so req(access_token()) isn't blocked.
    access_token <- reactive({
        if (identical(APP_CONFIG, "dev-offline")) {
            "offline-mock-token"
        } else {
            req(token())
            token()$access_token
        }
    })
    
    # Currently selected tab's time_frame - gates fetching in mod_metrics_display.R's progressive-loading observer.
    active_tab <- reactive({
        req(input$main_nav)
        input$main_nav
    })
    
    observeEvent(get_cookie("date_range_mode"), {
        saved_mode <- get_cookie("date_range_mode")
        if (!is.null(saved_mode) && (saved_mode %in% DATE_RANGE_MODES)) {
            date_range_mode(saved_mode)
            # Keeps an already-rendered popover's input in sync - output$header only recomputes on token()
            # changes now (see bindEvent() comment there), so it won't pick this up on its own.
            updateRadioButtons(session, "date_range_mode", selected = saved_mode)
        }
    }, once = TRUE)

    observeEvent(input$date_range_mode, {
        req(input$date_range_mode)
        date_range_mode(input$date_range_mode)
        set_cookie("date_range_mode", input$date_range_mode, expiration = 365)
    })

    observeEvent(get_cookie("week_start_day"), {
        saved_day <- get_cookie("week_start_day")
        if (!is.null(saved_day) && (saved_day %in% WEEK_START_DAYS)) {
            week_start_day(saved_day)
            updateRadioButtons(session, "week_start_day", selected = saved_day)
        }
    }, once = TRUE)

    observeEvent(input$week_start_day, {
        req(input$week_start_day)
        week_start_day(input$week_start_day)
        set_cookie("week_start_day", input$week_start_day, expiration = 365)
    })

    observeEvent(get_cookie("steps_goal"), {
        saved_goal <- suppressWarnings(as.numeric(get_cookie("steps_goal")))
        if (length(saved_goal) > 0 && !is.na(saved_goal)) {
            steps_goal(saved_goal)
            updateNumericInput(session, "steps_goal", value = saved_goal)
        }
    }, once = TRUE)

    observeEvent(get_cookie("exercise_goal"), {
        saved_goal <- suppressWarnings(as.numeric(get_cookie("exercise_goal")))
        if (length(saved_goal) > 0 && !is.na(saved_goal)) {
            exercise_goal(saved_goal)
            updateNumericInput(session, "exercise_goal", value = saved_goal)
        }
    }, once = TRUE)

    observeEvent(get_cookie("weight_goal"), {
        saved_goal <- suppressWarnings(as.numeric(get_cookie("weight_goal")))
        if (length(saved_goal) > 0 && !is.na(saved_goal)) {
            weight_goal(saved_goal)
            updateNumericInput(session, "weight_goal", value = saved_goal)
        }
    }, once = TRUE)

    # Goal inputs allow a blank value (no goal, no reference line - see build_steps_plot()/build_exercise_plot()).
    # A cleared numericInput reaches the server as NA (not NULL), so ignoreNULL's default (which would otherwise only
    # skip the observer's own creation-time NULL, before the settings popover has rendered) still applies here
    # without needing to be turned off.
    observeEvent(input$steps_goal, {
        if (is.na(input$steps_goal)) {
            steps_goal(NULL)
            remove_cookie("steps_goal")
        } else {
            steps_goal(input$steps_goal)
            set_cookie("steps_goal", as.character(input$steps_goal), expiration = 365)
        }
    })

    observeEvent(input$exercise_goal, {
        if (is.na(input$exercise_goal)) {
            exercise_goal(NULL)
            remove_cookie("exercise_goal")
        } else {
            exercise_goal(input$exercise_goal)
            set_cookie("exercise_goal", as.character(input$exercise_goal), expiration = 365)
        }
    })

    observeEvent(input$weight_goal, {
        if (is.na(input$weight_goal)) {
            weight_goal(NULL)
            remove_cookie("weight_goal")
        } else {
            weight_goal(input$weight_goal)
            set_cookie("weight_goal", as.character(input$weight_goal), expiration = 365)
        }
    })

    metrics_display_server("week_metrics",
                           time_frame      = "week",
                           access_token    = access_token,
                           active_tab      = active_tab,
                           date_range_mode = date_range_mode,
                           week_start_day  = week_start_day,
                           steps_goal      = steps_goal,
                           exercise_goal   = exercise_goal,
                           weight_goal     = weight_goal,
                           cache_session   = cache_session)
    metrics_display_server("month_metrics",
                           time_frame      = "month",
                           access_token    = access_token,
                           active_tab      = active_tab,
                           date_range_mode = date_range_mode,
                           week_start_day  = week_start_day,
                           steps_goal      = steps_goal,
                           exercise_goal   = exercise_goal,
                           weight_goal     = weight_goal,
                           cache_session   = cache_session)
    metrics_display_server("year_metrics",
                           time_frame      = "year",
                           access_token    = access_token,
                           active_tab      = active_tab,
                           date_range_mode = date_range_mode,
                           week_start_day  = week_start_day,
                           steps_goal      = steps_goal,
                           exercise_goal   = exercise_goal,
                           weight_goal     = weight_goal,
                           cache_session   = cache_session)
    metrics_display_server("custom_metrics",
                           time_frame      = "custom",
                           access_token    = access_token,
                           active_tab      = active_tab,
                           date_range_mode = date_range_mode,
                           week_start_day  = week_start_day,
                           steps_goal      = steps_goal,
                           exercise_goal   = exercise_goal,
                           weight_goal     = weight_goal,
                           cache_session   = cache_session)
    
    # Rebuilds only on login-state change - the popover's own inputs write back into these reactiveVals on
    # every keystroke/click, so depending on them here would tear the open popover down mid-edit.
    output$header <- renderUI({
        show_settings <- identical(APP_CONFIG, "dev-offline") || !is.null(token())

        week_start_input <- radioButtons(
            "week_start_day",
            label    = "Week Start",
            choices  = setNames(WEEK_START_DAYS, WEEK_START_DAYS),
            selected = week_start_day()
        )

        tags$div(style = "display: flex; align-items: center; justify-content: space-between;",
                 tags$h2("Google Health", style = "margin: 0;"),
                 if (show_settings) {
                     popover(
                         trigger = actionButton("settings_btn", label = NULL, icon = icon("gear"), class = "btn-sm btn-outline-secondary"),
                         title   = "Settings",
                         radioButtons(
                             "date_range_mode",
                             label    = "Date Range Mode",
                             choices  = c("Calendar" = "calendar", "Lookback" = "lookback"),
                             selected = date_range_mode()
                         ),
                         week_start_input,
                         numericInput(
                             "steps_goal",
                             label = "Steps per Day Goal",
                             value = steps_goal(),
                             step  = 500,
                             min   = 0
                         ),
                         numericInput(
                             "exercise_goal",
                             label = "Exercise Minutes per Day Goal",
                             value = exercise_goal(),
                             step  = 5,
                             min   = 0
                         ),
                         numericInput(
                             "weight_goal",
                             label = "Weight Goal (lbs)",
                             value = weight_goal(),
                             step  = 1,
                             min   = 0
                         ),
                         if (!identical(APP_CONFIG, "dev-offline")) {
                             tagList(
                                 tags$hr(),
                                 actionButton("logout", "Log out", class = "btn btn-sm btn-outline-secondary w-100")
                             )
                         }
                     )
                 }
        )
    }) |> bindEvent(token(), ignoreNULL = FALSE)
    
    output$content <- renderUI({
        if (!is.null(ngrok_start_error)) {
            tags$p(style = "color: red;", glue("ngrok tunnel failed to start: {ngrok_start_error}"))
        } else if (!identical(APP_CONFIG, "dev-offline") && is.null(token())) {
            tags$a(href = build_auth_url(), "Log in with Google", class = "btn btn-primary")
        } else {
            tagList(
                navset_pill(
                    id = "main_nav",
                    nav_panel("Week",   value = "week",   metrics_display_ui("week_metrics",   "week")),
                    nav_panel("Month",  value = "month",  metrics_display_ui("month_metrics",  "month")),
                    nav_panel("Year",   value = "year",   metrics_display_ui("year_metrics",   "year")),
                    nav_panel("Custom", value = "custom", metrics_display_ui("custom_metrics", "custom"))
                ),
                tags$hr(),
                if (!identical(APP_CONFIG, "dev-offline")) {
                    tagList(
                        tags$h4("Download Data"),
                        dateRangeInput(
                            "download_date_range",
                            label = "Date Range",
                            start = default_download_start_date(),
                            end   = local_today()
                        ),
                        div(class = "dropdown d-inline-block",
                            tags$button(
                                class            = "btn btn-primary dropdown-toggle",
                                type             = "button",
                                `data-bs-toggle` = "dropdown",
                                "aria-expanded"  = "false",
                                "Download"
                            ),
                            tags$ul(class = "dropdown-menu",
                                    tags$li(downloadLink("download_steps",                  "Steps",                     class = "dropdown-item")),
                                    tags$li(downloadLink("download_exercise",               "Exercise",                  class = "dropdown-item")),
                                    tags$li(downloadLink("download_resting_heart_rate",     "Resting Heart Rate",        class = "dropdown-item")),
                                    tags$li(downloadLink("download_heart_rate_zones",          "Heart Rate Zones",            class = "dropdown-item")),
                                    tags$li(downloadLink("download_calories_burned",           "Calories Burned",             class = "dropdown-item")),
                                    tags$li(downloadLink("download_heart_rate_zone_definitions", "Heart Rate Zone Definitions", class = "dropdown-item")),
                                    tags$li(downloadLink("download_sleep",                     "Sleep",                       class = "dropdown-item")),
                                    tags$li(downloadLink("download_weight",                    "Weight",                      class = "dropdown-item"))
                            )
                        ),
                        tags$br(), tags$br(), tags$br()
                    )
                }
            )
        }
    })
    
    download_date_range <- function() input$download_date_range
    live_access_token    <- function() token()$access_token
    
    output$download_steps <- make_download_handler(
        fetch_fn     = get_daily_steps,
        filename     = "daily_steps.csv",
        label        = "steps data",
        access_token = live_access_token,
        date_range   = download_date_range
    )
    
    output$download_exercise <- make_download_handler(
        fetch_fn     = get_exercise_data,
        filename     = "exercise_sessions.csv",
        label        = "exercise sessions",
        access_token = live_access_token,
        date_range   = download_date_range
    )
    
    output$download_resting_heart_rate <- make_download_handler(
        fetch_fn     = get_daily_resting_heart_rate,
        filename     = "resting_heart_rate.csv",
        label        = "resting heart rate data",
        access_token = live_access_token,
        date_range   = download_date_range
    )
    
    output$download_heart_rate_zones <- make_download_handler(
        fetch_fn     = get_daily_time_in_heart_rate_zones,
        filename     = "time_in_heart_rate_zones.csv",
        label        = "time in heart rate zones data",
        access_token = live_access_token,
        date_range   = download_date_range
    )

    output$download_calories_burned <- make_download_handler(
        fetch_fn     = get_daily_total_calories,
        filename     = "total_calories.csv",
        label        = "total calories data",
        access_token = live_access_token,
        date_range   = download_date_range
    )

    output$download_heart_rate_zone_definitions <- make_download_handler(
        fetch_fn     = get_daily_heart_rate_zone_definitions,
        filename     = "heart_rate_zone_definitions.csv",
        label        = "heart rate zone definitions",
        access_token = live_access_token,
        date_range   = download_date_range
    )

    output$download_sleep <- make_download_handler(
        fetch_fn     = get_sleep_data,
        filename     = "sleep_sessions.csv",
        label        = "sleep sessions",
        access_token = live_access_token,
        date_range   = download_date_range
    )

    output$download_weight <- make_download_handler(
        fetch_fn     = get_weight_data,
        filename     = "weight.csv",
        label        = "weight data",
        access_token = live_access_token,
        date_range   = download_date_range
    )

    # token(NULL) is what switches output$content/output$header back to the login screen - do this directly rather
    # than relying solely on session$reload() to reinitialize it, since remove_cookie()/reload() are separate
    # WebSocket messages with no guaranteed completion ordering on the client. The reload still runs afterward to
    # clear any stale OAuth redirect state lingering in the URL or reactive graph.
    observeEvent(input$logout, {
        auth_log("logout: removing session cookie")
        token(NULL)
        remove_cookie("google_health_session")
        session$reload()
    })
}

shinyApp(ui, server)
