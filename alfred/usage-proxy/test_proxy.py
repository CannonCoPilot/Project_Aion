"""
Phase 1 Test Suite — Usage Proxy & JSONL Parser

Tests:
  1. Unit tests for pure functions (cost calc, header parsing, timestamp conversion)
  2. Mock proxy integration (crafted response with all 6 header families)
  3. SSE streaming passthrough (mock streaming with final usage capture)
  4. JSONL parser validation (real session file parsing + edge cases)
"""

import asyncio
import json
import os
import tempfile
import time
from datetime import datetime, timezone
from decimal import Decimal
from pathlib import Path
from unittest.mock import AsyncMock, patch, MagicMock

import pytest
import httpx
from fastapi.testclient import TestClient

# Import from proxy module
from proxy import (
    app,
    _compute_cost,
    _safe_int,
    _safe_decimal,
    _epoch_to_dt,
    _passthrough_headers,
    _parse_request_body,
)
from jsonl_parser import parse_jsonl_file, compute_cost as parser_compute_cost, extract_project_name


# ═══════════════════════════════════════════════════════════════════════════════
# 1. UNIT TESTS — Pure Functions
# ═══════════════════════════════════════════════════════════════════════════════

class TestComputeCost:
    """Test cost calculation for different models and token counts."""

    def test_opus_cost(self):
        # 1000 input + 100 output for Opus
        cost = _compute_cost("claude-opus-4-6", 1000, 100, 0, 0)
        # 1000 * 15/1M + 100 * 75/1M = 0.015 + 0.0075 = 0.0225
        assert cost == Decimal("0.0225")

    def test_sonnet_cost(self):
        cost = _compute_cost("claude-sonnet-4-6", 1000, 100, 0, 0)
        # 1000 * 3/1M + 100 * 15/1M = 0.003 + 0.0015 = 0.0045
        assert cost == Decimal("0.0045")

    def test_haiku_cost(self):
        cost = _compute_cost("claude-haiku-4-5", 1000, 100, 0, 0)
        # 1000 * 0.8/1M + 100 * 4/1M = 0.0008 + 0.0004 = 0.0012
        assert cost == Decimal("0.0012")

    def test_cache_read_cost(self):
        # Cache reads are 0.1x input for Opus = $1.50/MTok
        cost = _compute_cost("claude-opus-4-6", 0, 0, 100000, 0)
        # 100000 * 1.50/1M = 0.15
        assert cost == Decimal("0.15")

    def test_cache_write_cost(self):
        # Cache writes are 1.25x input for Opus = $18.75/MTok
        cost = _compute_cost("claude-opus-4-6", 0, 0, 0, 100000)
        # 100000 * 18.75/1M = 1.875
        assert cost == Decimal("1.875")

    def test_combined_cost(self):
        cost = _compute_cost("claude-opus-4-6", 1000, 500, 50000, 10000)
        expected = Decimal(str(round(
            1000 * 15 / 1e6 + 500 * 75 / 1e6 + 50000 * 1.5 / 1e6 + 10000 * 18.75 / 1e6,
            6
        )))
        assert cost == expected

    def test_unknown_model_defaults_to_sonnet(self):
        cost = _compute_cost("some-future-model", 1000, 100, 0, 0)
        sonnet_cost = _compute_cost("claude-sonnet-4-6", 1000, 100, 0, 0)
        assert cost == sonnet_cost

    def test_zero_tokens(self):
        cost = _compute_cost("claude-opus-4-6", 0, 0, 0, 0)
        assert cost == Decimal("0")

    def test_large_token_count(self):
        # 1M input tokens on Opus = $15.00
        cost = _compute_cost("claude-opus-4-6", 1_000_000, 0, 0, 0)
        assert cost == Decimal("15.0")


class TestSafeInt:
    def test_valid_int(self):
        assert _safe_int("42") == 42

    def test_valid_int_object(self):
        assert _safe_int(42) == 42

    def test_none(self):
        assert _safe_int(None) is None

    def test_invalid_string(self):
        assert _safe_int("not_a_number") is None

    def test_empty_string(self):
        assert _safe_int("") is None

    def test_float_string(self):
        # "3.14" should fail int conversion
        assert _safe_int("3.14") is None


class TestSafeDecimal:
    def test_valid_decimal(self):
        result = _safe_decimal("0.690000")
        assert result == Decimal("0.690000")

    def test_high_precision(self):
        result = _safe_decimal("0.018842345678")
        assert result == Decimal("0.018842345678")

    def test_none(self):
        assert _safe_decimal(None) is None

    def test_quoted_string(self):
        # Some headers might have quotes
        result = _safe_decimal('"1.000000"')
        assert result == Decimal("1.000000")

    def test_invalid(self):
        assert _safe_decimal("not_a_number") is None

    def test_zero(self):
        assert _safe_decimal("0.0") == Decimal("0.0")

    def test_one(self):
        assert _safe_decimal("1.0") == Decimal("1.0")


class TestEpochToDt:
    def test_valid_epoch(self):
        # 1745539200 = 2025-04-25 00:00:00 UTC (as used in mock headers)
        result = _epoch_to_dt("1745539200")
        assert result is not None
        assert result.tzinfo == timezone.utc
        assert result.year >= 2025

    def test_none(self):
        assert _epoch_to_dt(None) is None

    def test_invalid(self):
        assert _epoch_to_dt("not_a_timestamp") is None

    def test_integer_input(self):
        result = _epoch_to_dt(1745539200)
        assert result is not None
        assert result.year >= 2025

    def test_zero(self):
        result = _epoch_to_dt("0")
        assert result is not None
        assert result.year == 1970


class TestPassthroughHeaders:
    def test_forwards_anthropic_headers(self):
        headers = {
            "anthropic-ratelimit-tokens-remaining": "5000",
            "anthropic-ratelimit-unified-5h-utilization": "0.69",
            "content-type": "application/json",
            "server": "cloudflare",
        }
        result = _passthrough_headers(headers)
        assert "anthropic-ratelimit-tokens-remaining" in result
        assert "anthropic-ratelimit-unified-5h-utilization" in result
        assert "content-type" not in result
        assert "server" not in result

    def test_forwards_request_id(self):
        headers = {"request-id": "req_abc123"}
        result = _passthrough_headers(headers)
        assert "request-id" in result

    def test_forwards_retry_after(self):
        headers = {"retry-after": "30"}
        result = _passthrough_headers(headers)
        assert "retry-after" in result

    def test_forwards_cf_ray(self):
        headers = {"cf-ray": "abc123-SLC"}
        result = _passthrough_headers(headers)
        assert "cf-ray" in result

    def test_empty_headers(self):
        assert _passthrough_headers({}) == {}


class TestParseRequestBody:
    def test_valid_messages_request(self):
        body = json.dumps({
            "model": "claude-sonnet-4-6",
            "max_tokens": 1024,
            "stream": True,
            "messages": [{"role": "user", "content": "hello"}],
            "metadata": {
                "session_id": "abc-123",
                "project": "jarvis",
                "agent_name": "code-analyzer",
                "task_id": "AION-xyz",
            }
        }).encode()
        result = _parse_request_body(body)
        assert result["model"] == "claude-sonnet-4-6"
        assert result["stream"] is True
        assert result["session_id"] == "abc-123"
        assert result["project"] == "jarvis"
        assert result["agent_name"] == "code-analyzer"
        assert result["task_id"] == "AION-xyz"

    def test_minimal_request(self):
        body = json.dumps({
            "model": "claude-haiku-4-5",
            "messages": [{"role": "user", "content": "hi"}],
        }).encode()
        result = _parse_request_body(body)
        assert result["model"] == "claude-haiku-4-5"
        assert result["stream"] is False
        assert result["session_id"] is None

    # An unparseable body still yields the attribution keys (x-aion-* header fallback), all None.
    # request_meta (2026-11-16) is always a dict; with no headers it holds only the body size.
    def test_invalid_json(self):
        result = _parse_request_body(b"not json")
        meta = result.pop("request_meta")
        assert "model" not in result and set(result.values()) == {None}
        assert meta == {"body_bytes": 8}

    def test_empty_body(self):
        result = _parse_request_body(b"")
        meta = result.pop("request_meta")
        assert "model" not in result and set(result.values()) == {None}
        assert meta == {"body_bytes": 0}


class TestUsageDetail:
    """The usage fields beyond the four counts (2026-11-03). Absent must stay None, never 0."""

    FULL = {
        "input_tokens": 2, "output_tokens": 1339, "cache_read_input_tokens": 219221,
        "cache_creation_input_tokens": 1719,
        "output_tokens_details": {"thinking_tokens": 887},
        "server_tool_use": {"web_search_requests": 1, "web_fetch_requests": 0},
        "service_tier": "standard",
        "cache_creation": {"ephemeral_1h_input_tokens": 1719, "ephemeral_5m_input_tokens": 0},
        "inference_geo": "global",
    }

    def test_full_object(self):
        from proxy import _usage_detail
        d = _usage_detail(self.FULL)
        assert d == {"thinking_tokens": 887, "cache_write_5m_tokens": 0, "cache_write_1h_tokens": 1719,
                     "web_search_requests": 1, "web_fetch_requests": 0,
                     "service_tier": "standard", "inference_geo": "global"}

    def test_absent_fields_are_none_not_zero(self):
        from proxy import _usage_detail
        d = _usage_detail({"input_tokens": 5, "output_tokens": 7})
        assert all(v is None for v in d.values())

    def test_malformed_nested_values_are_none(self):
        from proxy import _usage_detail
        d = _usage_detail({"cache_creation": "x", "output_tokens_details": {"thinking_tokens": "9"},
                           "service_tier": 3})
        assert all(v is None for v in d.values())


# ═══════════════════════════════════════════════════════════════════════════════
# 2. MOCK PROXY INTEGRATION — Crafted Response with All Header Families
# ═══════════════════════════════════════════════════════════════════════════════

# Build a mock response with all 6 header families
MOCK_RESPONSE_HEADERS = {
    # Family 1: Universal
    "request-id": "req_test_mock_001",
    "anthropic-organization-id": "org-test-12345",
    "content-type": "application/json",

    # Family 2: Standard rate limits (12 headers)
    "anthropic-ratelimit-requests-limit": "4000",
    "anthropic-ratelimit-requests-remaining": "3999",
    "anthropic-ratelimit-requests-reset": "2026-04-24T00:01:00Z",
    "anthropic-ratelimit-tokens-limit": "400000",
    "anthropic-ratelimit-tokens-remaining": "398500",
    "anthropic-ratelimit-tokens-reset": "2026-04-24T00:01:00Z",
    "anthropic-ratelimit-input-tokens-limit": "200000",
    "anthropic-ratelimit-input-tokens-remaining": "199000",
    "anthropic-ratelimit-input-tokens-reset": "2026-04-24T00:01:00Z",
    "anthropic-ratelimit-output-tokens-limit": "50000",
    "anthropic-ratelimit-output-tokens-remaining": "49800",
    "anthropic-ratelimit-output-tokens-reset": "2026-04-24T00:01:00Z",

    # Family 4: Unified / Max plan (11 headers)
    "anthropic-ratelimit-unified-status": "within_limit",
    "anthropic-ratelimit-unified-reset": "1745539200",
    "anthropic-ratelimit-unified-5h-status": "within_limit",
    "anthropic-ratelimit-unified-5h-reset": "1745539200",
    "anthropic-ratelimit-unified-5h-utilization": "0.690000",
    "anthropic-ratelimit-unified-7d-status": "within_limit",
    "anthropic-ratelimit-unified-7d-reset": "1745971200",
    "anthropic-ratelimit-unified-7d-utilization": "0.120000",
    "anthropic-ratelimit-unified-representative-claim": "five_hour",
    "anthropic-ratelimit-unified-fallback-percentage": "1.000000",
    # unified-overage-disabled-reason is ABSENT when overage is enabled

    # Family 5: Fast mode (not present in this test — model is sonnet)
}

MOCK_RESPONSE_BODY = {
    "id": "msg_test_001",
    "type": "message",
    "role": "assistant",
    "model": "claude-sonnet-4-6",
    "content": [{"type": "text", "text": "Hello!"}],
    "stop_reason": "end_turn",
    "stop_sequence": None,
    "usage": {
        "input_tokens": 150,
        "output_tokens": 25,
        "cache_creation_input_tokens": 5000,
        "cache_read_input_tokens": 40000,
    }
}


class TestMockProxyIntegration:
    """Test proxy with a crafted Anthropic-like response containing all header families."""

    def test_non_streaming_captures_all_headers(self):
        """Verify that a mock 200 response with all headers is captured correctly."""
        mock_response = httpx.Response(
            status_code=200,
            headers=MOCK_RESPONSE_HEADERS,
            content=json.dumps(MOCK_RESPONSE_BODY).encode(),
        )

        # We test the telemetry recording logic directly instead of full HTTP round-trip
        # (full round-trip requires a running DB which is in Docker)
        from proxy import _record_telemetry
        resp_headers = dict(MOCK_RESPONSE_HEADERS)
        resp_body = json.dumps(MOCK_RESPONSE_BODY).encode()
        req_context = {
            "model": "claude-sonnet-4-6",
            "stream": False,
            "session_id": "test-session-001",
            "project": "test-project",
            "agent_name": "test-agent",
            "task_id": "AION-test",
        }

        # Extract what _record_telemetry would extract (without DB write)
        usage = MOCK_RESPONSE_BODY["usage"]
        h = {k.lower(): v for k, v in resp_headers.items()}

        # Verify header extraction
        assert h.get("request-id") == "req_test_mock_001"
        assert h.get("anthropic-organization-id") == "org-test-12345"

        # Family 2: Standard rate limits
        assert _safe_int(h.get("anthropic-ratelimit-requests-limit")) == 4000
        assert _safe_int(h.get("anthropic-ratelimit-requests-remaining")) == 3999
        assert _safe_int(h.get("anthropic-ratelimit-tokens-remaining")) == 398500
        assert _safe_int(h.get("anthropic-ratelimit-input-tokens-remaining")) == 199000
        assert _safe_int(h.get("anthropic-ratelimit-output-tokens-remaining")) == 49800

        # Family 4: Unified / Max
        assert h.get("anthropic-ratelimit-unified-status") == "within_limit"
        assert h.get("anthropic-ratelimit-unified-5h-status") == "within_limit"
        assert _safe_decimal(h.get("anthropic-ratelimit-unified-5h-utilization")) == Decimal("0.690000")
        assert _safe_decimal(h.get("anthropic-ratelimit-unified-7d-utilization")) == Decimal("0.120000")
        assert h.get("anthropic-ratelimit-unified-representative-claim") == "five_hour"
        assert _safe_decimal(h.get("anthropic-ratelimit-unified-fallback-percentage")) == Decimal("1.000000")

        # Unified resets (Unix epoch → datetime)
        reset_5h = _epoch_to_dt(h.get("anthropic-ratelimit-unified-5h-reset"))
        assert reset_5h is not None
        assert reset_5h.year == 2025 or reset_5h.year == 2026  # depends on epoch value

        reset_7d = _epoch_to_dt(h.get("anthropic-ratelimit-unified-7d-reset"))
        assert reset_7d is not None

        # Overage disabled reason absent = overage is enabled
        assert h.get("anthropic-ratelimit-unified-overage-disabled-reason") is None

        # Usage from body
        assert usage["input_tokens"] == 150
        assert usage["output_tokens"] == 25
        assert usage["cache_read_input_tokens"] == 40000
        assert usage["cache_creation_input_tokens"] == 5000

        # Cost calculation
        cost = _compute_cost("claude-sonnet-4-6", 150, 25, 40000, 5000)
        # 150*3/1M + 25*15/1M + 40000*0.30/1M + 5000*3.75/1M
        # = 0.00045 + 0.000375 + 0.012 + 0.01875 = 0.031575
        assert cost == Decimal("0.031575")

        # Raw headers collected
        raw = {k: v for k, v in h.items()
               if k.startswith("anthropic-") or k == "request-id" or k == "retry-after"}
        assert len(raw) >= 20  # At least 20 anthropic-* headers + request-id

    def test_429_response_captures_retry_after(self):
        """Verify 429 error response captures retry-after header."""
        headers = {
            "request-id": "req_test_429",
            "retry-after": "30",
            "content-type": "application/json",
        }
        h = {k.lower(): v for k, v in headers.items()}

        assert _safe_int(h.get("retry-after")) == 30
        assert h.get("request-id") == "req_test_429"

    def test_fast_mode_headers(self):
        """Verify Fast Mode (Family 5) headers are parsed correctly."""
        headers = {
            "anthropic-fast-input-tokens-limit": "100000",
            "anthropic-fast-input-tokens-remaining": "99200",
            "anthropic-fast-input-tokens-reset": "2026-04-24T00:01:00Z",
            "anthropic-fast-output-tokens-limit": "20000",
            "anthropic-fast-output-tokens-remaining": "19700",
            "anthropic-fast-output-tokens-reset": "2026-04-24T00:01:00Z",
        }
        h = {k.lower(): v for k, v in headers.items()}

        assert _safe_int(h.get("anthropic-fast-input-tokens-remaining")) == 99200
        assert _safe_int(h.get("anthropic-fast-output-tokens-remaining")) == 19700

    def test_passthrough_preserves_all_anthropic_headers(self):
        """Verify passthrough filter keeps all anthropic-* and drops non-anthropic."""
        result = _passthrough_headers(MOCK_RESPONSE_HEADERS)
        # Should have all anthropic-* headers + request-id
        anthropic_count = sum(1 for k in MOCK_RESPONSE_HEADERS if k.startswith("anthropic-"))
        # request-id is also forwarded
        assert len(result) >= anthropic_count + 1
        # Should NOT have content-type (not anthropic-*)
        assert "content-type" not in result


# ═══════════════════════════════════════════════════════════════════════════════
# 3. SSE STREAMING — Mock streaming with final usage capture
# ═══════════════════════════════════════════════════════════════════════════════

class TestSSEParsing:
    """Test that streaming SSE events are parsed correctly for usage data."""

    def test_extract_usage_from_message_delta(self):
        """The proxy scans SSE data: lines for usage in message_start and message_delta events."""
        sse_events = [
            'event: message_start\ndata: {"type":"message_start","message":{"id":"msg_01","type":"message","role":"assistant","model":"claude-sonnet-4-6","usage":{"input_tokens":150,"output_tokens":0}}}\n\n',
            'event: content_block_start\ndata: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}\n\n',
            'event: content_block_delta\ndata: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Hello"}}\n\n',
            'event: content_block_delta\ndata: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"!"}}\n\n',
            'event: content_block_stop\ndata: {"type":"content_block_stop","index":0}\n\n',
            'event: message_delta\ndata: {"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":25}}\n\n',
            'event: message_stop\ndata: {"type":"message_stop"}\n\n',
        ]

        # Simulate the CORRECTED proxy SSE scanning logic
        # message_start has usage nested inside "message" key
        # message_delta has usage at top level
        collected_usage = {}
        for event in sse_events:
            for line in event.split("\n"):
                if line.startswith("data: ") and '"usage"' in line:
                    try:
                        event_data = json.loads(line[6:])
                        if event_data.get("type") == "message_start":
                            msg = event_data.get("message", {})
                            if "usage" in msg:
                                collected_usage.update(msg["usage"])
                        elif "usage" in event_data:
                            collected_usage.update(event_data["usage"])
                    except json.JSONDecodeError:
                        pass

        # message_start gives input_tokens, message_delta gives output_tokens
        assert collected_usage.get("input_tokens") == 150
        assert collected_usage.get("output_tokens") == 25

    def test_empty_stream_produces_empty_usage(self):
        """If no usage events in stream, collected_usage stays empty."""
        sse_events = [
            'event: error\ndata: {"type":"error","error":{"type":"overloaded_error"}}\n\n',
        ]
        collected_usage = {}
        for event in sse_events:
            for line in event.split("\n"):
                if line.startswith("data: ") and '"usage"' in line:
                    try:
                        event_data = json.loads(line[6:])
                        if "usage" in event_data:
                            collected_usage.update(event_data["usage"])
                    except json.JSONDecodeError:
                        pass

        assert collected_usage == {}

    def test_malformed_sse_data_doesnt_crash(self):
        """Malformed JSON in SSE data should be silently skipped."""
        sse_events = [
            'data: {"usage": not valid json}\n\n',
            'data: {"type":"message_delta","usage":{"output_tokens":10}}\n\n',
        ]
        collected_usage = {}
        for event in sse_events:
            for line in event.split("\n"):
                if line.startswith("data: ") and '"usage"' in line:
                    try:
                        event_data = json.loads(line[6:])
                        if "usage" in event_data:
                            collected_usage.update(event_data["usage"])
                    except json.JSONDecodeError:
                        pass

        # Only the valid line should be captured
        assert collected_usage.get("output_tokens") == 10


# ═══════════════════════════════════════════════════════════════════════════════
# 4. JSONL PARSER VALIDATION
# ═══════════════════════════════════════════════════════════════════════════════

class TestJSONLParser:
    """Test JSONL session file parsing."""

    def _make_jsonl(self, records: list[dict]) -> Path:
        """Write records to a temp JSONL file and return its path."""
        tmpfile = tempfile.NamedTemporaryFile(mode="w", suffix=".jsonl", delete=False)
        for rec in records:
            tmpfile.write(json.dumps(rec) + "\n")
        tmpfile.close()
        return Path(tmpfile.name)

    def test_parse_assistant_turns_with_usage(self):
        """Parse a file with assistant turns containing usage data."""
        records = [
            {"type": "user", "sessionId": "test-session"},
            {
                "type": "assistant",
                "sessionId": "test-session",
                "requestId": "req_turn1",
                "timestamp": "2026-04-23T18:00:00Z",
                "message": {
                    "model": "claude-opus-4-6",
                    "role": "assistant",
                    "usage": {
                        "input_tokens": 100,
                        "output_tokens": 50,
                        "cache_read_input_tokens": 5000,
                        "cache_creation_input_tokens": 1000,
                    }
                }
            },
            {"type": "user", "sessionId": "test-session"},
            {
                "type": "assistant",
                "sessionId": "test-session",
                "requestId": "req_turn2",
                "timestamp": "2026-04-23T18:01:00Z",
                "message": {
                    "model": "claude-opus-4-6",
                    "role": "assistant",
                    "usage": {
                        "input_tokens": 200,
                        "output_tokens": 75,
                        "cache_read_input_tokens": 10000,
                        "cache_creation_input_tokens": 0,
                    }
                }
            },
        ]
        filepath = self._make_jsonl(records)
        try:
            parsed = parse_jsonl_file(filepath)
            assert len(parsed) == 2

            # First turn
            assert parsed[0]["request_id"] == "req_turn1"
            assert parsed[0]["model"] == "claude-opus-4-6"
            assert parsed[0]["input_tokens"] == 100
            assert parsed[0]["output_tokens"] == 50
            assert parsed[0]["cache_read_tokens"] == 5000
            assert parsed[0]["cache_write_tokens"] == 1000
            assert parsed[0]["session_id"] == "test-session"
            assert parsed[0]["source"] == "jsonl"

            # Second turn
            assert parsed[1]["request_id"] == "req_turn2"
            assert parsed[1]["output_tokens"] == 75
        finally:
            os.unlink(filepath)

    def test_skip_non_assistant_records(self):
        """Only assistant turns should be parsed."""
        records = [
            {"type": "file-history-snapshot"},
            {"type": "user", "sessionId": "test"},
            {"type": "system", "sessionId": "test"},
        ]
        filepath = self._make_jsonl(records)
        try:
            parsed = parse_jsonl_file(filepath)
            assert len(parsed) == 0
        finally:
            os.unlink(filepath)

    def test_skip_assistant_without_usage(self):
        """Assistant turns without usage data should be skipped."""
        records = [
            {
                "type": "assistant",
                "sessionId": "test",
                "message": {
                    "model": "claude-opus-4-6",
                    "role": "assistant",
                    "usage": {},
                }
            },
        ]
        filepath = self._make_jsonl(records)
        try:
            parsed = parse_jsonl_file(filepath)
            assert len(parsed) == 0
        finally:
            os.unlink(filepath)

    def test_handle_malformed_lines(self):
        """Malformed JSON lines should be silently skipped."""
        tmpfile = tempfile.NamedTemporaryFile(mode="w", suffix=".jsonl", delete=False)
        tmpfile.write("not valid json\n")
        tmpfile.write('{"type": "assistant", "message": {"usage": {"input_tokens": 10, "output_tokens": 5}, "model": "claude-opus-4-6"}, "sessionId": "test", "requestId": "req_ok", "timestamp": "2026-04-23T18:00:00Z"}\n')
        tmpfile.write("{truncated json\n")
        tmpfile.close()
        try:
            parsed = parse_jsonl_file(Path(tmpfile.name))
            assert len(parsed) == 1
            assert parsed[0]["request_id"] == "req_ok"
        finally:
            os.unlink(tmpfile.name)

    def test_synthetic_request_id_when_missing(self):
        """Generate synthetic request_id when requestId is absent."""
        records = [
            {
                "type": "assistant",
                "sessionId": "test-session",
                "timestamp": "2026-04-23T18:00:00Z",
                "message": {
                    "model": "claude-opus-4-6",
                    "usage": {"input_tokens": 10, "output_tokens": 5},
                }
            },
        ]
        filepath = self._make_jsonl(records)
        try:
            parsed = parse_jsonl_file(filepath)
            assert len(parsed) == 1
            assert parsed[0]["request_id"].startswith("jsonl_")
        finally:
            os.unlink(filepath)

    def test_cost_calculation_matches_proxy(self):
        """Parser cost calculation should match proxy cost calculation."""
        # Both modules have compute_cost — they should agree
        proxy_cost = _compute_cost("claude-opus-4-6", 1000, 500, 50000, 10000)
        parser_cost = parser_compute_cost("claude-opus-4-6", 1000, 500, 50000, 10000)
        assert proxy_cost == parser_cost


class TestExtractProjectName:
    def test_jarvis(self):
        assert extract_project_name("-Users-nathanielcannon-Claude-Jarvis") == "Jarvis"

    def test_aifred_pro(self):
        assert extract_project_name("-Users-nathanielcannon-Claude-AIFred-Pro") == "Pro"

    def test_simple(self):
        assert extract_project_name("-Users-foo-project") == "project"

    def test_empty(self):
        assert extract_project_name("") == ""


# ═══════════════════════════════════════════════════════════════════════════════
# 5. REAL JSONL FILE PARSING (if available)
# ═══════════════════════════════════════════════════════════════════════════════

REAL_JSONL = Path.home() / ".claude" / "projects" / "-Users-nathanielcannon-Claude-Jarvis" / "fbd7528a-c1bd-414a-bdaa-c3cc23f53215.jsonl"


@pytest.mark.skipif(not REAL_JSONL.exists(), reason="Real JSONL file not available")
class TestRealJSONLParsing:
    def test_parse_real_session(self):
        """Parse a real session file and verify basic structure."""
        records = parse_jsonl_file(REAL_JSONL)
        assert len(records) > 0

        for rec in records:
            assert "request_id" in rec
            assert "model" in rec
            assert "input_tokens" in rec
            assert "output_tokens" in rec
            assert rec["source"] == "jsonl"
            assert rec["cost_usd"] >= 0

    def test_real_session_has_cache_data(self):
        """Real Jarvis sessions should have significant cache_read_tokens."""
        records = parse_jsonl_file(REAL_JSONL)
        total_cache_read = sum(r["cache_read_tokens"] for r in records)
        # Jarvis sessions load massive system prompts — expect substantial cache
        assert total_cache_read > 0


# ═══════════════════════════════════════════════════════════════════════════════
# 5. REGRESSION — CONTENT-ENCODING NEGOTIATION (2026-08-24)
# ═══════════════════════════════════════════════════════════════════════════════

class TestContentEncodingRegression:
    """Guards the defect that broke Claude-in-Chrome for seven days.

    The proxy forwarded the CLIENT's `accept-encoding` verbatim. Claude Code sends
    `gzip, deflate, br, zstd`; upstream honoured it and replied in Brotli; this httpx
    build decodes only identity/gzip/deflate; so the still-compressed body reached
    `json.loads()` and raised UnicodeDecodeError on byte 0x83, which FastAPI turned
    into a 500.

    Only NON-STREAMING callers were affected — the streaming path never parses a whole
    body — and auto mode's browser safety classifier is one of the few. It reported the
    500 as "<model> is temporarily unavailable", which sent the investigation upstream
    instead of here. Five levers were "refuted" against that false trail.
    """

    def test_advertised_encodings_are_all_decodable(self):
        """The advertised set must never exceed what httpx can actually decode."""
        from proxy import DECODABLE_ENCODINGS
        supported = set(httpx._decoders.SUPPORTED_DECODERS)
        for enc in (e.strip() for e in DECODABLE_ENCODINGS.split(",")):
            assert enc in supported, f"advertised {enc!r} which httpx cannot decode"

    def test_brotli_and_zstd_absent_unless_installed(self):
        """The exact codecs that caused the outage. Only advertise if truly installed."""
        from proxy import DECODABLE_ENCODINGS
        supported = set(httpx._decoders.SUPPORTED_DECODERS)
        for enc in ("br", "zstd"):
            if enc not in supported:
                assert enc not in DECODABLE_ENCODINGS

    def _mock_upstream(self, payload: bytes, content_type: str):
        fake = MagicMock()
        fake.content = payload
        fake.status_code = 200
        fake.headers = {"content-type": content_type, "request-id": "req_regression"}
        client = MagicMock()
        client.request = AsyncMock(return_value=fake)
        return client

    def test_client_accept_encoding_is_overridden_upstream(self):
        """THE ROOT CAUSE. A client asking for br/zstd must not reach upstream."""
        import proxy as proxy_mod
        from proxy import DECODABLE_ENCODINGS
        mock_client = self._mock_upstream(b'{"ok":true}', "application/json")
        with patch.object(proxy_mod, "http_client", mock_client), \
             patch.object(proxy_mod, "pool", None):
            TestClient(app).post(
                "/v1/messages",
                json={"model": "claude-opus-4-6", "stream": False},
                headers={"accept-encoding": "gzip, deflate, br, zstd"},
            )
        sent = mock_client.request.call_args.kwargs["headers"]
        # The client asked for br+zstd; upstream must receive only what WE can decode.
        # Asserting equality with DECODABLE_ENCODINGS rather than a literal is
        # deliberate: this repo's test venv HAS brotli while the proxy container does
        # NOT, so any hardcoded expectation is wrong in one of the two environments.
        # That divergence is the whole reason the value is derived instead of literal.
        assert sent["accept-encoding"] == DECODABLE_ENCODINGS
        supported = set(httpx._decoders.SUPPORTED_DECODERS)
        for enc in (e.strip() for e in sent["accept-encoding"].split(",")):
            assert enc in supported

    def test_undecodable_body_is_relayed_not_500(self):
        """Defence in depth: an unparseable body must pass through, never become a 500.

        0x83 is the literal first byte from the production traceback.
        """
        import proxy as proxy_mod
        payload = b"\x83\x00\xff\xfe"
        mock_client = self._mock_upstream(payload, "application/octet-stream")
        with patch.object(proxy_mod, "http_client", mock_client), \
             patch.object(proxy_mod, "pool", None):
            resp = TestClient(app).post(
                "/v1/messages", json={"model": "m", "stream": False}
            )
        assert resp.status_code == 200, "unparseable body must not become a proxy 500"
        assert resp.content == payload, "bytes must be relayed verbatim, not re-encoded"

    def test_json_body_relayed_byte_for_byte(self):
        """The proxy observes; it does not modify. Whitespace included."""
        import proxy as proxy_mod
        payload = b'{"id":"msg_1",  "usage":{"input_tokens":5}}'
        mock_client = self._mock_upstream(payload, "application/json")
        with patch.object(proxy_mod, "http_client", mock_client), \
             patch.object(proxy_mod, "pool", None):
            resp = TestClient(app).post(
                "/v1/messages", json={"model": "m", "stream": False}
            )
        assert resp.content == payload

    def test_stale_content_encoding_never_forwarded(self):
        """httpx hands back DECODED bytes, so upstream's content-encoding would lie."""
        result = _passthrough_headers({
            "content-encoding": "gzip",
            "content-length": "12345",
            "anthropic-ratelimit-tokens-remaining": "5000",
        })
        assert "content-encoding" not in result
        assert "content-length" not in result
        assert "anthropic-ratelimit-tokens-remaining" in result


# ═══════════════════════════════════════════════════════════════════════════════
# 2026-11-03: the INSERT maps every new column to the right placeholder
# ═══════════════════════════════════════════════════════════════════════════════

class _FakePool:
    def __init__(self):
        self.calls = []

    async def execute(self, sql, *args):
        self.calls.append((sql, args))


def _columns_to_args(sql, args):
    """Pair the INSERT column list with its positional args, so a shifted $N fails loudly."""
    import re
    cols = re.search(r"INSERT INTO api_requests \((.*?)\) VALUES", sql, re.S).group(1)
    cols = [c.strip() for c in cols.replace("\n", " ").split(",") if c.strip()]
    vals = re.search(r"VALUES \((.*?)\)\s*ON CONFLICT", sql, re.S).group(1)
    vals = [v.strip() for v in vals.replace("\n", " ").split(",") if v.strip()]
    assert len(cols) == len(vals), (len(cols), len(vals))
    out = {}
    for c, v in zip(cols, vals):
        if v.startswith("$"):
            out[c] = args[int(v[1:]) - 1]
    return out


class TestInsertMapping:
    def _run(self, **kw):
        import asyncio
        import proxy as proxy_mod
        fake = _FakePool()
        with patch.object(proxy_mod, "pool", fake):
            asyncio.run(proxy_mod._record_telemetry(**kw))
        assert len(fake.calls) == 1
        return _columns_to_args(*fake.calls[0])

    def test_streaming_usage_detail_lands_in_named_columns(self):
        row = self._run(
            resp_headers={"request-id": "req_map_1",
                          "anthropic-ratelimit-unified-7d-utilization": "0.32",
                          "anthropic-ratelimit-unified-overage-status": "rejected"},
            resp_body=None, req_context={"model": "claude-opus-5-5", "stream": True},
            http_status=200, streaming_usage=dict(TestUsageDetail.FULL))
        assert row["thinking_tokens"] == 887
        assert row["cache_write_1h_tokens"] == 1719 and row["cache_write_5m_tokens"] == 0
        assert row["web_search_requests"] == 1 and row["web_fetch_requests"] == 0
        assert row["service_tier"] == "standard" and row["inference_geo"] == "global"
        assert row["unified_overage_status"] == "rejected"
        assert row["usage_source"] == "proxy"
        assert json.loads(row["usage_raw"])["cache_read_input_tokens"] == 219221
        assert row["error_type"] is None

    def test_non_streaming_error_body_records_type(self):
        body = json.dumps({"type": "error", "error": {"type": "rate_limit_error",
                                                       "message": "Number of concurrent connections exceeded"}}).encode()
        row = self._run(resp_headers={}, resp_body=body, req_context={"model": "m"}, http_status=429)
        assert row["error_type"] == "rate_limit_error"
        assert "concurrent" in row["error_message"]
        assert row["usage_raw"] is None and row["usage_source"] is None   # no usage, not a zero-usage row

    def test_mid_stream_error_event_records_type(self):
        row = self._run(resp_headers={}, resp_body=None, req_context={"model": "m", "stream": True},
                        http_status=200, streaming_usage={"input_tokens": 3},
                        stream_error={"type": "overloaded_error", "message": "Overloaded"})
        assert row["error_type"] == "overloaded_error" and row["error_message"] == "Overloaded"


# ═══════════════════════════════════════════════════════════════════════════════
# 2026-11-03: SSE usage survives ANY chunk boundary (the old scanner dropped split lines)
# ═══════════════════════════════════════════════════════════════════════════════

_START_USAGE = {"input_tokens": 2, "cache_creation_input_tokens": 1719, "cache_read_input_tokens": 219221,
                "cache_creation": {"ephemeral_5m_input_tokens": 0, "ephemeral_1h_input_tokens": 1719},
                "output_tokens": 1, "service_tier": "standard", "inference_geo": "global",
                "server_tool_use": {"web_search_requests": 0, "web_fetch_requests": 0}}
_DELTA_USAGE = {"output_tokens": 1339, "output_tokens_details": {"thinking_tokens": 887}}
_SSE = (
    "event: message_start\n"
    "data: " + json.dumps({"type": "message_start", "message": {"id": "msg_é", "usage": _START_USAGE}}) + "\n\n"
    "event: content_block_delta\n"
    "data: " + json.dumps({"type": "content_block_delta", "delta": {"text": "naïve ünïcödé"}}) + "\n\n"
    "event: message_delta\n"
    "data: " + json.dumps({"type": "message_delta", "usage": _DELTA_USAGE}) + "\n\n"
).encode()


class TestSSEUsageScanner:
    def _scan(self, chunks):
        from proxy import SSEUsageScanner
        s = SSEUsageScanner()
        for c in chunks:
            s.feed(c)
        s.close()
        return s

    def test_every_two_way_split_recovers_full_usage(self):
        for i in range(len(_SSE) + 1):
            s = self._scan([_SSE[:i], _SSE[i:]])
            assert s.usage.get("service_tier") == "standard", i
            assert s.usage.get("cache_creation", {}).get("ephemeral_1h_input_tokens") == 1719, i
            assert s.usage.get("output_tokens") == 1339, i            # delta overrides start
            assert s.usage["output_tokens_details"]["thinking_tokens"] == 887, i

    def test_byte_at_a_time(self):
        s = self._scan([_SSE[i:i + 1] for i in range(len(_SSE))])
        assert s.usage["inference_geo"] == "global" and s.usage["output_tokens"] == 1339

    def test_bad_line_does_not_cost_its_neighbours(self):
        bad = b"data: {not json, \"usage\": 1}\n"
        s = self._scan([bad + _SSE])
        assert s.usage["service_tier"] == "standard"

    def test_mid_stream_error_event(self):
        err = b'event: error\ndata: {"type":"error","error":{"type":"overloaded_error","message":"Overloaded"}}\n\n'
        s = self._scan([_SSE[:40], _SSE[40:] + err[:17], err[17:]])
        assert s.error == {"type": "overloaded_error", "message": "Overloaded"}

    def test_crlf_line_endings(self):
        s = self._scan([_SSE.replace(b"\n", b"\r\n")])
        assert s.usage["service_tier"] == "standard"


class TestIterationsFallback:
    def test_cache_split_summed_from_iterations_when_top_level_absent(self):
        from proxy import _usage_detail
        u = {"iterations": [
            {"cache_creation": {"ephemeral_1h_input_tokens": 812, "ephemeral_5m_input_tokens": 0}},
            {"cache_creation": {"ephemeral_1h_input_tokens": 100, "ephemeral_5m_input_tokens": 7}}]}
        d = _usage_detail(u)
        assert d["cache_write_1h_tokens"] == 912 and d["cache_write_5m_tokens"] == 7


# ═══════════════════════════════════════════════════════════════════════════════
# 2026-11-16: request-side telemetry, timing, stop reason, and rows that used to be lost
# ═══════════════════════════════════════════════════════════════════════════════

_SID = "2e952a2c-d643-476e-8182-0397b1a35778"


class TestClientSessionId:
    def test_legacy_underscore_form(self):
        from proxy import _client_session_id
        assert _client_session_id(f"user_abc123_account_11111111-2222-3333-4444-555555555555_session_{_SID}") == _SID

    def test_json_form(self):
        from proxy import _client_session_id
        uid = json.dumps({"device_id": "d", "account_uuid": "11111111-2222-3333-4444-555555555555", "session_id": _SID})
        assert _client_session_id(uid) == _SID

    def test_account_uuid_alone_is_never_taken_for_a_session(self):
        from proxy import _client_session_id
        assert _client_session_id("user_abc_account_11111111-2222-3333-4444-555555555555") is None

    def test_garbage(self):
        from proxy import _client_session_id
        for v in (None, "", 7, {"session_id": _SID}, "session_not-a-uuid", json.dumps({"session_id": "nope"})):
            assert _client_session_id(v) is None


class TestRequestMeta:
    def test_fields_from_headers_and_body(self):
        body = json.dumps({
            "model": "claude-fable-5-2", "stream": True, "max_tokens": 64000,
            "thinking": {"type": "adaptive"}, "output_config": {"effort": "high"},
            "messages": [{"role": "user", "content": "SECRET PROMPT TEXT"}] * 3,
            "tools": [{"name": "a"}, {"name": "b"}],
            "metadata": {"user_id": f"user_x_account_y_session_{_SID}"},
        }).encode()
        r = _parse_request_body(body, headers={
            "User-Agent": "claude-cli/2.1.325 (external, cli)", "x-app": "cli",
            "anthropic-beta": "b-two, a-one", "anthropic-version": "2023-06-01",
            "authorization": "Bearer SECRET_TOKEN", "x-api-key": "SECRET_KEY"})
        assert r["client_version"] == "2.1.325" and r["client_session_id"] == _SID
        m = r["request_meta"]
        assert m["max_tokens"] == 64000 and m["thinking_type"] == "adaptive" and m["effort"] == "high"
        assert m["n_messages"] == 3 and m["n_tools"] == 2 and m["betas"] == ["a-one", "b-two"]
        assert m["x_app"] == "cli" and m["body_bytes"] == len(body)
        # Sizes and switches only: no prompt text and no credential may reach the row.
        dumped = json.dumps(r)
        assert "SECRET" not in dumped

    def test_non_claude_code_client_has_no_version(self):
        r = _parse_request_body(b'{"model":"m"}', headers={"user-agent": "python-httpx/0.27"})
        assert r["client_version"] is None and r["client_session_id"] is None


class TestStopReason:
    def test_scanner_reads_stop_reason_from_message_delta(self):
        from proxy import SSEUsageScanner
        sse = ("event: message_delta\n"
               "data: " + json.dumps({"type": "message_delta", "delta": {"stop_reason": "tool_use"},
                                      "usage": {"output_tokens": 9}}) + "\n\n").encode()
        for cut in range(1, len(sse)):          # across every chunk boundary
            sc = SSEUsageScanner(); sc.feed(sse[:cut]); sc.feed(sse[cut:]); sc.close()
            assert sc.stop_reason == "tool_use" and sc.usage["output_tokens"] == 9

    def test_stream_without_delta_has_no_stop_reason(self):
        from proxy import SSEUsageScanner
        sc = SSEUsageScanner(); sc.feed(_SSE); sc.close()
        assert sc.stop_reason is None and sc.usage["output_tokens"] == 1339


class TestNewColumnsMapping(TestInsertMapping):
    def test_timing_and_request_columns_land(self):
        row = self._run(
            resp_headers={"request-id": "req_new_1"}, resp_body=None,
            req_context={"model": "claude-fable-5-2", "stream": True, "ttfb_ms": 812, "duration_ms": 9400,
                         "stop_reason": "end_turn", "client_version": "2.1.325", "client_session_id": _SID,
                         "request_meta": {"endpoint": "/v1/messages", "n_tools": 4}},
            http_status=200, streaming_usage={"input_tokens": 1, "output_tokens": 2})
        assert row["ttfb_ms"] == 812 and row["duration_ms"] == 9400
        assert row["stop_reason"] == "end_turn" and row["client_version"] == "2.1.325"
        assert row["client_session_id"] == _SID
        assert json.loads(row["request_meta"]) == {"endpoint": "/v1/messages", "n_tools": 4}

    def test_absent_timing_is_null_not_zero(self):
        row = self._run(resp_headers={}, resp_body=None, req_context={"model": "m"}, http_status=200)
        assert row["ttfb_ms"] is None and row["duration_ms"] is None and row["stop_reason"] is None
        assert json.loads(row["request_meta"]) == {}


from contextlib import contextmanager


@contextmanager
def _live_client(mock_client, fake_pool):
    """A TestClient whose event loop stays open (so spawned telemetry tasks can be drained),
    with the real startup/shutdown hooks removed: they would open a database pool and replace
    the mocked upstream client."""
    import proxy as proxy_mod
    with patch.object(app.router, "on_startup", []), patch.object(app.router, "on_shutdown", []), \
         patch.object(proxy_mod, "http_client", mock_client), patch.object(proxy_mod, "pool", fake_pool):
        with TestClient(app) as c:
            yield c
            c.portal.call(_drain_bg())


def _drain_bg():
    """Run every telemetry task the proxy spawned to completion."""
    import proxy as proxy_mod

    async def _w():
        while proxy_mod._bg_tasks:
            await asyncio.gather(*list(proxy_mod._bg_tasks), return_exceptions=True)
    return _w


class TestUpstreamFailureIsRecorded:
    """2026-11-12: 11 upstream ConnectTimeouts became bare 500s with NO row. Each must now be a
    gateway status in Anthropic's error shape AND a row that names the failure."""

    def _post(self, exc, stream):
        import proxy as proxy_mod
        fake = _FakePool()
        mock_client = MagicMock()
        mock_client.request = AsyncMock(side_effect=exc)
        ctx = MagicMock(); ctx.__aenter__ = AsyncMock(side_effect=exc); ctx.__aexit__ = AsyncMock()
        mock_client.stream = MagicMock(return_value=ctx)
        with _live_client(mock_client, fake) as c:
            resp = c.post("/v1/messages", json={"model": "claude-fable-5-2", "stream": stream},
                          headers={"x-aion-agent-name": "jarvis-dev-w3"})
        return resp, fake

    @pytest.mark.parametrize("stream", [False, True])
    def test_connect_timeout_is_504_with_a_row(self, stream):
        resp, fake = self._post(httpx.ConnectTimeout("timed out"), stream)
        assert resp.status_code == 504
        assert resp.json()["type"] == "error" and "ConnectTimeout" in resp.json()["error"]["message"]
        assert resp.headers["x-usage-proxy-error"] == "ConnectTimeout"
        assert len(fake.calls) == 1
        row = _columns_to_args(*fake.calls[0])
        assert row["http_status"] == 504 and row["error_type"] == "proxy_upstream_ConnectTimeout"
        assert row["agent_name"] == "jarvis-dev-w3" and row["model"] == "claude-fable-5-2"
        assert row["usage_source"] is None                    # no usage: not a zero-usage row

    def test_connection_reset_is_502(self):
        resp, fake = self._post(httpx.ConnectError("reset"), False)
        assert resp.status_code == 502
        assert _columns_to_args(*fake.calls[0])["error_type"] == "proxy_upstream_ConnectError"


class TestStreamRowSurvivesDisconnect:
    """The row used to be awaited inside the generator's `finally`. A client that hangs up first
    cancels that await: the row was lost and the upstream stream never closed."""

    class _Upstream:
        status_code = 200
        headers = {"request-id": "req_cut_1", "content-type": "text/event-stream"}

        async def aiter_bytes(self):
            yield _SSE[:200]
            await asyncio.sleep(3600)        # the client goes away while upstream is still sending

    def test_cancelled_generator_still_writes_the_row_and_closes_upstream(self):
        import proxy as proxy_mod
        fake = _FakePool()

        class SlowPool(_FakePool):
            async def execute(self, sql, *args):
                await asyncio.sleep(0.05)    # a real INSERT yields; the old code died right here
                fake.calls.append((sql, args))

        ctx = MagicMock(); ctx.__aenter__ = AsyncMock(return_value=self._Upstream()); ctx.__aexit__ = AsyncMock()
        mock_client = MagicMock(); mock_client.stream = MagicMock(return_value=ctx)

        async def scenario():
            with patch.object(proxy_mod, "http_client", mock_client), patch.object(proxy_mod, "pool", SlowPool()):
                req_context = {"model": "claude-fable-5-2", "stream": True, "t0": time.monotonic(),
                               "request_meta": {}}
                request = MagicMock(); request.method = "POST"
                resp = await proxy_mod._handle_streaming(request, "/v1/messages", {}, b"{}", req_context)

                async def consume():
                    async for _ in resp.body_iterator:
                        pass
                # Starlette streams inside an anyio task group and CANCELS ITS SCOPE when the
                # client disconnects. An anyio scope is level-triggered: every later await in
                # that task raises again, including awaits inside `finally`. A plain
                # task.cancel() is delivered once and would let the old code pass this test.
                import anyio
                async with anyio.create_task_group() as tg:
                    tg.start_soon(consume)
                    await anyio.sleep(0.05)
                    tg.cancel_scope.cancel()
                await _drain_bg()()
        asyncio.run(scenario())
        assert len(fake.calls) == 1, "the telemetry row was lost on client disconnect"
        row = _columns_to_args(*fake.calls[0])
        assert row["request_id"] == "req_cut_1" and row["duration_ms"] is not None
        assert json.loads(row["request_meta"]).get("client_aborted") is True
        ctx.__aexit__.assert_awaited()


class TestHeadIsForwarded:
    def test_head_reaches_upstream_and_writes_no_row(self):
        import proxy as proxy_mod
        fake = _FakePool()
        up = MagicMock(); up.status_code = 200; up.content = b""; up.headers = {"request-id": "req_head"}
        mock_client = MagicMock(); mock_client.request = AsyncMock(return_value=up)
        with _live_client(mock_client, fake) as c:
            resp = c.head("/api/hello")
        assert resp.status_code == 200                      # was 405 from the proxy itself
        assert mock_client.request.call_args.kwargs["method"] == "HEAD"
        assert mock_client.request.call_args.kwargs["url"] == "/api/hello"
        assert fake.calls == []

    def test_query_string_is_forwarded(self):
        import proxy as proxy_mod
        up = MagicMock(); up.status_code = 200; up.content = b"{}"; up.headers = {"content-type": "application/json"}
        mock_client = MagicMock(); mock_client.request = AsyncMock(return_value=up)
        with _live_client(mock_client, _FakePool()) as c:
            c.post("/v1/messages?beta=true", json={"model": "m"})
        assert mock_client.request.call_args.kwargs["url"] == "/v1/messages?beta=true"
