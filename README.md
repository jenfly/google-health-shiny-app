# Google Health Dashboard

A personal fitness dashboard that gathers steps, exercise, and other data from Google Health (including Fitbit
devices) into week/month/year/custom trend views, instead of Google Health's day-only snapshot. The Calories box also
shows calories eaten from the food-log app (see [Calories Eaten](#calories-eaten-food-log)).

## Configurations

The app switches between 3 modes based on the `APP_CONFIG` environment variable (defaults to `dev-offline` if
unset). Deployed and dev-online both authenticate via Google OAuth and fetch live from the Google Health API;
dev-offline needs neither and reads from local mock CSVs instead.

- **Deployed** (`APP_CONFIG=deployed`) — on Posit Connect Cloud.
- **Online Development** (`APP_CONFIG=dev-online`) — for testing against a stable HTTPS redirect URI without
  deploying each time. See [ngrok Setup](#ngrok-setup-for-local-oauth-testing-macos).
- **Offline Development** (`APP_CONFIG=dev-offline`, the default) — no API credentials needed; lets you develop and
  test the UI standalone.

## Initial Setup

1. [Google Health API OAuth Setup](#google-health-api-oauth-setup)
2. [ngrok Setup for Local OAuth Testing](#ngrok-setup-for-local-oauth-testing-macos) - optional, for use in
   `dev-online` configuration
3. [Offline Setup](#offline-setup) - optional, for use in `dev-offline` configuration

## Deployment

- One-time setup: sign in at [connect.posit.cloud](https://connect.posit.cloud/), then authenticate RStudio
  against the account:
```r
rsconnect::connectCloudUser()
```
  (GUI equivalent: **Tools > Global Options > Publishing > Connect...**)
- Ensure `shiny_app/.Renviron` exists and contains the required
  [environment variables for deployment](#6-set-the-values-in-renviron)
- On initial deployment, or whenever those values have changed, load `shiny_app/.Renviron` into the R session
  first — only the project-root `.Renviron` loads automatically on session start, so this file needs
  `readRenviron()` explicitly:
```r
readRenviron("shiny_app/.Renviron")
```
  then deploy app to Posit Connect Cloud, passing `envVars` so rsconnect uploads their current session values
  (Connect Cloud doesn't read `.Renviron` on its own the way local `Sys.getenv()` does):
```r
rsconnect::deployApp(
    appDir  = "shiny_app",
    appName = "google-health-dashboard",
    envVars = c("APP_CONFIG", "GOOGLE_HEALTH_CLIENT_ID", "GOOGLE_HEALTH_CLIENT_SECRET",
                "GOOGLE_HEALTH_REDIRECT_URI", "GOOGLE_HEALTH_SCOPE", "SESSION_ENCRYPTION_KEY", 
                "USER_TIMEZONE", "SUPABASE_URL", "SUPABASE_SECRET_KEY", "FOOD_LOG_USER_ID")
)
```
  Every variable listed in `envVars` must be set (non-empty) in the session, or Connect Cloud rejects the deploy
  with an HTTP 422 `secrets[n].value` error (`n` counts from 0 in the order above). That includes `USER_TIMEZONE`,
  which is optional for local runs but not with this command; set it, or drop it from `envVars` to use the
  default.
  On later redeploys where none of these values have changed, `envVars` can be omitted — Connect Cloud keeps
  the previously set values.
- After the first deploy, set a custom subdomain under the app's **Settings > URL** in the Connect Cloud
  dashboard, then update `GOOGLE_HEALTH_REDIRECT_URI` (in `.Renviron`, then redeploy or update it under
  **Settings > Variables**) and the [OAuth client's authorized redirect URI](#4-create-the-oauth-client) to
  match, then restart the app.

## Online Development

- Ensure `.Renviron` file exists in the project root folder and contains the required
  [environment variables for dev-online](#6-point-the-app-at-the-tunnel-url-and-restart-r)
- Launch the app with:
```
# port must match NGROK_PORT (defaults to 8100 if NGROK_PORT is unset)
shiny::runApp("shiny_app", port = 8100, launch.browser = T)
```

The app starts the ngrok tunnel itself on launch (using `GOOGLE_HEALTH_REDIRECT_URI`'s domain and `NGROK_PORT`) and
stops it when the app stops - no need to run `ngrok` manually.

## Offline Development

- Ensure `.Renviron` file exists in the project root folder and contains the required
  [environment variables for dev-offline](#offline-setup)
- Launch the app with:
```
# port can be omitted for dev-offline
shiny::runApp("shiny_app", launch.browser = T)
```

---

# Supabase Cache

Metrics fetched from the Google Health API are cached in Supabase, so long date ranges aren't re-fetched from Google
on every session. Each metric has its own table, plus `google_health_cache_coverage`, which records the date range
each metric has cached.

## Setup

1. In the Supabase project's SQL editor, run `supabase/schema.sql`. It creates the `google_health_*` tables and
   enables row level security (RLS) on each with no policies. The project can be shared with other apps because
   every table is prefixed `google_health_`.
2. Create a secret key under the project's **Settings > API Keys** and set `SUPABASE_URL` and `SUPABASE_SECRET_KEY`
   in `.Renviron` (and in the deployed app's environment variables, see [Deployment](#deployment)). Never commit the
   key or expose it to the browser.
3. Backfill the cache (below).

## Backfill

Run the app with `APP_CONFIG=dev-online` (or use the deployed app), open the **Custom** tab, and pick a date range
from the earliest date you want cached (e.g. Jan 1, 2025) through today. Every metric is fetched from Google once and
stored, which takes a few minutes; after that, sessions only fetch the days the cache is missing.

Coverage only advances after a metric's rows are stored, so if the backfill is interrupted, load the same range again
to finish it. To force a metric to be re-fetched from scratch, delete its row from `google_health_cache_coverage`.

## How it works

- **Tables and keys:** the tables store exactly what the fetchers return, with no extra timezone conversion (the
  fetchers already derive the local `date` in `USER_TIMEZONE`).

  | Metric | Table | Primary key |
  | --- | --- | --- |
  | steps | `google_health_steps` | `date` |
  | exercise | `google_health_exercise` | `date`, `start_time_utc` |
  | resting heart rate | `google_health_resting_heart_rate` | `date` |
  | time in heart rate zones | `google_health_time_in_heart_rate_zones` | `date`, `heart_rate_zone` |
  | total calories | `google_health_total_calories` | `date` |
  | heart rate zone definitions | `google_health_heart_rate_zone_definitions` | `date`, `heart_rate_zone` |
  | sleep | `google_health_sleep_sessions` | `date`, `start_time_utc`, `sleep_stage` |
  | weight | `google_health_weight` | `sample_time_utc` |
  | coverage | `google_health_cache_coverage` | `metric` |

- **Coverage:** each metric's cached range is one contiguous interval (`covered_from` to `covered_through`). The app
  always trusts this table, not the min/max of the rows, so a day with no data is distinguishable from a day that was
  never fetched. A failed Google fetch never advances coverage.
- **What gets fetched:** only days before the cached range, and a late-sync tail (the last 3 cached days, in case a
  device synced late, through today). The tail is re-fetched at most once per metric per day in a session, and only
  when the requested range reaches it. The requested range is then read back from Supabase.
- **Today:** today's rows are shown but never stored, since the device may still be syncing. They are held in memory
  for the session.
- **Writes:** upserts overwrite every column of a row with a matching key. Sleep sessions with no stage breakdown are
  stored with `sleep_stage = 'UNSTAGED'` (primary key columns can't be null) and returned as NA.
- **Security:** the app has no Supabase login. It uses the secret key, which bypasses RLS, and access to the app
  itself is gated by Google OAuth. With RLS enabled and no policies, the publishable key used by other apps on the
  project cannot read or write these tables.
- **Failure:** if Supabase is unreachable (including a paused free-tier project), the app loads directly from Google
  Health for the rest of the session and shows a warning. The cause is logged with a `[cache]` prefix.
- **Offline:** `dev-offline` never uses the cache.

## Limitations

- Data that arrives more than 3 days after it was cached isn't refreshed, short of deleting that metric's coverage
  row.
- If an exercise or sleep session's start time changes between fetches, the old row stays behind as a stale row.
- Metrics sync one at a time, in the order the tabs load them.

## Tests

`Rscript tests/test_supabase_cache.R` checks the cache logic against in-memory fakes of Supabase and Google (no
network or credentials needed). `Rscript tests/test_food_log.R` checks the calories eaten read, the Calories and Weight
plots, and the saved custom range cookie, with Supabase faked.

# Calories Eaten (Food Log)

The Calories box plots calories burned (Google Health) and calories eaten (the food-log app) as two lines, and shows
the average eaten per day under the burned average. The food-log app writes one row per logged food to the `entries`
table in the same Supabase project, and the dashboard reads it directly with `SUPABASE_SECRET_KEY` (not through the
cache).

- The secret key bypasses RLS and can see every user's entries, so the read filters on `FOOD_LOG_USER_ID`, your
  Supabase user id (**Authentication > Users** in the Supabase dashboard, the UUID in the User UID column). Set it in
  `.Renviron` and in the deployed app's environment variables.
- Each day's total is the sum of its entries that aren't soft-deleted (`deleted_at is null`). `log_date` is already
  the phone's local date, so it is used as is. A day with no entries is unlogged, not 0 kcal: it is a gap in the plot
  and is left out of the average.
- If `FOOD_LOG_USER_ID` is unset or the read fails, the box shows calories burned on its own (the failure is logged,
  with no warning in the app). In `dev-offline`, eaten comes from an optional `calories_eaten.csv` in the mock folder,
  and is empty without it.

# Google Health API OAuth Setup

## 1. Create or select a Google Cloud project

Go to the [Google Cloud console](https://console.cloud.google.com/) and create a new project (or pick an existing
one).

## 2. Enable the Google Health API

- Menu > **APIs & Services > Library**
- Search for "Google Health API" and enable it for the project

## 3. Configure the OAuth consent screen

- Menu > **APIs & Services > Credentials** > **+ Create Credentials > OAuth client ID**
- If prompted, click **Configure consent screen** and complete it:
  - App name and support email
  - User type: **External**
  - Contact email
- While the app is unverified, only the first 100 authorized users can log in. Add each tester's Google account
  email under **Audience > Test users**.

## 4. Create the OAuth client

- **APIs & Services > Credentials > + Create Credentials > OAuth client ID**
- Application type: **Web application**
- **Authorized redirect URIs**: the app's deployed Posit Connect Cloud URL, with a trailing slash, e.g.:
  ```
  https://your-account-name-google-health-dashboard.share.connect.posit.cloud/
  ```
- Create the client, then copy the **Client ID** and **Client secret** shown

## 5. Generate the session encryption key

Separate from OAuth, but needed for login to work:

```r
openssl::rand_bytes(32) |> openssl::base64_encode()
```

## 6. Set the values in `.Renviron`

Create a `shiny_app/.Renviron` file:

```
APP_CONFIG=deployed

GOOGLE_HEALTH_CLIENT_ID=<client ID from step 4>
GOOGLE_HEALTH_CLIENT_SECRET=<client secret from step 4>
GOOGLE_HEALTH_REDIRECT_URI=<same redirect URI registered in step 4, trailing slash>
GOOGLE_HEALTH_SCOPE="https://www.googleapis.com/auth/googlehealth.activity_and_fitness.readonly https://www.googleapis.com/auth/googlehealth.health_metrics_and_measurements.readonly https://www.googleapis.com/auth/googlehealth.sleep.readonly"
SESSION_ENCRYPTION_KEY=<key from step 5>
USER_TIMEZONE=<your IANA timezone, e.g. America/Vancouver - required by the deploy command's envVars>
SUPABASE_URL=<project URL, e.g. https://<project-ref>.supabase.co>
SUPABASE_SECRET_KEY=<secret key (sb_secret_...) from the Supabase project's API Keys settings>
FOOD_LOG_USER_ID=<your Supabase user id, for calories eaten - see Calories Eaten (Food Log)>
```

This file must be in the `shiny_app` folder at the same level as `app.R` to ensure it is bundled in deployment.
Don't commit `.Renviron` to source control.

## Notes

- Users not added as test users get a login failure with no clear error message.
- If the redirect URI registered in the Cloud console doesn't exactly match `GOOGLE_HEALTH_REDIRECT_URI` (including
  the trailing slash), the OAuth exchange will fail with a `redirect_uri_mismatch` error.

---

# ngrok Setup for Local OAuth Testing (macOS)

## 1. Install ngrok via Homebrew

```bash
brew install ngrok
```

## 2. Get your authtoken

Sign up or log in at ngrok.com, then copy your authtoken from
`https://dashboard.ngrok.com/get-started/your-authtoken`.

## 3. Configure the authtoken

```bash
ngrok config add-authtoken YOUR_TOKEN
```

## 4. Find your free dev domain

Go to:

`https://dashboard.ngrok.com/domains` (or **Cloud Edge > Domains** in the sidebar)

Every free account is auto-assigned one static dev domain (e.g. `your-dev-domain.ngrok-free.dev`). You
don't name it yourself — it's already listed there. Copy the exact domain shown.

## 5. Register the redirect URI in Google Cloud Console

In the OAuth client's settings, add as an authorized redirect URI:

```
https://your-dev-domain.ngrok-free.dev
```

## 6. Point the app at the tunnel URL and restart R

Create `.Renviron` file in the project root folder:

```
APP_CONFIG=dev-online
GOOGLE_HEALTH_REDIRECT_URI=https://your-dev-domain.ngrok-free.dev
# other variables same as in shiny_app/.Renviron, including optional USER_TIMEZONE
```

Restart R so the env vars reload.

## 7. Run the Shiny app on a fixed port

```r
shiny::runApp("shiny_app", port = 8100, launch.browser = T)
```

A fixed port is required so the tunnel always points at the right place. The app starts and stops the ngrok tunnel
itself (see `NGROK_PORT` below) - it doesn't need to be run manually.

## 8. (Optional) Set NGROK_PORT if not using 8100

`NGROK_PORT` (in `.Renviron`) controls which local port the app tunnels - it defaults to `8100` if unset, and must
match the `port` passed to `runApp()` above:

```
NGROK_PORT=8100
```

## Notes

- The dev domain is per-account, not per-tunnel — there's only one, and it doesn't change between restarts.
- The free tier shows a click-through interstitial warning page before reaching the app on each new browser
  session. This shows up once when the OAuth redirect lands — click through, it's not an error.
- Free plan limits: 20k requests/month, 1GB bandwidth, 3 concurrent endpoints. Won't matter for solo testing.
- This doesn't replicate Posit Connect Cloud's ephemeral, multi-instance architecture — still verify cookie/OAuth
  fixes against a real deploy before considering them confirmed.

---

# Offline Setup

1. Create a folder to store the mock data files
2. Populate it with these eight files, matching the required columns exactly:

| File | Required columns |
|---|---|
| `daily_steps.csv` | `date`, `steps` |
| `exercise_sessions.csv` | `date`, `start_time_utc`, `exercise_type`, `active_duration_min`, `steps`, `avg_heart_rate_bpm` |
| `resting_heart_rate.csv` | `date`, `resting_heart_rate_bpm`, `calculation_method` |
| `time_in_heart_rate_zones.csv` | `date`, `heart_rate_zone`, `minutes` |
| `total_calories.csv` | `date`, `total_calories_kcal` |
| `heart_rate_zone_definitions.csv` | `date`, `heart_rate_zone`, `min_bpm`, `max_bpm` |
| `sleep_sessions.csv` | `date`, `start_time_utc`, `end_time_utc`, `sleep_stage`, `stage_minutes`, `minutes_asleep`, `minutes_awake`, `minutes_in_sleep_period`, `minutes_to_fall_asleep`, `minutes_after_wake_up`, `nap` |
| `weight.csv` | `date`, `sample_time_utc`, `weight_lbs`, `notes` |

   Optionally, add `calories_eaten.csv` (`date`, `calories_eaten_kcal`, one row per logged day) to show calories eaten
   offline.

3. The easiest source for real data: run the app once in **online** mode (`deployed` or `dev-online`), log in, and use
   each item in the **Download** dropdown to export a CSV in the exact shape these mock readers expect, and drop it
   into the mock folder.

   Alternatively, run `mock/download_mock_data_app.R` - it logs in with Google, starts the ngrok tunnel itself, and
   writes all seven files straight into `mock/data/` under the right names, no manual export/rename needed:
   ```r
   shiny::runApp(here::here("mock", "download_mock_data_app.R"), port = 8100, launch.browser = TRUE)
   ```
   The `port = 8100` is required, not optional - it must match `NGROK_PORT` (defaults to 8100) so the ngrok tunnel
   started by the app has something to forward to. Omitting it makes Shiny bind to a random port instead, and the
   Google login redirect fails with an `ERR_NGROK_8012`/"connection refused" error once you get back from signing
   in.
4. Create a `.Renviron` file in the project root folder if you don't already have it:
```
APP_CONFIG=dev-offline
MOCK_LOCATION=<mock folder location from step 1> # either an absolute path or a path relative to shiny_app folder
# USER_TIMEZONE=<your IANA timezone> # optional, defaults to America/Vancouver
```