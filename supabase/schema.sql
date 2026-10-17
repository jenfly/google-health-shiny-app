-- Tables for the Supabase cache (see "Supabase Cache" in README.md). Run in the Supabase SQL editor.
-- Column names and order match what the fetchers in shiny_app/R/google_health_api.R return.
-- Timestamps and dates are stored exactly as the fetchers return them: `date` is already the local date in
-- USER_TIMEZONE, and nothing is converted at the cache layer.

create table if not exists google_health_steps (
    date date primary key,
    steps integer not null
);

create table if not exists google_health_exercise (
    date date not null,
    start_time_utc timestamptz not null,
    exercise_type text,
    active_duration_min numeric,
    steps integer,
    avg_heart_rate_bpm numeric,
    primary key (date, start_time_utc)
);

create table if not exists google_health_resting_heart_rate (
    date date primary key,
    resting_heart_rate_bpm numeric,
    calculation_method text
);

create table if not exists google_health_time_in_heart_rate_zones (
    date date not null,
    heart_rate_zone text not null,
    minutes numeric,
    primary key (date, heart_rate_zone)
);

create table if not exists google_health_total_calories (
    date date primary key,
    total_calories_kcal numeric
);

create table if not exists google_health_heart_rate_zone_definitions (
    date date not null,
    heart_rate_zone text not null,
    min_bpm numeric,
    max_bpm numeric,
    primary key (date, heart_rate_zone)
);

-- One row per sleep stage per session. Sessions with no stage breakdown (e.g. CLASSIC-type sleep) are stored with
-- sleep_stage = 'UNSTAGED', because primary key columns cannot be null.
create table if not exists google_health_sleep_sessions (
    date date not null,
    start_time_utc timestamptz not null,
    end_time_utc timestamptz,
    sleep_stage text not null,
    stage_minutes numeric,
    minutes_asleep numeric,
    minutes_awake numeric,
    minutes_in_sleep_period numeric,
    minutes_to_fall_asleep numeric,
    minutes_after_wake_up numeric,
    nap boolean,
    primary key (date, start_time_utc, sleep_stage)
);

create table if not exists google_health_weight (
    sample_time_utc timestamptz primary key,
    date date not null,
    weight_lbs numeric,
    notes text
);

-- One row per metric; `metric` is the table name without the google_health_ prefix. The cached range is a single
-- contiguous interval, advanced only after a fetch and upsert succeed.
create table if not exists google_health_cache_coverage (
    metric text primary key,
    covered_from date,
    covered_through date,
    updated_at timestamptz not null default now()
);

-- No policies: the app connects with the secret key, which bypasses RLS, while the publishable key used by other apps
-- on the same project gets no access.
alter table google_health_steps enable row level security;
alter table google_health_exercise enable row level security;
alter table google_health_resting_heart_rate enable row level security;
alter table google_health_time_in_heart_rate_zones enable row level security;
alter table google_health_total_calories enable row level security;
alter table google_health_heart_rate_zone_definitions enable row level security;
alter table google_health_sleep_sessions enable row level security;
alter table google_health_weight enable row level security;
alter table google_health_cache_coverage enable row level security;
