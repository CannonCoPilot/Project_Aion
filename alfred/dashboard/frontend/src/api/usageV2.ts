/**
 * Usage v2 API client — calendar-day / calendar-week periods (2026-11-03).
 *
 * Anthropic stopped sending the 5-hour unified rate-limit headers on 2026-10-31 (Ultra tier);
 * the 7-day window is the only quota left. These hooks read Pulse /usage/v2/*, which anchors
 * on the local calendar and the quota week instead of the vanished 5h window.
 *
 * NULL means "not reported / not captured", never zero. Every token block carries
 * detail_coverage so a missing detail field is never read as an absence of use.
 */

import { keepPreviousData, useQuery } from '@tanstack/react-query';
import { get } from './client';

export type Span = 'day' | 'week';
export type WeekMode = 'sun' | 'mon' | 'quota';

export interface TokenBlock {
  requests: number;
  ok: number;
  errors: number;
  err_429: number;
  err_5xx: number;
  input: number;
  cache_read: number;
  cache_write: number;
  output: number;
  thinking: number | null;
  cache_write_5m: number | null;
  cache_write_1h: number | null;
  detail_rows: number;
  detail_output: number;
  max_prompt: number | null;
  sessions: number;
  processed: number;
  fresh: number;
  cache_hit: number | null;
  detail_coverage: number | null;
  thinking_share: number | null;
}

export interface SeriesBucket extends TokenBlock {
  i: number;
  t: string;
  t_end: string;
  label: string;
  future: boolean;
  partial: boolean;
  util_burned: number | null;
  util_last: number | null;
  /** Every OTHER quota window that reported in the period, keyed by its header name (e.g. 7d_oi). */
  util_w: Record<string, { burned: number | null; last: number | null }>;
  prompt_p50: number | null;
  prompt_p90: number | null;
  prompt_max: number | null;
}

export interface LaneRow extends TokenBlock {
  lane: string;
  first_seen: string;
  last_seen: string;
}
export interface ModelRow extends TokenBlock { model: string }
export interface ProjectRow extends TokenBlock { project: string }

export interface ErrorGroup {
  http_status: number;
  error_type: string;
  count: number;
  first: string;
  last: string;
  lanes: string[];
  sample: string | null;
}

export interface HeatCell {
  t: string;
  dow: string;
  date: string;
  hour: number;
  future: boolean;
  requests: number;
  fresh: number;
  output: number;
}

export interface LaneBucket { fresh: number; cache_read: number; output: number; requests: number }

export interface Period {
  span: Span;
  week: WeekMode | null;
  tz: string;
  label: string;
  anchor: string;
  start: string;
  end: string;
  is_current: boolean;
  is_future: boolean;
  elapsed_fraction: number;
  prev_anchor: string;
  next_anchor: string;
  bucket: 'hour' | 'day' | 'quota-day';
  totals: TokenBlock;
  previous: TokenBlock;
  previous_to_date: TokenBlock;
  utilization: {
    burned: number | null;
    readings_buckets: number;
    baseline_at_start: Record<string, number>;
    resets_inside: string[];
    resolution: number;
    windows: Record<string, {
      label: string;
      burned: number | null;
      readings_buckets: number;
      baseline_at_start: Record<string, number>;
      resets_inside: string[];
      models: string[];
    }>;
  };
  series: SeriesBucket[];
  lanes: LaneRow[];
  lane_series: Record<string, LaneBucket[]>;
  models: ModelRow[];
  projects: ProjectRow[];
  mix: { k: string; v: string; n: number }[];
  errors: ErrorGroup[];
  server_tools: { web_search: number | null; web_fetch: number | null; reporting_rows: number };
  /** Timing from the proxy's own clock; captured from 2026-11-16, so older periods have no rows. */
  speed: {
    timed_requests: number;
    ok_requests: number;
    models: {
      model: string;
      requests: number;
      ttfb_p50_ms: number | null;
      ttfb_p90_ms: number | null;
      duration_p50_ms: number | null;
      duration_p90_ms: number | null;
      duration_max_ms: number | null;
      output_tokens_per_s: number | null;
      origin_p50_ms: number | null;
      client_aborted: number;
    }[];
  };
  peak_minute: { at: string; requests: number } | null;
  heatmap: HeatCell[] | null;
  generated_at: string;
}

export interface QuotaWeek {
  reset_at: string;
  start: string;
  peak_utilization: number;
  readings: number;
  first_reading: string;
  last_reading: string;
  is_current: boolean;
  fresh_tokens: number | null;
  cache_read_tokens: number | null;
  requests: number | null;
}

/** One live quota window, discovered from the headers (never named in code). */
export interface QuotaWindow {
  name: string;
  label: string;
  header: string;
  utilization: number | null;
  last_reading: number | null;
  status: string | null;
  reset_at: string;
  reset_seconds: number;
  window_start: string | null;
  elapsed_fraction: number | null;
  projected_at_reset: number | null;
  burned_last_24h: number | null;
  burned_since_first_reading: number | null;
  first_reading: string;
  surpassed_threshold: string | null;
  last_seen: string;
  stale_seconds: number;
  readings: number;
  scope_models: string[];
  all_models: boolean;
}

export interface WindowWeek {
  name: string;
  reset_at: string;
  start: string;
  peak_utilization: number;
  readings: number;
  models: string[];
  is_current: boolean;
}

export interface Quota {
  status?: 'no_proxy_data';
  message?: string;
  last_updated: string;
  stale_seconds: number;
  unified_status: string | null;
  representative_claim: string | null;
  overage_status: string | null;
  overage_disabled_reason: string | null;
  fallback_pct: number | null;
  seven_day: {
    status: string | null;
    utilization: number | null;
    reset_at: string | null;
    reset_seconds: number | null;
    window_start: string | null;
    elapsed_fraction: number | null;
    projected_at_reset: number | null;
    burned_last_24h: number | null;
    surpassed_threshold: string | null;
  };
  five_hour: { reported: boolean; last_seen: string | null; last_utilization: number | null };
  windows: QuotaWindow[];
  governing: { name: string; label: string; utilization: number; reset_at: string; reset_seconds: number } | null;
  window_history: WindowWeek[];
  weeks: QuotaWeek[];
}

export interface HeaderInventory {
  days: string[];
  requests_per_day: Record<string, number>;
  keys: {
    key: string;
    days: Record<string, number>;
    first_seen: string;
    last_seen: string;
    state: 'gone' | 'new' | 'present';
  }[];
}

export const BROWSER_TZ = Intl.DateTimeFormat().resolvedOptions().timeZone || 'America/Denver';

export function useUsagePeriod(span: Span, anchor: string | null, week: WeekMode) {
  // A past period never changes; a current one refreshes. `anchor === null` means "now".
  return useQuery<Period>({
    queryKey: ['usage-v2', 'period', span, anchor, span === 'week' ? week : null, BROWSER_TZ],
    queryFn: () =>
      get('/usage/v2/period', {
        span,
        anchor: anchor ?? undefined,
        tz: BROWSER_TZ,
        week: span === 'week' ? week : undefined,
      }),
    refetchInterval: (q) => (q.state.data && !q.state.data.is_current ? false : 30_000),
    staleTime: 15_000,
    placeholderData: keepPreviousData, // keep the page up while a navigation refetches
  });
}

export function useQuota() {
  return useQuery<Quota>({
    queryKey: ['usage-v2', 'quota'],
    queryFn: () => get('/usage/v2/quota'),
    refetchInterval: 15_000,
    staleTime: 10_000,
  });
}

export function useHeaderInventory(days = 14) {
  return useQuery<HeaderInventory>({
    queryKey: ['usage-v2', 'headers', days],
    queryFn: () => get('/usage/v2/headers', { days: String(days) }),
    refetchInterval: 5 * 60_000,
    staleTime: 60_000,
  });
}
