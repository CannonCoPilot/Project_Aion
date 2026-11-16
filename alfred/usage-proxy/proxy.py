"""
AIFred-Pro Usage Proxy — Anthropic API Reverse Proxy with Telemetry Capture

Intercepts all Claude API traffic, captures response headers (rate limits,
unified budget state) and body usage data, writes to PostgreSQL, and forwards
everything transparently to the client.

Architecture:
  Claude Code → http://localhost:9800 → this proxy → https://api.anthropic.com
  (ANTHROPIC_BASE_URL)                                (upstream)

The proxy NEVER modifies requests or responses. It only observes and records.
"""

import asyncio
import codecs
import json
import os
import re
import time
from datetime import datetime, timezone
from decimal import Decimal
from typing import Optional

import asyncpg
import httpx
from fastapi import FastAPI, Request
from fastapi.responses import Response, StreamingResponse

# ─── Configuration ───────────────────────────────────────────────────────────

UPSTREAM_URL = os.getenv("UPSTREAM_URL", "https://api.anthropic.com")
DB_HOST = os.getenv("PROXY_DB_HOST", "postgres")
DB_PORT = int(os.getenv("PROXY_DB_PORT", "5432"))
DB_NAME = os.getenv("PROXY_DB_NAME", "pulse_dev")
DB_USER = os.getenv("PROXY_DB_USER", "pulse_dev")
DB_PASS = os.getenv("PROXY_DB_PASSWORD", "")
PROXY_PORT = int(os.getenv("PROXY_PORT", "9800"))
ERROR_BODY_CAP = 16_384   # bytes of an error reply kept for error_type/error_message

# Telemetry writes run as their OWN tasks, held here so the event loop cannot garbage-collect
# them mid-flight. They used to be awaited inside the streaming generator's `finally`: when the
# client hung up first (a `claude -p` exits the moment it has its answer; a user presses Esc),
# Starlette cancelled the generator, the await raised CancelledError, the row was never written
# and the upstream stream was never closed. Measured 2026-11-16: 1 of 4,852 transcript requests
# in 7 days had no row, and it was exactly such a `claude -p` probe.
_bg_tasks: set = set()


def _spawn(coro) -> None:
    t = asyncio.create_task(coro)
    _bg_tasks.add(t)
    t.add_done_callback(_bg_tasks.discard)

# Encodings we may advertise upstream — derived from what this httpx build can actually
# DECODE, so the two can never desync. Read from a private httpx attribute, hence the
# fallback: if a future httpx renames it, degrade to the codecs stdlib always supports
# rather than taking the whole proxy down. `identity` is dropped from the advertised set
# (it is the implicit default) but is the safe floor if introspection yields nothing.
try:
    DECODABLE_ENCODINGS = ", ".join(
        k for k in httpx._decoders.SUPPORTED_DECODERS if k != "identity"
    ) or "identity"
except Exception:  # pragma: no cover — private-API guard
    DECODABLE_ENCODINGS = "gzip, deflate"

# Model pricing (per million tokens). claude-opus-4-8 assumed equal to the
# opus-4-x tier ($15/$75) — VERIFY against Anthropic's published 4.8 rates.
MODEL_PRICING = {
    "claude-opus-4-8":   {"input": 15.00, "output": 75.00, "cache_write": 18.75, "cache_read": 1.50},
    "claude-opus-4-6":   {"input": 15.00, "output": 75.00, "cache_write": 18.75, "cache_read": 1.50},
    "claude-sonnet-4-6": {"input":  3.00, "output": 15.00, "cache_write":  3.75, "cache_read": 0.30},
    "claude-haiku-4-5":  {"input":  0.80, "output":  4.00, "cache_write":  1.00, "cache_read": 0.08},
}

# ─── App ─────────────────────────────────────────────────────────────────────

app = FastAPI(title="AIFred Usage Proxy", version="1.0.0")
pool: Optional[asyncpg.Pool] = None
http_client: Optional[httpx.AsyncClient] = None


@app.on_event("startup")
async def startup():
    global pool, http_client
    pool = await asyncpg.create_pool(
        host=DB_HOST, port=DB_PORT, database=DB_NAME,
        user=DB_USER, password=DB_PASS, min_size=1, max_size=5
    )
    http_client = httpx.AsyncClient(
        base_url=UPSTREAM_URL,
        timeout=httpx.Timeout(300.0, connect=10.0),
        follow_redirects=True,
    )


@app.on_event("shutdown")
async def shutdown():
    if http_client:
        await http_client.aclose()
    if pool:
        await pool.close()


# ─── Health ──────────────────────────────────────────────────────────────────

@app.get("/health")
async def health():
    return {"status": "ok", "upstream": UPSTREAM_URL, "version": "1.0.0"}


# ─── Proxy ───────────────────────────────────────────────────────────────────

@app.api_route("/{path:path}", methods=["GET", "POST", "PUT", "DELETE", "PATCH", "HEAD", "OPTIONS"])
async def proxy(request: Request, path: str):
    """Forward any request to the upstream Anthropic API and capture telemetry."""
    t0 = time.monotonic()

    # Read request body
    body = await request.body()

    # Build upstream headers (forward everything except host)
    headers = dict(request.headers)
    headers.pop("host", None)
    headers.pop("content-length", None)

    # ONLY ADVERTISE ENCODINGS httpx CAN ACTUALLY DECODE.
    # Claude Code sends `accept-encoding: gzip, deflate, br, zstd`. Forwarding that
    # verbatim made upstream reply in Brotli, which this httpx build cannot decode
    # (SUPPORTED_DECODERS == identity/gzip/deflate — brotli and zstandard are not
    # installed). The body then arrived still-compressed, json.loads() died on byte
    # 0x83, FastAPI turned that into a 500, and the caller saw an opaque failure.
    #
    # That is what broke Claude-in-Chrome for 7 days: auto mode's safety classifier
    # is one of the few NON-STREAMING callers, and the streaming path never does a
    # whole-body json.loads, so ordinary traffic never tripped it. The classifier's
    # 500 surfaced to the user as "<model> is temporarily unavailable", which pointed
    # every investigation upstream instead of here.
    #
    # Negotiating down to what we can decode is correct regardless of which codecs are
    # installed later: it can never desync from SUPPORTED_DECODERS the way a hardcoded
    # passthrough can. Do NOT "fix" this by forwarding the client's header again.
    headers["accept-encoding"] = DECODABLE_ENCODINGS

    # Parse request body for context (with x-aion-* header fallback for clients
    # that can't easily inject metadata.* into the body — e.g. claude-code's
    # internal SDK). See designs/reverse-proxy-paradigm-and-surfacing-2026-05-05.md §8.5.
    req_context = _parse_request_body(body, headers=headers)
    req_context["t0"] = t0
    req_context["request_meta"]["endpoint"] = "/" + path
    req_context["request_meta"]["method"] = request.method
    is_streaming = req_context.get("stream", False)
    url = f"/{path}" + (f"?{request.url.query}" if request.url.query else "")

    # Claude Code's connectivity check is `HEAD /api/hello`. This route did not list HEAD, so
    # every session start got a 405 from the proxy instead of upstream's answer. Forward it;
    # it carries no usage, so it writes no row.
    record = request.method not in ("HEAD", "OPTIONS")
    try:
        if is_streaming:
            return await _handle_streaming(request, url, headers, body, req_context)
        return await _handle_non_streaming(request, url, headers, body, req_context, record)
    except httpx.HTTPError as e:
        # Upstream never answered (connect timeout, reset, DNS). This used to escape as an
        # unhandled exception: FastAPI turned it into a bare 500 and NO row was written, so
        # 11 such failures on 2026-11-12 are visible only in `docker logs`. Record it, and
        # answer in Anthropic's error shape with a gateway status the client retries.
        status = 504 if isinstance(e, httpx.TimeoutException) else 502
        kind = type(e).__name__
        if record:
            _spawn(_record_telemetry(
                resp_headers={}, resp_body=None, req_context=req_context, http_status=status,
                stream_error={"type": f"proxy_upstream_{kind}", "message": str(e) or kind},
            ))
        return Response(
            content=json.dumps({"type": "error", "error": {
                "type": "api_error", "message": f"usage-proxy: upstream {kind}"}}),
            status_code=status, media_type="application/json",
            headers={"x-usage-proxy-error": kind},
        )


async def _handle_non_streaming(request, url, headers, body, req_context, record=True):
    """Forward non-streaming request, capture full response."""
    upstream_resp = await http_client.request(
        method=request.method,
        url=url,
        headers=headers,
        content=body,
    )

    resp_body = upstream_resp.content
    resp_headers = dict(upstream_resp.headers)
    done = time.monotonic()
    req_context["ttfb_ms"] = req_context["duration_ms"] = int((done - req_context["t0"]) * 1000)

    # Parse and store telemetry (fire-and-forget)
    if record:
        _spawn(_record_telemetry(
            resp_headers=resp_headers,
            resp_body=resp_body,
            req_context=req_context,
            http_status=upstream_resp.status_code,
        ))

    # Forward response transparently — RELAY THE BYTES, DO NOT RE-SERIALISE.
    # The old code did JSONResponse(content=json.loads(resp_body)), which meant ANY
    # body that was not valid UTF-8 JSON crashed the proxy and became a 500. That
    # converted every recoverable upstream condition (a CDN error page, a compressed
    # body, a plain-text 502) into an opaque proxy failure that looked like an outage.
    # Relaying bytes also restores this module's stated contract: it observes, it does
    # not modify. `content-type` must ride along for the client to parse the body.
    return Response(
        content=resp_body,
        status_code=upstream_resp.status_code,
        headers=_passthrough_headers(resp_headers),
        media_type=resp_headers.get("content-type"),
    )


async def _close_stream(stream_ctx) -> None:
    try:
        await stream_ctx.__aexit__(None, None, None)
    except Exception:
        pass


async def _handle_streaming(request, url, headers, body, req_context):
    """Forward SSE streaming request without buffering, capture headers + final usage."""
    # httpx.stream() returns an async context manager — we need to hold it open
    # for the duration of the streaming response. We store it on a wrapper object
    # so the generator can access it after the context is entered.
    stream_ctx = http_client.stream(
        method=request.method,
        url=url,
        headers=headers,
        content=body,
    )
    upstream_resp = await stream_ctx.__aenter__()
    # Time to first byte = until upstream's response HEADERS arrive (queueing + prompt
    # processing). duration_ms, set when the stream ends, adds generation time.
    req_context["ttfb_ms"] = int((time.monotonic() - req_context["t0"]) * 1000)

    resp_headers = dict(upstream_resp.headers)
    http_status = upstream_resp.status_code
    # An error reply to a streaming request is a plain JSON body, not SSE. Keep the first
    # bytes of it so the error TYPE is recorded (a bare 429 row with no headers cannot say
    # whether it was rate_limit_error or overloaded_error). Bounded: error bodies are small.
    error_body = bytearray()
    scanner = SSEUsageScanner()

    async def stream_generator():
        outcome = {}
        try:
            async for chunk in upstream_resp.aiter_bytes():
                if http_status >= 400 and len(error_body) < ERROR_BODY_CAP:
                    error_body.extend(chunk[:ERROR_BODY_CAP - len(error_body)])
                scanner.feed(chunk)
                yield chunk
            outcome["complete"] = True
        except httpx.HTTPError as e:
            # Upstream dropped mid-stream. The status line already said 200; say what happened.
            outcome["error"] = {"type": f"proxy_stream_{type(e).__name__}", "message": str(e) or type(e).__name__}
            raise
        finally:
            scanner.close()
            req_context["duration_ms"] = int((time.monotonic() - req_context["t0"]) * 1000)
            req_context["stop_reason"] = scanner.stop_reason
            # A stream that ended with neither a stop_reason nor an error was cut by the CLIENT
            # (Esc, process exit). Its tokens were still spent; mark it so it is not read as whole.
            if not outcome.get("complete") and not outcome.get("error") and http_status < 400:
                req_context["request_meta"]["client_aborted"] = True
            # Independent tasks, NOT awaits: this block also runs under cancellation (see _bg_tasks).
            _spawn(_record_telemetry(
                resp_headers=resp_headers,
                resp_body=bytes(error_body) if error_body else None,
                req_context=req_context,
                http_status=http_status,
                streaming_usage=scanner.usage,
                stream_error=scanner.error or outcome.get("error"),
            ))
            _spawn(_close_stream(stream_ctx))

    return StreamingResponse(
        stream_generator(),
        status_code=http_status,
        headers=_passthrough_headers(resp_headers),
        media_type=resp_headers.get("content-type", "text/event-stream"),
    )


# ─── Telemetry Recording ────────────────────────────────────────────────────

async def _record_telemetry(
    resp_headers: dict,
    resp_body: Optional[bytes],
    req_context: dict,
    http_status: int,
    streaming_usage: Optional[dict] = None,
    stream_error: Optional[dict] = None,
):
    """Parse response headers + body and write to PostgreSQL."""
    try:
        # Extract usage from body or streaming accumulator
        usage = streaming_usage or {}
        error_type = error_message = None
        if resp_body and not usage:
            try:
                body_json = json.loads(resp_body)
                usage = body_json.get("usage") or {}
                if isinstance(body_json.get("stop_reason"), str):
                    req_context["stop_reason"] = body_json["stop_reason"]
                # Capture model from response if not in request
                if not req_context.get("model") and "model" in body_json:
                    req_context["model"] = body_json["model"]
                err = body_json.get("error") if body_json.get("type") == "error" else None
                if isinstance(err, dict):
                    error_type = err.get("type")
                    error_message = (err.get("message") or "")[:500] or None
            except (json.JSONDecodeError, UnicodeDecodeError, AttributeError):
                # UnicodeDecodeError is NOT a subclass of JSONDecodeError, so a
                # non-UTF-8 body used to escape this handler and land in the generic
                # `except Exception` below — logged as a vague "telemetry error"
                # instead of naming a decode problem. A response body we cannot parse
                # simply has no usage to record; the request itself still succeeds.
                pass

        if stream_error:
            error_type = stream_error.get("type")
            error_message = (stream_error.get("message") or "")[:500] or None

        input_tokens = usage.get("input_tokens", 0)
        output_tokens = usage.get("output_tokens", 0)
        cache_read = usage.get("cache_read_input_tokens", 0)
        cache_write = usage.get("cache_creation_input_tokens", 0)
        speed = usage.get("speed")
        detail = _usage_detail(usage)

        # Cost is intentionally NOT estimated from a hardcoded token→$ table.
        # On subscription plans there is no authoritative per-request dollar figure;
        # telemetry relies exclusively on the intercepted Anthropic unified-usage
        # headers (unified_5h/7d_utilization etc.) captured below. cost_usd stays NULL.
        model = req_context.get("model", "unknown")
        cost = None

        # Extract headers (case-insensitive lookup)
        h = {k.lower(): v for k, v in resp_headers.items()}

        # Collect raw anthropic-* headers. Set PROXY_DEBUG_ALL_HEADERS=1 to
        # capture the FULL unfiltered response header set instead — a diagnostic
        # for verifying exactly what upstream returns (e.g. whether any header
        # carries a dollar cost). Off by default to avoid storing CDN/transport noise.
        if os.getenv("PROXY_DEBUG_ALL_HEADERS") == "1":
            raw = dict(h)
        else:
            # server-timing carries upstream's own processing time (x-originResponse;dur=<ms>), which
            # separates "Anthropic was slow" from "the network or this proxy was slow"; cf-ray ends in
            # the edge location that served the request. Both verified in a full capture 2026-11-16;
            # nothing else outside anthropic-* carries information (CDN and security boilerplate).
            raw = {k: v for k, v in h.items()
                   if k.startswith("anthropic-") or k in ("request-id", "retry-after", "server-timing", "cf-ray")}

        # Parse unified reset timestamps (Unix epoch → datetime)
        unified_5h_reset = _epoch_to_dt(h.get("anthropic-ratelimit-unified-5h-reset"))
        unified_7d_reset = _epoch_to_dt(h.get("anthropic-ratelimit-unified-7d-reset"))

        await pool.execute("""
            INSERT INTO api_requests (
                request_id, timestamp, organization_id,
                model, is_streaming, session_id, project, agent_name, task_id,
                input_tokens, output_tokens, cache_read_tokens, cache_write_tokens,
                speed, cost_usd,
                rl_requests_limit, rl_requests_remaining,
                rl_tokens_limit, rl_tokens_remaining,
                rl_input_remaining, rl_output_remaining,
                unified_status, unified_5h_status, unified_5h_utilization, unified_5h_reset,
                unified_7d_status, unified_7d_utilization, unified_7d_reset,
                unified_representative_claim, unified_fallback_pct, unified_overage_disabled,
                fast_input_remaining, fast_output_remaining,
                http_status, retry_after_secs, raw_headers, source,
                thinking_tokens, cache_write_5m_tokens, cache_write_1h_tokens,
                web_search_requests, web_fetch_requests, service_tier, inference_geo,
                usage_raw, error_type, error_message, unified_overage_status, usage_source,
                ttfb_ms, duration_ms, stop_reason, client_version, client_session_id, request_meta
            ) VALUES (
                $1, NOW(), $2,
                $3, $4, $5, $6, $7, $8,
                $9, $10, $11, $12,
                $13, $14,
                $15, $16, $17, $18, $19, $20,
                $21, $22, $23, $24,
                $25, $26, $27,
                $28, $29, $30,
                $31, $32,
                $33, $34, $35, 'proxy',
                $36, $37, $38,
                $39, $40, $41, $42,
                $43, $44, $45, $46, $47,
                $48, $49, $50, $51, $52, $53
            )
            ON CONFLICT (request_id) DO NOTHING
        """,
            h.get("request-id"),
            h.get("anthropic-organization-id"),
            req_context.get("model"),
            req_context.get("stream", False),
            req_context.get("session_id"),
            req_context.get("project"),
            req_context.get("agent_name"),
            req_context.get("task_id"),
            input_tokens,
            output_tokens,
            cache_read,
            cache_write,
            speed,
            cost,
            _safe_int(h.get("anthropic-ratelimit-requests-limit")),
            _safe_int(h.get("anthropic-ratelimit-requests-remaining")),
            _safe_int(h.get("anthropic-ratelimit-tokens-limit")),
            _safe_int(h.get("anthropic-ratelimit-tokens-remaining")),
            _safe_int(h.get("anthropic-ratelimit-input-tokens-remaining")),
            _safe_int(h.get("anthropic-ratelimit-output-tokens-remaining")),
            h.get("anthropic-ratelimit-unified-status"),
            h.get("anthropic-ratelimit-unified-5h-status"),
            _safe_decimal(h.get("anthropic-ratelimit-unified-5h-utilization")),
            unified_5h_reset,
            h.get("anthropic-ratelimit-unified-7d-status"),
            _safe_decimal(h.get("anthropic-ratelimit-unified-7d-utilization")),
            unified_7d_reset,
            h.get("anthropic-ratelimit-unified-representative-claim"),
            _safe_decimal(h.get("anthropic-ratelimit-unified-fallback-percentage")),
            h.get("anthropic-ratelimit-unified-overage-disabled-reason"),
            _safe_int(h.get("anthropic-fast-input-tokens-remaining")),
            _safe_int(h.get("anthropic-fast-output-tokens-remaining")),
            http_status,
            _safe_int(h.get("retry-after")),
            json.dumps(raw),
            detail["thinking_tokens"],
            detail["cache_write_5m_tokens"],
            detail["cache_write_1h_tokens"],
            detail["web_search_requests"],
            detail["web_fetch_requests"],
            detail["service_tier"],
            detail["inference_geo"],
            json.dumps(usage) if usage else None,
            error_type,
            error_message,
            h.get("anthropic-ratelimit-unified-overage-status"),
            "proxy" if usage else None,
            req_context.get("ttfb_ms"),
            req_context.get("duration_ms"),
            req_context.get("stop_reason"),
            req_context.get("client_version"),
            req_context.get("client_session_id"),
            json.dumps(req_context.get("request_meta") or {}),
        )
    except Exception as e:
        # Never let telemetry recording break the proxy
        print(f"[usage-proxy] telemetry error: {e}", flush=True)


# ─── Helpers ─────────────────────────────────────────────────────────────────

class SSEUsageScanner:
    """Collects `usage` (message_start + message_delta) and any `error` event from an SSE
    byte stream, ACROSS chunk boundaries.

    The old scanner split each network chunk on "\\n" independently, so a `data:` line that
    straddled two chunks failed json.loads and was dropped, along with the rest of that
    chunk. message_start (where service_tier, inference_geo and the cache TTL split live)
    was the usual casualty. Partial lines now carry over, bytes decode incrementally (a
    UTF-8 sequence can split too), and one bad line no longer costs its neighbours.
    """

    CARRY_CAP = 1_048_576   # a line longer than this is not one we parse (content deltas)

    def __init__(self):
        self.usage: dict = {}
        self.error: dict = {}
        self.stop_reason: Optional[str] = None
        self._carry = ""
        self._decoder = codecs.getincrementaldecoder("utf-8")(errors="replace")

    def feed(self, chunk: bytes) -> None:
        text = self._carry + self._decoder.decode(chunk)
        lines = text.split("\n")
        self._carry = lines.pop()
        if len(self._carry) > self.CARRY_CAP:
            self._carry = ""          # an oversized partial line; drop it, keep scanning
        for line in lines:
            self._line(line)

    def close(self) -> None:
        tail = self._carry + self._decoder.decode(b"", final=True)
        self._carry = ""
        if tail:
            self._line(tail)

    def _line(self, line: str) -> None:
        line = line.rstrip("\r")
        if not line.startswith("data: ") or ('"usage"' not in line and '"error"' not in line):
            return
        try:
            ev = json.loads(line[6:])
        except (json.JSONDecodeError, ValueError):
            return
        if not isinstance(ev, dict):
            return
        t = ev.get("type")
        if t == "error" and isinstance(ev.get("error"), dict):
            # A mid-stream failure (overloaded, api_error) arrives as an SSE `error` event
            # on an HTTP 200 stream; record it, the status code won't.
            self.error.update(ev["error"])
        elif t == "message_start":
            u = (ev.get("message") or {}).get("usage")
            if isinstance(u, dict):
                self.usage.update(u)
        elif isinstance(ev.get("usage"), dict):
            self.usage.update(ev["usage"])
            # message_delta carries the final usage AND delta.stop_reason on the same line.
            sr = (ev.get("delta") or {}).get("stop_reason") if isinstance(ev.get("delta"), dict) else None
            if isinstance(sr, str):
                self.stop_reason = sr


def _usage_detail(usage: dict) -> dict:
    """The usage fields beyond the four token counts (present since 2026-10; captured
    from 2026-11-03). Absent fields stay None, never 0: "not reported" and "zero" must
    stay distinguishable, or a period before capture began reads as a period of no use.
    thinking_tokens is a SUBSET of output_tokens, not an addition to it."""
    def _int(d, k):
        v = d.get(k) if isinstance(d, dict) else None
        return v if isinstance(v, int) else None
    cc = usage.get("cache_creation")
    if not isinstance(cc, dict):
        # message_delta carries the TTL split only per iteration; sum them when present.
        its = [i.get("cache_creation") for i in (usage.get("iterations") or [])
               if isinstance(i, dict) and isinstance(i.get("cache_creation"), dict)]
        if its:
            cc = {k: sum(i[k] for i in its if isinstance(i.get(k), int))
                  for k in ("ephemeral_5m_input_tokens", "ephemeral_1h_input_tokens")
                  if any(isinstance(i.get(k), int) for i in its)}
    stu = usage.get("server_tool_use")
    otd = usage.get("output_tokens_details")
    return {
        "thinking_tokens": _int(otd, "thinking_tokens"),
        "cache_write_5m_tokens": _int(cc, "ephemeral_5m_input_tokens"),
        "cache_write_1h_tokens": _int(cc, "ephemeral_1h_input_tokens"),
        "web_search_requests": _int(stu, "web_search_requests"),
        "web_fetch_requests": _int(stu, "web_fetch_requests"),
        "service_tier": usage.get("service_tier") if isinstance(usage.get("service_tier"), str) else None,
        "inference_geo": usage.get("inference_geo") if isinstance(usage.get("inference_geo"), str) else None,
    }


def _parse_request_body(body: bytes, headers: Optional[dict] = None) -> dict:
    """Extract model, stream flag, and metadata from the request body.

    Resolution order per attribution field (session_id, project, agent_name,
    task_id):
      1. body data.metadata.<field>       (preferred — survives proxy bypass)
      2. x-aion-<field> request header    (fallback — easier for clients we
                                           don't control like claude-code's
                                           internal SDK)
      3. None                              (logged but not enforced)

    Closes the attribution discipline gap documented in
    designs/reverse-proxy-paradigm-and-surfacing-2026-05-05.md §8.5.
    """
    h = {k.lower(): v for k, v in (headers or {}).items()}

    def _resolve(body_meta: dict, field: str) -> Optional[str]:
        return body_meta.get(field) or h.get(f"x-aion-{field.replace('_', '-')}")

    # Request-side facts the response cannot tell us (added 2026-11-16). No message content,
    # no credentials: sizes, switches and client identity only.
    ua = h.get("user-agent") or ""
    m = re.search(r"claude-cli/([0-9][0-9A-Za-z.\-]*)", ua)
    client_version = m.group(1) if m else None
    request_meta = {k: v for k, v in {
        "user_agent": ua[:120] or None,
        "x_app": h.get("x-app"),
        "anthropic_version": h.get("anthropic-version"),
        "betas": sorted(b.strip() for b in h["anthropic-beta"].split(",") if b.strip())
                 if h.get("anthropic-beta") else None,
        "body_bytes": len(body) if body else 0,
    }.items() if v is not None}

    try:
        data = json.loads(body)
        meta = data.get("metadata") or {}
        thinking = data.get("thinking") if isinstance(data.get("thinking"), dict) else {}
        oc = data.get("output_config") if isinstance(data.get("output_config"), dict) else {}
        for k, v in {
            "max_tokens": data.get("max_tokens") if isinstance(data.get("max_tokens"), int) else None,
            "thinking_type": thinking.get("type"),
            "thinking_budget": thinking.get("budget_tokens"),
            "effort": oc.get("effort"),
            "n_messages": len(data["messages"]) if isinstance(data.get("messages"), list) else None,
            "n_tools": len(data["tools"]) if isinstance(data.get("tools"), list) else None,
            "speed": data.get("speed") if isinstance(data.get("speed"), str) else None,
        }.items():
            if v is not None:
                request_meta[k] = v
        return {
            "model": data.get("model"),
            "stream": data.get("stream", False),
            "session_id": _resolve(meta, "session_id"),
            "project": _resolve(meta, "project"),
            "agent_name": _resolve(meta, "agent_name"),
            "task_id": _resolve(meta, "task_id"),
            "client_version": client_version,
            "client_session_id": _client_session_id(meta.get("user_id")),
            "request_meta": request_meta,
        }
    except (json.JSONDecodeError, AttributeError, UnicodeDecodeError):
        # Body unparseable — still try header fallback for attribution
        return {
            "session_id": h.get("x-aion-session-id"),
            "project": h.get("x-aion-project"),
            "agent_name": h.get("x-aion-agent-name"),
            "task_id": h.get("x-aion-task-id"),
            "client_version": client_version,
            "client_session_id": None,
            "request_meta": request_meta,
        }


_UUID_RE = r"[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}"


def _client_session_id(user_id) -> Optional[str]:
    """The Claude Code SESSION uuid, from the request's own metadata.user_id.

    `x-aion-session-id` is baked into a lane's environment at launch, so it names the lane's
    FIRST session forever: every JICM /clear and every resume mints a new session the header
    never learns about. The CLI itself reports the live session in metadata.user_id, either as
    JSON ({"session_id": ...}) or as `user_<hash>_account_<uuid>_session_<uuid>`. Only the
    session uuid is kept; the account and device identifiers are not stored."""
    if not isinstance(user_id, str) or not user_id:
        return None
    try:
        j = json.loads(user_id)
        if isinstance(j, dict) and isinstance(j.get("session_id"), str):
            m = re.fullmatch(_UUID_RE, j["session_id"])
            return m.group(0).lower() if m else None
    except (json.JSONDecodeError, ValueError):
        pass
    m = re.search(r"session[_\-]?(?:id)?[_\-:]*(" + _UUID_RE + ")", user_id)
    return m.group(1).lower() if m else None


def _compute_cost(model: str, input_t: int, output_t: int, cache_read: int, cache_write: int) -> Decimal:
    """Compute cost in USD from token counts and model pricing."""
    # Try exact match, then prefix match
    pricing = MODEL_PRICING.get(model)
    if not pricing:
        for key, val in MODEL_PRICING.items():
            if model and model.startswith(key.rsplit("-", 1)[0]):
                pricing = val
                break
    if not pricing:
        pricing = MODEL_PRICING.get("claude-sonnet-4-6", {"input": 3.0, "output": 15.0, "cache_write": 3.75, "cache_read": 0.30})

    cost = (
        (input_t * pricing["input"] / 1_000_000)
        + (output_t * pricing["output"] / 1_000_000)
        + (cache_write * pricing["cache_write"] / 1_000_000)
        + (cache_read * pricing["cache_read"] / 1_000_000)
    )
    return Decimal(str(round(cost, 6)))


def _passthrough_headers(resp_headers: dict) -> dict:
    """Select headers to forward to the client. Forward all anthropic-* and rate-limit headers.

    DELIBERATELY OMITS `content-encoding` and `content-length`, and that omission is
    load-bearing, not an oversight: httpx has already DECODED the body by the time we
    relay it, so the upstream `content-encoding: gzip` no longer describes the bytes the
    client receives. Forwarding it would make the client try to gunzip plaintext. The
    stale `content-length` is wrong for the same reason; Starlette recomputes it.
    Do not add either to this allowlist.
    """
    forward = {}
    for k, v in resp_headers.items():
        kl = k.lower()
        if (kl.startswith("anthropic-") or kl == "request-id" or kl == "retry-after"
                or kl in ("x-request-id", "cf-ray")):
            forward[k] = v
    return forward


def _safe_int(val) -> Optional[int]:
    if val is None:
        return None
    try:
        return int(val)
    except (ValueError, TypeError):
        return None


def _safe_decimal(val) -> Optional[Decimal]:
    if val is None:
        return None
    try:
        return Decimal(str(val).strip('"'))
    except Exception:
        return None


def _epoch_to_dt(val) -> Optional[datetime]:
    """Convert Unix epoch integer (from unified headers) to datetime."""
    if val is None:
        return None
    try:
        return datetime.fromtimestamp(int(val), tz=timezone.utc)
    except (ValueError, TypeError, OSError):
        return None


# ─── Entry Point ─────────────────────────────────────────────────────────────

if __name__ == "__main__":
    import uvicorn
    uvicorn.run(app, host="0.0.0.0", port=PROXY_PORT)
