-- 2026-11-03: test_run_telemetry records WHICH quota window its burn weight was measured on.
-- Anthropic stopped sending the 5h unified headers on 2026-10-31 (Ultra tier); burn weight now
-- falls back to the 7-day window, whose points are a different unit (1 pt of a week, not of 5h).
ALTER TABLE test_run_telemetry ADD COLUMN IF NOT EXISTS burn_window TEXT;  -- 'five_hour' | 'seven_day'
