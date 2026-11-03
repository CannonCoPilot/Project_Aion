/**
 * Compact Anthropic quota status for the Dashboard overview.
 *
 * Shows the 7-day window: how much is used, how much of the week has passed, and when it
 * resets. Anthropic stopped reporting the 5-hour window on 2026-10-31 (Ultra tier), so this
 * card no longer shows one; it says so instead of showing a frozen 5h value.
 * Data from proxy-captured Anthropic API headers exclusively (Pulse /usage/v2/quota).
 */

import { Link } from 'react-router-dom';
import { useQuota } from '../../api/usageV2';

function formatDuration(seconds: number): string {
  const d = Math.floor(seconds / 86400);
  const h = Math.floor((seconds % 86400) / 3600);
  const m = Math.floor((seconds % 3600) / 60);
  if (d > 0) return `${d}d ${h}h`;
  if (h > 0) return `${h}h ${m}m`;
  return `${m}m`;
}

export function AnthropicSessionCard() {
  const { data, isLoading } = useQuota();

  if (isLoading) {
    return (
      <div className="rounded-lg border border-default bg-surface-1 p-4">
        <h3 className="text-sm font-semibold text-secondary mb-3">Anthropic Quota</h3>
        <div className="h-16 flex items-center justify-center text-faint text-sm">Loading...</div>
      </div>
    );
  }

  if (!data || data.status === 'no_proxy_data') {
    return (
      <div className="rounded-lg border border-default bg-surface-1 p-4">
        <h3 className="text-sm font-semibold text-secondary mb-3">Anthropic Quota</h3>
        <div className="text-xs text-faint text-center py-4">No proxy data — set ANTHROPIC_BASE_URL</div>
      </div>
    );
  }

  const s = data.seven_day;
  const util = s.utilization != null ? s.utilization * 100 : null;
  const elapsed = s.elapsed_fraction != null ? s.elapsed_fraction * 100 : null;
  const status = data.unified_status ?? 'unknown';
  const statusColor =
    status === 'allowed' ? 'text-emerald-400' : status === 'rejected' ? 'text-red-400' : 'text-amber-400';

  return (
    <div className="rounded-lg border border-default bg-surface-1 p-4">
      <div className="flex items-center justify-between mb-3">
        <Link to="/usage" className="text-sm font-semibold text-secondary hover:text-primary">Anthropic Quota</Link>
        <span className={`text-[10px] font-semibold uppercase ${statusColor}`}>{status.replace(/_/g, ' ')}</span>
      </div>

      {util != null ? (
        <>
          <div className="flex items-center justify-between text-xs mb-1">
            <span className="text-muted">7-day window</span>
            <span className="text-secondary font-mono">{util.toFixed(0)}% used</span>
          </div>
          {/* bar = used, tick = share of the week already elapsed */}
          <div className="relative h-2.5 bg-surface-2 rounded-full">
            <div
              className={`absolute inset-y-0 left-0 rounded-full transition-all duration-700 ${
                util >= 90 ? 'bg-red-500' : util >= 75 ? 'bg-amber-500' : 'bg-emerald-500'
              }`}
              style={{ width: `${Math.min(util, 100)}%` }}
            />
            {elapsed != null && (
              <div className="absolute -top-1 -bottom-1 w-0.5 bg-secondary" style={{ left: `${Math.min(elapsed, 100)}%` }} title="Week elapsed" />
            )}
          </div>
          <div className="flex justify-between text-[10px] text-faint mt-1">
            <span>{elapsed != null ? `${elapsed.toFixed(0)}% of week elapsed` : ''}</span>
            <span>{s.reset_seconds != null ? `Resets in ${formatDuration(s.reset_seconds)}` : ''}</span>
          </div>
        </>
      ) : (
        <div className="text-xs text-faint">Awaiting proxy data...</div>
      )}
    </div>
  );
}
