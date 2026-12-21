/**
 * Usage Page v2 — calendar-day and calendar-week views of Anthropic API usage (2026-11-03).
 *
 * Anthropic stopped sending the 5-hour unified rate-limit headers on 2026-10-31 (Ultra tier);
 * the 7-day window is the only quota left. The old page was anchored on the 5h window and froze
 * on Oct 31 numbers, presenting them as "this window". This page is anchored on the local
 * calendar (one day, one week Sun–Sat / Mon–Sun) and on Anthropic's own quota week.
 *
 * Sources: proxy-captured requests (tokens, errors) and the 7-day utilization header. Nothing
 * is estimated or weighted. NULL is "not reported", never zero; detail coverage is always shown.
 */

import { useMemo, useState, type ReactNode } from 'react';
import {
  Bar,
  BarChart,
  Cell,
  CartesianGrid,
  Line,
  LineChart,
  ReferenceLine,
  ResponsiveContainer,
  Tooltip,
  XAxis,
  YAxis,
} from 'recharts';
import { Header } from '../components/layout/Header';
import {
  BROWSER_TZ,
  useHeaderInventory,
  useQuota,
  useUsagePeriod,
  type HeatCell,
  type Period,
  type Quota,
  type SeriesBucket,
  type Span,
  type TokenBlock,
  type WeekMode,
} from '../api/usageV2';

// ── Palette (dataviz reference dark steps, validated on surface #16121F: all six checks PASS) ──

const C = {
  input: '#3987e5', // slot 1 — uncached input
  cacheWrite: '#d95926', // slot 2 — cache write
  output: '#199e70', // slot 3 — output
  cacheRead: '#9085e9', // slot 7 — cache read (charted alone, never stacked with the others)
  util: '#3987e5',
  util2: '#d95926', // a second quota window on the same chart (slot 2)
  util3: '#199e70',
  grid: '#2C2338',
  axis: '#7A7480',
  other: '#7A7480',
};
// Colour follows the ENTITY, never its rank: a lane keeps its hue whatever the period shows.
const LANE_COLOR: Record<string, string> = {
  jarvis: '#3987e5',
  'jarvis-dev': '#d95926',
  urist: '#199e70',
  genie: '#c98500',
  jaques: '#d55181',
  fleming: '#008300',
  fielding: '#9085e9',
  protos: '#e66767',
  chain: '#e66767',
  alfred: '#3987e5',
};
// The validated palette ends at eight hues, so lanes nine and ten are a HATCH over a related
// lane's hue, never a new hue: chains fork from Protos, Alfred pairs with Jarvis.
const HATCHED = new Set(['chain', 'alfred']);
const HATCH_GAP = '#16121F';
const laneColor = (l: string) => LANE_COLOR[l] ?? C.other;
/** CSS background for a lane's swatch or bar. */
const laneSwatch = (l: string) =>
  HATCHED.has(l)
    ? `repeating-linear-gradient(45deg, ${laneColor(l)} 0 2px, ${HATCH_GAP} 2px 3.5px)`
    : laneColor(l);
/** SVG fill for a lane's chart segment; the patterns are defined in LaneChart. */
const laneFill = (l: string) => (HATCHED.has(l) ? `url(#lane-hatch-${l})` : laneColor(l));
// Sequential blue, dark mode: low values recede toward the surface, high values brighten.
const SEQ = ['#0d366b', '#104281', '#184f95', '#1c5cab', '#256abf', '#2a78d6', '#3987e5', '#5598e7', '#6da7ec', '#86b6ef'];
const STATUS = { good: '#0ca30c', warning: '#fab219', serious: '#ec835a', critical: '#d03b3b' };

// ── Formatting ──

function fmtTok(n: number | null | undefined): string {
  if (n == null) return '—';
  const a = Math.abs(n);
  if (a >= 1e9) return `${(n / 1e9).toFixed(a >= 1e10 ? 1 : 2)}B`;
  if (a >= 1e6) return `${(n / 1e6).toFixed(a >= 1e7 ? 1 : 2)}M`;
  if (a >= 1e3) return `${(n / 1e3).toFixed(a >= 1e4 ? 0 : 1)}K`;
  return `${Math.round(n)}`;
}
const fmtPct = (f: number | null | undefined, d = 1) => (f == null ? '—' : `${(f * 100).toFixed(d)}%`);
const fmtPts = (f: number | null | undefined) => (f == null ? '—' : `${Math.round(f * 100)} pts`);
const fmtInt = (n: number | null | undefined) => (n == null ? '—' : n.toLocaleString());

function fmtTime(iso: string, opts: Intl.DateTimeFormatOptions = {}): string {
  return new Date(iso).toLocaleString(undefined, { timeZone: BROWSER_TZ, ...opts });
}
const fmtWhen = (iso: string) =>
  fmtTime(iso, { weekday: 'short', month: 'short', day: 'numeric', hour: 'numeric', minute: '2-digit' });

function fmtDuration(sec: number | null | undefined): string {
  if (sec == null) return '—';
  const d = Math.floor(sec / 86400);
  const h = Math.floor((sec % 86400) / 3600);
  const m = Math.floor((sec % 3600) / 60);
  if (d > 0) return `${d}d ${h}h`;
  if (h > 0) return `${h}h ${m}m`;
  return `${m}m`;
}

function fmtAgo(sec: number): string {
  if (sec < 60) return `${sec}s ago`;
  if (sec < 3600) return `${Math.floor(sec / 60)}m ago`;
  return `${Math.floor(sec / 3600)}h ago`;
}

function todayLocal(): string {
  // YYYY-MM-DD in the browser zone (en-CA formats as ISO date)
  return new Date().toLocaleDateString('en-CA', { timeZone: BROWSER_TZ });
}

// ── Shell pieces ──

function Card({ title, right, children, note }: { title: string; right?: ReactNode; children: ReactNode; note?: ReactNode }) {
  return (
    <section className="rounded-lg border border-default bg-surface-1 p-4">
      <div className="flex items-baseline justify-between gap-3 mb-3">
        <h3 className="text-sm font-semibold text-secondary">{title}</h3>
        {right && <div className="text-xs text-muted">{right}</div>}
      </div>
      {children}
      {note && <div className="text-[11px] text-faint mt-3 leading-relaxed">{note}</div>}
    </section>
  );
}

function Segmented<T extends string>({ value, options, onChange, label }: {
  value: T;
  options: { value: T; label: string; title?: string }[];
  onChange: (v: T) => void;
  label: string;
}) {
  return (
    <div role="radiogroup" aria-label={label} className="inline-flex rounded-md border border-default bg-surface-2 p-0.5">
      {options.map((o) => (
        <button
          key={o.value}
          role="radio"
          aria-checked={value === o.value}
          title={o.title}
          onClick={() => onChange(o.value)}
          className={`px-3 py-1 text-xs rounded transition-colors ${
            value === o.value ? 'bg-accent text-primary font-semibold' : 'text-muted hover:text-secondary'
          }`}
        >
          {o.label}
        </button>
      ))}
    </div>
  );
}

function Legend({ items }: { items: { color: string; label: string }[] }) {
  return (
    <div className="flex flex-wrap gap-x-4 gap-y-1 text-[11px] text-muted mb-2">
      {items.map((i) => (
        <span key={i.label} className="inline-flex items-center gap-1.5">
          <span className="inline-block w-2.5 h-2.5 rounded-sm" style={{ background: i.color }} />
          {i.label}
        </span>
      ))}
    </div>
  );
}

function Delta({ now, prev, invert = false, unit = '' }: { now: number | null; prev: number | null; invert?: boolean; unit?: string }) {
  if (now == null || prev == null) return <span className="text-faint">no comparison</span>;
  if (prev === 0) return <span className="text-faint">{now === 0 ? 'no change' : `new ${unit}`.trim()}</span>;
  const r = (now - prev) / prev;
  const up = r > 0;
  const good = invert ? !up : up;
  const cls = Math.abs(r) < 0.05 ? 'text-muted' : good ? 'text-emerald-400' : 'text-amber-400';
  return <span className={cls}>{up ? '▲' : '▼'} {Math.abs(r * 100).toFixed(0)}%</span>;
}

function Tile({ label, value, sub, delta }: { label: string; value: ReactNode; sub?: ReactNode; delta?: ReactNode }) {
  return (
    <div className="rounded-lg border border-default bg-surface-1 p-4 min-w-0">
      <div className="text-[11px] text-muted uppercase tracking-wide mb-1 truncate">{label}</div>
      <div className="text-2xl font-semibold text-primary">{value}</div>
      {sub && <div className="text-xs text-muted mt-1 truncate">{sub}</div>}
      {delta && <div className="text-xs mt-0.5">{delta}</div>}
    </div>
  );
}

function ChartTip({ active, payload, label, rows }: any) {
  if (!active || !payload?.length) return null;
  const b: SeriesBucket = payload[0].payload;
  return (
    <div className="rounded-md border border-subtle bg-surface-2 px-3 py-2 text-xs shadow-lg min-w-[180px]">
      <div className="font-semibold text-secondary mb-1">{label ?? b.label}{b.partial ? ' (in progress)' : ''}</div>
      {(rows as { k: string; v: (b: SeriesBucket) => string; color?: string }[]).map((r) => (
        <div key={r.k} className="flex justify-between gap-4 text-muted">
          <span className="inline-flex items-center gap-1.5">
            {r.color && <span className="inline-block w-2 h-2 rounded-sm" style={{ background: r.color }} />}
            {r.k}
          </span>
          <span className="text-primary">{r.v(b)}</span>
        </div>
      ))}
    </div>
  );
}

const axisProps = { stroke: C.axis, tick: { fill: C.axis, fontSize: 11 }, tickLine: false, axisLine: false } as const;

// ── Live quota (always NOW, independent of the selected period) ──

function QuotaPanel({ q }: { q: Quota | undefined }) {
  if (!q) return <div className="h-[132px] rounded-lg border border-default bg-surface-1" />;
  if (q.status === 'no_proxy_data') {
    return <Card title="7-day quota">{q.message}</Card>;
  }
  const s = q.seven_day;
  const u = s.utilization ?? 0;
  const el = s.elapsed_fraction ?? 0;
  const ahead = s.utilization != null && s.elapsed_fraction != null ? s.utilization - s.elapsed_fraction : null;
  const tone = u >= 0.9 ? STATUS.critical : u >= 0.75 ? STATUS.serious : (ahead ?? 0) > 0.1 ? STATUS.warning : STATUS.good;
  const toneLabel = u >= 0.9 ? 'Near limit' : u >= 0.75 ? 'High' : (ahead ?? 0) > 0.1 ? 'Ahead of pace' : 'On pace';
  const stale = q.stale_seconds > 600;
  return (
    <section className="rounded-lg border border-default bg-surface-1 p-4">
      <div className="flex flex-wrap items-start justify-between gap-4">
        <div>
          <div className="text-[11px] text-muted uppercase tracking-wide">7-day quota · used now</div>
          <div className="flex items-baseline gap-3">
            <span className="text-4xl font-semibold text-primary">{fmtPct(s.utilization, 0)}</span>
            <span className="inline-flex items-center gap-1.5 text-xs text-secondary">
              <span aria-hidden className="inline-block w-2 h-2 rounded-full" style={{ background: tone }} />
              {toneLabel}
            </span>
          </div>
          <div className="text-xs text-muted mt-1">
            Resets {s.reset_at ? fmtWhen(s.reset_at) : '—'} · in {fmtDuration(s.reset_seconds)}
          </div>
        </div>
        <dl className="grid grid-cols-2 sm:grid-cols-4 gap-x-6 gap-y-2 text-xs">
          <div><dt className="text-faint">Last 24 h</dt><dd className="text-primary">{s.burned_last_24h != null ? `+${fmtPts(s.burned_last_24h)}` : '—'}</dd></div>
          <div title="Straight-line projection of the current pace to the reset. A projection, not a measurement.">
            <dt className="text-faint">Projected at reset</dt><dd className="text-primary">{fmtPct(s.projected_at_reset, 0)}</dd>
          </div>
          <div><dt className="text-faint">Week elapsed</dt><dd className="text-primary">{fmtPct(s.elapsed_fraction, 0)}</dd></div>
          <div><dt className="text-faint">Status</dt><dd className="text-primary">{q.unified_status ?? '—'}</dd></div>
          <div><dt className="text-faint">Overage</dt><dd className="text-primary">{q.overage_status ?? '—'}{q.overage_disabled_reason ? ` (${q.overage_disabled_reason.replace(/_/g, ' ')})` : ''}</dd></div>
          <div><dt className="text-faint">Fallback</dt><dd className="text-primary">{fmtPct(q.fallback_pct, 0)}</dd></div>
          <div><dt className="text-faint">Governing claim</dt><dd className="text-primary">{q.representative_claim?.replace('_', '-') ?? '—'}</dd></div>
          <div><dt className="text-faint">Updated</dt><dd className={stale ? 'text-amber-400' : 'text-primary'}>{fmtAgo(q.stale_seconds)}</dd></div>
        </dl>
      </div>
      {/* Used vs elapsed on one track: the bar is utilization, the tick is how much of the week has passed. */}
      <div className="mt-4" aria-label={`Utilization ${fmtPct(u, 0)}, week elapsed ${fmtPct(el, 0)}`}>
        <div className="relative h-2.5 rounded-full bg-surface-2">
          <div className="absolute inset-y-0 left-0 rounded-full" style={{ width: `${Math.min(100, u * 100)}%`, background: C.util }} />
          <div className="absolute -top-1 -bottom-1 w-0.5 bg-secondary" style={{ left: `${Math.min(100, el * 100)}%` }} title="Week elapsed" />
        </div>
        <div className="flex justify-between text-[11px] text-faint mt-1">
          <span>{s.window_start ? fmtWhen(s.window_start) : ''}</span>
          <span>bar = used · tick = week elapsed</span>
          <span>{s.reset_at ? fmtWhen(s.reset_at) : ''}</span>
        </div>
      </div>
      <WindowList q={q} />
      {!q.five_hour.reported && (
        <div className="text-[11px] text-faint mt-3">
          The 5-hour window is no longer reported by Anthropic (last header {q.five_hour.last_seen ? fmtWhen(q.five_hour.last_seen) : '—'}).
        </div>
      )}
    </section>
  );
}

// Every window Anthropic reports, nearest-its-limit first. A window is whatever the response
// headers name (unified-<window>-utilization); a per-model one is sent only on that model's replies.
function WindowList({ q }: { q: Quota }) {
  const ws = (q.windows ?? []).filter((w) => w.name !== 'overage');
  if (ws.length < 2) return null;
  const g = q.governing;
  return (
    <div className="mt-4 border-t border-default pt-3">
      <div className="flex flex-wrap items-baseline justify-between gap-2 mb-2">
        <div className="text-[11px] text-muted uppercase tracking-wide">All quota windows · {ws.length} reported</div>
        {g && g.name !== '7d' && (
          <div className="text-xs text-amber-400">
            Nearest its limit: {g.label} at {fmtPct(g.utilization, 0)}, ahead of the all-model window
          </div>
        )}
      </div>
      <div className="space-y-2.5">
        {ws.map((w) => {
          const u = w.utilization ?? 0;
          const el = w.elapsed_fraction ?? 0;
          const tone = u >= 0.9 ? STATUS.critical : u >= 0.75 ? STATUS.serious : u - el > 0.1 ? STATUS.warning : STATUS.good;
          const burn = w.burned_last_24h != null ? `+${fmtPts(w.burned_last_24h)} in 24 h`
            : w.burned_since_first_reading != null ? `+${fmtPts(w.burned_since_first_reading)} since ${fmtTime(w.first_reading, { weekday: 'short', hour: 'numeric', minute: '2-digit' })}` : '';
          return (
            <div key={w.name} className="grid grid-cols-1 md:grid-cols-[190px_minmax(0,1fr)_minmax(0,470px)] items-center gap-x-3 gap-y-1 text-xs"
              title={`${w.header} · ${w.readings} readings · seen on ${w.scope_models.join(', ')}`}>
              <div>
                <div className="text-primary">{w.label}{g?.name === w.name ? ' ●' : ''}</div>
                <div className="text-[11px] text-faint">{w.all_models ? 'every model' : `only on ${w.scope_models.map((m) => m.replace('claude-', '')).join(', ')}`}</div>
              </div>
              <div aria-label={`${w.label}: used ${fmtPct(u, 0)}, window elapsed ${fmtPct(el, 0)}`}>
                <div className="relative h-2 rounded-full bg-surface-2">
                  <div className="absolute inset-y-0 left-0 rounded-full" style={{ width: `${Math.min(100, u * 100)}%`, background: tone }} />
                  <div className="absolute -top-1 -bottom-1 w-0.5 bg-secondary" style={{ left: `${Math.min(100, el * 100)}%` }} title="Window elapsed" />
                </div>
              </div>
              <div className="text-right tabular-nums">
                <span className="text-primary font-semibold">{fmtPct(w.utilization, 0)}</span>
                <span className="text-faint"> · {burn}{burn ? ' · ' : ''}proj. {fmtPct(w.projected_at_reset, 0)} · resets in {fmtDuration(w.reset_seconds)}</span>
                {w.stale_seconds > 3600 && <span className="text-amber-400"> · last seen {fmtAgo(w.stale_seconds)}</span>}
              </div>
            </div>
          );
        })}
      </div>
      <div className="text-[11px] text-faint mt-2">● = nearest its limit; the Nexus dispatch gate and the statusline follow it. Bar = used, tick = window elapsed. Projection is a straight line from the pace so far.</div>
    </div>
  );
}

// ── Period tiles ──

function PeriodTiles({ p }: { p: Period }) {
  const t = p.totals;
  const cmp = p.is_current ? p.previous_to_date : p.previous;
  const cmpLabel = p.is_current
    ? `vs ${p.span === 'day' ? 'yesterday' : 'last week'} at this point`
    : `vs previous ${p.span}`;
  return (
    <div>
      <div className="grid grid-cols-2 md:grid-cols-3 xl:grid-cols-6 gap-3">
        <Tile label="Fresh tokens" value={fmtTok(t.fresh)} sub="all but cache reads" delta={<Delta now={t.fresh} prev={cmp.fresh} invert />} />
        <Tile label="Output" value={fmtTok(t.output)}
          sub={t.thinking_share != null ? `${fmtPct(t.thinking_share, 0)} thinking` : 'thinking not captured'}
          delta={<Delta now={t.output} prev={cmp.output} invert />} />
        <Tile label="Cache reads" value={fmtTok(t.cache_read)} sub={`hit rate ${fmtPct(t.cache_hit, 1)}`} delta={<Delta now={t.cache_read} prev={cmp.cache_read} invert />} />
        <Tile label="Requests" value={fmtInt(t.requests)}
          sub={t.errors ? `${t.errors} err · ${t.err_429}×429 · ${t.err_5xx}×5xx` : 'no errors'}
          delta={<Delta now={t.requests} prev={cmp.requests} invert />} />
        <Tile label="7-day quota burned" value={p.utilization.burned != null ? fmtPts(p.utilization.burned) : '—'}
          sub={(() => {
            const others = Object.values(p.utilization.windows ?? {}).filter((w) => w.burned != null);
            if (others.length) return others.map((w) => `${w.label.split(' · ').pop()}: +${fmtPts(w.burned as number)}`).join(' · ');
            return p.utilization.resets_inside.length ? 'spans a quota reset' : 'measured from headers';
          })()} />
        <Tile label="Largest prompt" value={fmtTok(t.max_prompt)} sub={`${t.sessions} sessions`} />
      </div>
      <div className="text-[11px] text-faint mt-2">
        Change arrows compare {cmpLabel}. Amber = more usage than the comparison, green = less.
      </div>
    </div>
  );
}

// ── Charts ──

function TokensChart({ p }: { p: Period }) {
  const data = p.series;
  return (
    <Card title={p.span === 'day' ? 'Fresh tokens per hour' : 'Fresh tokens per day'}
      right={`${fmtTok(p.totals.fresh)} total`}
      note="Fresh = everything except cache reads (uncached input, cache writes, output). Cache reads are ~100× larger, so they have their own chart below; stacking them here would flatten everything else.">
      <Legend items={[{ color: C.input, label: 'Uncached input' }, { color: C.cacheWrite, label: 'Cache write' }, { color: C.output, label: 'Output' }]} />
      <div className="h-[260px]">
        <ResponsiveContainer width="100%" height="100%">
          <BarChart data={data} margin={{ top: 8, right: 20, bottom: 0, left: 0 }} barCategoryGap={p.span === 'day' ? 2 : 8}>
            <CartesianGrid stroke={C.grid} vertical={false} />
            <XAxis dataKey="label" {...axisProps} interval={p.span === 'day' ? 2 : 0} />
            <YAxis {...axisProps} tickFormatter={fmtTok} width={48} />
            <Tooltip cursor={{ fill: '#ffffff08' }} content={<ChartTip rows={[
              { k: 'Uncached input', v: (b: SeriesBucket) => fmtTok(b.input), color: C.input },
              { k: 'Cache write', v: (b: SeriesBucket) => fmtTok(b.cache_write), color: C.cacheWrite },
              { k: 'Output', v: (b: SeriesBucket) => fmtTok(b.output), color: C.output },
              { k: '  of which thinking', v: (b: SeriesBucket) => fmtTok(b.thinking) },
              { k: 'Requests', v: (b: SeriesBucket) => fmtInt(b.requests) },
            ]} />} />
            <Bar dataKey="input" stackId="t" fill={C.input} stroke="#16121F" strokeWidth={1} isAnimationActive={false} />
            <Bar dataKey="cache_write" stackId="t" fill={C.cacheWrite} stroke="#16121F" strokeWidth={1} isAnimationActive={false} />
            <Bar dataKey="output" stackId="t" fill={C.output} stroke="#16121F" strokeWidth={1} radius={[3, 3, 0, 0]} isAnimationActive={false} />
          </BarChart>
        </ResponsiveContainer>
      </div>
    </Card>
  );
}

function CacheChart({ p }: { p: Period }) {
  return (
    <Card title={p.span === 'day' ? 'Cache reads per hour' : 'Cache reads per day'}
      right={`hit rate ${fmtPct(p.totals.cache_hit, 2)}`}
      note={<>Hit rate = cache reads ÷ all prompt tokens. Cache writes this period: {fmtTok(p.totals.cache_write)}
        {p.totals.cache_write_1h != null && <> ({fmtTok(p.totals.cache_write_1h)} at 1-hour TTL, {fmtTok(p.totals.cache_write_5m)} at 5-minute, from requests that report the split)</>}.</>}>
      <div className="h-[200px]">
        <ResponsiveContainer width="100%" height="100%">
          <BarChart data={p.series} margin={{ top: 8, right: 20, bottom: 0, left: 0 }} barCategoryGap={p.span === 'day' ? 2 : 8}>
            <CartesianGrid stroke={C.grid} vertical={false} />
            <XAxis dataKey="label" {...axisProps} interval={p.span === 'day' ? 2 : 0} />
            <YAxis {...axisProps} tickFormatter={fmtTok} width={48} />
            <Tooltip cursor={{ fill: '#ffffff08' }} content={<ChartTip rows={[
              { k: 'Cache reads', v: (b: SeriesBucket) => fmtTok(b.cache_read), color: C.cacheRead },
              { k: 'Hit rate', v: (b: SeriesBucket) => fmtPct(b.cache_hit, 2) },
              { k: 'Cache writes', v: (b: SeriesBucket) => fmtTok(b.cache_write) },
            ]} />} />
            <Bar dataKey="cache_read" fill={C.cacheRead} radius={[3, 3, 0, 0]} isAnimationActive={false} />
          </BarChart>
        </ResponsiveContainer>
      </div>
    </Card>
  );
}

function UtilChart({ p }: { p: Period }) {
  // Carry each window's level forward through quiet buckets so its line does not drop to
  // nothing, but stop at "now": future buckets stay empty. One line per reported window.
  const others = Object.keys(p.utilization.windows ?? {}).sort();
  const WCOL = [C.util2, C.util3, C.cacheRead];
  const data = useMemo(() => {
    let last: number | null = null;
    const base = Object.values(p.utilization.baseline_at_start);
    if (base.length) last = Math.max(...base);
    const lastW: Record<string, number | null> = {};
    for (const n of others) {
      const b = Object.values(p.utilization.windows[n].baseline_at_start);
      lastW[n] = b.length ? Math.max(...b) : null;
    }
    return p.series.map((b) => {
      if (b.util_last != null) last = b.util_last;
      const row: Record<string, unknown> = { ...b, level: b.future ? null : last != null ? last * 100 : null };
      for (const n of others) {
        const r = b.util_w?.[n];
        if (r?.last != null) lastW[n] = r.last;
        row[`w_${n}`] = b.future || lastW[n] == null ? null : (lastW[n] as number) * 100;
      }
      return row as SeriesBucket & { level: number | null } & Record<string, number | null>;
    });
  }, [p]); // eslint-disable-line react-hooks/exhaustive-deps
  const levels = data.flatMap((d) => [d.level, ...others.map((n) => d[`w_${n}`] as number | null)]).filter((v): v is number => v != null);
  const lo = levels.length ? Math.max(0, Math.floor((Math.min(...levels) - 5) / 5) * 5) : 0;
  const hi = levels.length ? Math.min(100, Math.ceil((Math.max(...levels) + 5) / 5) * 5) : 100;
  const resetLabels = new Set(
    p.utilization.resets_inside.map((r) => data.find((b) => b.t <= r && r < b.t_end)?.label).filter(Boolean),
  );
  const burnedRight = [
    p.utilization.burned != null ? `all models +${fmtPts(p.utilization.burned)}` : null,
    ...others.map((n) => {
      const w = p.utilization.windows[n];
      return w.burned != null ? `${w.label.split(' · ').pop()} +${fmtPts(w.burned)}` : null;
    }),
  ].filter(Boolean).join(' · ');
  return (
    <Card title="Quota used" right={burnedRight ? `${burnedRight} this ${p.span}` : 'no readings'}
      note={`The level Anthropic reports in each utilization header, at the end of each bucket (quantised to 1 point). A per-model window is sent only on that model's replies, so its line starts at the first such reply. The axis is fitted to ${lo}–${hi}% so the climb is visible. A vertical line marks a quota reset inside the period.`}>
      <Legend items={[{ color: C.util, label: '7-day · all models' },
        ...others.map((n, i) => ({ color: WCOL[i % WCOL.length], label: p.utilization.windows[n].label }))]} />
      <div className="h-[200px]">
        <ResponsiveContainer width="100%" height="100%">
          <LineChart data={data} margin={{ top: 8, right: 20, bottom: 0, left: 0 }}>
            <CartesianGrid stroke={C.grid} vertical={false} />
            <XAxis dataKey="label" {...axisProps} interval={p.span === 'day' ? 2 : 0} />
            <YAxis {...axisProps} domain={[lo, hi]} allowDataOverflow tickFormatter={(v) => `${v}%`} width={40} />
            {[...resetLabels].map((l) => <ReferenceLine key={l as string} x={l as string} stroke={C.axis} />)}
            <Tooltip content={<ChartTip rows={[
              { k: 'All models, used at end', v: (b: SeriesBucket) => fmtPct(b.util_last, 0), color: C.util },
              { k: 'All models, burned', v: (b: SeriesBucket) => (b.util_burned == null ? 'no reading' : `+${fmtPts(b.util_burned)}`) },
              ...others.flatMap((n, i) => [
                { k: `${p.utilization.windows[n].label.split(' · ').pop()}, used at end`, v: (b: SeriesBucket) => fmtPct(b.util_w?.[n]?.last ?? null, 0), color: WCOL[i % WCOL.length] },
                { k: `${p.utilization.windows[n].label.split(' · ').pop()}, burned`, v: (b: SeriesBucket) => (b.util_w?.[n]?.burned == null ? 'no reading' : `+${fmtPts(b.util_w[n].burned as number)}`) },
              ]),
              { k: 'Fresh tokens', v: (b: SeriesBucket) => fmtTok(b.fresh) },
            ]} />} />
            {/* Straight segments between bucket-end levels, so each window reads as a trendline.
                (The old stepAfter drew the current bucket as a zero-width vertical tick, and two
                windows' ticks landed on top of each other.) A dot marks every reading-bearing point. */}
            <Line type="linear" name="7-day · all models" dataKey="level" stroke={C.util} strokeWidth={2}
              dot={{ r: 2, fill: C.util, strokeWidth: 0 }} activeDot={{ r: 4 }} connectNulls={false} isAnimationActive={false} />
            {others.map((n, i) => (
              <Line key={n} type="linear" name={p.utilization.windows[n].label} dataKey={`w_${n}`} stroke={WCOL[i % WCOL.length]} strokeWidth={2}
                dot={{ r: 2, fill: WCOL[i % WCOL.length], strokeWidth: 0 }} activeDot={{ r: 4 }} connectNulls={false} isAnimationActive={false} />
            ))}
          </LineChart>
        </ResponsiveContainer>
      </div>
    </Card>
  );
}

function LaneChart({ p }: { p: Period }) {
  const lanes = p.lanes.filter((l) => l.fresh > 0).map((l) => l.lane);
  // Fixed-colour lanes keep their own series; anything else folds into "Other".
  // Stack in FIXED palette order, not by rank: adjacent segments are then the colour pairs the
  // palette validator checked, and a lane never changes position between periods.
  const ORDER = Object.keys(LANE_COLOR);
  const named = ORDER.filter((l) => lanes.includes(l));
  const hasOther = lanes.some((l) => !LANE_COLOR[l]);
  const data = p.series.map((b, i) => {
    const row: Record<string, number | string> = { label: b.label };
    let other = 0;
    for (const [lane, arr] of Object.entries(p.lane_series)) {
      const v = arr[i]?.fresh ?? 0;
      if (LANE_COLOR[lane]) row[lane] = v;
      else other += v;
    }
    row.Other = other;
    return row;
  });
  const keys = [...named, ...(hasOther ? ['Other'] : [])];
  return (
    <Card title={p.span === 'day' ? 'Fresh tokens per hour, by lane' : 'Fresh tokens per day, by lane'}
      note="Lane = the Archon window that sent the request (from its attribution header). Chain = all pipeline task windows together. Tokens only; quota is never apportioned to lanes because the header is account-wide.">
      <Legend items={keys.map((k) => ({ color: laneSwatch(k), label: k }))} />
      <div className="h-[240px]">
        <ResponsiveContainer width="100%" height="100%">
          <BarChart data={data} margin={{ top: 8, right: 20, bottom: 0, left: 0 }} barCategoryGap={p.span === 'day' ? 2 : 8}>
            <defs>
              {[...HATCHED].map((l) => (
                <pattern key={l} id={`lane-hatch-${l}`} width={5} height={5} patternUnits="userSpaceOnUse" patternTransform="rotate(45)">
                  <rect width={5} height={5} fill={HATCH_GAP} />
                  <rect width={3} height={5} fill={laneColor(l)} />
                </pattern>
              ))}
            </defs>
            <CartesianGrid stroke={C.grid} vertical={false} />
            <XAxis dataKey="label" {...axisProps} interval={p.span === 'day' ? 2 : 0} />
            <YAxis {...axisProps} tickFormatter={fmtTok} width={48} />
            <Tooltip cursor={{ fill: '#ffffff08' }} content={({ active, payload, label }: any) => {
              if (!active || !payload?.length) return null;
              const rows = payload.filter((x: any) => x.value > 0).sort((a: any, b: any) => b.value - a.value);
              return (
                <div className="rounded-md border border-subtle bg-surface-2 px-3 py-2 text-xs shadow-lg min-w-[160px]">
                  <div className="font-semibold text-secondary mb-1">{label}</div>
                  {rows.length ? rows.map((x: any) => (
                    <div key={x.dataKey} className="flex justify-between gap-4 text-muted">
                      <span className="inline-flex items-center gap-1.5"><span className="inline-block w-2 h-2 rounded-sm" style={{ background: laneSwatch(x.dataKey) }} />{x.dataKey}</span>
                      <span className="text-primary">{fmtTok(x.value)}</span>
                    </div>
                  )) : <div className="text-faint">no traffic</div>}
                </div>
              );
            }} />
            {keys.map((k, idx) => (
              <Bar key={k} dataKey={k} stackId="l" fill={laneFill(k)} stroke="#16121F" strokeWidth={1}
                radius={idx === keys.length - 1 ? [3, 3, 0, 0] : undefined} isAnimationActive={false} />
            ))}
          </BarChart>
        </ResponsiveContainer>
      </div>
    </Card>
  );
}

function PromptChart({ p }: { p: Period }) {
  return (
    <Card title="Prompt size per request" right={`largest ${fmtTok(p.totals.max_prompt)}`}
      note="Prompt = uncached input + cache reads + cache writes for one request: the context the model read. Median and 90th percentile per bucket.">
      <Legend items={[{ color: C.input, label: 'Median' }, { color: C.cacheWrite, label: '90th percentile' }, { color: C.output, label: 'Largest' }]} />
      <div className="h-[200px]">
        <ResponsiveContainer width="100%" height="100%">
          <LineChart data={p.series} margin={{ top: 8, right: 20, bottom: 0, left: 0 }}>
            <CartesianGrid stroke={C.grid} vertical={false} />
            <XAxis dataKey="label" {...axisProps} interval={p.span === 'day' ? 2 : 0} />
            <YAxis {...axisProps} tickFormatter={fmtTok} width={48} />
            <Tooltip content={<ChartTip rows={[
              { k: 'Median', v: (b: SeriesBucket) => fmtTok(b.prompt_p50), color: C.input },
              { k: '90th pct', v: (b: SeriesBucket) => fmtTok(b.prompt_p90), color: C.cacheWrite },
              { k: 'Largest', v: (b: SeriesBucket) => fmtTok(b.prompt_max), color: C.output },
            ]} />} />
            <Line dataKey="prompt_p50" stroke={C.input} strokeWidth={2} dot={false} connectNulls isAnimationActive={false} />
            <Line dataKey="prompt_p90" stroke={C.cacheWrite} strokeWidth={2} dot={false} connectNulls isAnimationActive={false} />
            <Line dataKey="prompt_max" stroke={C.output} strokeWidth={2} dot={false} connectNulls isAnimationActive={false} />
          </LineChart>
        </ResponsiveContainer>
      </div>
    </Card>
  );
}

function Heatmap({ cells }: { cells: HeatCell[] }) {
  const [hover, setHover] = useState<HeatCell | null>(null);
  const days = useMemo(() => {
    const m = new Map<string, HeatCell[]>();
    for (const c of cells) {
      const k = c.date;
      if (!m.has(k)) m.set(k, []);
      m.get(k)!.push(c);
    }
    return [...m.entries()];
  }, [cells]);
  const max = Math.max(1, ...cells.map((c) => c.fresh));
  // Square-root scale: one hot hour would otherwise push every other cell into the bottom two steps.
  const step = (v: number) => SEQ[Math.min(SEQ.length - 1, Math.floor(Math.sqrt(v / max) * SEQ.length))];
  return (
    <Card title="When the week was busy" right={hover ? `${hover.dow} ${hover.hour}:00 · ${fmtTok(hover.fresh)} fresh · ${hover.requests} req` : 'hover a cell'}
      note="Each cell is one local hour; darker = fewer fresh tokens, brighter = more. Empty cells had no traffic; hatched cells are still in the future.">
      <div className="overflow-x-auto">
        <div className="min-w-[620px]">
          <div className="grid gap-[2px]" style={{ gridTemplateColumns: `44px repeat(24, minmax(0, 1fr))` }}>
            <div />
            {Array.from({ length: 24 }, (_, h) => (
              <div key={h} className="text-[10px] text-faint text-center">{h % 3 === 0 ? (h === 0 ? '12a' : h < 12 ? `${h}a` : h === 12 ? '12p' : `${h - 12}p`) : ''}</div>
            ))}
            {days.map(([date, row]) => {
              const byHour = new Map(row.map((c) => [c.hour, c]));
              return [
                <div key={`${date}-l`} className="text-[11px] text-muted pr-1 leading-[18px]">{row[0].dow} {Number(date.slice(8))}</div>,
                ...Array.from({ length: 24 }, (_, h) => {
                  const c = byHour.get(h);
                  const bg = !c ? 'transparent' : c.future ? undefined : c.fresh > 0 ? step(c.fresh) : '#221A2C';
                  return (
                    <div key={`${date}-${h}`}
                      onMouseEnter={() => c && setHover(c)} onMouseLeave={() => setHover(null)}
                      title={c ? `${c.dow} ${h}:00 — ${fmtTok(c.fresh)} fresh, ${fmtTok(c.output)} output, ${c.requests} requests` : ''}
                      className={`h-[18px] rounded-[3px] ${c?.future ? 'bg-[repeating-linear-gradient(45deg,#221A2C_0_3px,transparent_3px_6px)]' : ''}`}
                      style={{ background: c?.future ? undefined : bg }} />
                  );
                }),
              ];
            })}
          </div>
          <div className="flex items-center gap-1 mt-2 text-[10px] text-faint">
            <span>less</span>
            {SEQ.map((s) => <span key={s} className="inline-block w-4 h-2 rounded-sm" style={{ background: s }} />)}
            <span>more · square-root scale · max {fmtTok(max)}/h</span>
          </div>
        </div>
      </div>
    </Card>
  );
}

// ── Tables ──

function ShareBar({ f, color }: { f: number; color: string }) {
  return (
    <div className="h-1.5 w-full rounded-full bg-surface-2">
      <div className="h-1.5 rounded-full" style={{ width: `${Math.max(0, Math.min(100, f * 100))}%`, background: color }} />
    </div>
  );
}

function BreakdownTable({ title, rows, nameKey, colorOf, note }: {
  title: string;
  rows: (TokenBlock & Record<string, any>)[];
  nameKey: string;
  colorOf?: (name: string) => string;
  note?: ReactNode;
}) {
  const total = rows.reduce((s, r) => s + r.fresh, 0) || 1;
  return (
    <Card title={title} note={note}>
      <div className="overflow-x-auto">
        <table className="w-full text-xs">
          <thead>
            <tr className="text-faint text-left">
              <th className="font-normal py-1 pr-2">Name</th>
              <th className="font-normal py-1 px-2 w-[22%]">Share of fresh</th>
              <th className="font-normal py-1 px-2 text-right">Fresh</th>
              <th className="font-normal py-1 px-2 text-right">Output</th>
              <th className="font-normal py-1 px-2 text-right">Cache reads</th>
              <th className="font-normal py-1 px-2 text-right">Hit</th>
              <th className="font-normal py-1 pl-2 text-right">Requests</th>
            </tr>
          </thead>
          <tbody>
            {rows.filter((r) => r.requests > 0).map((r) => {
              const name = String(r[nameKey]);
              const color = colorOf ? colorOf(name) : C.axis;
              return (
                <tr key={name} className="border-t border-default">
                  <td className="py-1.5 pr-2 text-secondary whitespace-nowrap">
                    {colorOf && <span className="inline-block w-2 h-2 rounded-sm mr-1.5 align-middle" style={{ background: color }} />}{name}
                  </td>
                  <td className="py-1.5 px-2"><ShareBar f={r.fresh / total} color={color} /></td>
                  <td className="py-1.5 px-2 text-right text-primary">{fmtTok(r.fresh)}</td>
                  <td className="py-1.5 px-2 text-right text-primary">{fmtTok(r.output)}</td>
                  <td className="py-1.5 px-2 text-right text-primary">{fmtTok(r.cache_read)}</td>
                  <td className="py-1.5 px-2 text-right text-primary">{fmtPct(r.cache_hit, 1)}</td>
                  <td className="py-1.5 pl-2 text-right text-primary whitespace-nowrap">{fmtInt(r.requests)}{r.errors ? <span className="text-amber-400"> · {r.errors} err</span> : null}</td>
                </tr>
              );
            })}
          </tbody>
        </table>
      </div>
    </Card>
  );
}

function SeriesTable({ p }: { p: Period }) {
  const [open, setOpen] = useState(false);
  return (
    <section className="rounded-lg border border-default bg-surface-1">
      <button onClick={() => setOpen(!open)} className="w-full text-left px-4 py-3 text-sm font-semibold text-secondary flex justify-between">
        <span>Data table ({p.span === 'day' ? 'hourly' : 'daily'})</span>
        <span className="text-xs text-muted">{open ? 'hide' : 'show'}</span>
      </button>
      {open && (
        <div className="overflow-x-auto px-4 pb-4">
          <table className="w-full text-xs">
            <thead>
              <tr className="text-faint text-right">
                <th className="font-normal text-left py-1">{p.span === 'day' ? 'Hour' : 'Day'}</th>
                <th className="font-normal">Requests</th><th className="font-normal">Errors</th>
                <th className="font-normal">Uncached in</th><th className="font-normal">Cache write</th>
                <th className="font-normal">Output</th><th className="font-normal">Thinking</th>
                <th className="font-normal">Cache read</th><th className="font-normal">Hit</th>
                <th className="font-normal">Quota used</th><th className="font-normal">Burned</th>
              </tr>
            </thead>
            <tbody>
              {p.series.map((b) => (
                <tr key={b.i} className={`border-t border-default text-right ${b.future ? 'text-faint' : 'text-primary'}`}>
                  <td className="text-left py-1 text-secondary">{b.label}{b.partial ? ' •' : ''}</td>
                  <td>{fmtInt(b.requests)}</td><td>{b.errors || ''}</td>
                  <td>{fmtTok(b.input)}</td><td>{fmtTok(b.cache_write)}</td>
                  <td>{fmtTok(b.output)}</td><td>{fmtTok(b.thinking)}</td>
                  <td>{fmtTok(b.cache_read)}</td><td>{fmtPct(b.cache_hit, 1)}</td>
                  <td>{fmtPct(b.util_last, 0)}</td><td>{b.util_burned == null ? '' : `+${fmtPts(b.util_burned)}`}</td>
                </tr>
              ))}
            </tbody>
          </table>
          <div className="text-[11px] text-faint mt-2">• = bucket still in progress. A blank quota cell means no request reported the header in that bucket.</div>
        </div>
      )}
    </section>
  );
}

function ErrorsCard({ p }: { p: Period }) {
  return (
    <Card title="Errors" right={p.totals.errors ? `${p.totals.errors} of ${fmtInt(p.totals.requests)} requests` : 'none'}
      note="Error type comes from the reply body. 'not captured' = before the proxy recorded it (2026-11-03). A burst that hits every lane at once is an account-level limit, not one lane's behaviour.">
      {p.errors.length === 0 ? (
        <div className="text-xs text-muted">No failed requests in this period.</div>
      ) : (
        <ul className="divide-y divide-[var(--color-default)] text-xs">
          {p.errors.map((e) => {
            const sameMinute = e.first.slice(0, 16) === e.last.slice(0, 16);
            return (
              <li key={`${e.http_status}-${e.error_type}`} className="py-2">
                <div className="flex items-baseline justify-between gap-3">
                  <span className="text-primary"><span className="font-semibold">{e.http_status}</span> · {e.error_type}</span>
                  <span className="text-primary">{e.count}×</span>
                </div>
                <div className="text-muted mt-0.5">
                  {fmtWhen(e.first)}{sameMinute ? '' : ` → ${fmtWhen(e.last)}`}
                </div>
                <div className="text-faint mt-0.5">Lanes: {e.lanes.join(', ') || '—'}</div>
                {e.sample && e.sample !== 'Error' && <div className="text-faint mt-0.5">“{e.sample}”</div>}
              </li>
            );
          })}
        </ul>
      )}
    </Card>
  );
}

function QuotaHistory({ q }: { q: Quota | undefined }) {
  if (!q || q.status === 'no_proxy_data') return null;
  const data = [...q.weeks].reverse().map((w) => ({
    ...w,
    label: fmtTime(w.start, { month: 'short', day: 'numeric' }),
    pct: Math.round(w.peak_utilization * 100),
  }));
  return (
    <Card title="Quota weeks" right="peak 7-day use per week"
      note="Each bar is one quota week (Sat → Sat) at the highest utilization the header reported. The lighter bar is the current week, still running. A bar labelled limit reached 100%. Tokens in the tooltip are from proxy-captured requests.">
      <div className="h-[200px]">
        <ResponsiveContainer width="100%" height="100%">
          <BarChart data={data} margin={{ top: 16, right: 8, bottom: 0, left: 0 }} barCategoryGap={10}>
            <CartesianGrid stroke={C.grid} vertical={false} />
            <XAxis dataKey="label" {...axisProps} />
            <YAxis {...axisProps} domain={[0, 100]} tickFormatter={(v) => `${v}%`} width={40} />
            <ReferenceLine y={100} stroke={STATUS.critical} strokeOpacity={0.6} />
            <Tooltip cursor={{ fill: '#ffffff08' }} content={({ active, payload }: any) => {
              if (!active || !payload?.length) return null;
              const w = payload[0].payload;
              return (
                <div className="rounded-md border border-subtle bg-surface-2 px-3 py-2 text-xs shadow-lg">
                  <div className="font-semibold text-secondary mb-1">Week of {w.label}{w.is_current ? ' (current)' : ''}</div>
                  <div className="text-muted">Peak use <span className="text-primary">{w.pct}%</span></div>
                  <div className="text-muted">Fresh tokens <span className="text-primary">{fmtTok(w.fresh_tokens)}</span></div>
                  <div className="text-muted">Cache reads <span className="text-primary">{fmtTok(w.cache_read_tokens)}</span></div>
                  <div className="text-muted">Requests <span className="text-primary">{fmtInt(w.requests)}</span></div>
                </div>
              );
            }} />
            <Bar dataKey="pct" radius={[3, 3, 0, 0]} isAnimationActive={false}
              label={{ position: 'top', fill: C.axis, fontSize: 10, formatter: (v: any) => (v >= 100 ? 'limit' : '') }}>
              {data.map((w) => <Cell key={w.reset_at} fill={w.is_current ? SEQ[8] : C.util} />)}
            </Bar>
          </BarChart>
        </ResponsiveContainer>
      </div>
      {(q.window_history ?? []).length > 0 && (
        <div className="mt-4">
          <div className="text-[11px] text-muted uppercase tracking-wide mb-1">Other windows · peak per week (last 120 days)</div>
          <table className="w-full text-xs">
            <thead><tr className="text-faint text-left"><th className="font-normal py-1">Window</th><th className="font-normal">Week of</th><th className="font-normal text-right">Peak</th><th className="font-normal pl-4">Seen on</th></tr></thead>
            <tbody>
              {q.window_history.map((h) => (
                <tr key={`${h.name}-${h.reset_at}`} className="border-t border-default">
                  <td className="py-1 text-secondary">{h.name}{h.is_current ? ' (current)' : ''}</td>
                  <td className="text-muted">{fmtTime(h.start, { month: 'short', day: 'numeric' })}</td>
                  <td className="text-right tabular-nums" style={{ color: h.peak_utilization >= 1 ? STATUS.critical : undefined }}>
                    {fmtPct(h.peak_utilization, 0)}{h.peak_utilization >= 1 ? ' limit' : ''}
                  </td>
                  <td className="pl-4 text-muted">{h.models.map((m) => m.replace('claude-', '')).join(', ')}</td>
                </tr>
              ))}
            </tbody>
          </table>
        </div>
      )}
    </Card>
  );
}

function HeadersCard() {
  const { data } = useHeaderInventory(14);
  if (!data) return null;
  const quota = data.keys.filter((k) => k.key.startsWith('anthropic-ratelimit'));
  const other = data.keys.filter((k) => !k.key.startsWith('anthropic-ratelimit'));
  const chip = (s: string) =>
    s === 'gone' ? 'bg-red-500/15 text-red-300' : s === 'new' ? 'bg-emerald-500/15 text-emerald-300' : 'bg-surface-2 text-muted';
  const row = (k: (typeof data.keys)[number]) => (
    <tr key={k.key} className="border-t border-default">
      <td className="py-1 pr-2 font-mono text-[11px] text-secondary">{k.key.replace('anthropic-ratelimit-unified-', '…unified-')}</td>
      <td className="py-1 px-2"><span className={`px-1.5 py-0.5 rounded text-[10px] ${chip(k.state)}`}>{k.state}</span></td>
      <td className="py-1 pl-2 text-muted whitespace-nowrap">{fmtWhen(k.last_seen)}</td>
    </tr>
  );
  return (
    <Card title="Response headers from Anthropic" right="last 14 days"
      note="What the gateway sees on each reply. 'gone' = not sent for 24 h while traffic continued; 'new' = first seen in the last 2 days. Threshold and retry-after headers appear only when a limit is near or hit.">
      <table className="w-full text-xs">
        <thead><tr className="text-faint text-left"><th className="font-normal py-1">Header</th><th className="font-normal px-2">State</th><th className="font-normal pl-2">Last seen</th></tr></thead>
        <tbody>{quota.map(row)}{other.map(row)}</tbody>
      </table>
    </Card>
  );
}

const fmtMs = (ms: number | null | undefined) =>
  ms == null ? '—' : ms >= 10_000 ? `${(ms / 1000).toFixed(0)} s` : ms >= 1000 ? `${(ms / 1000).toFixed(1)} s` : `${Math.round(ms)} ms`;

function SpeedCard({ p }: { p: Period }) {
  const sp = p.speed;
  const stops = p.mix.filter((m) => m.k === 'stop_reason').sort((a, b) => b.n - a.n);
  const aborted = sp?.models.reduce((a, m) => a + m.client_aborted, 0) ?? 0;
  return (
    <Card title="Speed" right={sp?.timed_requests ? `${fmtInt(sp.timed_requests)} of ${fmtInt(sp.ok_requests)} requests timed` : 'no timed requests'}
      note="Timed by the gateway's own clock, streaming requests only. First byte = from the request leaving until Anthropic's reply starts (queueing plus reading the prompt). Total = until the last byte. Output rate = output tokens ÷ time after the first byte. Timing is recorded from Nov 16, 2026; earlier requests have none.">
      {!sp?.models.length ? (
        <div className="text-xs text-muted">No timed requests in this period.</div>
      ) : (
        <table className="w-full text-xs tabular-nums">
          <thead>
            <tr className="text-faint text-right">
              <th className="font-normal text-left py-1">Model</th><th className="font-normal">Requests</th>
              <th className="font-normal">First byte p50</th><th className="font-normal">p90</th>
              <th className="font-normal">Total p50</th><th className="font-normal">p90</th><th className="font-normal">Longest</th>
              <th className="font-normal">Output rate</th>
            </tr>
          </thead>
          <tbody>
            {sp.models.map((m) => (
              <tr key={m.model} className="border-t border-default text-right text-primary">
                <td className="text-left py-1 text-secondary">{m.model.replace('claude-', '')}</td>
                <td>{fmtInt(m.requests)}</td>
                <td>{fmtMs(m.ttfb_p50_ms)}</td><td>{fmtMs(m.ttfb_p90_ms)}</td>
                <td>{fmtMs(m.duration_p50_ms)}</td><td>{fmtMs(m.duration_p90_ms)}</td><td>{fmtMs(m.duration_max_ms)}</td>
                <td>{m.output_tokens_per_s != null ? `${Math.round(m.output_tokens_per_s)} tok/s` : '—'}</td>
              </tr>
            ))}
          </tbody>
        </table>
      )}
      {stops.length > 0 && (
        <div className="text-xs text-muted mt-3">
          Replies ended by: <span className="text-primary">{stops.map((m) => `${m.v.replace(/_/g, ' ')} ${fmtInt(m.n)}`).join(' · ')}</span>
          {aborted > 0 && <span className="text-amber-400"> · {aborted} cut off by the client</span>}
        </div>
      )}
    </Card>
  );
}

function DataNotes({ p }: { p: Period }) {
  const mix = (k: string) => p.mix.filter((m) => m.k === k).sort((a, b) => b.n - a.n);
  const line = (k: string) => mix(k).map((m) => `${m.v} ${fmtInt(m.n)}`).join(' · ') || '—';
  return (
    <Card title="Data coverage"
      note="Detail fields (thinking, cache TTL split, tier, region) come from the reply's usage object. The proxy records them from 2026-11-03; earlier requests were filled in from Claude Code transcripts by request id. Requests with neither (headless jobs, helper calls) stay blank, never zero.">
      <dl className="grid grid-cols-1 sm:grid-cols-2 gap-x-6 gap-y-2 text-xs">
        <div><dt className="text-faint">Detail coverage</dt><dd className="text-primary">{fmtPct(p.totals.detail_coverage, 0)} of successful requests</dd></div>
        <div><dt className="text-faint">Detail source</dt><dd className="text-primary">{line('usage_source')}</dd></div>
        <div><dt className="text-faint">Service tier</dt><dd className="text-primary">{line('service_tier')}</dd></div>
        <div><dt className="text-faint">Speed</dt><dd className="text-primary">{line('speed')}</dd></div>
        <div><dt className="text-faint">Inference region</dt><dd className="text-primary">{line('inference_geo')}</dd></div>
        <div><dt className="text-faint">Busiest minute</dt><dd className="text-primary">{p.peak_minute ? `${p.peak_minute.requests} requests at ${fmtWhen(p.peak_minute.at)}` : '—'}</dd></div>
        <div><dt className="text-faint">Server tools</dt><dd className="text-primary">
          {p.server_tools.reporting_rows ? `${fmtInt(p.server_tools.web_search)} web searches · ${fmtInt(p.server_tools.web_fetch)} fetches` : 'not reported'}</dd></div>
        <div><dt className="text-faint">Claude Code version</dt><dd className="text-primary">{line('client_version')}</dd></div>
        <div><dt className="text-faint">Effort setting</dt><dd className="text-primary">{line('effort')}</dd></div>
        <div><dt className="text-faint">Time zone</dt><dd className="text-primary">{p.tz}</dd></div>
      </dl>
    </Card>
  );
}

// ── Page ──

export default function UsagePage() {
  const [span, setSpan] = useState<Span>('day');
  const [week, setWeek] = useState<WeekMode>('sun');
  const [anchor, setAnchor] = useState<string | null>(null); // null = "now"
  const { data: p, error, isFetching } = useUsagePeriod(span, anchor, week);
  const { data: q } = useQuota();
  const today = todayLocal();

  const go = (a: string | null) => setAnchor(a && a >= today ? null : a);

  return (
    <div className="space-y-5 max-w-6xl mx-auto">
      <Header title="Usage" />

      <QuotaPanel q={q} />

      {/* One control row for every chart below */}
      <div className="flex flex-wrap items-center gap-3 sticky top-0 z-20 bg-surface-base border-b border-default py-2">
        <Segmented label="Period" value={span} onChange={(v) => setSpan(v)}
          options={[{ value: 'day', label: 'Day' }, { value: 'week', label: 'Week' }]} />
        {span === 'week' && (
          <Segmented label="Week type" value={week} onChange={(v) => setWeek(v)}
            options={[
              { value: 'sun', label: 'Sun–Sat' },
              { value: 'mon', label: 'Mon–Sun' },
              { value: 'quota', label: 'Quota week', title: "Anthropic's 7-day window: Saturday 12:00 UTC to Saturday 12:00 UTC" },
            ]} />
        )}
        <div className="inline-flex items-center gap-1">
          <button aria-label="Previous" onClick={() => p && go(p.prev_anchor)} className="px-2 py-1 rounded border border-default text-secondary hover:bg-surface-2">‹</button>
          <div className="px-2 text-sm text-primary min-w-[220px] text-center">{p?.label ?? '…'}</div>
          <button aria-label="Next" onClick={() => p && go(p.next_anchor)} disabled={!p || p.is_current}
            className="px-2 py-1 rounded border border-default text-secondary hover:bg-surface-2 disabled:opacity-30">›</button>
        </div>
        <input type="date" aria-label="Pick a date" max={today} value={anchor ?? today}
          onChange={(e) => go(e.target.value || null)}
          className="rounded border border-default bg-surface-2 px-2 py-1 text-xs text-secondary [color-scheme:dark]" />
        {anchor && <button onClick={() => setAnchor(null)} className="text-xs text-accent-text hover:underline">{span === 'day' ? 'Today' : 'This week'}</button>}
        <span className="text-[11px] text-faint ml-auto">
          {isFetching ? 'updating…' : p?.is_current ? `live · ${fmtPct(p.elapsed_fraction, 0)} of the ${span} elapsed` : 'complete'}
        </span>
      </div>

      {error && <div className="rounded-lg border border-red-500/40 bg-red-500/10 p-3 text-xs text-red-300">Could not load usage: {String((error as Error).message)}</div>}

      {p && (
        <>
          <PeriodTiles p={p} />
          <TokensChart p={p} />
          <div className="grid grid-cols-1 lg:grid-cols-2 gap-4">
            <UtilChart p={p} />
            <CacheChart p={p} />
          </div>
          <LaneChart p={p} />
          {p.heatmap && <Heatmap cells={p.heatmap} />}
          <div className="grid grid-cols-1 xl:grid-cols-2 gap-4">
            <BreakdownTable title="By lane" rows={p.lanes} nameKey="lane" colorOf={laneSwatch} />
            <BreakdownTable title="By model" rows={p.models} nameKey="model"
              note="Model as named in the request." />
          </div>
          <div className="grid grid-cols-1 lg:grid-cols-2 gap-4">
            <PromptChart p={p} />
            <ErrorsCard p={p} />
          </div>
          <SpeedCard p={p} />
          <BreakdownTable title="By project" rows={p.projects} nameKey="project" />
          <SeriesTable p={p} />
        </>
      )}

      <QuotaHistory q={q} />
      <div className="grid grid-cols-1 lg:grid-cols-2 gap-4 items-start">
        <HeadersCard />
        {p && <DataNotes p={p} />}
      </div>
    </div>
  );
}
