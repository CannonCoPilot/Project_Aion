-- 2026-11-16: request timing, stop reason and request-side facts.
-- NULL = not captured (rows before this migration, and backfilled rows). Never read NULL as 0.
ALTER TABLE api_requests ADD COLUMN IF NOT EXISTS ttfb_ms            INTEGER;  -- request start -> upstream response headers
ALTER TABLE api_requests ADD COLUMN IF NOT EXISTS duration_ms        INTEGER;  -- request start -> last byte relayed
ALTER TABLE api_requests ADD COLUMN IF NOT EXISTS stop_reason        TEXT;     -- end_turn / tool_use / max_tokens / refusal ...
ALTER TABLE api_requests ADD COLUMN IF NOT EXISTS client_version     TEXT;     -- claude-cli/<version> from user-agent
ALTER TABLE api_requests ADD COLUMN IF NOT EXISTS client_session_id  TEXT;     -- the CLI's LIVE session uuid (metadata.user_id); x-aion-session-id is launch-time only
ALTER TABLE api_requests ADD COLUMN IF NOT EXISTS request_meta       JSONB;    -- endpoint, method, max_tokens, thinking, effort, n_messages, n_tools, betas, client_aborted
CREATE INDEX IF NOT EXISTS idx_api_requests_client_session ON api_requests (client_session_id) WHERE client_session_id IS NOT NULL;
