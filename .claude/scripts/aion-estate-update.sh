#!/bin/bash
# aion-estate-update.sh — move every Archon lane onto a new model, IN PLACE, one lane at a time.
#
# Entry point: `launch-aion.sh --restart update [--dry-run] [--fresh] [--model <id>]`.
# Built 2026-11-16 (Fable 5.2 migration) from the `--restart update` sketch in launch-aion.sh.
#
# WHY NOT kill-server + relaunch (the sketch's plan): every lane restart primitive already exists in
# aion-lane-restart.sh, which waits for idle, refuses a lane with background work, asks the lane to
# save its scratchpad, resumes the CURRENT session id, and verifies the respawn. The only thing it
# could not do was change the model: it re-uses the window's own launch command, model included.
# It now takes --model <id> and rewrites every --model flag in that command. So a migration is that
# primitive per lane, plus the three ESTATE markers the lanes and Nexus read the model from:
#     .claude/context/.aion-resolved-model (+ .window)   the estate's single source of truth
#     tmux GLOBAL env AION_MODEL / AION_RESOLVED_WINDOW   respawned panes inherit it (chain-executor)
#     alfred/.claude/jobs/state/seed-model                what Nexus forks headless tasks onto
# No kill-server, no LaunchAgent bootout, no service window touched.
#
# STEPS
#   0. Detach. A live run started from inside a tmux pane re-launches itself in a new session
#      (setsid) with no TMUX/TMUX_PANE, so restarting the lane that started it cannot kill it.
#   1. Resolve the target: --model, else the head of launch-aion.sh's AION_MODEL_CASCADE.
#   2. PROBE it lean. The id that SERVES must equal the target, or abort: a wrong id does not error
#      anywhere else, it falls back and the estate comes up on the old model looking healthy.
#   3. Publish the estate markers (live runs only).
#   4. Restart each lane via aion-lane-restart.sh <key> --model <target> --yes. A lane already on the
#      target is skipped, so the verb is idempotent. A REFUSED lane (busy, background work) does not
#      stop the run: it is reported, and a re-run picks it up.
#   5. Verify each restarted lane's LIVE --model in ps, and report to the w0 + dev inboxes.
#
# Bash 3.2 (macOS). Never `set -euo pipefail`.

PROJECT_DIR="${CLAUDE_PROJECT_DIR:-/Users/nathanielcannon/Claude/Project_Aion}"
TMUX_BIN="${TMUX_BIN:-/Users/nathanielcannon/bin/tmux}"
SESSION_NAME="${TMUX_SESSION:-aion}"
SCRIPTS="$PROJECT_DIR/.claude/scripts"
LAUNCHER="$SCRIPTS/launch-aion.sh"
LANE_RESTART="$SCRIPTS/aion-lane-restart.sh"
RESOLVED="$PROJECT_DIR/.claude/context/.aion-resolved-model"
SEED_MODEL_FILE="$PROJECT_DIR/alfred/.claude/jobs/state/seed-model"
LOGDIR="$PROJECT_DIR/.claude/logs"
# Order: every other lane first, Jarvis-dev LAST (the lane most likely to have started this run).
LANES="protos urist genie jaques fleming fielding w0 dev"

DRY_RUN=0; FRESH=0; TARGET=""; FORCE=0
while [[ $# -gt 0 ]]; do
    case "$1" in
        --dry-run) DRY_RUN=1; shift ;;
        --fresh)   FRESH=1; shift ;;
        --force)   FORCE=1; shift ;;     # restart lanes even if already on the target
        --model)   TARGET="${2:-}"; shift 2 ;;
        --lanes)   LANES="${2:-$LANES}"; shift 2 ;;
        *) echo "aion-estate-update: unknown argument '$1'" >&2; exit 64 ;;
    esac
done

window_of() {
    case "$1" in
        w0) echo Jarvis ;; protos) echo Protos ;; urist) echo Urist ;; dev) echo Jarvis-dev ;;
        genie) echo Genie ;; jaques) echo Jacques ;; fleming) echo Fleming ;; fielding) echo Fielding ;;
    esac
}

# --- 0. Detach (live runs started inside tmux). ---------------------------------------------
if [[ "$DRY_RUN" -eq 0 && -n "${TMUX_PANE:-}${TMUX:-}" && -z "${AION_ESTATE_DETACHED:-}" ]]; then
    mkdir -p "$LOGDIR"
    LOGFILE="$LOGDIR/aion-estate-update-$(date -u +%Y%m%dT%H%M%SZ).log"
    ARGS=()
    [[ "$FRESH" -eq 1 ]] && ARGS+=(--fresh)
    [[ "$FORCE" -eq 1 ]] && ARGS+=(--force)
    [[ -n "$TARGET" ]] && ARGS+=(--model "$TARGET")
    ARGS+=(--lanes "$LANES")
    env -u TMUX -u TMUX_PANE -u AION_MODEL -u AION_RESOLVED_WINDOW AION_ESTATE_DETACHED=1 \
        /usr/bin/python3 -c '
import os, sys
if os.fork(): sys.exit(0)
os.setsid()
log = os.open(sys.argv[1], os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o644)
nul = os.open(os.devnull, os.O_RDONLY)
os.dup2(nul, 0); os.dup2(log, 1); os.dup2(log, 2)
os.execv("/bin/bash", ["/bin/bash"] + sys.argv[2:])
' "$LOGFILE" "$0" "${ARGS[@]}"
    echo "aion-estate-update: detached (new session, outside tmux). Log: $LOGFILE"
    echo "  Result goes to the w0 and dev inboxes when it finishes."
    exit 0
fi

LOG="$LOGDIR/aion-estate-update.log"
_log() { printf '%s %s\n' "$(date '+%Y-%m-%dT%H:%M:%S%z')" "$*" | tee -a "$LOG"; }
_die() { _log "ABORT: $*"; _report "ABORTED: $*"; exit 1; }
_report() {
    [[ "$DRY_RUN" -eq 1 ]] && return 0
    local body="$1"
    for k in w0 dev; do
        printf '%s\n\nLog: %s\n' "$body" "$LOG" | "$SCRIPTS/aion-inbox.sh" send "$k" --from estate-update \
            --subject "Estate model update: ${SUMMARY_LINE:-see body}" >/dev/null 2>&1
    done
}
live_model() {   # the --model of the claude process under a lane's pane ('' if none)
    local win="$1" pane
    pane="$("$TMUX_BIN" display -p -t "$SESSION_NAME:$win" '#{pane_pid}' 2>/dev/null)"
    [[ -n "$pane" ]] || return 0
    ps -axo pid,ppid,command 2>/dev/null | awk -v p="$pane" '$2==p && $0 ~ /claude/' \
        | grep -oE -- "--model[[:space:]]+[^ ]+" | head -1 | awk '{print $2}' | tr -d "'"
}

_log "==== estate update requested: dry_run=$DRY_RUN fresh=$FRESH force=$FORCE lanes=[$LANES] ===="
_log "CLI: $(claude --version 2>/dev/null | head -1)"

# --- 1. Target. --------------------------------------------------------------------------------
if [[ -z "$TARGET" ]]; then
    eval "$(sed -n '/^AION_MODEL_CASCADE=(/,/^)/p' "$LAUNCHER")"
    TARGET="${AION_MODEL_CASCADE[0]:-}"
fi
[[ -n "$TARGET" ]] || _die "no target model (cascade head unreadable and no --model given)"
_log "target: $TARGET"

# --- 2. Probe. ----------------------------------------------------------------------------------
PD="$(mktemp -d "${TMPDIR:-/tmp}/aion-estate-probe.XXXXXX")" || _die "mktemp failed"
printf '{"mcpServers":{}}' > "$PD/mcp.json"
PROBE="$(cd "$PD" && env -u AION_MODEL timeout "${AION_PROBE_TIMEOUT:-90}" claude -p 'ok' --model "$TARGET" \
        --output-format json --strict-mcp-config --mcp-config "$PD/mcp.json" \
        --dangerously-skip-permissions 2>/dev/null < /dev/null \
    | /usr/bin/python3 -c '
import json, sys
try: d = json.loads(sys.stdin.read())
except Exception: raise SystemExit
for e in (d if isinstance(d, list) else [d]):
    if e.get("type") == "result":
        if e.get("is_error"): print("ERROR", str(e.get("result"))[:200].replace("\n", " ")); raise SystemExit
        for m, u in (e.get("modelUsage") or {}).items(): print(m, u.get("contextWindow", 0)); raise SystemExit
')"
rm -rf "$PD" 2>/dev/null
SERVED="${PROBE%% *}"; WINDOW="${PROBE##* }"
[[ -n "$PROBE" ]] || _die "probe returned nothing for $TARGET (is the CLI new enough?)"
[[ "$SERVED" == "ERROR" ]] && _die "probe error for $TARGET: ${PROBE#ERROR }"
# Compare without the [1m] suffix: the CLI reports bare ids (measured 2026-11-16).
[[ "${SERVED%\[1[mM]\]}" == "${TARGET%\[1[mM]\]}" ]] || _die "probe served '$SERVED', not the target '$TARGET'"
_log "probe: served $SERVED, contextWindow $WINDOW"

# --- 3. Estate markers. ------------------------------------------------------------------------
if [[ "$DRY_RUN" -eq 1 ]]; then
    _log "DRY RUN: would write $RESOLVED=$TARGET (.window=$WINDOW), tmux -g AION_MODEL, $SEED_MODEL_FILE"
else
    printf '%s\n' "$TARGET" > "$RESOLVED"; printf '%s\n' "$WINDOW" > "$RESOLVED.window"
    "$TMUX_BIN" set-environment -g AION_MODEL "$TARGET"
    "$TMUX_BIN" set-environment -g AION_RESOLVED_WINDOW "$WINDOW"
    [[ -d "$(dirname "$SEED_MODEL_FILE")" ]] && printf '%s' "$TARGET" > "$SEED_MODEL_FILE"
    _log "markers: .aion-resolved-model=$(cat "$RESOLVED") window=$(cat "$RESOLVED.window") tmux-g=$("$TMUX_BIN" show-environment -g AION_MODEL 2>/dev/null) seed-model=$(cat "$SEED_MODEL_FILE" 2>/dev/null)"
fi

# --- 4. Lanes. ----------------------------------------------------------------------------------
DONE=""; SKIPPED=""; REFUSED=""; ABSENT=""
for key in $LANES; do
    win="$(window_of "$key")"
    [[ -n "$win" ]] || { _log "unknown lane key '$key' — skipped"; continue; }
    if ! "$TMUX_BIN" list-windows -t "$SESSION_NAME" -F '#{window_name}' 2>/dev/null | grep -qx "$win"; then
        ABSENT="$ABSENT $key"; _log "$key: window $win absent — skipped"; continue
    fi
    cur="$(live_model "$win")"
    if [[ "$FORCE" -eq 0 && "${cur%\[1[mM]\]}" == "${TARGET%\[1[mM]\]}" ]]; then
        SKIPPED="$SKIPPED $key"; _log "$key: already on $cur — skipped"; continue
    fi
    _log "$key ($win): $cur -> $TARGET"
    args=("$key" --model "$TARGET" --yes)
    # Protos is the Nexus fork SEED: its launch command carries no session id, and aion-lane-restart.sh
    # documents `--fresh` as its normal reset (a seed must offer a clean surface to fork from).
    [[ "$FRESH" -eq 1 || "$key" == "protos" ]] && args+=(--fresh)
    [[ "$DRY_RUN" -eq 1 ]] && args+=(--dry-run)
    if /bin/bash "$LANE_RESTART" "${args[@]}" >> "$LOG" 2>&1; then
        DONE="$DONE $key"
    else
        REFUSED="$REFUSED $key"; _log "$key: lane restart REFUSED or FAILED (see aion-lane-restart.log); re-run to retry"
    fi
done

# --- 5. Verify + report. ------------------------------------------------------------------------
BAD=""
if [[ "$DRY_RUN" -eq 0 && -n "$DONE" ]]; then
    sleep 20
    for key in $DONE; do
        m="$(live_model "$(window_of "$key")")"
        if [[ "${m%\[1[mM]\]}" == "${TARGET%\[1[mM]\]}" ]]; then _log "VERIFIED $key: live --model $m"
        else BAD="$BAD $key"; _log "NOT VERIFIED $key: live --model '${m:-none}' (expected $TARGET)"; fi
    done
fi
SUMMARY_LINE="target $TARGET · restarted:${DONE:- none} · already:${SKIPPED:- none} · refused:${REFUSED:- none} · unverified:${BAD:- none}"
_log "SUMMARY: $SUMMARY_LINE${ABSENT:+ · absent:$ABSENT}"
[[ "$DRY_RUN" -eq 1 ]] && { _log "DRY RUN complete — nothing was restarted or written."; exit 0; }
_report "Estate model update finished.
$SUMMARY_LINE${ABSENT:+ · absent:$ABSENT}
CLI $(claude --version 2>/dev/null | head -1); probe served $SERVED (window $WINDOW).
Refused lanes were busy or had background work; re-run \`launch-aion.sh --restart update\` to pick them up."
[[ -z "$REFUSED$BAD" ]] && exit 0 || exit 1
