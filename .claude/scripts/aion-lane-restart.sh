#!/bin/bash
# aion-lane-restart.sh — restart ONE Archon lane's Claude window in place.
#
# WHY THIS EXISTS
# ---------------
# Some Claude Code config is resolved once, at process launch, and cannot be picked up by a
# running session: workspace trust (~/.claude.json hasTrustDialogAccepted), project
# permissions.allow, MCP config, --permission-mode. A /clear does NOT reload THOSE — /clear mints
# a new session inside the SAME process. So "edit settings.json, then /clear" silently changes
# nothing for them, which is exactly how W13 stayed stuck in auto mode on 2026-08-14. The only
# fix is a real process restart of that one lane.
#
# CORRECTION 2026-08-17 — HOOKS ARE NOT IN THAT LIST. Measured, one variable, same edit at
# 21:39:11Z: jaques had just /cleared and its brand-new session fired the newly-registered
# PostToolUse hook 8 SECONDS later; genie kept its running session and still fired nothing after
# a real tool call 5 minutes on. So hook REGISTRATION is read at SESSION start (a /clear is
# enough), and a hook's SCRIPT BODY is re-read at every exec (edits are live with no restart at
# all). Do not send someone here for a hook change — it costs a lane restart for nothing.
#
# Before this script the only path was re-running launch-aion.sh, which is a whole-session
# operation — that is why lane restarts were framed as "it'll bounce the other windows".
# launch-aion.sh --restart covers ONLY docker/service windows (infra, pulse, proxy, dashboard,
# pipeline, styx, watcher, hud, ollama, mlx, litellm) and explicitly leaves Claude windows alone.
#
# THE LANDMINE THIS EXISTS TO AVOID
# ---------------------------------
# Every lane window wraps Claude in a loop that prints "Press Enter to --resume". That looks
# like the restart mechanism, and it is a TRAP: the uuid baked into that loop is the lane's
# SEED uuid, fixed at launch. But /clear MINTS A NEW SESSION, so after any clear the live
# session id has moved on while the loop still names the seed. Pressing Enter therefore resumes
# a stale session — and because the seed transcript still exists on disk, it SUCCEEDS silently
# and restores days-old context instead of erroring. Observed on jaques 2026-08-14: loop said
# 79e6488b (seed, transcript 2 days old), live session was f7389f86.
# So: we always resume the CURRENT session id, resolved from the registry, never the baked one.
#
# HOW IT RESTARTS
# ---------------
# We do NOT rebuild the launch command — duplicating it would drift from launch-aion.sh the
# moment Sir edits either copy (the same duplicated-derivation failure that let the [1m] token
# bug survive for weeks). Instead we read tmux's own `pane_start_command`, which retains the
# window's full original command including every env export and flag, rewrite ONLY the session
# uuid inside it, and respawn the window with that. The launcher stays the single source of
# truth and this script never has to know what flags a lane uses.
#
# Usage:
#   aion-lane-restart.sh <lane> [--dry-run] [--force] [--idle-sec N] [--yes] [--fresh] [--model <id>]
#   lane: jaques|jacques|fleming|genie|dev|w0|protos|urist   (or the tmux window name)
#
# Exit: 0 restarted (or dry-run OK) · 1 refused/failed · 64 usage
# NOTE: bash 3.2 on macOS — no assoc arrays, no readarray. Never `set -euo pipefail` here.

PROJECT_DIR="${CLAUDE_PROJECT_DIR:-/Users/nathanielcannon/Claude/Project_Aion}"
TMUX_BIN="${TMUX_BIN:-/Users/nathanielcannon/bin/tmux}"   # full path: $HOME/bin/tmux breaks under zsh
SESSION_NAME="${TMUX_SESSION:-aion}"
ACTUATE="$PROJECT_DIR/.claude/scripts/jicm-actuate.sh"
LOG="$PROJECT_DIR/.claude/logs/aion-lane-restart.log"

DRY_RUN=0; FORCE=0; ASSUME_YES=0; IDLE_SEC=20; ALLOW_BG_KILL=0; FRESH=0; NEW_MODEL=""
# Overridable so the give-up branch is testable without sitting through the full wait — a guard
# that takes 3 minutes to exercise is a guard that never gets exercised.
IDLE_WAIT_MAX="${AION_RESTART_IDLE_WAIT_MAX:-180}"
LANE=""

_log() { printf '%s %s\n' "$(date '+%Y-%m-%dT%H:%M:%S%z')" "$*" | tee -a "$LOG"; }
_die() { _log "REFUSED: $*"; exit 1; }

while [[ $# -gt 0 ]]; do
    case "$1" in
        --dry-run)  DRY_RUN=1; shift ;;
        --force)    FORCE=1; shift ;;
        --yes|-y)   ASSUME_YES=1; shift ;;
        --idle-sec) IDLE_SEC="${2:-20}"; shift 2 ;;
        # Scoped override for the background-work refusal ONLY. Deliberately NOT folded into
        # --force: --force also disables the idle check, so requiring it here would make every
        # restart of a lane running a trivial poller silently drop an unrelated guard. A guard
        # that can only be bypassed by disabling a second guard is a guard that will collapse.
        --allow-bg-kill) ALLOW_BG_KILL=1; shift ;;
        # ZERO-STATE restart: come back on a BRAND-NEW session instead of resuming the current
        # one. Strips --resume/--session-id rather than rewriting it, so Claude Code starts
        # clean while every LAUNCH-TIME property is restored from the pane's own start command:
        # MCP servers (--mcp-config), permissions (--permission-mode), --add-dir, model, the
        # system prompt. That is the whole point — a /clear mints a new session but REUSES the
        # process, so it can restore none of those; only a respawn can. Built for Protos, whose
        # priority role is a seed: it must reset to the default tool/permission surface, NOT to
        # its last conversation.
        --fresh)    FRESH=1; shift ;;
        # MODEL MIGRATION (2026-11-16): rewrite every `--model '<id>'` in the retained start command.
        # Without this, a restart re-uses the launch-time model forever: the reason a model change
        # needed kill-server + a full relaunch. Used per lane by aion-estate-update.sh.
        --model)    NEW_MODEL="${2:-}"; shift 2 ;;
        -h|--help)  echo "usage: aion-lane-restart.sh <jaques|fleming|genie|dev|w0|protos|urist|fielding> [--dry-run] [--force] [--allow-bg-kill] [--idle-sec N] [--yes]"; exit 0 ;;
        -*)         echo "unknown flag: $1" >&2; exit 64 ;;
        *)          LANE="$1"; shift ;;
    esac
done
[[ -n "$LANE" ]] || { echo "usage: aion-lane-restart.sh <jaques|fleming|genie|dev|w0|protos|urist|fielding> [--dry-run] [--force]" >&2; exit 64; }

# --- lane -> (registry key, tmux window). Jacques is spelled `jaques` everywhere in the
# --- codebase (registry key, uuid file, graph namespace); accept both spellings as input.
case "$LANE" in
    jaques|jacques|Jacques|5) KEY="jaques"; WIN="Jacques" ;;
    fleming|Fleming|6) KEY="fleming"; WIN="Fleming" ;;
    # NUMERIC ALIASES CORRECTED 2026-10-09. These still read 12 and 11 from BEFORE the
    # 2026-09-07 renumber, so `aion-lane-restart.sh 12` resolved to GENIE. With Fielding now
    # at aion:12 that would have respawned Genie's live session on a request for Fielding.
    genie|Genie|4)             KEY="genie";  WIN="Genie" ;;
    dev|Jarvis-dev|3)          KEY="dev";    WIN="Jarvis-dev" ;;
    fielding|Fielding|12)      KEY="fielding"; WIN="Fielding" ;;
    w0|jarvis|Jarvis|0)        KEY="w0";     WIN="Jarvis" ;;
    # protos (aion:1) — the Alfred Pulse-Nexus seed. Its PRIORITY role is to be forked from,
    # so `--fresh` is its normal reset: a seed must offer the default tool/permission surface,
    # never the residue of whatever one-off interactive session last used it.
    protos|Protos|1)           KEY="protos"; WIN="Protos" ;;
    urist|Urist|2)             KEY="urist";  WIN="Urist" ;;
    *) _die "unknown lane '$LANE' (expected jaques|fleming|genie|dev|w0|protos|urist|fielding)" ;;
esac

_log "==== lane-restart requested: lane=$KEY window=$WIN dry_run=$DRY_RUN force=$FORCE ===="

# --- 0. Guard: a lane may never restart ITSELF. This is protocol, enforced in code.
#
# It is not etiquette — self-restart cannot be done safely, for two independent reasons:
#   1. `respawn-window -k` (step 9) kills the process running THIS script, so steps 9-10 never
#      execute. The verification — did the pane pid change, is a process actually alive — is
#      exactly what distinguishes a restart from a silently dead window, and a dead window still
#      appears in `list-windows`. You would be trading a verified operation for an unverified one.
#   2. Nothing survives to report the outcome. A restart that half-failed would go unnoticed by
#      the only party who wanted it.
#
# Protocol: REQUEST -> EXTERNAL EXECUTOR -> VERIFY -> REPORT. A lane asks another lane (or the
# User) to restart it. The invariant is only "restarter != restartee" — no lane is privileged;
# W11:Jarvis-dev is merely the usual executor because it owns this tooling. If W11 needs restarting,
# another lane or the User runs it.
if [[ -n "$TMUX_PANE" ]]; then
    self_win="$("$TMUX_BIN" display -p -t "$TMUX_PANE" '#{window_name}' 2>/dev/null)"
    [[ "$self_win" == "$WIN" ]] && _die "a lane cannot restart itself ($WIN): the respawn would kill this very process before it could verify or report the result. Ask another lane (e.g. W11:Jarvis-dev) or the User to run: aion-lane-restart.sh $LANE"
fi

# --- 1. Window must exist.
"$TMUX_BIN" list-windows -t "$SESSION_NAME" -F '#{window_name}' 2>/dev/null | grep -qx "$WIN" \
    || _die "tmux window '$SESSION_NAME:$WIN' not found"

# --- 2. Refuse while a JICM actuation holds the lane. Both would drive the same pane, and a
# --- respawn mid-cycle would kill Claude between the /clear and the resume nudge — the exact
# --- state that strands a session with no context and no one restoring it.
LOCK="$PROJECT_DIR/.claude/context/jicm/signals/actuating.$KEY"
[[ -f "$LOCK" ]] && _die "JICM actuation in flight for $KEY (lock: $LOCK) — retry after it reaps"

# --- 3. Resolve the CURRENT session id. Registry first (the gate keeps it fresh), then the
# --- uuid file. We deliberately do NOT trust the uuid inside pane_start_command (see header).
REG="$PROJECT_DIR/.claude/context/jicm/registry/$KEY.json"
SID=""
[[ -f "$REG" ]] && SID="$(jq -r '.session_id // empty' "$REG" 2>/dev/null)"
if [[ -z "$SID" ]]; then
    UUID_FILE="$PROJECT_DIR/.claude/context/.current-$KEY-uuid"
    [[ -s "$UUID_FILE" ]] && SID="$(tr -d '[:space:]' < "$UUID_FILE")"
    [[ -n "$SID" ]] && _log "session id from uuid-file fallback (registry had none): $SID"
fi
if [[ -z "$SID" ]]; then
    # PANE fallback — read the session id off the live claude process. Sessions files are named
    # <pid>.json. This is the only source that works for a lane with no registry entry and no
    # uuid breadcrumb, which is exactly Protos's situation (it launches without JARVIS_WINDOW,
    # so no gate ever registered it). Used for the transcript/idle checks, never to pick a
    # resume target: the pane is authoritative about who is running, and nothing is guessed.
    _pane_pid="$("$TMUX_BIN" display -p -t "$SESSION_NAME:$WIN" '#{pane_pid}' 2>/dev/null)"
    for _c in $(pgrep -P "${_pane_pid:-0}" 2>/dev/null); do
        _f="$HOME/.claude/sessions/$_c.json"
        [[ -f "$_f" ]] && SID="$(jq -r '.sessionId // empty' "$_f" 2>/dev/null)" && [[ -n "$SID" ]] && break
    done
    [[ -n "$SID" ]] && _log "session id from PANE fallback (no registry entry, no uuid file): $SID"
fi
# --fresh does not resume anything, so an unresolvable id costs only the transcript-based idle
# check — it must not block the reset. Say so explicitly rather than proceeding quietly.
if [[ -z "$SID" ]]; then
    [[ "$FRESH" -eq 1 ]] \
        && _log "WARNING: no session id for $KEY — proceeding because --fresh resumes nothing, but the transcript idle check cannot run (falling back to the background-work check alone)" \
        || _die "cannot resolve current session id for $KEY — refusing to guess (a wrong resume silently restores stale context)"
fi

# Transcript must exist, or --resume starts an empty session while claiming to resume one.
#
# A SESSION IS NOT WHERE THE REGISTRY SAYS IT IS. Claude Code derives the project dir from the
# cwd it was LAUNCHED with, and the ~/Claude/Jarvis symlink means one workspace encodes to more
# than one dir (see §1 transcript triplication). W0's registry names the canonical
# -Claude-Project-Aion path while its transcript has always lived under -Claude-Jarvis, so a
# search restricted to the registry's dir found nothing and the tool refused to restart a
# perfectly healthy session.
#
# Two defects, both fixed here: the registry dir EXISTING was treated as the dir being RIGHT
# (so no fallback ran), and the fallback itself was dead code — `-maxdepth 1` over
# ~/.claude/projects can never match, because transcripts live one level deeper.
_find_transcript() {
    local sid="$1" hinted="$2" hits best
    # 1. The registry's own dir, when it actually holds the file.
    if [[ -n "$hinted" && -f "$hinted/$sid.jsonl" ]]; then echo "$hinted/$sid.jsonl"; return; fi
    # 2. Every project dir. Copies are hardlinks of equal size, so "largest" does NOT decide it
    #    — an unqualified `head -1` would silently fall back to ALPHABETICAL order and can pick
    #    a legacy-symlink path (trap 15). Decide ties explicitly: newest mtime, then name.
    hits="$(find "$HOME/.claude/projects" -maxdepth 2 -name "$sid.jsonl" 2>/dev/null)"
    [[ -n "$hits" ]] || return
    best="$(printf '%s\n' "$hits" | while IFS= read -r f; do
                [[ -n "$f" ]] && printf '%s\t%s\t%s\n' "$(stat -f %m "$f" 2>/dev/null || echo 0)" "$(wc -c <"$f" 2>/dev/null || echo 0)" "$f"
            done | sort -k1,1nr -k2,2nr -k3,3 | head -1 | cut -f3-)"
    echo "$best"
}
TDIR="$(jq -r '.transcript_path // empty' "$REG" 2>/dev/null | sed 's|/[^/]*$||')"
TRANSCRIPT="$(_find_transcript "$SID" "$TDIR")"
# --fresh resumes nothing, so a missing transcript must not block it. A session that never took a
# turn writes NO transcript file: that is the normal state of the Protos fork seed, and it refused
# the seed's own model change (2026-11-16, Opus 5.5 switch). No transcript = no conversation to
# interrupt, so _idle_for reports it idle; the background-work check below still runs.
if [[ -z "$TRANSCRIPT" ]]; then
    [[ "$FRESH" -eq 1 ]] \
        && _log "WARNING: no transcript for session ${SID:-<none>} — proceeding because --fresh resumes nothing (a session with no transcript has taken no turn)" \
        || _die "no transcript found for session $SID in any project dir — resuming it would start an empty session"
fi
if [[ -n "$TRANSCRIPT" && -n "$TDIR" && "$TRANSCRIPT" != "$TDIR/"* ]]; then
    _log "NOTE: transcript is NOT where the registry says (registry: $TDIR) — using $TRANSCRIPT"
fi
[[ -n "$TRANSCRIPT" ]] && _log "resolved live session: $SID ($(wc -c <"$TRANSCRIPT" | tr -d ' ') bytes)"

# --- 4. Capture the window's real launch command (single source of truth: the launcher wrote it).
START_CMD="$("$TMUX_BIN" display -p -t "$SESSION_NAME:$WIN" '#{pane_start_command}' 2>/dev/null)"
[[ -n "$START_CMD" ]] || _die "tmux retained no pane_start_command for $WIN — cannot reconstruct the launch without duplicating launch-aion.sh"
# tmux wraps the whole thing in literal double quotes; strip the outer pair only.
START_CMD="${START_CMD#\"}"; START_CMD="${START_CMD%\"}"
case "$START_CMD" in *claude*) : ;; *) _die "pane_start_command does not launch claude — wrong window?" ;; esac

# --- 4b. MIGRATE STALE MCP FLAGS. The retained command is a SNAPSHOT of how the pane was first
# --- launched, so it faithfully replays flags that have since changed centrally. Replaying is
# --- normally what we want (no duplication of launch-aion.sh) but it cannot see a flag change.
#
# 2026-08-24: the per-persona mcp.json files were retired in favour of one shared .mcp.json with
# ${VAR:-default} expansion, and --strict-mcp-config was dropped because it replaces EVERY config
# source and was silently costing genie/jaques/urist all 8 claude.ai connectors. A pane launched
# before that change would restart pointing --mcp-config at a DELETED file, and --strict-mcp-config
# would then give the lane ZERO MCP servers — silently, since a missing config is not an error.
# Caught by --dry-run before it hit a live Archon.
_pre_mcp="$START_CMD"
START_CMD="$(printf '%s' "$START_CMD" | sed -E "s#--mcp-config '[^']*/personas/[^']*/mcp\.json'#--mcp-config '$PROJECT_DIR/.mcp.json'#g; s# --strict-mcp-config##g")"
[[ "$START_CMD" != "$_pre_mcp" ]] && _log "migrated stale MCP flags: shared .mcp.json, --strict-mcp-config dropped"
unset _pre_mcp

# GUARD (durable, not migration-specific): never respawn a lane pointed at an --mcp-config that
# does not exist. Claude Code does not treat a missing config as an error — it just starts with
# nothing — so without this check the lane comes up looking healthy and silently toolless.
_mcp_target="$(printf '%s' "$START_CMD" | sed -nE "s/.*--mcp-config '([^']*)'.*/\1/p")"
if [[ -n "$_mcp_target" && ! -f "$_mcp_target" ]]; then
    _die "--mcp-config target does not exist: $_mcp_target
    Respawning would give this lane ZERO MCP servers, silently. Fix the path (or the launcher)
    before restarting; a missing MCP config is not reported as an error by Claude Code."
fi
unset _mcp_target

# --- 5. Rewrite the session id, and normalise --session-id to --resume. A first-ever launch
# --- uses `--session-id <uuid>` (create); replaying that verbatim against an id that now exists
# --- is a different operation than resuming it.
# UNESCAPE BEFORE REUSE — `display -p '#{pane_start_command}'` returns an ESCAPED representation,
# not the literal command. A never-restarted window already reports `\\n` where its launch line
# contained `\n`. Feeding that back into respawn-window bakes the escaped form in as real text, so
# every restart DOUBLES the backslashes: 1 -> 2 -> 4 -> 8. Measured live — Genie and Jacques, each
# restarted twice, carried EIGHT backslashes in ANTHROPIC_CUSTOM_HEADERS, whose `$'...\n...'` is
# supposed to separate three headers and had degenerated into one literal line.
#
# Collapsing each doubled backslash restores the launch line's real semantics and makes the reuse
# IDEMPOTENT — the property it silently lacked. (This corruption is cosmetic-to-harmful depending on
# what the string carries; it was NOT the cause of Genie's 401, which was credential-related. Fixed
# on its own merits, not as a guess at that failure.)
# Collapse REPEATEDLY, not once: a single pass only halves damage that has already compounded
# (8 -> 4), and lanes restarted twice are already at 8. Iterating converges to the launch line's
# original single backslash and is a no-op on a healthy command. Safe here because the only
# backslashes these launch lines carry are the `\n` header separators — bounded so a pathological
# string can never spin.
_collapse_escapes() {
    local s="$1" prev="" i=0
    while [[ "$s" == *'\\'* && "$i" -lt 12 ]]; do
        prev="$s"; s="$(printf '%s' "$s" | sed -E 's/\\\\/\\/g')"
        [[ "$s" == "$prev" ]] && break
        i=$(( i + 1 ))
    done
    printf '%s' "$s"
}
_ESC_BEFORE="$(printf '%s' "$START_CMD" | grep -oE '\\+n' | head -1 | tr -d 'n' | awk '{print length}')"
START_CMD="$(_collapse_escapes "$START_CMD")"
_ESC_AFTER="$(printf '%s' "$START_CMD" | grep -oE '\\+n' | head -1 | tr -d 'n' | awk '{print length}')"
[[ -n "$_ESC_BEFORE" && "${_ESC_BEFORE:-0}" -gt 1 ]] && \
    _log "escape repair: backslash run before 'n' ${_ESC_BEFORE} -> ${_ESC_AFTER:-0} (tmux re-escapes on every reuse; left uncorrected it doubles per restart)"
OLD_IDS="$(printf '%s' "$START_CMD" | grep -oE '(--resume|--session-id)[[:space:]]+[0-9a-fA-F-]{36}' | awk '{print $2}' | sort -u | tr '\n' ' ')"
if [[ "$FRESH" -eq 1 ]]; then
    # STRIP, don't rewrite: no --resume at all, so Claude Code mints a new session and the
    # lane comes up on its default context with the full launch-time surface intact.
    NEW_CMD="$(printf '%s' "$START_CMD" \
        | sed -E "s/--session-id[[:space:]]+[0-9a-fA-F-]{36}[[:space:]]*//g; s/--resume[[:space:]]+[0-9a-fA-F-]{36}[[:space:]]*//g")"
    # Verify the removal actually happened. A silent sed miss would respawn the OLD session
    # while the log claimed a zero-state reset — the exact shape of a laundered failure.
    printf '%s' "$NEW_CMD" | grep -qE -- '(--resume|--session-id)[[:space:]]+[0-9a-fA-F-]{36}' \
        && _die "--fresh: session flag survived the strip — refusing to respawn with an unverified command"
    case "$NEW_CMD" in *claude*) : ;; *) _die "--fresh: rewrite destroyed the claude invocation — refusing" ;; esac
    # PERSONA PROMPT (W3 2026-10-30). A NEW session needs the lane's init prompt, but the retained
    # start command carries it only if the window's LAST launch minted a session: launch-aion.sh
    # omits it on --resume, and a resume restart strips it. So --fresh on a resumed window started
    # a persona-less session (observed: Jacques 2026-10-30, prompt sent by hand). Re-add it from a
    # per-lane table that MIRRORS launch-aion.sh's `local init=` lines; keep the two in step. Lanes
    # whose launch has no init prompt (w0, protos; fielding, whose persona is its cwd CLAUDE.md) get none.
    case "$KEY" in
        dev)                 _INIT_FILE="$PROJECT_DIR/.claude/context/dev-session-instructions.md" ;;
        genie|fleming|urist) _INIT_FILE="$PROJECT_DIR/.claude/personas/$KEY/CLAUDE.md" ;;
        jaques)              _INIT_FILE="$PROJECT_DIR/.claude/personas/jacques/CLAUDE.md" ;;
        *)                   _INIT_FILE="" ;;
    esac
    if [[ -n "$_INIT_FILE" ]] && ! printf '%s' "$NEW_CMD" | grep -q "Please load these files into context: @"; then
        [[ -f "$_INIT_FILE" ]] || _die "--fresh: init file missing: $_INIT_FILE — refusing to start $KEY without its persona"
        case "$NEW_CMD" in *"; while true"*) : ;; *) _die "--fresh: no '; while true' marker to anchor the persona prompt — refusing" ;; esac
        # The prompt is the FIRST claude call's last argument, i.e. just before the exit loop, so the
        # loop's own resume command never carries it (the launcher's `$first $init_arg; while true`).
        _head="${NEW_CMD%%; while true*}"; _tail="${NEW_CMD#"$_head"}"
        _head="${_head%"${_head##*[! ]}"}"
        NEW_CMD="$_head 'Please load these files into context: @$_INIT_FILE'$_tail"
        [[ "$(printf '%s' "$NEW_CMD" | grep -o 'Please load these files into context' | wc -l | tr -d ' ')" == "1" ]] \
            || _die "--fresh: persona prompt did not land exactly once — refusing to respawn with an unverified command"
        _log "FRESH: persona init prompt added (@$_INIT_FILE): the retained start command carried none"
    fi
    _log "FRESH (zero-state): stripped session flags [$OLD_IDS] — lane will start a NEW session on its default context"
else
    NEW_CMD="$(printf '%s' "$START_CMD" \
        | sed -E "s/--session-id[[:space:]]+[0-9a-fA-F-]{36}/--resume $SID/g; s/--resume[[:space:]]+[0-9a-fA-F-]{36}/--resume $SID/g")"
    printf '%s' "$NEW_CMD" | grep -q -- "--resume $SID" || _die "uuid rewrite failed — refusing to respawn with an unverified command"
    _log "uuid rewrite: [$OLD_IDS] -> $SID"
    # A --resume restart must NOT replay the launcher's persona prompt ('Please load these files
    # into context: @...'): the resumed transcript already holds it, and it would land as a fresh
    # USER turn that looks like Sir wrote it (W2:Urist 2026-10-27, point 8). --fresh keeps it.
    if printf '%s' "$NEW_CMD" | grep -q "Please load these files into context: @"; then
        NEW_CMD="$(printf '%s' "$NEW_CMD" | sed -E "s/ '?Please load these files into context: @[^';]*'?//")"
        printf '%s' "$NEW_CMD" | grep -q "Please load these files into context" \
            && _die "persona-prompt strip failed — refusing to respawn with an unverified command"
        _log "persona init prompt stripped (resume restart)"
    fi
    if [[ "$OLD_IDS" != *"$SID"* ]]; then
        _log "NOTE: the window's baked uuid was STALE (the 'Press Enter to --resume' path would have resumed the wrong session)"
    fi
fi

# --- 5b. MODEL rewrite (--model <id>). The same principle as the uuid: rewrite ONE token inside the
# --- launcher's own command, never rebuild it. Every `claude` call in the line is rewritten (W0's
# --- wrapper carries three: the first launch and the resume loop), so a later "Press Enter to
# --- --resume" cannot fall back onto the old model either.
if [[ -n "$NEW_MODEL" ]]; then
    printf '%s' "$NEW_MODEL" | grep -qE '^[A-Za-z0-9._-]+(\[1[mM]\])?$' \
        || _die "--model: '$NEW_MODEL' is not a model id (letters, digits, . _ - and an optional [1m])"
    _n_before="$(printf '%s' "$NEW_CMD" | grep -oE -- "--model[[:space:]]+" | wc -l | tr -d ' ')"
    [[ "$_n_before" -gt 0 ]] \
        || _die "--model: the start command carries no --model flag — the lane would start on settings.json's default, not $NEW_MODEL"
    OLD_MODELS="$(printf '%s' "$NEW_CMD" | grep -oE -- "--model[[:space:]]+('[^']*'|[^' ;]+)" | awk '{print $2}' | tr -d "'" | sort -u | tr '\n' ' ')"
    NEW_CMD="$(printf '%s' "$NEW_CMD" | sed -E "s/--model[[:space:]]+'[^']*'/--model '$NEW_MODEL'/g; s/--model[[:space:]]+[^' ;]+/--model '$NEW_MODEL'/g")"
    # Verify: same number of --model flags, and every one now names the target. A partial rewrite
    # would leave the resume loop on the old model — a lane that silently reverts on its next exit.
    _n_after="$(printf '%s' "$NEW_CMD" | grep -oE -- "--model[[:space:]]+" | wc -l | tr -d ' ')"
    _n_target="$(printf '%s' "$NEW_CMD" | grep -oF -- "--model '$NEW_MODEL'" | wc -l | tr -d ' ')"
    [[ "$_n_after" == "$_n_before" && "$_n_target" == "$_n_before" ]] \
        || _die "--model: rewrite incomplete ($_n_target of $_n_before flags name $NEW_MODEL) — refusing to respawn with an unverified command"
    _log "model rewrite: [$OLD_MODELS] -> $NEW_MODEL ($_n_before --model flag(s))"
fi

# --- 6. Idle check. A respawn is a kill: whatever the lane is mid-turn is lost, and unlike a
# --- threshold clear there is no urgency forcing our hand, so we wait rather than interrupt.
_idle_for() {   # echo seconds since the transcript last grew
    local m now
    # No transcript (only reachable under --fresh, see step 3): nothing to interrupt. The old
    # `echo 0` here read as "busy forever" and would have timed the fresh path out after 180 s.
    [[ -n "$TRANSCRIPT" ]] || { echo 99999; return; }
    m="$(stat -f %m "$TRANSCRIPT" 2>/dev/null)" || { echo 0; return; }
    now="$(date +%s)"; echo $(( now - m ))
}
if [[ "$FORCE" -eq 0 ]]; then
    waited=0
    while :; do
        idle="$(_idle_for)"
        [[ "$idle" -ge "$IDLE_SEC" ]] && { _log "lane idle ${idle}s (>= ${IDLE_SEC}s) — proceeding"; break; }
        [[ "$waited" -ge "$IDLE_WAIT_MAX" ]] && _die "lane still busy after ${IDLE_WAIT_MAX}s (idle ${idle}s) — use --force only if you accept losing the in-flight turn"
        sleep 5; waited=$(( waited + 5 ))
    done
else
    _log "WARNING: --force — skipping the idle check; an in-flight turn will be lost"
fi

# --- 6.5 Background-work check. AN IDLE HEAD IS NOT AN IDLE LANE.
#
# The idle check above reads the TRANSCRIPT, so it only sees the conversation. A lane that
# launched work in the background is idle by that measure while the work runs — and a respawn
# kills the whole pane process tree, taking it with it. Observed 2026-08-14: the 15:27 genie
# restart passed both the idle check and the scratchpad gate, and killed a 55-paper extraction
# at 17 papers. Nothing warned, and the loss surfaced only because Genie mentioned it later.
#
# Losing unfinished work to a convenience restart is not an acceptable degradation, so this
# REFUSES and names the processes rather than reporting success over a silent loss. --force
# still overrides, but now it means "I accept killing these named jobs", not "I didn't know".
_background_work() {   # echo one "pid etime command" line per agent-launched job
    local pane="$1" head
    [[ -n "$pane" ]] || return 0
    # THE WORK IS A GRANDCHILD, NOT A CHILD. The pane's only direct child is the claude head;
    # everything an agent starts hangs off the HEAD. A first version of this checked the pane's
    # direct children, found only claude, filtered it, and reported a confident "nothing to
    # lose" — the same false all-clear it was written to prevent.
    head="$(ps -eo pid,ppid,comm 2>/dev/null | awk -v p="$pane" '$2==p && $3 ~ /claude/ {print $1; exit}')"
    [[ -n "$head" ]] || return 0
    # Claude Code routes EVERY Bash tool call through a shell-snapshot wrapper, so that path is
    # an exact signature for agent-launched work. It is what separates a background job from the
    # MCP servers and language server that are also children of the head — those are started BY
    # the head and are meant to die with it (identical etime), whereas a job is not.
    ps -eo pid,ppid,etime,command 2>/dev/null \
        | awk -v h="$head" '$2==h && /shell-snapshots/ {print}' \
        | cut -c1-160
}
BG_WORK="$(_background_work "$("$TMUX_BIN" display -p -t "$SESSION_NAME:$WIN" '#{pane_pid}' 2>/dev/null)")"
if [[ -n "${BG_WORK//[[:space:]]/}" ]]; then
    _log "background work detected under the pane — a respawn would kill it:"
    printf '%s\n' "$BG_WORK" | while IFS= read -r l; do [[ -n "$l" ]] && _log "    $l"; done
    if [[ "$FORCE" -eq 1 || "$ALLOW_BG_KILL" -eq 1 ]]; then
        _log "WARNING: proceeding and killing the jobs listed above (override: $( [[ "$ALLOW_BG_KILL" -eq 1 ]] && echo --allow-bg-kill || echo --force ))"
    elif [[ "$DRY_RUN" -eq 1 ]]; then
        _log "WOULD REFUSE: background work is running; a live run would stop here"
    else
        _die "refusing: background work is running under this pane (listed above). Let it finish, stop it deliberately, or re-run with --allow-bg-kill to accept killing exactly those jobs (--force also works but additionally disables the idle check)"
    fi
else
    _log "no background work under the pane — nothing to lose beyond the head"
fi

# --- 7. Working-state gate BEFORE the kill.
#
# What actually preserves continuity here is `--resume`: the restarted process re-attaches to the
# same transcript, so the conversation survives in full. That is NOT true of a JICM clear, and the
# distinction matters — do not "improve" this by adding a compression cycle. The checkpoint and
# scratchpad are the FALLBACK, for when the resume itself misbehaves.
#
# `jicm-actuate.sh <key> prepare` is a READ-ONLY ADVISORY gate: it inspects the scratchpad and
# checkpoint and prints "verdict : READY|NOT READY". It writes no checkpoint, and it ALWAYS
# EXITS 0 — the verdict exists only in stdout. An earlier version of this script tested its exit
# status, which meant the guard could never fire for any lane under any condition: it reported
# "preserve" in the log while verifying nothing. Parse the verdict, never the exit code.
# The gate runs in DRY-RUN too. A preview that skips the checks cannot tell you the run would be
# refused — which is the single most useful thing a preview can say.
GATE_FAILED=0; GATE_REQUEST=0
_gate_fail() { [[ "$DRY_RUN" -eq 1 ]] && { GATE_FAILED=1; _log "WOULD REFUSE: $*"; return 0; }; _die "$*"; }

# Resolve the lane's canonical scratchpad from jicm-config (the single source of truth for that
# path — it moved once already). Subshell so its JICM_*/JK_* exports cannot clobber ours.
SCRATCHPAD="$(source "$PROJECT_DIR/.claude/scripts/jicm-config.sh" >/dev/null 2>&1; jicm_key_paths "$KEY" >/dev/null 2>&1; printf '%s' "$JK_SCRATCHPAD")"
[[ -n "$SCRATCHPAD" ]] || SCRATCHPAD="$PROJECT_DIR/.claude/context/.scratchpad.$KEY.md"

_prep_verdict() {   # echo READY / NOT READY / (empty if unparseable)
    local out; out="$("$ACTUATE" "$KEY" prepare 2>&1)"
    printf '%s\n' "$out" >> "$LOG"
    printf '%s' "$out" | grep -E '^[[:space:]]*verdict' | head -1 | sed 's/.*: *//'
}

# Ask the lane to save its own working state, then WAIT for it to actually do so.
# Rationale: a stale scratchpad is not a reason to refuse a restart the lane itself requested —
# it is a reason to ask for a fresh one. The lane is running and can comply; refusing just makes
# a human relay the request. We still never proceed on stale state, so nothing is degraded: the
# wait either ends in a genuinely fresh save or in a refusal.
_request_and_wait_for_save() {
    local before after waited=0 nudged=0 rc
    local poll="${AION_RESTART_SAVE_POLL:-5}" max="${AION_RESTART_SAVE_WAIT:-300}"
    # ABSENT IS NOT ZERO: a missing scratchpad must not read as "mtime 0, therefore any file is
    # newer". Track existence separately so we require a real write either way.
    if [[ -f "$SCRATCHPAD" ]]; then before="$(stat -f %m "$SCRATCHPAD" 2>/dev/null || echo 0)"
    else before=""; _log "save-request: scratchpad does not exist yet ($SCRATCHPAD)"; fi

    while :; do
        # (Re)send the request. nudge rc=3 means the head was busy — that is fine and expected
        # while it works; retry on the next tick rather than giving up.
        if [[ "$nudged" -eq 0 ]]; then
            JICM_NUDGE_TEXT="${AION_RESTART_SAVE_MSG:+$AION_RESTART_SAVE_MSG

}Restart requested for your lane ($KEY). Before it runs, SAVE YOUR WORKING STATE to $SCRATCHPAD now (what you are mid-way through, next step, anything not yet committed). The restart resumes this same session, so the conversation survives — this is the fallback if the resume misbehaves. Reply briefly once saved; the restart fires automatically when the file updates." \
                "$ACTUATE" "$KEY" nudge >>"$LOG" 2>&1; rc=$?
            case "$rc" in
                0) nudged=1; _log "save-request: asked $KEY to update $(basename "$SCRATCHPAD")" ;;
                3) _log "save-request: lane busy, will retry the ask (rc=3)" ;;
                *) _log "save-request: nudge failed rc=$rc — will retry" ;;
            esac
        fi
        if [[ -f "$SCRATCHPAD" ]]; then
            after="$(stat -f %m "$SCRATCHPAD" 2>/dev/null || echo 0)"
            if [[ -z "$before" || "$after" -gt "$before" ]]; then
                _log "save-request: scratchpad updated ($(( $(date +%s) - after ))s ago) — re-checking verdict"
                return 0
            fi
        fi
        [[ "$waited" -ge "$max" ]] && return 1
        sleep "$poll"; waited=$(( waited + poll ))
        # Re-ask once at the halfway mark in case the first injection landed while it was mid-turn.
        [[ "$waited" -ge $(( max / 2 )) ]] && nudged=0
    done
}

# The working-state gate exists to protect CONTINUITY: don't restart a lane whose in-progress
# work isn't written down. A zero-state reset has the opposite intent — it is DISCARDING that
# session deliberately — so asking the lane to save first would be incoherent, and for Protos it
# would preserve exactly the one-off interactive residue the reset exists to remove.
# Skipping it here is NOT a weakened guard: the idle check and the background-work refusal both
# still apply, so unfinished BACKGROUND work still blocks the restart. What is dropped is only
# the demand to persist a conversation the caller has asked to throw away.
if [[ "$FRESH" -eq 1 ]]; then
    _log "working-state gate: SKIPPED (--fresh discards this session by design; idle + background-work guards still enforced)"
elif true; then
    [[ -x "$ACTUATE" ]] || _gate_fail "jicm-actuate.sh not executable at $ACTUATE — cannot check working state"
    _log "working-state gate: jicm-actuate.sh $KEY prepare (advisory; verdict parsed from stdout)"
    PREP_VERDICT="$(_prep_verdict)"
    case "$PREP_VERDICT" in
        READY*) _log "working-state gate: READY" ;;
        *)
            if [[ "$FORCE" -eq 1 ]]; then
                _log "WARNING: working state not READY (${PREP_VERDICT:-unparseable}) — proceeding under --force"
            elif [[ "$DRY_RUN" -eq 1 ]]; then
                GATE_REQUEST=1
                _log "WOULD REQUEST: working state not READY (${PREP_VERDICT:-unparseable}) — a live run would ask $KEY to save its scratchpad and wait up to ${AION_RESTART_SAVE_WAIT:-300}s"
            else
                _log "working state not READY (${PREP_VERDICT:-unparseable}) — asking the lane to save rather than refusing"
                if _request_and_wait_for_save; then
                    PREP_VERDICT="$(_prep_verdict)"
                    case "$PREP_VERDICT" in
                        READY*) _log "working-state gate: READY after save" ;;
                        *) _die "scratchpad was updated but the verdict is still '${PREP_VERDICT:-unparseable}' — not restarting on state the gate still rejects" ;;
                    esac
                    # The nudge made the lane busy. Re-wait for idle or we would kill it mid-write.
                    if [[ "$FORCE" -eq 0 ]]; then
                        rewait=0
                        while [[ "$(_idle_for)" -lt "$IDLE_SEC" ]]; do
                            [[ "$rewait" -ge "$IDLE_WAIT_MAX" ]] && _die "lane busy again after saving and did not settle in ${IDLE_WAIT_MAX}s"
                            sleep 5; rewait=$(( rewait + 5 ))
                        done
                        _log "lane idle again after save — proceeding"
                    fi
                else
                    _die "asked $KEY to save its working state but $(basename "$SCRATCHPAD") did not change within ${AION_RESTART_SAVE_WAIT:-300}s — not restarting on stale state (retry, or --force to accept it)"
                fi
            fi ;;
    esac
fi

# --- 8. Confirm (a restart is destructive to the live process).
if [[ "$DRY_RUN" -eq 0 && "$ASSUME_YES" -eq 0 && -t 0 ]]; then
    echo
    echo "About to restart $SESSION_NAME:$WIN  (lane=$KEY)"
    echo "  resume session : $SID"
    echo "  other windows  : UNTOUCHED"
    printf 'Proceed? [y/N] '
    read -r ans
    case "$ans" in y|Y|yes) : ;; *) _log "aborted by user"; exit 1 ;; esac
fi

if [[ "$DRY_RUN" -eq 1 ]]; then
    if [[ "$GATE_FAILED" -eq 1 ]]; then
        _log "DRY RUN VERDICT: would REFUSE (see WOULD REFUSE above) — no respawn. Command it would otherwise use:"
    elif [[ "$GATE_REQUEST" -eq 1 ]]; then
        _log "DRY RUN VERDICT: would ASK the lane to save, wait for a fresh scratchpad, then proceed (refusing only if it never saves). Command it would use:"
    else
        _log "DRY RUN VERDICT: would proceed."
    fi
    _log "DRY RUN — would respawn $SESSION_NAME:$WIN with:"
    printf '%s\n' "$NEW_CMD" | fold -w 160 | sed 's/^/    /'
    exit 0
fi

# --- 9. Respawn just this window. -k kills the existing process; scoped to one window, so no
# --- other lane is affected (that is the entire point of this script).
OLD_PID="$("$TMUX_BIN" display -p -t "$SESSION_NAME:$WIN" '#{pane_pid}' 2>/dev/null)"

# --- 8b. Hand the MCP-server credentials to the respawned pane.
#
# 🔴 WITHOUT THIS, A RESTART SILENTLY FAILS AT ITS MAIN JOB. The persona mcp.json files hold
#    "${NEO4J_PASSWORD}" / "${ANNAS_SECRET_KEY}" rather than literals (the literals were removed
#    from a PUBLIC repo). Claude Code expands those from the LAUNCHING PROCESS's environment.
#    respawn-window builds the new pane from the tmux SERVER's environment, and this server was
#    started long before those exports existed — measured 2026-08-24: NEO4J_PASSWORD,
#    NEO4J_USER, NEO4J_URI and ANNAS_SECRET_KEY were all ABSENT from both `show-environment -t`
#    and `-g`. So every lane restarted by this script came back with graphiti returning
#    Neo.ClientError.Security.Unauthorized and annas-archive silently supplying nothing.
#
# ⚠️ VIA `-e`, NEVER an inline `export` in $NEW_CMD. An inline export is recorded permanently in
#    `pane_start_command`, where `tmux list-windows -F '#{pane_start_command}'` prints it on
#    demand — and THIS SCRIPT REUSES pane_start_command, so the secret would be copied forward
#    into every future restart. Same rule as the Alfred executors.
_RESPAWN_ENV=()
_cred_for_restart() { bash "$PROJECT_DIR/.claude/scripts/get-credential.sh" "$1" --or-empty 2>/dev/null; }
_r_neo4j_pw="$(_cred_for_restart .database.neo4j.password)"
if [ -n "$_r_neo4j_pw" ]; then
    _RESPAWN_ENV+=(-e "NEO4J_PASSWORD=${_r_neo4j_pw}")
    _RESPAWN_ENV+=(-e "NEO4J_USER=$(_cred_for_restart .database.neo4j.user)")
    _RESPAWN_ENV+=(-e "NEO4J_URI=bolt://localhost:7687")
else
    _log "WARNING: NEO4J_PASSWORD unresolved — graphiti MCP will fail auth in $WIN after restart"
fi
_r_annas="$(_cred_for_restart .annas_archive.secret_key)"
if [ -n "$_r_annas" ]; then
    _RESPAWN_ENV+=(-e "ANNAS_SECRET_KEY=${_r_annas}")
else
    _log "WARNING: ANNAS_SECRET_KEY unresolved — annas-archive MCP will supply nothing in $WIN"
fi
unset _r_neo4j_pw _r_annas

_log "respawning $SESSION_NAME:$WIN (old pane pid $OLD_PID, ${#_RESPAWN_ENV[@]} env args)"
if ! "$TMUX_BIN" respawn-window -k -t "$SESSION_NAME:$WIN" \
        ${_RESPAWN_ENV[@]+"${_RESPAWN_ENV[@]}"} "$NEW_CMD" 2>>"$LOG"; then
    _die "tmux respawn-window FAILED — window may be dead; inspect '$SESSION_NAME:$WIN' by hand"
fi

# --- 10. Verify. A restart that silently produced a dead pane is worse than no restart, because
# --- the lane looks present in the window list while running nothing.
sleep 6
NEW_PID="$("$TMUX_BIN" display -p -t "$SESSION_NAME:$WIN" '#{pane_pid}' 2>/dev/null)"
[[ -n "$NEW_PID" && "$NEW_PID" != "$OLD_PID" ]] || _die "pane pid did not change ($OLD_PID -> $NEW_PID) — respawn did not take"
if pgrep -P "$NEW_PID" >/dev/null 2>&1 || ps -p "$NEW_PID" >/dev/null 2>&1; then
    # Report what was actually DONE, not what the non-fresh path would have done. Under --fresh
    # nothing is resumed — $SID is only the OUTGOING session — and saying "resuming <sid>" would
    # be a false success message: the next reader would hunt for continuity that was discarded
    # on purpose.
    if [[ "$FRESH" -eq 1 ]]; then
        _log "OK: $WIN respawned (pane pid $OLD_PID -> $NEW_PID), ZERO-STATE — started a NEW session (discarded $SID)"
        SESSION_LINE="session        : NEW (zero-state; discarded ${SID:-<none>})"
    else
        _log "OK: $WIN respawned (pane pid $OLD_PID -> $NEW_PID), resuming $SID"
        SESSION_LINE="resumed session: $SID"
    fi
else
    _die "no live process under the new pane pid $NEW_PID"
fi

cat <<EOF

✅ Restarted $SESSION_NAME:$WIN
   lane           : $KEY
   $SESSION_LINE
   pane pid       : $OLD_PID -> $NEW_PID
   other windows  : untouched

   Launch-time config (workspace trust, permissions.allow, hooks, MCP) is now reloaded.
   Give it ~10s to finish loading, then verify in that lane.
   Log: $LOG
EOF
