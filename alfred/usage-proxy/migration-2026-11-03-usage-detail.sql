-- 2026-11-03: usage detail beyond the four token counts, error identity, overage status.
-- Anthropic stopped sending the 5h unified headers at 2026-10-31 23:19-23:22 UTC (Ultra
-- tier: the 7-day window is now the only claim). The usage body meanwhile grew fields the
-- proxy discarded. All columns NULLable: NULL = "not reported / not captured", never 0.
ALTER TABLE api_requests ADD COLUMN IF NOT EXISTS thinking_tokens        INTEGER;   -- subset of output_tokens
ALTER TABLE api_requests ADD COLUMN IF NOT EXISTS cache_write_5m_tokens  INTEGER;
ALTER TABLE api_requests ADD COLUMN IF NOT EXISTS cache_write_1h_tokens  INTEGER;
ALTER TABLE api_requests ADD COLUMN IF NOT EXISTS web_search_requests    INTEGER;
ALTER TABLE api_requests ADD COLUMN IF NOT EXISTS web_fetch_requests     INTEGER;
ALTER TABLE api_requests ADD COLUMN IF NOT EXISTS service_tier           TEXT;
ALTER TABLE api_requests ADD COLUMN IF NOT EXISTS inference_geo          TEXT;
ALTER TABLE api_requests ADD COLUMN IF NOT EXISTS usage_raw              JSONB;     -- the whole usage object
ALTER TABLE api_requests ADD COLUMN IF NOT EXISTS usage_source           TEXT;      -- 'proxy' | 'transcript-backfill'
ALTER TABLE api_requests ADD COLUMN IF NOT EXISTS error_type             TEXT;      -- error.type from the reply body
ALTER TABLE api_requests ADD COLUMN IF NOT EXISTS error_message          TEXT;
ALTER TABLE api_requests ADD COLUMN IF NOT EXISTS unified_overage_status TEXT;
CREATE INDEX IF NOT EXISTS idx_api_requests_agent_ts ON api_requests (agent_name, timestamp);
