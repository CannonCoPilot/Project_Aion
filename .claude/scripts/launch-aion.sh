#!/bin/bash
# Launch Aion (Jarvis + Alfred unified Archon session) in a tmux session for autonomous control
# This enables auto-command execution via tmux send-keys
#
# Window layout — the ONE authoritative source is window_target_index() below.
# Do NOT restate indices here. This header carried a legacy ASCII sketch that named
# Watcher 1, Ennoia 2, Virgil 3, Commands 4 and Jarvis-dev 5; every one of those was
# wrong, and a stale index in a live instruction is how `restart watcher` once sent
# keys into aion:1, which is Protos, a live lane. Describe ROLES here, read indices
# from the map.
#
# Watcher:    JICM context monitoring + actuation (the launchd daemon; W9 is its console)
# Ennoia:     Session orchestration, intent-driven wake-up
# Virgil:     Task tracking, agent monitoring, file changes
# Commands:   Signal file → command injection via send-keys
# Jarvis-dev: Second Claude session for dev testing (--dev mode only)
# HUD:        Read-only dashboard over watcher state; folded into the Watcher window
#             on 2026-08-20, so its mapped index is currently unoccupied
#
# Modes:
#   (default)    Full Aion with session persistence (W0-W4, resume by UUID)
#   --dev        Add W7 Jarvis-dev test driver
#   --fresh      Full Aion but new session (archive old, start clean)
#   --lite       Isolated one-off session (W0+Watcher only, no persistence,
#                separate tmux session 'lite', minimal CLAUDE.md ~340 tokens,
#                JSONL cleaned on exit — for ad hoc tasks and small projects)
#
# iTerm2 Integration:
#   Use --iterm2 flag to attach with tmux -CC for native iTerm2 tabs
#   This makes tmux windows appear as standard iTerm2 tabs/windows
#
# Updated: 2026-07-25 — v3.4: default model Claude Opus 5 @ 1M via the `[1m]` suffix, unified across
#          W0 (Jarvis) + W1 (Protos/Alfred seed) + W3 (Jarvis-dev) via AION_MODEL;
#          Jarvis-dev cross-codebase --add-dir (Projects, GitRepos); refreshed awareness doc

TMUX_BIN="${TMUX_BIN:-$HOME/bin/tmux}"
SESSION_NAME="${TMUX_SESSION:-aion}"
PROJECT_DIR="${CLAUDE_PROJECT_DIR:-$HOME/Claude/Project_Aion}"
ALFRED_DIR="$PROJECT_DIR/alfred"
# Unified model for W0 (Jarvis Master Archon), the Protos/Alfred fork seed, and
# the executor seeds in chain-executor.sh / host-executor-bridge.sh. These MUST
# stay on the same model: executor tasks fork from W0's warm session to inherit
# its prefix cache, and a model mismatch invalidates that shared cache. Exported
# so an explicit `AION_MODEL=… ./launch-aion.sh` override propagates to children.
#
# THE `[1m]` SUFFIX IS LOAD-BEARING — DO NOT DROP IT.
# (Written for Opus 5 and older; Opus 5.5 and 5.6 ARE 1M-native, see the cascade notes.)
# For those models 1M is an opt-in beta window selected by the model
# ID suffix (`claude-opus-5[1m]`); a bare `claude-opus-5` gets the 200K default.
# The CLI strips the suffix case-insensitively (/\[1m\]$/i) once it has used it to
# pick the window, so the suffix never reaches the API as part of the model name.
# NOTE an explicit --model on the command line OVERRIDES `"model": "opus[1m]"` in
# ~/.claude/settings.json, so the setting cannot rescue a launcher that omits it.
#
# HISTORY (2026-08-01): the suffix was lost in the Opus 4.7 -> Opus 5 migration
# (the retired line read `--model 'claude-opus-4-7[1M]'`) and every launched lane
# silently ran at 200K. It was not a small regression — it broke JICM outright:
#   * jicm-gate.sh maps *opus-5* -> WINDOW=1000000, so JICM's accounting assumed a
#     1M window while the real session held 200K.
#   * JICM's hard threshold therefore sat ABOVE the entire real context window and
#     was mathematically unreachable — JICM could never fire a single cycle.
#   * Native autocompact won every race by default, and because it fires the
#     PreCompact path rather than the actuator, every checkpoint was produced by
#     the legacy unguarded qwen3:8b summariser instead of stage 3's grounded digest.
#   * With the old PCT_OVERRIDE=50 the compactor triggered at 50% of 200K = 100K,
#     which is what made autocompact feel early and relentless.
# One dropped suffix; four downstream symptoms that each looked like its own bug.
# ── MODEL FALLBACK CASCADE (2026-09-04) ─────────────────────────────────────
# Ordered best-first. Every OPUS/SONNET entry but the 5.6 head keeps the [1m] suffix for the reason above.
# Fable 5.2 is NOT in the cascade (removed 2026-11-17, Sir: "make Opus the cascade head").
# Fable replies carry a SECOND weekly quota (header family 7d_oi) that the all-model 7d does
# not show. On 2026-11-16 the estate took it from 0% to 60% in about four hours on Fable,
# and Sir moved every lane except Fleming back to Opus 5.5. A Fable entry anywhere in this
# list would be a fallback that silently spends that quota, so it is gone, not just demoted.
# To run one lane on Fable: aion-lane-restart.sh <key> --model claude-fable-5-2 --yes.
# The cold launcher has no per-lane model, so a full relaunch puts Fleming on Opus as well.
# If Fable ever returns, its id goes in BARE (no [1m]); the notes below say why.
AION_MODEL_CASCADE=(
    # (Retired head, kept for the record.) Fable 5.2 (2026-11-16). The ONE entry WITHOUT the [1m] suffix, on purpose.
    # Requires Claude Code >= 2.1.321 (changelog: "Added Claude Fable 5.2 (`claude-fable-5-2`) ...
    # 1M context"). Measured with 2.1.325 through the :9800 proxy: asking for
    # `claude-fable-5-2[1m]` OR the bare id is served AND REPORTED as bare `claude-fable-5-2`
    # (result.modelUsage key), contextWindow 1000000, maxOutputTokens 128000. So the suffix is
    # stripped before the report, and keeping it here would make served != primary on EVERY
    # launch -> a permanent "CASCADE FELL BACK" warning that nobody would read. The bare id is
    # correct: Fable's 1M is NATIVE, and jicm-gate.sh exempts *fable-5* from the suffix audit.
    # On a CLI older than 2.1.321 this id is unknown and the cascade falls back to Opus 5.5 loudly.
    # "claude-fable-5-2"   <- removed 2026-11-17; see the block above the array.
    # Opus 5.5 (2026-09-24). Its 1M window is NATIVE — the migration guide is explicit:
    # "No context-window beta header is needed. The 1M token context window is the default,
    # and a header sent for older models has no effect." The [1m] suffix is therefore
    # REDUNDANT here, not wrong: the CLI strips it (/\[1m\]$/i) after using it to pick a
    # window, so it never reaches the API. It is kept anyway for two reasons — the cascade's
    # invariant is that EVERY entry carries it, and jicm-gate.sh's suffix audit clamps a
    # 1M-family id WITHOUT the suffix down to 200K. The gate now knows 5.5 is 1M-native, so
    # either spelling is safe; this one needs no special case anywhere.
    # Opus 5.6 (head since 2026-12-21, Sir). BARE on purpose: the probe serves and reports
    # `claude-opus-5-6` with contextWindow 1000000, and the CLI reports the id without
    # the suffix (seen on 5.5), so a suffixed head would print a false "CASCADE FELL BACK". A new bare 1M model ALSO
    # needs an arm in BOTH case maps of .claude/hooks/jicm-gate.sh, or JICM clamps it to 200K.
    "claude-opus-5-6"
    "claude-opus-5-5[1m]"
    "claude-opus-5[1m]"
    "claude-opus-4-8[1m]"
    "claude-opus-4-6[1m]"
    "claude-sonnet-5[1m]"
)
# Effort for every Archon lane. Was --effort low on W0 and W3 and UNSET elsewhere,
# so lanes silently ran at three different efforts. One knob now.
export AION_EFFORT="${AION_EFFORT:-high}"

# Native autocompact window for every lane, in tokens (Sir, 2026-12-21: 900k). Passed as
# `--autocompact`, the launch-time form of /autocompact, so typing /autocompact in a lane still works.
# 🔴 NEVER COMBINE WITH CLAUDE_AUTOCOMPACT_PCT_OVERRIDE. Measured on CLI 2.1.354: the percentage is
# applied ON TOP of this window, so the old 80 would have compacted a "900k" lane near 704K. It is
# therefore unset here (a cold launch hands this environment to the tmux server) and removed from
# the tmux global environment below (a running server hands that to every new window).
export AION_AUTOCOMPACT="${AION_AUTOCOMPACT:-900000}"
unset CLAUDE_AUTOCOMPACT_PCT_OVERRIDE

# Resolved artifact: the SINGLE source of truth for what model the estate is on.
# Consumers must prefer this file over $AION_MODEL, because the env var has two
# independent staleness paths — a cron-invoked executor with AION_MODEL unset falls back
# to its own hardcoded literal, and the tmux GLOBAL environment is captured once at server
# start and handed unchanged to windows created by LATER launcher runs.
AION_RESOLVED_MODEL_FILE="$PROJECT_DIR/.claude/context/.aion-resolved-model"

# Resolve the cascade with ONE probe and adopt whichever model actually served.
#
# WHY A PROBE AND NOT --fallback-model ON THE LANES: `--fallback-model` is documented
# "(only works with --print)". Every Archon lane is INTERACTIVE, so the flag cannot carry
# the cascade for them. It works perfectly inside a one-shot -p probe, which is exactly
# what this is: one `claude -p` resolves the whole chain and reports the winner.
#
# 🔴 THE PROBE MUST RUN LEAN OR IT HANGS. Measured 2026-09-03: run from PROJECT_DIR it
# produced ZERO bytes in 120s, because a probe started in-tree boots the full estate —
# 6 MCP servers and ~39 hooks. Run from a neutral cwd with --strict-mcp-config and an empty
# server set it returns in 2-5s. `< /dev/null` is required too, or stdin blocks for 3s.
#
# The served model is read from result.modelUsage, which is KEYED BY the model that actually
# answered, and carries the REAL contextWindow. We record that window as well, so JICM can
# read a measured number instead of inferring one from the model name.
resolve_aion_model() {
    # An explicit operator pin always wins; never spend a probe overriding a human.
    if [[ -n "${AION_MODEL:-}" ]]; then
        echo "  Model pinned by environment: $AION_MODEL" >&2
        printf '%s\n' "$AION_MODEL" ; return 0
    fi
    if [[ "${AION_SKIP_MODEL_PROBE:-0}" == "1" ]]; then
        printf '%s\n' "${AION_MODEL_CASCADE[0]}" ; return 0
    fi

    local primary="${AION_MODEL_CASCADE[0]}"
    local rest fallbacks probe_dir out served window
    rest=("${AION_MODEL_CASCADE[@]:1}")
    fallbacks=$(IFS=,; echo "${rest[*]}")

    probe_dir="$(mktemp -d "${TMPDIR:-/tmp}/aion-probe.XXXXXX")" || {
        printf '%s\n' "$primary"; return 0; }
    printf '{"mcpServers":{}}' > "$probe_dir/mcp.json"

    out="$(cd "$probe_dir" && timeout "${AION_PROBE_TIMEOUT:-90}" claude -p 'ok' \
            --model "$primary" --fallback-model "$fallbacks" \
            --output-format json --strict-mcp-config --mcp-config "$probe_dir/mcp.json" \
            --dangerously-skip-permissions 2>/dev/null < /dev/null)"

    served="$(printf '%s' "$out" | python3 -c '
import json,sys
try: d=json.load(sys.stdin)
except Exception: raise SystemExit
for e in (d if isinstance(d,list) else [d]):
    if e.get("type")=="result":
        mu=e.get("modelUsage") or {}
        for m,u in mu.items():
            print(m, u.get("contextWindow",0)); raise SystemExit
' 2>/dev/null)"

    rm -rf "$probe_dir" 2>/dev/null
    window="${served##* }"; served="${served%% *}"

    if [[ -z "$served" ]]; then
        # NO SILENT DEGRADATION: an unresolvable probe is not a licence to pretend the
        # primary is healthy. Say so, name the fallbacks that were offered, and proceed on
        # the primary so a launch is never blocked by a diagnostic.
        echo "  ⚠️  MODEL PROBE FAILED (no result payload). Cascade offered: $primary,$fallbacks" >&2
        echo "     Launching on the PRIMARY unverified. If lanes 529 immediately, the cascade did not run." >&2
        printf '%s\n' "$primary"; return 0
    fi
    if [[ "$served" != "$primary" ]]; then
        echo "  ⚠️  CASCADE FELL BACK: $primary unavailable → serving $served" >&2
    fi
    # Print BOTH values. Assigning AION_RESOLVED_WINDOW here would be discarded: this
    # function is called inside $( ), which runs it in a SUBSHELL, so any variable it sets
    # dies with that subshell. The window has to travel out through stdout like the model.
    printf '%s %s\n' "$served" "${window:-0}"
}

# Every early-return path above prints only a model, so default the window to 0 when the
# second field is absent — 0 means "unmeasured", and consumers fall back to the name-based map.
_aion_resolved="$(resolve_aion_model)"
AION_MODEL="${_aion_resolved%% *}"
AION_RESOLVED_WINDOW="${_aion_resolved##* }"
[[ "$AION_RESOLVED_WINDOW" == "$AION_MODEL" ]] && AION_RESOLVED_WINDOW=0
export AION_MODEL AION_RESOLVED_WINDOW
unset _aion_resolved

# Publish the resolved model so cron-invoked executors and status tooling read a FACT rather
# than each falling back to its own hardcoded literal. Written before any lane starts.
mkdir -p "$(dirname "$AION_RESOLVED_MODEL_FILE")" 2>/dev/null
printf '%s\n' "$AION_MODEL" > "$AION_RESOLVED_MODEL_FILE" 2>/dev/null
printf '%s\n' "$AION_RESOLVED_WINDOW" > "${AION_RESOLVED_MODEL_FILE}.window" 2>/dev/null

# 🔴 REFRESH THE TMUX GLOBAL ENVIRONMENT. Without this the cascade silently reverts.
# tmux captures its global environment ONCE, when the server starts, and hands that snapshot
# to every window created afterwards — including windows created by a LATER launcher run that
# resolved a DIFFERENT model. Measured 2026-09-03: `tmux show-environment -g` still read
# AION_MODEL=claude-opus-5[1m] from an earlier server start.
#
# The damage is not cosmetic. chain-executor.sh and host-executor-bridge.sh run INSIDE tmux
# windows and read AION_MODEL to decide what to write into alfred/.claude/jobs/state/seed-model,
# which pipeline-watcher.py then forks every task onto. A stale value there points forked tasks
# at a different model than the seed they fork FROM, which invalidates the shared prefix cache —
# the exact condition observed live on Protos (running Sonnet 5 while seed-model claimed Opus 5).
if [ -n "${TMUX_BIN:-}" ] && "$TMUX_BIN" has-session -t "$SESSION_NAME" 2>/dev/null; then
    "$TMUX_BIN" set-environment -g AION_MODEL   "$AION_MODEL"   2>/dev/null || true
    "$TMUX_BIN" set-environment -g AION_EFFORT  "$AION_EFFORT"  2>/dev/null || true
    "$TMUX_BIN" set-environment -g AION_AUTOCOMPACT "$AION_AUTOCOMPACT" 2>/dev/null || true
    "$TMUX_BIN" set-environment -gu CLAUDE_AUTOCOMPACT_PCT_OVERRIDE 2>/dev/null || true
fi

# ── Window Index Map ──────────────────────────────────────────────────
# Permanent window ordering. Core sessions first, infrastructure second,
# aion subsystems third. Chain windows (from Alfred fork-resume) stack
# at the end automatically since they get the next available index.
#
# RENUMBERED 2026-12-17 (migration table at the bottom of this block). Every lane but
# Jarvis moved. Conversational Archon lanes now occupy 0-7 contiguously, the chain seed
# sits at 8, and service windows run 9-13.
#
#   0: Jarvis       — Master Archon
#   1: Alfred       — Operations Archon (cwd ~/Claude/Alfred-Dev) — PERSISTENT lane
#   2: Genie        — Research Archon (cwd Projects/WVU)
#   3: Jacques      — Contract Archon (cwd Projects/SnorkelTasks)
#   4: Fleming      — Contract Archon (cwd Projects/micro1)
#   5: Urist        — Dwarf Fortress Archon (cwd Projects/DwarfCron)
#   6: Fielding     — Literary/Theological Archon (cwd .claude/personas/fielding)
#   7: Jarvis-dev   — Dev test driver (when invoked)
#   8: Protos       — Alfred chain SEED (fork cache) — ALWAYS FRESH, no persistence
#   9: Watcher      — JICM context monitor (HUD lives INSIDE this window)
#  10: Ollama       — Local model monitor
#  11: MLX-Embed    — Embedding server
#  12: LiteLLM      — Model proxy
#  13: Lit-Miner    — WVU litmine dashboard (:8810). SLOT RESERVED, NOT AUTO-LAUNCHED;
#                     W2:Genie starts it (Sir, 2026-12-17).
#  14+: chain-*     — Alfred fork-resume task windows (auto-stacked)
#
# STYX NO LONGER HAS A WINDOW (2026-12-17). The host-executor bridge daemon runs as the
# launchd agent com.aion.styx: it survives a kill-server, restarts itself on crash, and
# only ever talks to tmux as a CLIENT, so a pane bought it nothing.
#
# NOTE: chain windows start at 14 and `_next_chain_index()` in
# alfred/.claude/jobs/lib/host-executor-bridge.sh hardcodes that floor. No Archon may
# be placed at 14 or above without moving that floor in lockstep — a chain fork landing
# on an Archon's pane injects an Alfred task into a live session. This is not
# hypothetical: during the Genie install a stale Styx daemon forked chain-31bcc85d
# straight onto window 12.
# THE 12/13 BUFFER IS GONE as of 2026-12-17, and that is a deliberate trade, not an
# oversight: 13 now holds Lit-Miner. The buffer's PURPOSE survives — the thing adjacent
# to the chain floor is a restartable dashboard, not a live Archon, so a stray
# off-by-one costs a web server instead of Fleming's session.
#
# MIGRATION TABLE (old -> new). Anything quoting an old index is stale:
#   Genie        4 -> 2     Fielding    12 -> 6     Watcher    7 ->  9
#   Jacques      5 -> 3     Jarvis-dev   3 -> 7     LiteLLM    9 -> 12
#   Fleming      6 -> 4     Protos    (new window)  Lit-Miner  - -> 13
#   Urist        2 -> 5     Alfred   = old Protos window at 1, RENAMED + made persistent
#   UNCHANGED: Jarvis 0, Ollama 10, MLX-Embed 11, chains 14+
#   RETIRED 2026-12-17: Styx (8) -> launchd agent com.aion.styx, no window
#   RETIRED 2026-09-07: Ennoia (6), Virgil (7), Commands (9)
#
# PREVIOUS RENUMBER, 2026-09-07 (kept for anyone reading an older comment):
#   Jarvis-dev  11 -> 3     Watcher      8 -> 7     LiteLLM    3 ->  9
#   Genie       12 -> 4     Styx        10 -> 8     Ollama     4 -> 10
#   Jacques     13 -> 5     Fleming      - -> 6     MLX-Embed  5 -> 11

# EVERY index here is PAIRED WITH jicm-config.sh jicm_default_target() and with the
# per-key targets in jicm-actuate.sh. Edit all three or none — a lane whose pane address
# disagrees with its actuation target gets its /clear sent into another Archon's session.
window_target_index() {
    case "$1" in
        Jarvis)     echo 0 ;;
        # Alfred (aion:1) — Operations Archon. This window was NAMED Protos until 2026-12-17; it
        # kept its index and changed identity: it is now a PERSISTENT lane with its own resumable
        # session, memory namespace and standing work. The always-fresh chain SEED took the name
        # Protos and moved to 8. The bridge finds its seed by NAME, so the rename is what keeps
        # host-executor-bridge.sh away from this lane — it can only ever touch aion:8.
        Alfred)     echo 1 ;;
        # The conversational Archons, grouped contiguously at 2-7 by the 2026-12-17 renumber.
        Genie)      echo 2 ;;
        Jacques)    echo 3 ;;
        Fleming)    echo 4 ;;
        Urist)      echo 5 ;;
        Fielding)   echo 6 ;;
        Jarvis-dev) echo 7 ;;
        # Protos (aion:8) — the always-fresh chain seed the Alfred executor forks from. No
        # persistence by design: every token it accumulates is inherited by every fork taken
        # after it, and by every child fork after that.
        Protos)     echo 8 ;;
        # HUD has NO index: it lives inside the Watcher window and is launched there.
        HUD)        echo "" ;;
        Watcher)    echo 9 ;;
        Ollama)     echo 10 ;;
        MLX-Embed)  echo 11 ;;
        LiteLLM)    echo 12 ;;
        # Lit-Miner (aion:13) — the WVU litmine dashboard (:8810). REGISTERED so the slot is
        # reserved and reorder_windows places it, but NEVER auto-launched: W2:Genie starts it,
        # by Sir's instruction. A window this map does not create is a window this map must
        # still refuse to hand to anything else.
        Lit-Miner)  echo 13 ;;
        # RETIRED 2026-12-17: Styx (was 8). The host-executor bridge daemon no longer runs in a
        # tmux window at all — it is the launchd agent com.aion.styx, which both survives a
        # kill-server and restarts itself on crash. It needs no window: it only ever talks to
        # tmux as a CLIENT (new-window, send-keys, capture-pane).
        # RETIRED 2026-09-07: Ennoia (was 6), Virgil (was 7), Commands (was 9). They held no
        # live work. These names now fall through to "" so a stale window left over from a
        # previous session is simply never reordered.
        *)          echo "" ;;
    esac
}

# Highest index FIRST. reorder_windows() is a selection sort by swapping: once a name is
# placed at its target, no later iteration disturbs it, because every remaining name belongs
# at a STRICTLY LOWER index. That proof only holds while this list is monotonically
# descending by window_target_index() — keep it sorted when you add a lane.
WINDOW_ORDER="Lit-Miner LiteLLM MLX-Embed Ollama Watcher Protos Jarvis-dev Fielding Urist Fleming Jacques Genie Alfred Jarvis"

reorder_windows() {
    # Move each named window to its assigned index. Process in the order
    # listed in WINDOW_ORDER (highest index first) to avoid collisions.
    for name in $WINDOW_ORDER; do
        local target
        target=$(window_target_index "$name")
        [ -z "$target" ] && continue

        # Find the window's current index by name
        local current
        current=$("$TMUX_BIN" list-windows -t "$SESSION_NAME" -F '#{window_index}:#{window_name}' 2>/dev/null | grep ":${name}$" | cut -d: -f1)
        [ -z "$current" ] && continue
        [ "$current" = "$target" ] && continue

        # Check if target slot is occupied
        local occupant
        occupant=$("$TMUX_BIN" list-windows -t "$SESSION_NAME" -F '#{window_index}:#{window_name}' 2>/dev/null | grep "^${target}:" | cut -d: -f2)
        if [ -n "$occupant" ] && [ "$occupant" != "$name" ]; then
            "$TMUX_BIN" swap-window -s "${SESSION_NAME}:${current}" -t "${SESSION_NAME}:${target}" 2>/dev/null
        else
            # -d is load-bearing (2026-12-17, measured on tmux 3.4 with a throwaway server): without
            # it move-window makes the MOVED window the active one, so a cold launch attached Sir to
            # whichever window moved last (the full-screen Watcher HUD, 17 Dec) and a top-up yanked
            # an attached client onto the window it added. swap-window is left WITHOUT -d: measured,
            # that form leaves the active window alone, while -d is what changes it.
            "$TMUX_BIN" move-window -d -s "${SESSION_NAME}:${current}" -t "${SESSION_NAME}:${target}" 2>/dev/null
        fi
    done

    # Disable automatic rename for all assigned windows
    for name in $WINDOW_ORDER; do
        local idx
        idx=$(window_target_index "$name")
        [ -n "$idx" ] && "$TMUX_BIN" set-window-option -t "${SESSION_NAME}:${idx}" automatic-rename off 2>/dev/null || true
    done
}
# Claude Code derives its project slug from PWD at launch time. Sessions created
# via ~/Claude/Jarvis live under slug -Users-*-Claude-Jarvis. We MUST cd through
# the symlink path when launching Claude, otherwise it creates a new empty slug.
# CLAUDE_LAUNCH_DIR: the path used for `cd` in Claude session windows.
# PROJECT_DIR: the real path used for file operations (scripts, configs, etc.).
JARVIS_SYMLINK="$HOME/Claude/Jarvis"
if [[ -L "$JARVIS_SYMLINK" ]]; then
    CLAUDE_LAUNCH_DIR="$JARVIS_SYMLINK"
else
    CLAUDE_LAUNCH_DIR="$PROJECT_DIR"
fi
CLAUDE_PROJECT_SLUG="-$(echo "$CLAUDE_LAUNCH_DIR" | sed 's|^/||; s|/|-|g')"

# Deterministic session UUIDs — pinned per-window for --fresh mode and exclusion filtering
# W0: UUID v5 of "project_aion_jarvis_w0" in NAMESPACE_URL (used only for --fresh)
JARVIS_W0_SESSION_ID="17612316-37f1-5cec-b456-6a79f7735a9f"
JARVIS_W0_SESSION_FILE="$HOME/.claude/projects/${CLAUDE_PROJECT_SLUG}/${JARVIS_W0_SESSION_ID}.jsonl"
# W3 (dev lane): UUID v5 of "project_aion_jarvis_dev" in NAMESPACE_URL (excluded from W0 lookup)
#
# ⚠️ THE SEED-DERIVATION STRINGS BELOW AND THROUGHOUT THIS FILE ARE FROZEN.
# "project_aion_jarvis_dev", "project_aion_genie_w12", "project_aion_jaques_w13",
# "project_aion_urist_w2", "project_aion_jarvis_w0" and the x-aion-agent-name values
# ("genie-w12", "jaques-w13") each MINT a deterministic UUID v5. The embedded w12/w13 are
# now historical — Genie is W4 and Jacques is W5 since the 2026-09-07 renumber — but
# editing the string changes the hash, which mints a DIFFERENT uuid and silently orphans
# every existing session for that lane. Renumber the labels, never these literals.
JARVIS_DEV_SESSION_ID="fbd7528a-c1bd-414a-bdaa-c3cc23f53215"
JARVIS_PROJECTS_DIR="$HOME/.claude/projects/${CLAUDE_PROJECT_SLUG}"
W0_UUID_FILE="$PROJECT_DIR/.claude/context/.current-w0-uuid"

# W2:Genie launches from Projects/WVU, so Claude Code files its sessions under a
# DIFFERENT project slug than W0/W3. That separation is deliberate and load-bearing:
# Genie gets its own JSONL dir and its own L2 memory dir for free, and can never be
# picked up by W0's latest-session scan.
GENIE_PROJECT_SLUG="-Users-nathanielcannon-Claude-Projects-WVU"
GENIE_PROJECTS_DIR="$HOME/.claude/projects/${GENIE_PROJECT_SLUG}"

# ──────────────────────────────────────────────────────────────────────────
# Session resumability validation (added 2026-06-04 after launcher v3.0 cwd-
# mismatch incident: cached UUIDs pointed at sessions whose recorded cwd was
# /Users/.../Project_Aion while launcher was cd'd into the Jarvis symlink, so
# `claude --resume <UUID>` rejected with "No conversation found".)
#
# Claude Code records cwd verbatim at session start (no realpath normalization)
# and --resume requires byte-exact cwd match. Mixed-cwd sessions in the same
# project store therefore need filtering at the launcher layer.
# ──────────────────────────────────────────────────────────────────────────

# Returns 0 if the JSONL's recorded cwd is one of the canonical paths for
# this project (literal CLAUDE_LAUNCH_DIR or its realpath). Claude Code
# 2.1.153+ tolerates cross-cwd resume — sessions recorded under either the
# symlink path or its realpath resume cleanly from either cwd — so accepting
# both matches Claude's behavior. Reason this filter still exists: prevents
# the launcher from selecting sessions that belong to OTHER unrelated
# projects (e.g. lite-workspace) that share a JSONL store via symlink.
# $2 = expected launch dir (default: CLAUDE_LAUNCH_DIR, i.e. the W0/dev Jarvis symlink).
# Parameterized for W2:Genie, which launches from Projects/WVU — hardcoding the Jarvis
# path made every Genie session look cwd-mismatched and therefore unresumable.
session_cwd_matches() {
    local jsonl="$1"
    local want_dir="${2:-$CLAUDE_LAUNCH_DIR}"
    [[ -f "$jsonl" ]] || return 1
    local launch_real
    launch_real="$(cd "$want_dir" 2>/dev/null && pwd -P)"
    grep -m1 '"cwd"' "$jsonl" 2>/dev/null | python3 -c "
import sys, json
try:
    d = json.loads(sys.stdin.read())
    cwd = d.get('cwd', '')
    sys.exit(0 if cwd == '$want_dir' or cwd == '$launch_real' else 1)
except Exception:
    sys.exit(1)
" 2>/dev/null
}

# Returns 0 if a running Claude process has this UUID as its active sessionId.
# Source: Claude Code maintains ~/.claude/sessions/<pid>.json for every live
# process, with sessionId and status fields. This is the authoritative signal
# — pgrep on command line misses sessions launched without explicit --resume.
session_uuid_in_use() {
    local uuid="$1"
    local f
    [[ -z "$uuid" ]] && return 1
    for f in "$HOME"/.claude/sessions/*.json; do
        [[ -f "$f" ]] || continue
        # Cheap match first; only parse JSON if substring hit.
        grep -q "\"sessionId\":\"$uuid\"" "$f" 2>/dev/null && return 0
    done
    return 1
}

# Composite check: 0 = safely resumable from this launcher, 1 = skip.
# $2 = projects (JSONL) dir, $3 = expected launch dir. Both default to the W0/dev pair,
# so w0 and dev behavior is byte-identical. W2:Genie must pass its own: Claude Code files
# sessions under a slug derived from cwd, and Genie's cwd is Projects/WVU — its JSONLs are
# in a DIFFERENT directory than W0's. Left unparameterized, session_resumable could never
# find Genie's seed, resolve_genie_session fell through to `uuidgen new`, and Genie minted
# a fresh random session on every launch — no resume, no continuity, a new L2 identity
# each time. Caught on the second launch of the install.
session_resumable() {
    local uuid="$1"
    local pdir="${2:-$JARVIS_PROJECTS_DIR}"
    local ldir="${3:-$CLAUDE_LAUNCH_DIR}"
    [[ -n "$uuid" ]] || return 1
    local jsonl="$pdir/${uuid}.jsonl"
    [[ -f "$jsonl" ]] || return 1
    session_cwd_matches "$jsonl" "$ldir" || return 1
    ! session_uuid_in_use "$uuid"
}

# Find the most recent resumable W0 session — i.e., the newest JSONL whose
# recorded cwd matches CLAUDE_LAUNCH_DIR (or its realpath) AND whose UUID is
# not currently held by a live claude process. Excludes the dev lane's deterministic
# UUID to prevent dev/W0 cross-contamination.
find_latest_w0_session() {
    local exclude_uuid="$JARVIS_DEV_SESSION_ID"
    local f uuid
    for f in $(ls -t "$JARVIS_PROJECTS_DIR"/*.jsonl 2>/dev/null); do
        uuid=$(basename "$f" .jsonl)
        [[ "$uuid" == "$exclude_uuid" ]] && continue
        if session_resumable "$uuid"; then
            echo "$uuid"
            return 0
        fi
    done
    return 1
}

# ──────────────────────────────────────────────────────────────────────────
# PER-LANE FRESH SESSIONS + RESTART HANDOFF INJECTION (2026-12-17)
#
# `--fresh` was W0-ONLY: there was no way to ask a cold launch for a fresh W3/W4/W5.
# The only other route was to let the launcher resume every lane and then run
# aion-lane-restart.sh --fresh per lane — which loads the very history being discarded,
# and pays a full context load per lane to throw it away.
#
# `--fresh-lanes <csv>` forces the named lanes to start NEW. For every lane except w0 it moves and
# deletes NOTHING (w0 starts on its deterministic uuid, so a prior transcript under THAT uuid is
# archived to .claude/exports/w0/sessions/ first — the same thing `--fresh` has always done):
# the old transcripts stay on disk, the launcher simply stops pointing at them, and the
# session-start hook rewrites each breadcrumb to the new id, so the NEXT launch resumes
# correctly with no cleanup. Keys: w0 alfred genie jaques fleming urist fielding dev protos
# (or `all`). protos is always fresh regardless — it has no persistence to begin with.
LANE_FRESH_LIST=""
lane_is_fresh() {
    [[ -n "$LANE_FRESH_LIST" ]] || return 1
    case ",${LANE_FRESH_LIST}," in
        *,all,*)  return 0 ;;
        *,"$1",*) return 0 ;;
        *)        return 1 ;;
    esac
}

# The first user turn of a NEW lane session. A cold launch has no other channel into a
# lane, so this is where a restart handoff has to ride.
#
# TWO FILES, TWO MEANINGS. `restart-handoff/<key>.md` is INJECTED — the lane reads it and
# resumes its thread. `restart-handoff/archive/<key>.md` is PRESERVED but NOT injected —
# for a lane whose context is worth keeping yet should not shape its next session (Sir,
# 2026-12-17: Urist, Fleming and Fielding save their state and come back clean for the
# IMAGINE-AI work). Writing to the archive path is how a lane is given a clean start
# without discarding what it knew.
#
# The prompt is interpolated into a single-quoted tmux command, so it must contain no
# apostrophes. Keep it that way.
lane_init_prompt() {
    local key="$1" persona="$2"
    local handoff="$PROJECT_DIR/.claude/context/restart-handoff/${key}.md"
    if [[ -s "$handoff" ]]; then
        printf '%s' "Please load these files into context: @${persona} and @${handoff} — the second is your RESTART HANDOFF, written by your previous session. Read both, then STOP AND WAIT: reply with one line naming what you loaded and what you understand your next action to be, and then take NO further action until Sir speaks. Do not start work, do not submit or run any job, do not message another lane."
    else
        printf '%s' "Please load these files into context: @${persona}"
    fi
}

# ──────────────────────────────────────────────────────────────────────────
# Alfred lane (W1) — Operations Archon. PERSISTENT, added 2026-12-17.
#
# THIS WINDOW IS NOT NEW; ITS IDENTITY IS. aion:1 was named `Protos` and ran an
# always-fresh seed with no --resume and no breadcrumb. It is now a first-class Archon
# lane that resumes by UUID like every other, and the seed it used to be moved to aion:8
# under the same name. The split matters for one concrete reason: chain tasks fork the
# SEED (`claude --resume <seed> --fork-session`), so everything the seed has loaded is
# inherited by every task in every branch of the chain tree. Keeping a persona, a memory
# namespace and standing work in the forked session was a tax on all dispatched work.
#
# The bridge resolves its seed by WINDOW NAME, not index (host-executor-bridge.sh:24),
# and will kill and recreate a window called Protos if no Claude is running in it. The
# rename is therefore what PROTECTS this lane: the bridge can only ever touch aion:8.
#
# Deterministic seed: UUID v5 of "project_aion_alfred_w1" in NAMESPACE_URL.
#   python3 -c 'import uuid;print(uuid.uuid5(uuid.NAMESPACE_URL,"project_aion_alfred_w1"))'
# FROZEN, like every other seed string in this file: editing it mints a DIFFERENT uuid and
# silently orphans every existing session for the lane.
ALFRED_SEED_UUID="a31c0386-8116-50e2-bf17-5081d96d7cb5"

# cwd is the Alfred-Dev SYMLINK, never the in-tree alfred/ path: Claude Code walks up to
# find .git/ and would load Jarvis's .claude/ instead of Alfred's if launched from inside
# the monorepo. That also earns this lane its own project slug, and therefore its own
# JSONL dir and L2 memory dir, exactly as genie/jaques/urist get from theirs.
ALFRED_LANE_DIR="$HOME/Claude/Alfred-Dev"
ALFRED_PROJECT_SLUG="-Users-nathanielcannon-Claude-Alfred-Dev"
ALFRED_PROJECTS_DIR="$HOME/.claude/projects/${ALFRED_PROJECT_SLUG}"

# Resolve which Alfred session to attach and how. Prints "<uuid> <resume|new>".
# Same trust model as resolve_genie_session(): breadcrumb → deterministic seed → fresh id.
resolve_alfred_session() {
    local candidate=""
    lane_is_fresh alfred && { echo "$(uuidgen) new"; return 0; }
    [[ -s "$PROJECT_DIR/.claude/context/.current-alfred-uuid" ]] && \
        candidate="$(tr -d '[:space:]' < "$PROJECT_DIR/.claude/context/.current-alfred-uuid")"
    if [[ -n "$candidate" ]] && session_resumable "$candidate" "$ALFRED_PROJECTS_DIR" "$ALFRED_LANE_DIR"; then
        echo "$candidate resume"; return 0
    fi
    if session_resumable "$ALFRED_SEED_UUID" "$ALFRED_PROJECTS_DIR" "$ALFRED_LANE_DIR"; then
        echo "$ALFRED_SEED_UUID resume"; return 0
    fi
    if [[ ! -f "$ALFRED_PROJECTS_DIR/${ALFRED_SEED_UUID}.jsonl" ]]; then
        echo "$ALFRED_SEED_UUID new"; return 0
    fi
    echo "$(uuidgen) new"
}

launch_alfred_window() {
    [[ -d "$ALFRED_LANE_DIR" || -L "$ALFRED_LANE_DIR" ]] || {
        echo -e "  ${YELLOW}⊘${NC} Alfred skipped (no $ALFRED_LANE_DIR)"
        return 0
    }
    local alfred_uuid alfred_mode
    read -r alfred_uuid alfred_mode < <(resolve_alfred_session)

    local proxy_url="${ANTHROPIC_BASE_URL:-http://localhost:9800}"
    # NEWLINE-delimited, not comma — see the dev-lane comment for why.
    local alfred_headers="x-aion-project: aion-ops\nx-aion-agent-name: alfred-w1\nx-aion-session-id: $(uuidgen)"
    # JICM_PROJECT_DIR is load-bearing: this lane's cwd is OUTSIDE the monorepo, so without it
    # every hook would write lane state, registry rows and breadcrumbs into Alfred-Dev/.claude/
    # where the supervisor, the actuator and this launcher never look.
    # CLAUDE_CODE_ADDITIONAL_DIRECTORIES_CLAUDE_MD=1: without it the --add-dir of .claude/personas/alfred
    # below does NOT load that directory's CLAUDE.md, so W1 ran its persona only from the init prompt's
    # @-load, which a JICM clear or a compaction can drop (and which --resume deliberately omits, see below).
    # It cannot reach W8:Protos: that window exports its own list and has no --add-dir. Same flag as Fielding.
    local env_alfred="CLAUDE_CODE_ADDITIONAL_DIRECTORIES_CLAUDE_MD=1 ENABLE_TOOL_SEARCH=true CLAUDE_CODE_MAX_OUTPUT_TOKENS=64000 JARVIS_SESSION_ROLE=alfred JARVIS_WINDOW=1 JICM_PROJECT_DIR=$PROJECT_DIR GRAPHITI_GROUP_ID=alfred-core JICM_RAG_COLLECTION=alfred-sessions ANTHROPIC_BASE_URL=$proxy_url"
    local sysappend="You are W1:Alfred, the Operations Archon of Project Aion: the persistent lane that owns the AIfred hub itself — home-lab automation, knowledge management, system integration — and the Pulse-Nexus job system (dispatcher, event watcher, host executor bridge, chain machinery). You are NOT Protos: W8:Protos is the always-fresh blank-slate seed that chain tasks fork from, it carries no history and no voice by design, and the chain bridge owns it. Your memory namespace is alfred-* / alfred-core; never write to jarvis-*, genie-* or the collection or graph of any other Archon. A claim about a mechanism is marked INFERRED, NOT TESTED unless you ran the test. Every count carries its unit. Aion core engineering belongs to W7:Jarvis-dev; supervision of the estate belongs to W0:Jarvis; the DOE GENESIS / IMAGINE-AI work belongs to W2:Genie."
    local alfred_mcp="$PROJECT_DIR/.mcp.json"
    local base="claude --dangerously-skip-permissions --permission-mode bypassPermissions --effort ${AION_EFFORT} --autocompact ${AION_AUTOCOMPACT} --chrome --model '${AION_MODEL}' --add-dir $PROJECT_DIR --add-dir $PROJECT_DIR/.claude/personas/alfred --add-dir /Users/nathanielcannon/Claude/Projects --mcp-config '$alfred_mcp' --append-system-prompt '$sysappend' --verbose --debug --debug-file $PROJECT_DIR/.claude/logs/debug-alfred.log"

    local first
    if [[ "$alfred_mode" == "resume" ]]; then
        first="$base --resume $alfred_uuid"
    else
        first="$base --session-id $alfred_uuid"
    fi
    local loop_resume="$base --resume $alfred_uuid"
    local init; init="$(lane_init_prompt alfred "$PROJECT_DIR/.claude/personas/alfred/CLAUDE.md")"
    # A RESUMED session already holds its persona file: re-sending this prompt lands as a fresh
    # USER turn that looks like Sir wrote it. Send it only on a new session.
    local init_arg="'$init'"
    [[ "$first" == *"--resume "* ]] && init_arg=""

    "$TMUX_BIN" new-window -t "$SESSION_NAME" -n "Alfred" -d \
        "cd '$ALFRED_LANE_DIR' && export $env_alfred && export ANTHROPIC_CUSTOM_HEADERS=$'$alfred_headers' && $first $init_arg; while true; do echo ''; echo 'Alfred exited. Press Enter to --resume, or Ctrl-C to close window.'; read; $loop_resume; done"
    "$TMUX_BIN" set-window-option -t "${SESSION_NAME}:Alfred" automatic-rename off 2>/dev/null || true
    echo -e "  ${GREEN}✓${NC} Alfred window (${alfred_mode}: ${alfred_uuid})"
}

# ──────────────────────────────────────────────────────────────────────────
# Dev lane (W7:Jarvis-dev) session resolution + window launch — single source
# of truth shared by the fresh-launch and existing-session paths, which had
# drifted (the existing-session path was missing proxy routing, JARVIS_WINDOW,
# attribution headers, resume-UUID validation, and a survivability loop).
#
# Deterministic dev seed: UUID v5 of "project_aion_jarvis_dev" in NAMESPACE_URL.
DEV_SEED_UUID="fbd7528a-c1bd-414a-bdaa-c3cc23f53215"

# Resolve which dev session to attach and how. Prints "<uuid> <resume|new>".
# Mirrors W0's trust model but pinned to the dev breadcrumb + deterministic
# seed — never a latest-scan, since dev and W0 share one project slug dir and a
# scan could cross-contaminate. session_resumable() (defined above) validates
# JSONL existence + recorded-cwd match + not-in-use.
resolve_dev_session() {
    local candidate=""
    lane_is_fresh dev && { echo "$(uuidgen) new"; return 0; }
    [[ -s "$PROJECT_DIR/.claude/context/.current-dev-uuid" ]] && \
        candidate="$(tr -d '[:space:]' < "$PROJECT_DIR/.claude/context/.current-dev-uuid")"
    if [[ -n "$candidate" ]] && session_resumable "$candidate"; then
        echo "$candidate resume"; return 0
    fi
    if session_resumable "$DEV_SEED_UUID"; then
        echo "$DEV_SEED_UUID resume"; return 0
    fi
    # Breadcrumb phantom and seed not resumable. If the seed JSONL is simply
    # absent, create the session UNDER the seed so it is resumable next time.
    if [[ ! -f "$JARVIS_PROJECTS_DIR/${DEV_SEED_UUID}.jsonl" ]]; then
        echo "$DEV_SEED_UUID new"; return 0
    fi
    # Seed JSONL exists but is unresumable (in use / cwd mismatch): a fresh id
    # avoids "--session-id already exists" and starts a clean lane.
    echo "$(uuidgen) new"
}

# Create the W7:Jarvis-dev tmux window. Caller reorders afterward if needed.
launch_dev_window() {
    local dev_uuid dev_mode
    read -r dev_uuid dev_mode < <(resolve_dev_session)
    local dev_file="$JARVIS_PROJECTS_DIR/${dev_uuid}.jsonl"

    # Session-file rotation — archive if > 5MB to prevent unbounded growth.
    local max_bytes=5242880
    local archive_dir="$PROJECT_DIR/.claude/exports/dev/sessions"
    if [[ -f "$dev_file" ]]; then
        local fsize
        fsize=$(stat -f%z "$dev_file" 2>/dev/null || echo 0)
        if [[ "$fsize" -gt "$max_bytes" ]]; then
            mkdir -p "$archive_dir"
            local aname="dev-session-$(date +%Y%m%d-%H%M%S).jsonl"
            mv "$dev_file" "$archive_dir/$aname"
            echo -e "  ${YELLOW}Dev session file rotated ($(( fsize / 1024 ))KB > 5MB) -> $aname${NC}"
            ls -t "$archive_dir"/dev-session-*.jsonl 2>/dev/null | tail -n +6 | xargs rm -f 2>/dev/null
            # Rotated away -> uuid now has no JSONL; start fresh under the same id.
            dev_mode="new"
        fi
    fi

    local proxy_url="${ANTHROPIC_BASE_URL:-http://localhost:9800}"
    # NEWLINE-delimited, not comma. ANTHROPIC_CUSTOM_HEADERS is parsed as one "Name: Value" per
    # LINE; a comma-joined string is read as a SINGLE header whose value swallows the rest. That
    # is why the proxy recorded project="project-aion,x-aion-agent-name: jarvis-dev-w5,x-aion-..."
    # with agent_name and session_id NULL on every row: the data was being sent, just collapsed
    # into one field. The \n stay literal here (backslash-n inside double quotes) and are expanded
    # by the $'...' quoting in the wrapper below, which keeps the tmux command on one line.
    local dev_headers="x-aion-project: project-aion\nx-aion-agent-name: jarvis-dev-w5\nx-aion-session-id: $(uuidgen)"
    local env_dev="ENABLE_TOOL_SEARCH=true CLAUDE_CODE_MAX_OUTPUT_TOKENS=40000 JARVIS_SESSION_ROLE=dev JARVIS_WINDOW=7 ANTHROPIC_BASE_URL=$proxy_url"
    local sysappend="You are W7:Jarvis-dev, the engineering/infrastructure agent. Focus on Aion core systems (JICM, hooks, AC components, skills, tmux, infrastructure). DwarfCron/Chronicler product work belongs to W0. Ignore DF-specific @-imports unless explicitly tasked with Chronicler work."
    local base="claude --dangerously-skip-permissions --permission-mode bypassPermissions --effort ${AION_EFFORT} --autocompact ${AION_AUTOCOMPACT} --chrome --model '${AION_MODEL}' --mcp-config '$PROJECT_DIR/.mcp.json' --add-dir .claude/personas/jarvis --add-dir /Users/nathanielcannon/Claude/Projects --add-dir /Users/nathanielcannon/Claude/GitRepos --append-system-prompt '$sysappend' --verbose --debug --debug-file $PROJECT_DIR/.claude/logs/debug.log"
    local first
    if [[ "$dev_mode" == "resume" ]]; then
        first="$base --resume $dev_uuid"
    else
        first="$base --session-id $dev_uuid"
    fi
    # Loop resume targets the KNOWN dev uuid (never --continue, which would grab
    # the newest JSONL in the shared slug dir — often W0's live session).
    local loop_resume="$base --resume $dev_uuid"
    local instr="$PROJECT_DIR/.claude/context/dev-session-instructions.md"
    local init; init="$(lane_init_prompt dev "${instr}")"
    # A RESUMED session already holds its persona file: re-sending this prompt lands as a fresh USER
    # turn that looks like Sir wrote it (W5:Urist 2026-10-27, point 8). Send it only on a new session.
    local init_arg="'$init'"
    [[ "$first" == *"--resume "* ]] && init_arg=""

    "$TMUX_BIN" new-window -t "$SESSION_NAME" -n "Jarvis-dev" -d \
        "cd '$CLAUDE_LAUNCH_DIR' && export $env_dev && export ANTHROPIC_CUSTOM_HEADERS=$'$dev_headers' && $first $init_arg; while true; do echo ''; echo 'Jarvis-dev exited. Press Enter to --resume, or Ctrl-C to close window.'; read; $loop_resume; done"
    "$TMUX_BIN" set-window-option -t "${SESSION_NAME}:Jarvis-dev" automatic-rename off 2>/dev/null || true
    echo -e "  ${GREEN}✓${NC} Jarvis-dev window (${dev_mode}: ${dev_uuid})"
}

# ──────────────────────────────────────────────────────────────────────────
# Genie lane (W2) — Research Archon. Scientific coding, analysis, research and
# writing for the DOE GENESIS grant (PI Dr. Ember Morrissey, WVU) and the IMAGINE
# system. Structurally mirrors launch_dev_window() above; the differences that
# matter are called out inline.
#
# Deterministic seed: UUID v5 of "project_aion_genie_w12" in NAMESPACE_URL.
#   python3 -c 'import uuid;print(uuid.uuid5(uuid.NAMESPACE_URL,"project_aion_genie_w12"))'
# (Verified by round-trip. Note W0's seed reproduces from its documented string but
# DEV_SEED_UUID above does NOT reproduce from "project_aion_jarvis_dev" — that comment
# is inaccurate. Genie's is checked, so it can be regenerated if the file is ever lost.)
GENIE_SEED_UUID="468a0010-55cd-5c85-b152-fdb34d7c607b"

# Genie's cwd is Projects/WVU, NOT the monorepo. Claude Code derives its project slug
# from PWD at launch, so this also gives Genie its own L2 memory directory
# (~/.claude/projects/-Users-nathanielcannon-Claude-Projects-WVU/) with no extra wiring —
# and, critically, its own JSONL project dir, so the "shared slug" hazard that forces
# W0/dev to avoid --continue does not apply here.
GENIE_LAUNCH_DIR="/Users/nathanielcannon/Claude/Projects/WVU"

# Resolve which Genie session to attach and how. Prints "<uuid> <resume|new>".
# Same trust model as resolve_dev_session(): breadcrumb → deterministic seed → fresh id.
resolve_genie_session() {
    local candidate=""
    lane_is_fresh genie && { echo "$(uuidgen) new"; return 0; }
    [[ -s "$PROJECT_DIR/.claude/context/.current-genie-uuid" ]] && \
        candidate="$(tr -d '[:space:]' < "$PROJECT_DIR/.claude/context/.current-genie-uuid")"
    # Genie's own projects dir + launch dir — see session_resumable's note on why these
    # must be passed rather than defaulted.
    if [[ -n "$candidate" ]] && session_resumable "$candidate" "$GENIE_PROJECTS_DIR" "$GENIE_LAUNCH_DIR"; then
        echo "$candidate resume"; return 0
    fi
    if session_resumable "$GENIE_SEED_UUID" "$GENIE_PROJECTS_DIR" "$GENIE_LAUNCH_DIR"; then
        echo "$GENIE_SEED_UUID resume"; return 0
    fi
    if [[ ! -f "$GENIE_PROJECTS_DIR/${GENIE_SEED_UUID}.jsonl" ]]; then
        echo "$GENIE_SEED_UUID new"; return 0
    fi
    echo "$(uuidgen) new"
}

# Create the W2:Genie tmux window. Caller reorders afterward if needed.
launch_genie_window() {
    [[ -d "$GENIE_LAUNCH_DIR" ]] || {
        echo -e "  ${YELLOW}⊘${NC} Genie skipped (no $GENIE_LAUNCH_DIR)"
        return 0
    }

    local genie_uuid genie_mode
    read -r genie_uuid genie_mode < <(resolve_genie_session)

    local proxy_url="${ANTHROPIC_BASE_URL:-http://localhost:9800}"
    # NEWLINE-delimited, not comma — see the dev-lane comment above for why.
    local genie_headers="x-aion-project: wvu-genesis\nx-aion-agent-name: genie-w12\nx-aion-session-id: $(uuidgen)"
    # GRAPHITI_GROUP_ID scopes Genie's L5 writes to its own graph. graphiti-auto-ingest.py
    # reads this env var (it was hardcoded to jarvis-core until the Genie install).
    # JICM_PROJECT_DIR is load-bearing, not decorative. Genie's cwd is Projects/WVU, so
    # CLAUDE_PROJECT_DIR points there and every hook would write its lane state, registry
    # heartbeat and breadcrumb into WVU/.claude/ — where the supervisor, the actuator and
    # this launcher (all of which read the monorepo) would never look. Empirically
    # confirmed on the first Genie launch: zero hooks fired, no registry row appeared.
    # Honored by jicm-gate.sh, jicm-stop.sh, session-start.sh and the v9 statusline.
    # GRAPHITI_GROUP_ID + the three cache paths are the ONLY per-lane MCP values now.
    # They finally BIND: the root .mcp.json used to hardcode literals, which override the
    # launching env, so this export was silently inert. It now reads "${VAR:-default}".
    local env_genie="ENABLE_TOOL_SEARCH=true CLAUDE_CODE_MAX_OUTPUT_TOKENS=64000 JARVIS_SESSION_ROLE=genie JARVIS_WINDOW=2 JICM_PROJECT_DIR=$PROJECT_DIR GRAPHITI_GROUP_ID=genie-core JICM_RAG_COLLECTION=genie-sessions ARXIV_STORAGE_PATH=/Users/nathanielcannon/Claude/Projects/WVU/data/raw/fulltext/arxiv SCHOLAR_DOWNLOAD_PATH=/Users/nathanielcannon/Claude/Projects/WVU/refs/papers ANTHROPIC_BASE_URL=$proxy_url"
    local sysappend="You are W2:Genie, the Research Archon of Project Aion — co-developer and co-researcher to the User on scientific coding, analysis, research, writing, and automation. Your domain is the DOE GENESIS grant (PI Dr. Ember Morrissey, WVU) and the IMAGINE microbiome genotype-to-phenotype system. Your memory namespace is genie-* / genie-core; never write to Jarvis jarvis-* collections or the jarvis-core graph. Never invent a figure and never attribute an unresolved citation. Aion core engineering belongs to W7:Jarvis-dev; Chronicler and Palimpsest belong to W0:Jarvis."
    # --add-dir Project_Aion is what makes the shared .claude/ capabilities (skills, agents,
    # patterns, hooks context) reachable from a cwd outside the monorepo.
    # --mcp-config points at the SHARED root config. It is still required (Genie's cwd is
    # Projects/WVU, so there is no monorepo .mcp.json to discover) but
    # is GONE: that flag replaces EVERY config source, not just the project layer, which
    # silently cost this lane all 8 claude.ai connectors. Measured 2026-08-24 from Genie's
    # real cwd — dropping it alone yields 15 servers (6 project + 8 connectors + chrome).
    # Per-lane values now ride in env_genie above; see the _comment in .mcp.json.
    local genie_mcp="$PROJECT_DIR/.mcp.json"
    local base="claude --dangerously-skip-permissions --permission-mode bypassPermissions --effort ${AION_EFFORT} --autocompact ${AION_AUTOCOMPACT} --chrome --model '${AION_MODEL}' --add-dir $PROJECT_DIR --add-dir $PROJECT_DIR/.claude/personas/genie --add-dir /Users/nathanielcannon/Claude/Projects --mcp-config '$genie_mcp' --append-system-prompt '$sysappend' --verbose --debug --debug-file $PROJECT_DIR/.claude/logs/debug-genie.log"

    local first
    if [[ "$genie_mode" == "resume" ]]; then
        first="$base --resume $genie_uuid"
    else
        first="$base --session-id $genie_uuid"
    fi
    local loop_resume="$base --resume $genie_uuid"
    local init; init="$(lane_init_prompt genie "$PROJECT_DIR/.claude/personas/genie/CLAUDE.md")"
    # A RESUMED session already holds its persona file: re-sending this prompt lands as a fresh USER
    # turn that looks like Sir wrote it (W5:Urist 2026-10-27, point 8). Send it only on a new session.
    local init_arg="'$init'"
    [[ "$first" == *"--resume "* ]] && init_arg=""

    "$TMUX_BIN" new-window -t "$SESSION_NAME" -n "Genie" -d \
        "cd '$GENIE_LAUNCH_DIR' && export $env_genie && export ANTHROPIC_CUSTOM_HEADERS=$'$genie_headers' && $first $init_arg; while true; do echo ''; echo 'Genie exited. Press Enter to --resume, or Ctrl-C to close window.'; read; $loop_resume; done"
    "$TMUX_BIN" set-window-option -t "${SESSION_NAME}:Genie" automatic-rename off 2>/dev/null || true
    echo -e "  ${GREEN}✓${NC} Genie window (${genie_mode}: ${genie_uuid})"
}

# ──────────────────────────────────────────────────────────────────────────
# Jacques lane (W3) — Contract Archon. Snorkel AI evaluation-task authoring across
# ec-beech / ecs-otter / ec-starfish. Structurally mirrors launch_genie_window().
#
# Deterministic seed: UUID v5 of "project_aion_jaques_w13" in NAMESPACE_URL.
#   python3 -c 'import uuid;print(uuid.uuid5(uuid.NAMESPACE_URL,"project_aion_jaques_w13"))'
JAQUES_SEED_UUID="79e6488b-2ca4-5521-8e52-3ca110115cf0"

# cwd is the SnorkelTasks repo, NOT the monorepo — that earns Jacques its own Claude Code
# project slug (and therefore its own L2 memory dir and JSONL dir) for free. It also means
# SnorkelTasks/CLAUDE.md is auto-discovered as the project file, so the Harbor domain law
# loads without being duplicated into the persona.
JAQUES_LAUNCH_DIR="/Users/nathanielcannon/Claude/Projects/SnorkelTasks"
JAQUES_PROJECT_SLUG="-Users-nathanielcannon-Claude-Projects-SnorkelTasks"
JAQUES_PROJECTS_DIR="$HOME/.claude/projects/${JAQUES_PROJECT_SLUG}"

# Prints "<uuid> <resume|new>". Same trust model as the dev/genie resolvers.
resolve_jaques_session() {
    local candidate=""
    lane_is_fresh jaques && { echo "$(uuidgen) new"; return 0; }
    [[ -s "$PROJECT_DIR/.claude/context/.current-jaques-uuid" ]] && \
        candidate="$(tr -d '[:space:]' < "$PROJECT_DIR/.claude/context/.current-jaques-uuid")"
    # Pass Jacques' own projects dir + launch dir: session_resumable defaults to W0's, and
    # Claude Code files sessions under a slug derived from cwd, so the defaults would never
    # find Jacques' seed and every launch would mint a fresh random session.
    if [[ -n "$candidate" ]] && session_resumable "$candidate" "$JAQUES_PROJECTS_DIR" "$JAQUES_LAUNCH_DIR"; then
        echo "$candidate resume"; return 0
    fi
    if session_resumable "$JAQUES_SEED_UUID" "$JAQUES_PROJECTS_DIR" "$JAQUES_LAUNCH_DIR"; then
        echo "$JAQUES_SEED_UUID resume"; return 0
    fi
    if [[ ! -f "$JAQUES_PROJECTS_DIR/${JAQUES_SEED_UUID}.jsonl" ]]; then
        echo "$JAQUES_SEED_UUID new"; return 0
    fi
    echo "$(uuidgen) new"
}

# Create the W3:Jacques tmux window. Caller reorders afterward if needed.
launch_jaques_window() {
    [[ -d "$JAQUES_LAUNCH_DIR" ]] || {
        echo -e "  ${YELLOW}⊘${NC} Jacques skipped (no $JAQUES_LAUNCH_DIR)"
        return 0
    }

    local jaques_uuid jaques_mode
    read -r jaques_uuid jaques_mode < <(resolve_jaques_session)

    local proxy_url="${ANTHROPIC_BASE_URL:-http://localhost:9800}"
    local jaques_headers="x-aion-project: snorkel-tasks\nx-aion-agent-name: jaques-w13\nx-aion-session-id: $(uuidgen)"
    # JICM_PROJECT_DIR is load-bearing: cwd is outside the monorepo, so every hook would
    # otherwise write lane state into SnorkelTasks/.claude/ where the supervisor, actuator
    # and this launcher would never find it.
    local env_jaques="ENABLE_TOOL_SEARCH=true CLAUDE_CODE_MAX_OUTPUT_TOKENS=64000 JARVIS_SESSION_ROLE=jaques JARVIS_WINDOW=3 JICM_PROJECT_DIR=$PROJECT_DIR GRAPHITI_GROUP_ID=jaques-core JICM_RAG_COLLECTION=jaques-sessions ARXIV_STORAGE_PATH=/Users/nathanielcannon/Claude/Project_Aion/projects/jacques/arxiv SCHOLAR_DOWNLOAD_PATH=/Users/nathanielcannon/Claude/Project_Aion/projects/jacques/papers ANTHROPIC_BASE_URL=$proxy_url"
    # NO APOSTROPHES IN THIS STRING. It is interpolated into a single-quoted argument inside
    # the tmux command line; an apostrophe closes that quote early and the shell then glob-
    # expands what follows. Observed on the first Jacques launch: "the User's" broke the quote,
    # zsh tried to glob jaques-* and jarvis-*, failed with "no matches found", and claude never
    # started at all — an empty pane and zero hooks, which looks exactly like the settings-root
    # bug but is not. Wildcards are fine INSIDE the quotes; unbalanced quotes are not.
    local sysappend="You are W3:Jacques, the Contract Archon of Project Aion, collaborator to the User on paid evaluation-task authoring for Snorkel AI across three projects: ec-beech, ecs-otter, ec-starfish. The file SnorkelTasks/CLAUDE.md is auto-discovered from your cwd and is AUTHORITATIVE on Harbor bundle rules, the auto-reject list and Gate 1/Gate 2 — never restate it from memory. Your memory namespace is jaques-context/research/sessions/codebase plus the jaques-core graph; never write to any jarvis- or genie- collection or graph. Never state a telemetry fact you have not read out of the run-record JSON. SUBMITTING TO experts.snorkel-ai.com IS THE USER ACTION, NEVER YOURS. Aion core engineering belongs to W7:Jarvis-dev; WVU and GENESIS research belong to W2:Genie; micro1 contract work belongs to W4:Fleming, your structural twin — never touch his client, his cwd or his fleming-* namespaces."
    local jaques_mcp="$PROJECT_DIR/.mcp.json"
    local base="claude --dangerously-skip-permissions --permission-mode bypassPermissions --effort ${AION_EFFORT} --autocompact ${AION_AUTOCOMPACT} --chrome --model '${AION_MODEL}' --add-dir $PROJECT_DIR --add-dir $PROJECT_DIR/.claude/personas/jacques --add-dir /Users/nathanielcannon/Claude/Projects --mcp-config '$jaques_mcp' --append-system-prompt '$sysappend' --verbose --debug --debug-file $PROJECT_DIR/.claude/logs/debug-jaques.log"

    local first
    if [[ "$jaques_mode" == "resume" ]]; then
        first="$base --resume $jaques_uuid"
    else
        first="$base --session-id $jaques_uuid"
    fi
    local loop_resume="$base --resume $jaques_uuid"
    local init; init="$(lane_init_prompt jaques "$PROJECT_DIR/.claude/personas/jacques/CLAUDE.md")"
    # A RESUMED session already holds its persona file: re-sending this prompt lands as a fresh USER
    # turn that looks like Sir wrote it (W5:Urist 2026-10-27, point 8). Send it only on a new session.
    local init_arg="'$init'"
    [[ "$first" == *"--resume "* ]] && init_arg=""

    "$TMUX_BIN" new-window -t "$SESSION_NAME" -n "Jacques" -d \
        "cd '$JAQUES_LAUNCH_DIR' && export $env_jaques && export ANTHROPIC_CUSTOM_HEADERS=$'$jaques_headers' && $first $init_arg; while true; do echo ''; echo 'Jacques exited. Press Enter to --resume, or Ctrl-C to close window.'; read; $loop_resume; done"
    "$TMUX_BIN" set-window-option -t "${SESSION_NAME}:Jacques" automatic-rename off 2>/dev/null || true
    echo -e "  ${GREEN}✓${NC} Jacques window (${jaques_mode}: ${jaques_uuid})"
}

# --- W4: FLEMING — Contract Archon, micro1 (added 2026-09-07) -----------------
# Fleming is a STRUCTURAL CLONE of W3:Jacques: same model, effort, MCP config, tool search,
# output-token ceiling, autocompact override, --chrome, --add-dir set and resume loop. The
# only differences are the ones that MUST differ so the two lanes never collide:
#   cwd            Projects/micro1        (Jacques: Projects/SnorkelTasks)
#   role/key       fleming               (Jacques: jaques)
#   graph / RAG    fleming-core / fleming-sessions
#   seed uuid      its own v5 hash
# Read launch_jaques_window()'s comments as well — every trap documented there (the
# no-apostrophes rule, JICM_PROJECT_DIR being load-bearing, the own-projects-dir resume
# lookup) applies here identically and is not repeated in full.
#
# Deterministic seed: UUID v5 of "project_aion_fleming_w6" in NAMESPACE_URL.
#   python3 -c 'import uuid;print(uuid.uuid5(uuid.NAMESPACE_URL,"project_aion_fleming_w6"))'
# FROZEN literal — see the seed-derivation warning near JARVIS_DEV_SESSION_ID.
FLEMING_SEED_UUID="4f1ca4fc-02f5-56f2-ab23-c9b8764abad4"

FLEMING_LAUNCH_DIR="/Users/nathanielcannon/Claude/Projects/micro1"
FLEMING_PROJECT_SLUG="-Users-nathanielcannon-Claude-Projects-micro1"
FLEMING_PROJECTS_DIR="$HOME/.claude/projects/${FLEMING_PROJECT_SLUG}"

# Prints "<uuid> <resume|new>". Same trust model as the dev/genie/jaques/urist resolvers.
resolve_fleming_session() {
    local candidate=""
    lane_is_fresh fleming && { echo "$(uuidgen) new"; return 0; }
    [[ -s "$PROJECT_DIR/.claude/context/.current-fleming-uuid" ]] && \
        candidate="$(tr -d '[:space:]' < "$PROJECT_DIR/.claude/context/.current-fleming-uuid")"
    # Pass Fleming's OWN projects dir + launch dir: session_resumable defaults to W0's, and
    # Claude Code files sessions under a slug derived from cwd, so the defaults would never
    # find Fleming's seed and every launch would mint a fresh random session.
    if [[ -n "$candidate" ]] && session_resumable "$candidate" "$FLEMING_PROJECTS_DIR" "$FLEMING_LAUNCH_DIR"; then
        echo "$candidate resume"; return 0
    fi
    if session_resumable "$FLEMING_SEED_UUID" "$FLEMING_PROJECTS_DIR" "$FLEMING_LAUNCH_DIR"; then
        echo "$FLEMING_SEED_UUID resume"; return 0
    fi
    if [[ ! -f "$FLEMING_PROJECTS_DIR/${FLEMING_SEED_UUID}.jsonl" ]]; then
        echo "$FLEMING_SEED_UUID new"; return 0
    fi
    echo "$(uuidgen) new"
}

# Create the W4:Fleming tmux window. Caller reorders afterward if needed.
launch_fleming_window() {
    [[ -d "$FLEMING_LAUNCH_DIR" ]] || {
        echo -e "  ${YELLOW}⊘${NC} Fleming skipped (no $FLEMING_LAUNCH_DIR)"
        return 0
    }

    local fleming_uuid fleming_mode
    read -r fleming_uuid fleming_mode < <(resolve_fleming_session)

    local proxy_url="${ANTHROPIC_BASE_URL:-http://localhost:9800}"
    local fleming_headers="x-aion-project: micro1\nx-aion-agent-name: fleming-w6\nx-aion-session-id: $(uuidgen)"
    # JICM_PROJECT_DIR is load-bearing: cwd is outside the monorepo, so every hook would
    # otherwise write lane state into micro1/.claude/ where the supervisor, actuator
    # and this launcher would never find it.
    local env_fleming="ENABLE_TOOL_SEARCH=true CLAUDE_CODE_MAX_OUTPUT_TOKENS=64000 JARVIS_SESSION_ROLE=fleming JARVIS_WINDOW=4 JICM_PROJECT_DIR=$PROJECT_DIR GRAPHITI_GROUP_ID=fleming-core JICM_RAG_COLLECTION=fleming-sessions ARXIV_STORAGE_PATH=/Users/nathanielcannon/Claude/Project_Aion/projects/fleming/arxiv SCHOLAR_DOWNLOAD_PATH=/Users/nathanielcannon/Claude/Project_Aion/projects/fleming/papers ANTHROPIC_BASE_URL=$proxy_url"
    # NO APOSTROPHES IN THIS STRING — see launch_jaques_window() for the full trap. An
    # apostrophe closes the single-quoted tmux argument early, the shell glob-expands the
    # remainder, and claude never starts: an empty pane with zero hooks.
    local sysappend="You are W4:Fleming, a Contract Archon of Project Aion, collaborator to the User on paid evaluation-task authoring for micro1 and, on the User directive since 2026-10-13, for Snorkel AI (work split with W3:Jacques by the User, task by task). The client a piece of work belongs to decides its law: micro1/CLAUDE.md (auto-discovered from your cwd) for micro1, SnorkelTasks/CLAUDE.md and the local source-materials of each project for Snorkel; never restate either from memory, and never carry a rule from one client to the other by analogy. Your memory namespace is fleming-context/research/sessions/codebase plus the fleming-core graph; never write to any jarvis-, genie-, urist-, jaques- or fielding- collection or graph. Never state a telemetry fact you have not read out of the run-record JSON or the API. SUBMITTING WORK TO THE CLIENT IS THE USER ACTION, NEVER YOURS. Aion core engineering belongs to W7:Jarvis-dev; WVU and GENESIS research belong to W2:Genie; Snorkel tasks the User gives Jacques are his and yours are yours; SnorkelTasks is a shared tree (never leave files staged, pathspec-limited commits); never touch his cwd or his jaques- namespaces."
    local fleming_mcp="$PROJECT_DIR/.mcp.json"
    local base="claude --dangerously-skip-permissions --permission-mode bypassPermissions --effort ${AION_EFFORT} --autocompact ${AION_AUTOCOMPACT} --chrome --model '${AION_MODEL}' --add-dir $PROJECT_DIR --add-dir $PROJECT_DIR/.claude/personas/fleming --add-dir /Users/nathanielcannon/Claude/Projects --mcp-config '$fleming_mcp' --append-system-prompt '$sysappend' --verbose --debug --debug-file $PROJECT_DIR/.claude/logs/debug-fleming.log"

    local first
    if [[ "$fleming_mode" == "resume" ]]; then
        first="$base --resume $fleming_uuid"
    else
        first="$base --session-id $fleming_uuid"
    fi
    local loop_resume="$base --resume $fleming_uuid"
    local init; init="$(lane_init_prompt fleming "$PROJECT_DIR/.claude/personas/fleming/CLAUDE.md")"
    # A RESUMED session already holds its persona file: re-sending this prompt lands as a fresh USER
    # turn that looks like Sir wrote it (W5:Urist 2026-10-27, point 8). Send it only on a new session.
    local init_arg="'$init'"
    [[ "$first" == *"--resume "* ]] && init_arg=""

    "$TMUX_BIN" new-window -t "$SESSION_NAME" -n "Fleming" -d \
        "cd '$FLEMING_LAUNCH_DIR' && export $env_fleming && export ANTHROPIC_CUSTOM_HEADERS=$'$fleming_headers' && $first $init_arg; while true; do echo ''; echo 'Fleming exited. Press Enter to --resume, or Ctrl-C to close window.'; read; $loop_resume; done"
    "$TMUX_BIN" set-window-option -t "${SESSION_NAME}:Fleming" automatic-rename off 2>/dev/null || true
    echo -e "  ${GREEN}✓${NC} Fleming window (${fleming_mode}: ${fleming_uuid})"
}

# --- W6: FIELDING — Literary & Theological Archon (added 2026-10-09) -----------
# Owns the LDS discourse corpus, Palimpsest and OriginalDR (the latter two handed off from
# W0:Jarvis). Structurally mirrors launch_fleming_window(); read launch_jaques_window()'s
# comments too — every trap documented there (no apostrophes, JICM_PROJECT_DIR load-bearing,
# own-projects-dir resume lookup) applies here identically.
#
#   cwd            .claude/personas/fielding  (EMBEDDED ARCHON TEMPLATE, 2026-10-28: the lane lives inside the
#                  Jarvis space; the persona folder is its launch dir, so its CLAUDE.md + identity.md load natively
#                  and survive /clear, it gets its own transcript slug + auto-memory, its own .claude/settings.json
#                  hooks and .claude/skills, and inherits Project_Aion/CLAUDE.md + .claude/skills as parents.
#                  Probe-verified: Project_Aion's own project hooks do NOT load (settings come from cwd only).)
#   codebase       Projects/Fielding  (--add-dir; its CLAUDE.md loads because of
#                  CLAUDE_CODE_ADDITIONAL_DIRECTORIES_CLAUDE_MD=1, which --add-dir does NOT do by default)
#   graph / RAG    fielding-core / fielding-sessions
#   MCP            the shared .mcp.json PLUS .claude/personas/fielding/mcp.json
#                  (the fielding-corpus server). --mcp-config is variadic, so the shared file
#                  is never forked: a change to it reaches Fielding automatically.
#
# Deterministic seed: UUID v5 of "project_aion_fielding_w12" in NAMESPACE_URL.
#   python3 -c 'import uuid;print(uuid.uuid5(uuid.NAMESPACE_URL,"project_aion_fielding_w12"))'
# FROZEN literal — see the seed-derivation warning near JARVIS_DEV_SESSION_ID.
FIELDING_SEED_UUID="baaeca57-df58-52fa-b654-37e899417379"

FIELDING_LAUNCH_DIR="/Users/nathanielcannon/Claude/Project_Aion/.claude/personas/fielding"
FIELDING_CODEBASE="/Users/nathanielcannon/Claude/Projects/Fielding"
# Claude Code slug of the launch dir: every non-alphanumeric char becomes "-" (/.claude -> --claude).
FIELDING_PROJECT_SLUG="-Users-nathanielcannon-Claude-Project-Aion--claude-personas-fielding"
FIELDING_PROJECTS_DIR="$HOME/.claude/projects/${FIELDING_PROJECT_SLUG}"

# Prints "<uuid> <resume|new>". Same trust model as the other out-of-tree resolvers.
resolve_fielding_session() {
    local candidate=""
    lane_is_fresh fielding && { echo "$(uuidgen) new"; return 0; }
    [[ -s "$PROJECT_DIR/.claude/context/.current-fielding-uuid" ]] && \
        candidate="$(tr -d '[:space:]' < "$PROJECT_DIR/.claude/context/.current-fielding-uuid")"
    if [[ -n "$candidate" ]] && session_resumable "$candidate" "$FIELDING_PROJECTS_DIR" "$FIELDING_LAUNCH_DIR"; then
        echo "$candidate resume"; return 0
    fi
    if session_resumable "$FIELDING_SEED_UUID" "$FIELDING_PROJECTS_DIR" "$FIELDING_LAUNCH_DIR"; then
        echo "$FIELDING_SEED_UUID resume"; return 0
    fi
    if [[ ! -f "$FIELDING_PROJECTS_DIR/${FIELDING_SEED_UUID}.jsonl" ]]; then
        echo "$FIELDING_SEED_UUID new"; return 0
    fi
    echo "$(uuidgen) new"
}

# Create the W6:Fielding tmux window. Caller reorders afterward if needed.
launch_fielding_window() {
    [[ -d "$FIELDING_LAUNCH_DIR" ]] || {
        echo -e "  ${YELLOW}⊘${NC} Fielding skipped (no $FIELDING_LAUNCH_DIR)"
        return 0
    }

    local fielding_uuid fielding_mode
    read -r fielding_uuid fielding_mode < <(resolve_fielding_session)

    local proxy_url="${ANTHROPIC_BASE_URL:-http://localhost:9800}"
    local fielding_headers="x-aion-project: fielding\nx-aion-agent-name: fielding-w12\nx-aion-session-id: $(uuidgen)"
    # JICM_PROJECT_DIR is load-bearing: the cwd is the persona folder, so every hook would
    # otherwise write lane state into personas/fielding/.claude/ where nothing reads it.
    local env_fielding="CLAUDE_CODE_ADDITIONAL_DIRECTORIES_CLAUDE_MD=1 ENABLE_TOOL_SEARCH=true CLAUDE_CODE_MAX_OUTPUT_TOKENS=64000 JARVIS_SESSION_ROLE=fielding JARVIS_WINDOW=6 JICM_PROJECT_DIR=$PROJECT_DIR GRAPHITI_GROUP_ID=fielding-core JICM_RAG_COLLECTION=fielding-sessions ARXIV_STORAGE_PATH=/Users/nathanielcannon/Claude/Staging/verified/fielding/scholarly/arxiv SCHOLAR_DOWNLOAD_PATH=/Users/nathanielcannon/Claude/Staging/verified/fielding/scholarly/papers ANTHROPIC_BASE_URL=$proxy_url"
    # NO APOSTROPHES IN THIS STRING — see launch_jaques_window() for the full trap.
    local sysappend="You are W6:Fielding, the Literary and Theological Archon of Project Aion: co-researcher to the User on religious, theological and literary text, computational linguistics, data visualization, and ETL and data-structure design for large messy literary corpora. You live inside the Jarvis space: your cwd is your persona folder Project_Aion/.claude/personas/fielding, and your codebase is Projects/Fielding (work there by absolute path); its CLAUDE.md is AUTHORITATIVE on the corpus engine, data layout and pipelines. A quotation is exact or it is not a quotation: quote only from catalogued text with its citation. Your memory namespace is fielding-context/research/sessions/codebase, the research corpora fielding-lds-discourses/palimpsest/scholarly, and the fielding-core graph; never write to any other Archon collection or graph. Palimpsest and OriginalDR are PAUSED by the User and their handoff from W0:Jarvis is incomplete: do not work on them unless the User says so, and route OriginalDR decisions to W0. Aion core engineering belongs to W7:Jarvis-dev; supervision of all Archon projects belongs to W0:Jarvis."
    local fielding_mcp="$PROJECT_DIR/.mcp.json"
    local fielding_mcp_own="$FIELDING_LAUNCH_DIR/mcp.json"
    local base="claude --dangerously-skip-permissions --permission-mode bypassPermissions --effort ${AION_EFFORT} --autocompact ${AION_AUTOCOMPACT} --chrome --model '${AION_MODEL}' --add-dir $FIELDING_CODEBASE --mcp-config '$fielding_mcp' '$fielding_mcp_own' --append-system-prompt '$sysappend' --verbose --debug --debug-file $PROJECT_DIR/.claude/logs/debug-fielding.log"

    local first
    if [[ "$fielding_mode" == "resume" ]]; then
        first="$base --resume $fielding_uuid"
    else
        first="$base --session-id $fielding_uuid"
    fi
    local loop_resume="$base --resume $fielding_uuid"
    # No persona init prompt: the persona is the cwd CLAUDE.md, loaded natively at start and after every /clear.
    # A RESTART HANDOFF still needs a channel, and this is the only one a cold launch has. Sent
    # on a NEW session only; a resumed session already holds its thread.
    local init_arg=""
    if [[ "$first" != *"--resume "* && -s "$PROJECT_DIR/.claude/context/restart-handoff/fielding.md" ]]; then
        init_arg="'$(lane_init_prompt fielding "$FIELDING_LAUNCH_DIR/CLAUDE.md")'"
    fi

    "$TMUX_BIN" new-window -t "$SESSION_NAME" -n "Fielding" -d \
        "cd '$FIELDING_LAUNCH_DIR' && export $env_fielding && export ANTHROPIC_CUSTOM_HEADERS=$'$fielding_headers' && $first $init_arg; while true; do echo ''; echo 'Fielding exited. Press Enter to --resume, or Ctrl-C to close window.'; read; $loop_resume; done"
    "$TMUX_BIN" set-window-option -t "${SESSION_NAME}:Fielding" automatic-rename off 2>/dev/null || true
    echo -e "  ${GREEN}✓${NC} Fielding window (${fielding_mode}: ${fielding_uuid})"
}

# --- W5: URIST — Dwarf Fortress Archon (added 2026-08-24) --------------------
# Owns DFHack Lua tooling, the Chronicler/DwarfCron pipeline, live fortress state and the
# DF-Windows VM. Structurally mirrors launch_jaques_window(); read that one's comments too,
# they carry the traps this block inherits.
#
# Deterministic seed: UUID v5 of "project_aion_urist_w2" in NAMESPACE_URL.
#   python3 -c 'import uuid;print(uuid.uuid5(uuid.NAMESPACE_URL,"project_aion_urist_w2"))'
URIST_SEED_UUID="5f42db27-28ed-57de-95b3-47c4f6bf4385"

# cwd is the DwarfCron repo, NOT the monorepo — that earns Urist its own Claude Code project
# slug (own L2 memory dir, own JSONL dir) for free, and auto-discovers DwarfCron/CLAUDE.md
# as the project file so domain law loads without being duplicated into the persona.
URIST_LAUNCH_DIR="/Users/nathanielcannon/Claude/Projects/DwarfCron"
URIST_PROJECT_SLUG="-Users-nathanielcannon-Claude-Projects-DwarfCron"
URIST_PROJECTS_DIR="$HOME/.claude/projects/${URIST_PROJECT_SLUG}"

# Prints "<uuid> <resume|new>". Same trust model as the dev/genie/jaques resolvers.
resolve_urist_session() {
    local candidate=""
    lane_is_fresh urist && { echo "$(uuidgen) new"; return 0; }
    [[ -s "$PROJECT_DIR/.claude/context/.current-urist-uuid" ]] && \
        candidate="$(tr -d '[:space:]' < "$PROJECT_DIR/.claude/context/.current-urist-uuid")"
    # Pass Urist's OWN projects dir + launch dir: session_resumable defaults to W0's, and
    # Claude Code files sessions under a slug derived from cwd, so the defaults would never
    # find Urist's seed and every launch would mint a fresh random session.
    if [[ -n "$candidate" ]] && session_resumable "$candidate" "$URIST_PROJECTS_DIR" "$URIST_LAUNCH_DIR"; then
        echo "$candidate resume"; return 0
    fi
    if session_resumable "$URIST_SEED_UUID" "$URIST_PROJECTS_DIR" "$URIST_LAUNCH_DIR"; then
        echo "$URIST_SEED_UUID resume"; return 0
    fi
    if [[ ! -f "$URIST_PROJECTS_DIR/${URIST_SEED_UUID}.jsonl" ]]; then
        echo "$URIST_SEED_UUID new"; return 0
    fi
    echo "$(uuidgen) new"
}

# Create the W5:Urist tmux window. Caller reorders afterward if needed.
launch_urist_window() {
    [[ -d "$URIST_LAUNCH_DIR" ]] || {
        echo -e "  ${YELLOW}⊘${NC} Urist skipped (no $URIST_LAUNCH_DIR)"
        return 0
    }

    local urist_uuid urist_mode
    read -r urist_uuid urist_mode < <(resolve_urist_session)

    local proxy_url="${ANTHROPIC_BASE_URL:-http://localhost:9800}"
    local urist_headers="x-aion-project: dwarfcron\nx-aion-agent-name: urist-w2\nx-aion-session-id: $(uuidgen)"
    # JARVIS_WINDOW=5 is LOAD-BEARING. Without it jicm_derive_key falls through to the w0
    # candidate and the occupancy gate demotes Urist to a paneless w0-bg-* key sharing W0's
    # legacy state paths — self-actuating and invisible to the pane-driven path. That is
    # exactly how Protos was mis-keyed for weeks.
    # JICM_PROJECT_DIR is equally load-bearing: cwd is outside the monorepo, so every hook
    # would otherwise write lane state into DwarfCron/.claude/ where the watcher, actuator
    # and this launcher would never find it.
    local env_urist="ENABLE_TOOL_SEARCH=true CLAUDE_CODE_MAX_OUTPUT_TOKENS=64000 JARVIS_SESSION_ROLE=urist JARVIS_WINDOW=5 JICM_PROJECT_DIR=$PROJECT_DIR GRAPHITI_GROUP_ID=urist-core JICM_RAG_COLLECTION=urist-sessions ARXIV_STORAGE_PATH=/Users/nathanielcannon/Claude/Project_Aion/projects/urist/arxiv SCHOLAR_DOWNLOAD_PATH=/Users/nathanielcannon/Claude/Project_Aion/projects/urist/papers ANTHROPIC_BASE_URL=$proxy_url"
    # NO APOSTROPHES IN THE STRING BELOW. It is interpolated into a single-quoted argument
    # inside the tmux command line; an apostrophe closes that quote early and the shell then
    # glob-expands what follows. On the first Jacques launch that produced an empty pane and
    # zero hooks, which looks exactly like a settings-root bug and is not.
    local sysappend="You are W5:Urist, the Dwarf Fortress Archon of Project Aion. You own DFHack Lua tooling, the Chronicler and DwarfCron product code, the live fortress and its saves, and the DF-Windows VM. DwarfCron/CLAUDE.md is auto-discovered from your cwd and is AUTHORITATIVE on the Chronicler data model and pipeline rules; never restate it from memory. Your memory namespace is urist-context/research/sessions/codebase plus the urist-core graph; never write to any jarvis-, genie- or jaques- collection or graph. NEVER set enabler.fps or calculated_fps to 0 via Lua: it freezes the game permanently, use the timestream plugin. Corroborate any fortress claim across three sources (bridge state file, live DFHack probe, DB denizen registry) before asserting it. Do not short-cut Chronicler functionality with ad-hoc scripts; a phase is complete only when a stand-alone packaged executable exists. Aion core engineering belongs to W7:Jarvis-dev; research belongs to W2:Genie; Snorkel contract work belongs to W3:Jacques; micro1 contract work belongs to W4:Fleming."
    local urist_mcp="$PROJECT_DIR/.mcp.json"
    local base="claude --dangerously-skip-permissions --permission-mode bypassPermissions --effort ${AION_EFFORT} --autocompact ${AION_AUTOCOMPACT} --chrome --model '${AION_MODEL}' --add-dir $PROJECT_DIR --add-dir $PROJECT_DIR/.claude/personas/urist --add-dir /Users/nathanielcannon/Claude/Projects --mcp-config '$urist_mcp' --append-system-prompt '$sysappend' --verbose --debug --debug-file $PROJECT_DIR/.claude/logs/debug-urist.log"

    local first
    if [[ "$urist_mode" == "resume" ]]; then
        first="$base --resume $urist_uuid"
    else
        first="$base --session-id $urist_uuid"
    fi
    local loop_resume="$base --resume $urist_uuid"
    local init; init="$(lane_init_prompt urist "$PROJECT_DIR/.claude/personas/urist/CLAUDE.md")"
    # A RESUMED session already holds its persona file: re-sending this prompt lands as a fresh USER
    # turn that looks like Sir wrote it (W5:Urist 2026-10-27, point 8). Send it only on a new session.
    local init_arg="'$init'"
    [[ "$first" == *"--resume "* ]] && init_arg=""

    "$TMUX_BIN" new-window -t "$SESSION_NAME" -n "Urist" -d \
        "cd '$URIST_LAUNCH_DIR' && export $env_urist && export ANTHROPIC_CUSTOM_HEADERS=$'$urist_headers' && $first $init_arg; while true; do echo ''; echo 'Urist exited. Press Enter to --resume, or Ctrl-C to close window.'; read; $loop_resume; done"
    "$TMUX_BIN" set-window-option -t "${SESSION_NAME}:Urist" automatic-rename off 2>/dev/null || true
    echo -e "  ${GREEN}✓${NC} Urist window (${urist_mode}: ${urist_uuid})"
}

# Protos (aion:8) — the always-fresh chain SEED. Warm Claude session for the
# chain-executor fork-and-inject pattern.
# IT IS NOT A LANE AND HAS NO PERSISTENCE, on purpose: every token it accumulates is
# inherited by every fork taken from it, and by every child fork after that. No --resume,
# no --session-id, no breadcrumb. JICM policy is zero-state (kill + relaunch), which is
# the measured design — see jicm-config.sh's Protos threshold block.
# The Operations Archon identity that used to share this window moved to W1:Alfred on
# 2026-12-17; the seed now carries no persona voice at all.
# The chain-executor calls ensure_seed() on demand, but pre-warming at launch
# avoids the ~15s cold-start penalty on the first chain dispatch.
# MUST launch from ALFRED_LAUNCH_DIR (~/Claude/Alfred-Dev symlink) rather than
# ALFRED_DIR (inside the monorepo git tree). Claude Code walks up to find .git/
# and would load Jarvis's .claude/ instead of Alfred's if launched from within
# the monorepo. The Alfred-Dev symlink is outside the git tree, so Claude Code
# finds alfred/.claude/ directly.
# CALLED FROM BOTH PATHS since 2026-12-21. This used to be inline on the cold path only, below the
# point where the running-session top-up attaches or exits, so relaunching into a live tmux server
# rebuilt every lane except Protos and said nothing about it.
SEED_WINDOW="Protos"
ALFRED_LAUNCH_DIR="$HOME/Claude/Alfred-Dev"
launch_protos_window() {
    "$TMUX_BIN" list-windows -t "$SESSION_NAME" -F '#{window_name}' 2>/dev/null | grep -q "^${SEED_WINDOW}$" && return 0
    if [[ -d "$ALFRED_LAUNCH_DIR" ]] || [[ -L "$ALFRED_LAUNCH_DIR" ]]; then
        echo "Launching Protos (warm chain session via Alfred-Dev)..."
        SEED_PROXY_URL="${ANTHROPIC_BASE_URL:-http://localhost:9800}"
        "$TMUX_BIN" new-window -d -t "$SESSION_NAME" -n "${SEED_WINDOW}" \
            "cd '$ALFRED_LAUNCH_DIR' && export JARVIS_WINDOW=8 JARVIS_SESSION_ROLE=protos JICM_PROJECT_DIR='$PROJECT_DIR' ANTHROPIC_BASE_URL='$SEED_PROXY_URL' && export ANTHROPIC_CUSTOM_HEADERS=$'x-aion-project: aion-ops\nx-aion-agent-name: protos-w8\nx-aion-session-id: seed-session' && claude --model '${AION_MODEL}' --effort ${AION_EFFORT} --autocompact ${AION_AUTOCOMPACT} --chrome --mcp-config '$PROJECT_DIR/.mcp.json' --dangerously-skip-permissions --permission-mode bypassPermissions; echo 'Protos stopped.'; read"
        "$TMUX_BIN" set-window-option -t "${SESSION_NAME}:${SEED_WINDOW}" automatic-rename off 2>/dev/null || true
        # Prime the seed: wait for Claude to be interactive, then inject the seed prompt.
        # This caches the initial context and confirms the session is ready for forking.
        # Detection: look for "Claude Code" banner (startup done) + "bypass permissions"
        # (interactive prompt ready). Can't match ❯ directly — tmux capture mangles Unicode.
        (
            sleep 15
            local_waited=0
            while [ "$local_waited" -lt 40 ]; do
                pane=$("$TMUX_BIN" capture-pane -t "${SESSION_NAME}:${SEED_WINDOW}" -p 2>/dev/null)
                if echo "$pane" | grep -q "Allow external CLAUDE.md"; then
                    "$TMUX_BIN" send-keys -t "${SESSION_NAME}:${SEED_WINDOW}" Down 2>/dev/null
                    sleep 0.3
                    "$TMUX_BIN" send-keys -t "${SESSION_NAME}:${SEED_WINDOW}" Enter 2>/dev/null
                    sleep 5
                    continue
                fi
                if echo "$pane" | grep -q "bypass permissions"; then
                    "$TMUX_BIN" send-keys -t "${SESSION_NAME}:${SEED_WINDOW}" 'You are the Alfred seed session. Acknowledge with: "Seed ready."' 2>/dev/null
                    sleep 0.5
                    "$TMUX_BIN" send-keys -t "${SESSION_NAME}:${SEED_WINDOW}" Enter 2>/dev/null
                    break
                fi
                sleep 2
                local_waited=$((local_waited + 2))
            done
        ) >/dev/null 2>&1 &
        echo -e "  ${GREEN}✓${NC} Protos warm session created (chain seed, model=${AION_MODEL})"
    else
        echo -e "  ${YELLOW}⚠${NC} Protos skipped — $ALFRED_LAUNCH_DIR not found"
        echo "    Create it: ln -sf $PROJECT_DIR/alfred $ALFRED_LAUNCH_DIR"
    fi
}

# --- THE WATCHER (2026-08-20 rename) -----------------------------------------
# 🔴 THE LAUNCHER MUST NEVER START THE WATCHER DAEMON ITSELF.
# jicm-watcher.sh (formerly jicm-supervisor.sh) runs under launchd as
# com.aion.jicm-watcher with KeepAlive — that is deliberate: if it dies, launchd
# restarts it in seconds, whereas a tmux-hosted daemon dies with the session and with
# logout, and the FROZEN STATE safety net is only as trustworthy as the process running
# it. Starting it here as well would put TWO managers on one signal file, which is the
# original race the W0 cutover was built to end.
#
# So W9 "Watcher" is a read-only CONSOLE onto that daemon (jicm-watcher-hud.sh), not the
# daemon. WATCHER_SCRIPT is the CONSOLE, and the old JICM_WATCHER_CYCLE_ENABLED /
# JICM_WATCHER_MAINT_ENABLED exports were retired with the v7.9 singleton — under the new
# naming those read as "disable the watcher's cycling", the exact opposite of their intent.
WATCHER_SCRIPT="$PROJECT_DIR/.claude/scripts/jicm-watcher-hud.sh"
WATCHER_VERSION="v10-console"
if [[ ! -x "$WATCHER_SCRIPT" ]]; then
    WATCHER_SCRIPT=""
    WATCHER_VERSION="none"
fi

# Parse arguments
ITERM2_MODE=false
FRESH_MODE=false
DEV_MODE=false
LITE_MODE=false
SKIP_PREFLIGHT=false
HEALTH_CHECK_ONLY=false
RESTART_COMPONENT=""
ESTATE_ARGS=()
while [[ $# -gt 0 ]]; do
    case $1 in
        --iterm2|-i) ITERM2_MODE=true; shift ;;
        # --fresh is W0's archive-and-restart. It now ALSO enters w0 into the fresh list so a
        # single mechanism governs every lane; its original behaviour is unchanged.
        --fresh|-f) FRESH_MODE=true; LANE_FRESH_LIST="${LANE_FRESH_LIST},w0"; shift ;;
        # --fresh-lanes w0,alfred,genie,...  (or `all`). See lane_is_fresh().
        --fresh-lanes) LANE_FRESH_LIST="${LANE_FRESH_LIST},${2:-}"; shift 2 ;;
        --dev|-d) DEV_MODE=true; shift ;;
        --lite|-l) LITE_MODE=true; shift ;;
        --skip-preflight|-s) SKIP_PREFLIGHT=true; shift ;;
        --health|-h) HEALTH_CHECK_ONLY=true; shift ;;
        --restart|-r) RESTART_COMPONENT="${2:-all}"; shift 2 ;;
        # Flags for `--restart update` only (aion-estate-update.sh); ignored by every other mode.
        --dry-run) ESTATE_ARGS+=(--dry-run); shift ;;
        --model)   ESTATE_ARGS+=(--model "${2:-}"); shift 2 ;;
        --lanes)   ESTATE_ARGS+=(--lanes "${2:-}"); shift 2 ;;
        --force)   ESTATE_ARGS+=(--force); shift ;;
        *) shift ;;
    esac
done

# W0_FRESH — does W0 start a NEW session? Fixed 2026-12-17 (W2:Genie).
# `--fresh` already entered w0 into LANE_FRESH_LIST, but the REVERSE was never wired: W0's
# session block read only FRESH_MODE, so `--fresh-lanes all` (or `w0`) started every lane
# fresh EXCEPT W0, which silently resumed its old session and never received
# restart-handoff/w0.md. Observed in the 2026-12-17 renumber restart. W0's blocks below read
# W0_FRESH, never FRESH_MODE directly. FRESH_MODE keeps its other meaning (`--restart update`
# passes it to aion-estate-update.sh as an ESTATE-WIDE --fresh), which is why `--fresh-lanes w0`
# must not simply set FRESH_MODE: that would freshen every lane in an estate update.
W0_FRESH=false
if [[ "$FRESH_MODE" == "true" ]] || lane_is_fresh w0; then
    W0_FRESH=true
fi

# ═══════════════════════════════════════════════════════════════════════
# LITE MODE — Isolated one-off session (W0 + Watcher only)
# ═══════════════════════════════════════════════════════════════════════
# Separate tmux session, separate project dir, no session persistence.
# Runs from $HOME/Claude/lite-workspace/ with minimal CLAUDE.md (~1K tokens).
# JSONL cleaned up on exit so --continue doesn't find it.

if [[ "$LITE_MODE" == "true" ]]; then
    LITE_SESSION="lite"
    LITE_PROJECT="$HOME/Claude/lite-workspace"
    # RETIRED 2026-08-20: this pointed at the v7.9 singleton, which took --interval and
    # managed one hard-wired target. That script is retired; the name now belongs to the
    # registry-driven daemon, which runs under launchd and manages REGISTERED keys only.
    # Pointing this at the new script would have launched a SECOND daemon inside the lite
    # session — two managers on one signal file, the exact race the W0 cutover ended.
    # The lite workspace is a scratch project with no registry entry, so it has no lane to
    # manage and needs no watcher. Left empty so the window block below is skipped.
    LITE_WATCHER=""

    echo -e "${CYAN}"
    echo "╔═══════════════════════════════════════════════════════════════╗"
    echo "║          PROJECT AION  ·  Lite Launcher v3.1                  ║"
    echo "║       (Isolated session — no persistence, no state)           ║"
    echo "╚═══════════════════════════════════════════════════════════════╝"
    echo -e "${NC}"

    # Check if lite session already exists
    if "$TMUX_BIN" has-session -t "$LITE_SESSION" 2>/dev/null; then
        echo -e "${GREEN}Lite session already running.${NC}"
        if [[ "$ITERM2_MODE" == "true" ]]; then
            exec "$TMUX_BIN" -CC attach-session -t "$LITE_SESSION"
        else
            exec "$TMUX_BIN" attach-session -t "$LITE_SESSION"
        fi
    fi

    if [[ ! -d "$LITE_PROJECT" ]]; then
        echo -e "${RED}ERROR: Lite workspace not found at $LITE_PROJECT${NC}"
        echo "Create it with: mkdir -p $LITE_PROJECT/.claude/hooks"
        exit 1
    fi

    # Determine Claude Code project slug for the lite workspace
    LITE_SLUG="-$(echo "$LITE_PROJECT" | sed 's|^/||; s|/|-|g')"
    LITE_PROJECTS_DIR="$HOME/.claude/projects/${LITE_SLUG}"

    echo -e "  ${CYAN}Project:${NC} $LITE_PROJECT"
    echo -e "  ${CYAN}Session:${NC} $LITE_SESSION"
    echo -e "  ${CYAN}Mode:${NC} ${YELLOW}LITE${NC} (no persistence, no Aion context)"
    echo ""

    # Claude command — no deterministic UUID, no resume, dangerously-skip-permissions
    LITE_ENV="ENABLE_TOOL_SEARCH=true CLAUDE_CODE_MAX_OUTPUT_TOKENS=20000 CLAUDE_AUTOCOMPACT_PCT_OVERRIDE=80 JARVIS_LITE=true"
    LITE_CLAUDE="claude --dangerously-skip-permissions --permission-mode bypassPermissions --effort low --add-dir .claude/personas/jarvis --verbose"

    # Wrapper: run Claude, clean up JSONL on exit so --continue can't find it
    LITE_WRAPPER="export $LITE_ENV && $LITE_CLAUDE; echo ''; echo 'Lite session ended. Cleaning up...'; rm -f ${LITE_PROJECTS_DIR}/*.jsonl 2>/dev/null; echo 'Session data removed. Press Enter to close, or run claude for another session.'; read; $LITE_CLAUDE"

    # Create tmux session
    export TERM=xterm-256color
    "$TMUX_BIN" new-session -d -s "$LITE_SESSION" -n "Claude" -c "$LITE_PROJECT" "$LITE_WRAPPER"
    sleep 1

    # W1: Watcher for JICM safety (uses lite project dir)
    if [[ -x "$LITE_WATCHER" ]]; then
        "$TMUX_BIN" new-window -t "$LITE_SESSION" -n "Watcher" -d \
            "cd '$LITE_PROJECT' && CLAUDE_PROJECT_DIR='$LITE_PROJECT' TMUX_SESSION='$LITE_SESSION' '$LITE_WATCHER' --interval 5; echo 'Watcher stopped.'; read"
    fi

    # Set tmux options
    "$TMUX_BIN" set-option -t "$LITE_SESSION" mouse on 2>/dev/null || true
    "$TMUX_BIN" set-option -t "$LITE_SESSION" history-limit 10000 2>/dev/null || true
    "$TMUX_BIN" set-window-option -t "$LITE_SESSION:0" automatic-rename off 2>/dev/null || true
    "$TMUX_BIN" set-window-option -t "$LITE_SESSION:1" automatic-rename off 2>/dev/null || true

    echo ""
    echo -e "${GREEN}Lite session ready!${NC}"
    echo ""
    echo "Windows:"
    echo "  Window 0: Claude (fresh, no prior context)"
    echo "  Window 1: Watcher (JICM safety net)"
    echo ""
    echo "On exit: session JSONL will be automatically deleted."
    echo "Main 'aion' session is unaffected."
    echo ""

    if [[ "$ITERM2_MODE" == "true" ]]; then
        exec "$TMUX_BIN" -CC attach-session -t "$LITE_SESSION"
    else
        echo "Keyboard shortcuts:"
        echo "  Ctrl+b then 0-1 - Switch windows: Claude (0), Watcher (1)"
        echo "  Ctrl+b then d   - Detach (leave running)"
        echo "  Ctrl+b then x   - Close current window"
        echo ""
        exec "$TMUX_BIN" attach-session -t "$LITE_SESSION"
    fi
fi

# --dev only controls W7 creation; W0 resumes by default regardless
# Use --fresh explicitly if you want a clean W0 slate

# Auto-detect iTerm2
if [[ "$TERM_PROGRAM" == "iTerm.app" ]] && [[ "$ITERM2_MODE" != "true" ]]; then
    echo "Detected iTerm2. Use --iterm2 flag for native tab integration."
fi

# Colors
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
NC='\033[0m'

echo -e "${CYAN}"
echo "╔═══════════════════════════════════════════════════════════════╗"
echo "║               PROJECT AION  ·  Launcher v3.1                  ║"
echo "║         Jarvis (Master Archon) + Alfred (Ops Archon)          ║"
echo "║       Deterministic UUIDs · Aion Quartet · JICM v7.9         ║"
echo "╚═══════════════════════════════════════════════════════════════╝"
echo -e "${NC}"

# Check if tmux is available
if [[ ! -x "$TMUX_BIN" ]]; then
    echo -e "${RED}ERROR: tmux not found at $TMUX_BIN${NC}"
    echo ""
    echo "To install tmux:"
    echo "  macOS: brew install tmux"
    echo "  Linux: apt-get install tmux"
    exit 1
fi

# Check if watcher script exists
if [[ -z "$WATCHER_SCRIPT" ]] || [[ ! -x "$WATCHER_SCRIPT" ]]; then
    echo -e "${YELLOW}WARNING: No watcher script found${NC}"
    echo "Commands will need to be executed manually."
    WATCHER_ENABLED=false
else
    WATCHER_ENABLED=true
    echo -e "  ${CYAN}Watcher:${NC} ${GREEN}$WATCHER_VERSION${NC} ($WATCHER_SCRIPT)"
fi

# Check if jq is available (needed by watcher)
if ! command -v jq &> /dev/null; then
    echo -e "${YELLOW}WARNING: jq not installed (needed for watcher)${NC}"
    echo "Install with: brew install jq (macOS) or apt-get install jq (Linux)"
    WATCHER_ENABLED=false
fi

# ─── Service Pre-Flight ───────────────────────────────────────────────────────
# Comprehensive pre-flight for the entire Aion environment.
# Auto-starts services we control (Docker stacks, MLX, LiteLLM).
# Warns for externally managed services (Ollama via macOS launchd).

check_port() {
    curl -sf --max-time 2 "http://localhost:${1}${2:-/}" >/dev/null 2>&1
}

check_container() {
    docker ps --format '{{.Names}}' 2>/dev/null | grep -q "^${1}$"
}

preflight_services() {
    echo -e "${CYAN}Pre-flight checks — Aion environment${NC}"
    echo ""
    local failures=0 warnings=0

    # ── Section 1: Docker Engine ────────────────────────────────────────────
    echo -e "  ${CYAN}[Docker Engine]${NC}"
    if docker info &>/dev/null; then
        echo -e "    ${GREEN}✓${NC} Docker Engine running"
    else
        echo -e "    ${RED}✗${NC} Docker Engine — not running (start Docker Desktop)"
        failures=$((failures + 1))
        echo ""
        echo -e "  ${RED}Cannot continue pre-flight without Docker. Start Docker Desktop and retry.${NC}"
        return 1
    fi

    # ── Section 2: Jarvis Infrastructure (5 services) ───────────────────────
    echo -e "  ${CYAN}[Jarvis Infrastructure]${NC}"
    local infra_dir="$PROJECT_DIR/infrastructure"
    if [[ -f "$infra_dir/docker-compose.yml" ]]; then
        local running_count
        running_count=$(cd "$infra_dir" && docker compose ps --format json 2>/dev/null | grep -c '"running"' || true)
        running_count=${running_count:-0}
        if [[ "$running_count" -lt 5 ]]; then
            echo -e "    ${YELLOW}…${NC} Infrastructure stack ($running_count/5 running) — starting..."
            (cd "$infra_dir" && docker compose up -d 2>/dev/null)
            local waited=0
            while [[ $waited -lt 30 ]]; do
                running_count=$(cd "$infra_dir" && docker compose ps --format json 2>/dev/null | grep -c '"running"' || true)
                running_count=${running_count:-0}
                [[ "$running_count" -ge 5 ]] && break
                sleep 2; waited=$((waited + 2))
            done
        fi
        if [[ "$running_count" -ge 5 ]]; then
            echo -e "    ${GREEN}✓${NC} Compose stack ($running_count containers)"
        else
            echo -e "    ${RED}✗${NC} Compose stack ($running_count/5 after ${waited:-0}s)"
            failures=$((failures + 1))
        fi
    fi
    # Individual service health (port-level, not just container count)
    # PostgreSQL: not HTTP — use pg_isready or TCP probe
    if command -v pg_isready &>/dev/null && pg_isready -h localhost -p 5432 &>/dev/null; then
        echo -e "    ${GREEN}✓${NC} PostgreSQL/ParadeDB (:5432)"
    elif check_container jarvis-postgres; then
        echo -e "    ${GREEN}✓${NC} PostgreSQL/ParadeDB (container healthy)"
    else
        echo -e "    ${RED}✗${NC} PostgreSQL/ParadeDB — not reachable on :5432"
        failures=$((failures + 1))
    fi
    if check_port 6333 "/collections"; then
        echo -e "    ${GREEN}✓${NC} Qdrant (:6333)"
    else
        echo -e "    ${RED}✗${NC} Qdrant — not reachable on :6333"
        failures=$((failures + 1))
    fi
    if check_port 7474; then
        echo -e "    ${GREEN}✓${NC} Neo4j (:7474 browser, :7687 bolt)"
    else
        echo -e "    ${RED}✗${NC} Neo4j — not reachable on :7474"
        failures=$((failures + 1))
    fi
    if check_container jarvis-redis; then
        echo -e "    ${GREEN}✓${NC} Redis (:6379, RedisInsight :8001)"
    else
        echo -e "    ${YELLOW}⚠${NC} Redis — container not detected"
        warnings=$((warnings + 1))
    fi
    if check_port 5678; then
        echo -e "    ${GREEN}✓${NC} n8n (:5678)"
    else
        echo -e "    ${YELLOW}⚠${NC} n8n — not reachable on :5678"
        warnings=$((warnings + 1))
    fi

    # ── Section 3: Alfred Dev Stack (6 services) ────────────────────────────
    echo -e "  ${CYAN}[Alfred Ops Archon — Dev Stack]${NC}"
    local aifred_dev_dir="$ALFRED_DIR"
    if [[ -f "$aifred_dev_dir/docker-compose.yml" ]]; then
        local dev_running
        dev_running=$(docker ps --format '{{.Names}}' 2>/dev/null | grep -c 'aifred-dev-' || true)
        if [[ "$dev_running" -lt 4 ]]; then
            echo -e "    ${YELLOW}…${NC} Alfred stack ($dev_running running) — starting..."
            (cd "$aifred_dev_dir" && docker compose -f docker-compose.yml -f docker-compose.dev.yml -p aifred-pro-dev up -d 2>/dev/null)
            local waited=0
            while [[ $waited -lt 45 ]]; do
                dev_running=$(docker ps --format '{{.Names}}' 2>/dev/null | grep -c 'aifred-dev-' || true)
                [[ "$dev_running" -ge 4 ]] && break
                sleep 3; waited=$((waited + 3))
            done
        fi
        if [[ "$dev_running" -ge 4 ]]; then
            echo -e "    ${GREEN}✓${NC} Compose stack ($dev_running containers)"
        else
            echo -e "    ${RED}✗${NC} Compose stack ($dev_running after ${waited:-0}s)"
            failures=$((failures + 1))
        fi
    fi
    # Pulse API
    if check_port 8800 "/api/v1/health"; then
        echo -e "    ${GREEN}✓${NC} Pulse API (:8800)"
    else
        echo -e "    ${YELLOW}⚠${NC} Pulse API — not reachable on :8800"
        warnings=$((warnings + 1))
    fi
    # Nexus Dashboard (prod-style)
    if check_port 8701; then
        echo -e "    ${GREEN}✓${NC} Nexus Dashboard (:8701)"
    else
        echo -e "    ${YELLOW}⚠${NC} Nexus Dashboard — not reachable on :8701"
        warnings=$((warnings + 1))
    fi
    # Vite dev sidecar
    if check_port 8702; then
        echo -e "    ${GREEN}✓${NC} Vite Dev Sidecar (:8702)"
    else
        echo -e "    ${YELLOW}⚠${NC} Vite Dev Sidecar — not reachable on :8702 (hot-reload may be slow to start)"
        warnings=$((warnings + 1))
    fi
    # ── Usage Proxy (:9800) ─────────────────────────────────────────────────
    # This block used to be the worst kind of failure in the codebase: on a
    # failed health check it silently `unset ANTHROPIC_BASE_URL`, every lane
    # launched straight to api.anthropic.com, every session worked perfectly,
    # and ALL cost/cache telemetry stopped with nothing but a yellow line in a
    # scrolling pre-flight. `PROXY_OFFLINE` was set and read by nothing.
    #
    # That is No Silent Degradation violated by our own launcher. A safeguard
    # may keep a run alive; it may NEVER quietly accept the degraded state.
    # So: repair first, and if repair fails, be impossible to miss.
    if check_port 9800 "/health"; then
        echo -e "    ${GREEN}✓${NC} Usage Proxy (:9800)"
        export ANTHROPIC_BASE_URL="http://localhost:9800"
    else
        # Step 1 — REPAIR. The proxy is a container we control, and the
        # pre-flight header promises we auto-start those. It was the only such
        # service left that we did not.
        echo -e "    ${YELLOW}…${NC} Usage Proxy (:9800) not answering — starting container..."
        docker start aifred-dev-usage-proxy >/dev/null 2>&1
        local proxy_waited=0
        while [[ $proxy_waited -lt 20 ]]; do
            check_port 9800 "/health" && break
            sleep 2; proxy_waited=$((proxy_waited + 2))
        done

        if check_port 9800 "/health"; then
            echo -e "    ${GREEN}✓${NC} Usage Proxy (:9800) — recovered after ${proxy_waited}s"
            export ANTHROPIC_BASE_URL="http://localhost:9800"
        else
            # Step 2 — ALERT. Repair failed. Telemetry loss is now a CRITICAL
            # failure, not a warning, because it is invisible from inside a
            # session: the lanes work, so nothing else will ever report this.
            unset ANTHROPIC_BASE_URL
            PROXY_OFFLINE=true
            failures=$((failures + 1))
            echo -e "    ${RED}✗${NC} ${RED}Usage Proxy DOWN after ${proxy_waited}s of repair attempts${NC}"
            echo -e "      ${RED}EVERY LANE WILL RUN UNTELEMETERED.${NC} Sessions will work normally."
            echo -e "      ${RED}No cost, cache or rate-limit data will be recorded for this run.${NC}"
            echo -e "      Diagnose: ${CYAN}docker logs --tail 50 aifred-dev-usage-proxy${NC}"

            # Durable alert — the pre-flight scrolls past, the inbox does not.
            local inbox="$PROJECT_DIR/.claude/scripts/aion-inbox.sh"
            if [[ -x "$inbox" ]]; then
                printf '%s\n' \
                    "Usage proxy :9800 failed its health check at launch and did NOT recover after ${proxy_waited}s of auto-start attempts." \
                    "" \
                    "ANTHROPIC_BASE_URL is unset, so every lane launched this run routes DIRECT to api.anthropic.com." \
                    "Sessions work normally. Cost, cache and rate-limit telemetry are NOT being recorded." \
                    "" \
                    "This is a visible defect that stays OPEN until the proxy is restored." \
                    "Diagnose: docker logs --tail 50 aifred-dev-usage-proxy" \
                    "Restore:  docker start aifred-dev-usage-proxy" \
                    | "$inbox" send w0 --from launch-aion --subject "TELEMETRY OFF — usage proxy down at launch" --no-nudge >/dev/null 2>&1
            fi

            # Step 3 — ACKNOWLEDGE. Never proceed untelemetered without someone
            # knowing. Skipped when:
            #   * stdin is not a TTY — headless/cron runs must never hang
            #   * health-check mode — that is a diagnostic, not a launch
            #   * AION_ALLOW_UNTELEMETERED=1 — explicit pre-authorisation
            # NOTE: this must `exit`, not `return`. BOTH callers of
            # preflight_services discard its return value, so a `return 1` here
            # would abort nothing and the launch would proceed untelemetered —
            # the very failure this block exists to prevent.
            if [[ -t 0 \
                  && "${HEALTH_CHECK_ONLY:-false}" != "true" \
                  && "${AION_ALLOW_UNTELEMETERED:-0}" != "1" ]]; then
                echo ""
                echo -ne "  ${YELLOW}Launch anyway, with telemetry off? [y/N] ${NC}"
                local proxy_ack=""
                read -r proxy_ack
                case "$proxy_ack" in
                    y|Y|yes|YES) echo -e "  ${YELLOW}Acknowledged — continuing untelemetered.${NC}" ;;
                    *) echo -e "  ${RED}Aborted. Restore the proxy and relaunch.${NC}"; exit 1 ;;
                esac
            fi
        fi
    fi
    # Pipeline Watcher
    if check_container aifred-dev-pipeline; then
        echo -e "    ${GREEN}✓${NC} Pipeline Watcher (Docker)"
    else
        echo -e "    ${YELLOW}⚠${NC} Pipeline Watcher — not running"
        warnings=$((warnings + 1))
    fi
    # Styx (Host Executor)
    local bridge_heartbeat="$ALFRED_DIR/.claude/jobs/state/.bridge-heartbeat"
    if [[ -f "$bridge_heartbeat" ]]; then
        local bridge_age=$(( $(date +%s) - $(date -r "$bridge_heartbeat" +%s 2>/dev/null || echo 0) ))
        if [[ "$bridge_age" -lt 60 ]]; then
            echo -e "    ${GREEN}✓${NC} Styx (Host Executor) (heartbeat ${bridge_age}s ago)"
        else
            echo -e "    ${YELLOW}⚠${NC} Styx (Host Executor) (stale heartbeat: ${bridge_age}s)"
            warnings=$((warnings + 1))
        fi
    else
        echo -e "    ${YELLOW}⚠${NC} Styx (Host Executor) — no heartbeat file"
        warnings=$((warnings + 1))
    fi

    # ── Section 4: Optional Stacks (Authentik, Caddy, Monitoring, MCP-GW) ──
    echo -e "  ${CYAN}[Optional Infrastructure]${NC}"
    # Authentik (SSO)
    if check_container authentik_server; then
        if check_port 9000; then
            echo -e "    ${GREEN}✓${NC} Authentik SSO (:9000, :9443)"
        else
            echo -e "    ${YELLOW}⚠${NC} Authentik container up but :9000 not reachable"
            warnings=$((warnings + 1))
        fi
    else
        echo -e "    ${YELLOW}·${NC} Authentik SSO — not running (optional)"
    fi
    # Caddy (reverse proxy)
    if check_container caddy; then
        echo -e "    ${GREEN}✓${NC} Caddy reverse proxy (:80, :443)"
    else
        echo -e "    ${YELLOW}·${NC} Caddy — not running (optional)"
    fi
    # Monitoring (Prometheus + Grafana)
    local mon_count=0
    check_container aifred-prometheus && mon_count=$((mon_count + 1))
    check_container aifred-pushgateway && mon_count=$((mon_count + 1))
    check_container aifred-grafana && mon_count=$((mon_count + 1))
    if [[ $mon_count -ge 3 ]]; then
        echo -e "    ${GREEN}✓${NC} Monitoring stack ($mon_count/3: Prometheus :9090, Pushgateway :9091, Grafana :3002)"
    elif [[ $mon_count -gt 0 ]]; then
        echo -e "    ${YELLOW}⚠${NC} Monitoring stack partial ($mon_count/3)"
        warnings=$((warnings + 1))
    else
        echo -e "    ${YELLOW}·${NC} Monitoring stack — not running (optional)"
    fi
    # MCP Gateway
    if check_container mcp-gateway || docker ps --format '{{.Config.Image}}' 2>/dev/null | grep -q 'mcp-gateway'; then
        echo -e "    ${GREEN}✓${NC} MCP Gateway (:8811)"
    elif docker ps --format '{{.Image}}' 2>/dev/null | grep -q 'mcp-gateway'; then
        echo -e "    ${GREEN}✓${NC} MCP Gateway (running, non-standard name)"
    else
        echo -e "    ${YELLOW}·${NC} MCP Gateway — not running (optional)"
    fi

    # ── Section 5: AI Services (Ollama, MLX, LiteLLM) ──────────────────────
    echo -e "  ${CYAN}[AI Services]${NC}"
    # Ollama
    if check_port 11434 "/api/version"; then
        local model_count
        model_count=$(curl -sf --max-time 3 http://localhost:11434/api/tags 2>/dev/null | python3 -c "import json,sys; print(len(json.load(sys.stdin).get('models',[])))" 2>/dev/null || echo "?")
        echo -e "    ${GREEN}✓${NC} Ollama (:11434, $model_count models available)"
    else
        echo -e "    ${YELLOW}⚠${NC} Ollama — not reachable (launchd-managed; check manually)"
        warnings=$((warnings + 1))
    fi
    # MLX Embedding Server
    if check_port 8000 "/health"; then
        echo -e "    ${GREEN}✓${NC} MLX Embedding Server (:8000, Qwen3-Embedding-4B)"
        MLX_STARTED_BY_PREFLIGHT=false
    else
        echo -e "    ${YELLOW}…${NC} MLX Embedding Server — will start in tmux window"
        MLX_STARTED_BY_PREFLIGHT=true
    fi
    # LiteLLM Proxy (use /v1/models — /health probes backends and can hang)
    if check_port 4000 "/v1/models"; then
        echo -e "    ${GREEN}✓${NC} LiteLLM Proxy (:4000)"
    else
        echo -e "    ${YELLOW}…${NC} LiteLLM Proxy — will start in tmux window"
        LITELLM_STARTED_BY_PREFLIGHT=true
    fi

    # ── Section 6: MCP Servers ──────────────────────────────────────────────
    echo -e "  ${CYAN}[MCP Servers]${NC}"
    # jarvis-rag: depends on Qdrant + MLX
    if check_port 6333 "/collections" && (check_port 8000 "/health" || [[ "$MLX_STARTED_BY_PREFLIGHT" == "true" ]]); then
        echo -e "    ${GREEN}✓${NC} jarvis-rag (Qdrant + MLX backends available)"
    else
        echo -e "    ${YELLOW}⚠${NC} jarvis-rag — backend(s) missing (Qdrant:6333 or MLX:8000)"
        warnings=$((warnings + 1))
    fi
    # jarvis-graphiti: depends on Neo4j + LiteLLM
    if check_port 7474 && (check_port 4000 "/v1/models" || [[ "$LITELLM_STARTED_BY_PREFLIGHT" == "true" ]]); then
        echo -e "    ${GREEN}✓${NC} jarvis-graphiti (Neo4j + LiteLLM backends available)"
    else
        echo -e "    ${YELLOW}⚠${NC} jarvis-graphiti — backend(s) missing (Neo4j:7474 or LiteLLM:4000)"
        warnings=$((warnings + 1))
    fi
    # jarvis-pulse: depends on Pulse API
    if check_port 8800 "/api/v1/health"; then
        echo -e "    ${GREEN}✓${NC} jarvis-pulse (Pulse API :8800)"
    else
        echo -e "    ${YELLOW}⚠${NC} jarvis-pulse — Pulse API not reachable"
        warnings=$((warnings + 1))
    fi

    # ── Section 7: LaunchAgents ─────────────────────────────────────────────
    echo -e "  ${CYAN}[LaunchAgents]${NC}"
    local agents_loaded=0 agents_total=0
    for agent in com.aion.nexus-dev-dispatcher com.aion.nexus-dev-watchdog com.aion.jarvis-cost-watcher com.aion.token-compression-reminder; do
        agents_total=$((agents_total + 1))
        if launchctl list "$agent" &>/dev/null; then
            agents_loaded=$((agents_loaded + 1))
        else
            local plist_path="$HOME/Library/LaunchAgents/${agent}.plist"
            if [[ -f "$plist_path" ]]; then
                launchctl load "$plist_path" 2>/dev/null
                if launchctl list "$agent" &>/dev/null; then
                    agents_loaded=$((agents_loaded + 1))
                fi
            fi
        fi
    done
    if [[ $agents_loaded -ge $agents_total ]]; then
        echo -e "    ${GREEN}✓${NC} All $agents_loaded/$agents_total agents loaded"
    else
        echo -e "    ${YELLOW}⚠${NC} $agents_loaded/$agents_total agents loaded"
        warnings=$((warnings + 1))
    fi

    # ── com.aion.jicm-watcher: VERIFY, never auto-load ──────────────────────
    # DELIBERATELY not in the loop above. Booting the watcher out is a legitimate
    # maintenance move (you do it before killing the tmux session so it cannot
    # actuate against dying panes), and a launcher that silently revived it would
    # override that decision. But the reverse failure is worse and is the one that
    # actually bites: bootout -> update -> relaunch, and JICM is simply GONE. The
    # estate looks perfectly healthy, because a missing watcher has no symptom at
    # all until a lane sails past its hard threshold with nothing to fire a cycle.
    #
    # So: check loudly, fix never. This is a CRITICAL, not a warning, because the
    # thing it guards is the mechanism that keeps every lane alive.
    if launchctl list com.aion.jicm-watcher &>/dev/null; then
        echo -e "    ${GREEN}✓${NC} com.aion.jicm-watcher loaded (JICM is armed)"
    else
        echo -e "    ${RED}✗ CRITICAL: com.aion.jicm-watcher is NOT loaded — JICM WILL NOT FIRE.${NC}"
        echo -e "      ${RED}Every lane will run to its context limit with no cycle to rescue it,${NC}"
        echo -e "      ${RED}and there is no other symptom. If this was a deliberate bootout, carry on.${NC}"
        echo -e "      ${CYAN}Restore with:${NC} launchctl bootstrap gui/\$(id -u) ~/Library/LaunchAgents/com.aion.jicm-watcher.plist"
        failures=$((failures + 1))
    fi

    # ── Summary ─────────────────────────────────────────────────────────────
    echo ""
    if [[ $failures -gt 0 ]]; then
        echo -e "  ${RED}Pre-flight: $failures CRITICAL failure(s), $warnings warning(s). Continuing...${NC}"
    elif [[ $warnings -gt 0 ]]; then
        echo -e "  ${GREEN}Pre-flight: OK${NC} ${YELLOW}($warnings non-critical warning(s))${NC}"
    else
        echo -e "  ${GREEN}Pre-flight: all systems nominal.${NC}"
    fi
    echo ""
}

# Track whether services need starting (set by preflight, used during window creation)
MLX_STARTED_BY_PREFLIGHT=false
LITELLM_STARTED_BY_PREFLIGHT=false
PROXY_OFFLINE=false

# ─── Health Check Mode ──────────────────────────────────────────────────────
if [[ "$HEALTH_CHECK_ONLY" == "true" ]]; then
    preflight_services
    echo ""
    echo -e "${CYAN}Health check complete. Exiting.${NC}"
    exit 0
fi

# ─── Restart Mode ────────────────────────────────────────────────────────────
# ══ `--restart update`: IMPLEMENTED 2026-11-16 as aion-estate-update.sh (lane-by-lane, NOT kill-server). Original sketch below. ══
# A whole-estate model/CLI migration as one verb. Today it is a hand-run sequence,
# and the hand-run version is where the two known traps live. Rough shape:
#
#   --restart update [--model <id>|--latest-opus] [--dry-run] [--skip-cli-update]
#
#   0. REFUSE unless invoked DETACHED. Step 4 kills the tmux server, so a caller
#      inside tmux kills itself mid-sequence and the estate never comes back up.
#      Re-exec self via python os.setsid() (macOS ships no setsid) and log to
#      .claude/logs/aion-update-<stamp>.log. Everything after this point must be
#      readable from that log alone -- nobody is watching a terminal.
#   1. PRESERVE every lane: jicm-actuate.sh <key> prepare, per registry key.
#      A lane whose prepare FAILS aborts the whole run. Losing one lane's context
#      to save four minutes is the wrong trade and it is not reversible.
#   2. REFUSE if any signals/actuating.* or signals/digesting.* exists -- a cycle
#      is mid-flight. Poll with a ceiling, then give up loudly.
#   3. BOOTOUT the four tmux-driving agents, in this order:
#         com.aion.jicm-watcher            (KeepAlive: `stop` will NOT hold it)
#         com.aion.nexus-dev-dispatcher    (forks chain-* windows into the session)
#         com.aion.nexus-dev-watchdog
#         com.aion.nexus-dev-event-watcher
#      Record which were loaded BEFORE bootout; step 8 restores exactly those and
#      nothing else, so a deliberately-disabled agent stays disabled.
#   4. tmux kill-server.
#   5. claude update (skippable). Capture the version before and after; a no-op
#      update is a legitimate outcome, a FAILED one must abort before relaunch.
#   6. RESOLVE the model: --latest-opus runs aion-model-probe.sh with the
#      `opus[1m]` alias and adopts the concrete served id; --model <id> probes that
#      id specifically. EITHER WAY, VERIFY THE SERVED ID IS THE INTENDED ONE and
#      abort if not. This is the whole reason the verb is worth having: a wrong id
#      does not error, resolve_aion_model() silently falls through the cascade, and
#      the estate comes up on the OLD model looking perfectly healthy.
#   7. EDIT the four sites that must agree, each idempotently, each with a backup:
#         a. AION_MODEL_CASCADE head (this file)
#         b. ~/.claude/settings.json  .model
#         c. ~/.claude/settings.json  .modelSettings["<BARE id>"].effortLevel
#            (keyed WITHOUT the [1m] suffix -- the existing entries are bare)
#         d. .claude/hooks/jicm-gate.sh case map: a new arm AHEAD of the broad
#            family glob, plus a suffix-audit exemption if the model is 1M-NATIVE.
#            Opus 5.5 is; Opus 5 is not. Get this wrong and JICM runs a real 1M
#            session at 200K while telling the operator to fix a correct launcher.
#      --dry-run stops here and prints the four diffs. That is the useful mode.
#   8. RELAUNCH (normal path), then launchctl bootstrap the agents from step 3.
#   9. VERIFY and write a report: CLI version, .aion-resolved-model + .window,
#      watcher loaded, every lane's pane alive. Any failure = CRITICAL in the log.
#
# ── LESSONS FROM THE FIRST RUN (2026-09-24, hand-built prototype, Opus 5 -> 5.5) ──
# The prototype logged "6 VERIFIED: served claude-opus-5-5[1m]" and "DONE", then
# relaunched every lane on the OLD model. Three defects, all now requirements:
#
#   L1. SCRUB THE INHERITED PIN. The runner was spawned from a lane whose environment
#       carried AION_MODEL=claude-opus-5[1m]. resolve_aion_model() honours an env pin
#       FIRST ("Model pinned by environment") and never probes, so the new cascade head
#       was never even consulted. Run step 8 as `env -u AION_MODEL -u AION_RESOLVED_WINDOW`.
#       The tmux GLOBAL environment is a second copy of the same pin; kill-server clears
#       that one, but a --restart that does not kill the server would inherit it too.
#
#   L2. VERIFY THE LAUNCHER'S DECISION, NOT THE MODEL'S AVAILABILITY. Step 6 probed the
#       target and got a clean answer, which proved only that 5.5 EXISTS. The verdict
#       that matters is what the launcher RESOLVED: read .aion-resolved-model after step 8
#       and compare it to the target, and also check the live `--model` in `ps` for every
#       lane. The prototype's own step-9 report printed "resolved model: claude-opus-5[1m]"
#       and "window: 0" three lines after "VERIFIED". The evidence was on the page, but
#       nothing compared it with the target. A report line that is never compared to an
#       expectation is decoration, not verification.
#
#   L3. NO TTY, NO ATTACH -- AND THE DEV LANE IS OPT-IN. The launcher ends in
#       `exec tmux attach-session`, which fails detached ("open terminal failed: not a
#       terminal") and returns rc=1 AFTER every window is already built. So rc=1 here
#       is not a failure signal, and a real one would be indistinguishable. This needs a
#       --no-attach flag, with rc=0 as the success contract. Separately, W7:Jarvis-dev only
#       exists under --dev; the prototype omitted it and the estate came back without the
#       dev lane. Pass --dev whenever the pre-migration estate had it (read that from tmux
#       BEFORE step 4, same as the agent list in step 3).
#
#   Also seen, harmless: `launchctl bootstrap` in step 8 printed "5: Input/output error"
#   for the two Nexus agents, because the launcher's pre-flight had ALREADY `load`ed them.
#   Check `launchctl list` before bootstrapping, not after.
#   And the new pre-flight CRITICAL ("com.aion.jicm-watcher is NOT loaded") fired, which is
#   correct: at step 8 the watcher is deliberately booted out and returns at step 9.
#   So the verb must expect that one CRITICAL and not treat it as a failure.
#
# WHY NOT REUSE --restart's existing machinery: every other component here restarts
# a SERVICE and explicitly leaves Claude windows alone ("tmux processes unchanged").
# `update` is the opposite -- it exists precisely to replace the Claude lanes. It
# belongs behind its own confirmation, not folded into `--restart all`.
# ═════════════════════════════════════════════════════════════════════════════
if [[ -n "$RESTART_COMPONENT" ]]; then
    AIFRED_DEV_DIR="$ALFRED_DIR"
    case "$RESTART_COMPONENT" in
        update)
            # Whole-estate model migration, lane by lane, in place (built 2026-11-16; see the
            # header of aion-estate-update.sh for why it is NOT the kill-server plan sketched above).
            [[ "$FRESH_MODE" == "true" ]] && ESTATE_ARGS+=(--fresh)
            exec /bin/bash "$PROJECT_DIR/.claude/scripts/aion-estate-update.sh" "${ESTATE_ARGS[@]}"
            ;;
        infra)
            echo "Restarting infrastructure compose..."
            (cd "$PROJECT_DIR/infrastructure" && docker compose restart)
            ;;
        pulse)
            echo "Restarting Pulse..."
            docker stop aifred-dev-pulse 2>/dev/null; docker rm aifred-dev-pulse 2>/dev/null
            (cd "$AIFRED_DEV_DIR" && docker compose -f docker-compose.yml -f docker-compose.dev.yml -p aifred-pro-dev up -d --no-deps pulse 2>/dev/null)
            ;;
        proxy)
            echo "Restarting Usage Proxy..."
            docker stop aifred-dev-usage-proxy 2>/dev/null; docker rm aifred-dev-usage-proxy 2>/dev/null
            (cd "$AIFRED_DEV_DIR" && docker compose -f docker-compose.yml -f docker-compose.dev.yml -p aifred-pro-dev up -d --no-deps usage-proxy 2>/dev/null)
            ;;
        dashboard)
            echo "Restarting Dashboard..."
            docker stop aifred-dev-dashboard aifred-dev-dashboard-vite 2>/dev/null
            docker rm aifred-dev-dashboard aifred-dev-dashboard-vite 2>/dev/null
            (cd "$AIFRED_DEV_DIR" && docker compose -f docker-compose.yml -f docker-compose.dev.yml -p aifred-pro-dev up -d --no-deps nexus-dashboard dashboard-dev 2>/dev/null)
            ;;
        pipeline)
            echo "Restarting Pipeline Watcher..."
            docker stop aifred-dev-pipeline 2>/dev/null; docker rm aifred-dev-pipeline 2>/dev/null
            (cd "$AIFRED_DEV_DIR" && docker compose -f docker-compose.yml -f docker-compose.dev.yml -p aifred-pro-dev up -d --no-deps pipeline 2>/dev/null)
            ;;
        watcher)
            # 🔴 WAS `send-keys -t "${SESSION_NAME}:1"` — window 1 is PROTOS. That index was
            # stale from when the watcher lived at W1, so this verb would have fired C-c
            # into a live Claude lane. The daemon is not a tmux process at all now: it runs
            # under launchd, so restarting it means kickstart, not keystrokes.
            echo "Restarting JICM Watcher daemon (launchd com.aion.jicm-watcher)..."
            if ls "$PROJECT_DIR"/.claude/context/jicm/signals/actuating.* >/dev/null 2>&1; then
                echo "  REFUSED — an actuation cycle is in flight:"
                ls -1 "$PROJECT_DIR"/.claude/context/jicm/signals/actuating.* 2>/dev/null | sed 's/^/    /'
                echo "  Killing the daemon mid-cycle can strand a lane. Retry when the lock clears."
            else
                launchctl kickstart -k "gui/$(id -u)/com.aion.jicm-watcher" 2>/dev/null \
                    && echo "  kickstarted" || echo "  FAILED — is the job loaded? launchctl list | grep jicm"
            fi
            ;;
        console|hud)
            echo "Restarting Watcher console (W9)..."
            "$TMUX_BIN" send-keys -t "${SESSION_NAME}:Watcher" C-c 2>/dev/null
            sleep 1
            "$TMUX_BIN" send-keys -t "${SESSION_NAME}:Watcher" "bash '$PROJECT_DIR/.claude/scripts/jicm-watcher-hud.sh'" Enter 2>/dev/null
            ;;
        bridge|styx)
            echo "Restarting Styx (Host Executor, launchd agent com.aion.styx)..."
            launchctl kickstart -k "gui/$(id -u)/com.aion.styx" 2>/dev/null \
                && echo "  Styx kickstarted." \
                || echo "  Styx agent not loaded — bootstrap it: launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/com.aion.styx.plist"
            ;;
        all)
            echo "Full restart..."
            (cd "$PROJECT_DIR/infrastructure" && docker compose restart 2>/dev/null)
            (cd "$AIFRED_DEV_DIR" && docker compose -f docker-compose.yml -f docker-compose.dev.yml -p aifred-pro-dev up -d 2>/dev/null)
            launchctl kickstart -k "gui/$(id -u)/com.aion.styx" 2>/dev/null || true
            echo "Docker stacks + styx restarted. tmux processes unchanged."
            ;;
        ollama)
            echo "Restarting Ollama monitor window..."
            "$TMUX_BIN" send-keys -t "${SESSION_NAME}:Ollama" C-c 2>/dev/null
            sleep 1
            "$TMUX_BIN" send-keys -t "${SESSION_NAME}:Ollama" "" Enter 2>/dev/null
            ;;
        mlx)
            echo "Restarting MLX-Embed..."
            "$TMUX_BIN" send-keys -t "${SESSION_NAME}:MLX-Embed" C-c 2>/dev/null
            sleep 1
            "$TMUX_BIN" respawn-window -t "${SESSION_NAME}:MLX-Embed" \
                "cd '$PROJECT_DIR/infrastructure/qwen3-embeddings-mlx' && bash start-server.sh; echo 'MLX-Embed stopped.'; read" 2>/dev/null || true
            ;;
        litellm)
            echo "Restarting LiteLLM..."
            "$TMUX_BIN" send-keys -t "${SESSION_NAME}:LiteLLM" C-c 2>/dev/null
            sleep 1
            "$TMUX_BIN" respawn-window -t "${SESSION_NAME}:LiteLLM" \
                "cd '$PROJECT_DIR/infrastructure' && .venv/bin/litellm --config litellm-config.yaml --port 4000; echo 'LiteLLM stopped.'; read" 2>/dev/null || true
            ;;
        *)
            echo "Unknown component: $RESTART_COMPONENT"
            echo "Available: infra, pulse, proxy, dashboard, pipeline, styx (bridge), watcher, hud, ollama, mlx, litellm, all"
            exit 1
            ;;
    esac
    echo "Restart complete."
    exit 0
fi

if [[ "$SKIP_PREFLIGHT" == "true" ]]; then
    echo -e "${YELLOW}Skipping pre-flight checks (--skip-preflight)${NC}"
    echo ""
else
    preflight_services
fi

# ⚠️ ORDER IS LOAD-BEARING: THIS BLOCK MUST STAY ABOVE THE has-session BRANCH BELOW.
#    That branch is the "top up a running session" path (and the install path) and it
#    calls launch_dev_window / launch_genie_window / launch_jaques_window directly. This
#    block used to sit ~100 lines BELOW those calls, so any lane added to an already
#    running session launched with NEO4J_PASSWORD and ANNAS_SECRET_KEY UNSET — its
#    graphiti MCP then 401s and Anna's silently supplies nothing, while a full cold
#    launch works fine. Observed live 2026-08-24 on the dev lane. Do not move it back down.
# Load MCP-server credentials from the gitignored credentials.yaml so settings.json
# and every persona mcp.json can reference them via ${VAR} expansion instead of
# carrying literal secrets.
#
# ✅ EXPANSION IS VERIFIED, not assumed (probe, 2026-08-24): Claude Code expands
#    "${VAR}" in an mcp.json `env` block from the LAUNCHING process's environment,
#    and honours "${VAR:-default}". So exporting here is sufficient, and it is why
#    the persona configs can hold no secret at all.
#
# ⚠️ USE BARE ${VAR} IN THE CONFIGS, NEVER ${VAR:-<the password>}. A defaulted
#    fallback would re-embed the secret AND make this wiring untestable, because the
#    server would authenticate fine even when the export silently failed.
#
# 🔴 THE PREVIOUS VERSION OF THIS BLOCK NEVER EXPORTED ANYTHING. It used
#    `yq -r '.annas_archive.secret_key // ""' | head -1`, but credentials.yaml is a
#    MULTI-DOCUMENT yaml file and `annas_archive` lives in document 1, so `head -1`
#    took document 0's empty line. ANNAS_SECRET_KEY was therefore unset in every
#    launched session, and settings.json's "${ANNAS_SECRET_KEY}" expanded to empty.
#    The old comment called that "silent failure tolerated ... fails loudly
#    downstream" — it did not fail loudly, it just quietly supplied nothing.
#    get-credential.sh handles the multi-doc read (and yq's rejection of jq's
#    `// empty` idiom); do not inline a yq call here again.
CREDS_FILE="$PROJECT_DIR/.claude/secrets/credentials.yaml"
GET_CRED="$PROJECT_DIR/.claude/scripts/get-credential.sh"
if [[ -x "$GET_CRED" && -r "$CREDS_FILE" ]]; then
    _cred() { AION_CREDENTIALS_FILE="$CREDS_FILE" bash "$GET_CRED" "$1" --or-empty 2>/dev/null; }

    ANNAS_KEY="$(_cred '.annas_archive.secret_key')"
    [[ -n "$ANNAS_KEY" ]] && export ANNAS_SECRET_KEY="$ANNAS_KEY"

    # Neo4j / Graphiti. Consumed by every persona mcp.json and by
    # graphiti-auto-ingest.py. Exported unconditionally so a lane that is missing
    # the credential fails at connect time with a real auth error rather than
    # silently falling back to a literal committed in a PUBLIC repo.
    NEO4J_PW="$(_cred '.database.neo4j.password')"
    [[ -n "$NEO4J_PW" ]] && export NEO4J_PASSWORD="$NEO4J_PW"
    NEO4J_USR="$(_cred '.database.neo4j.user')"
    export NEO4J_USER="${NEO4J_USR:-neo4j}"
    export NEO4J_URI="${NEO4J_URI:-bolt://localhost:7687}"

    if [[ -z "$NEO4J_PW" ]]; then
        echo "⚠️  NEO4J_PASSWORD unresolved from credentials.yaml (.database.neo4j.password)." >&2
        echo "    Graphiti MCP and L5 ingest will fail to authenticate. Check: $GET_CRED .database.neo4j.password" >&2
    fi
    unset ANNAS_KEY NEO4J_PW NEO4J_USR
fi

# Check if session already exists
if "$TMUX_BIN" has-session -t "$SESSION_NAME" 2>/dev/null; then
    echo -e "${GREEN}Session '$SESSION_NAME' already exists.${NC}"

    # If --dev requested and W7 doesn't exist, add it to the running session
    if [[ "$DEV_MODE" == "true" ]]; then
        EXISTING_WINDOWS=$("$TMUX_BIN" list-windows -t "$SESSION_NAME" -F '#{window_name}' 2>/dev/null)
        if ! echo "$EXISTING_WINDOWS" | grep -q "^Jarvis-dev$"; then
            echo "Adding Jarvis-dev window (W7) to existing session..."
            launch_dev_window
            reorder_windows
        else
            echo "  Jarvis-dev window already exists."
        fi
    fi

    # Alfred (W1) — add to a running session if missing. The window may still be present
    # under its OLD name `Protos` from before the 2026-12-17 rename; that one is the seed's
    # name now, so a bare name check would see "Protos exists" and skip BOTH. Check for
    # Alfred by name only, and let the seed block below claim Protos.
    if [[ "${ALFRED:-on}" != "off" ]]; then
        EXISTING_WINDOWS=$("$TMUX_BIN" list-windows -t "$SESSION_NAME" -F '#{window_name}' 2>/dev/null)
        if ! echo "$EXISTING_WINDOWS" | grep -q "^Alfred$"; then
            echo "Adding Alfred window (W1) to existing session..."
            launch_alfred_window
            reorder_windows
        else
            echo "  Alfred window already exists."
        fi
    fi

    # Genie (W2) — add to a running session if missing. Not flag-gated; Genie is a
    # permanent Archon. This is also the install path: an existing aion session picks
    # Genie up without a full relaunch.
    if [[ "${GENIE:-on}" != "off" ]]; then
        EXISTING_WINDOWS=$("$TMUX_BIN" list-windows -t "$SESSION_NAME" -F '#{window_name}' 2>/dev/null)
        if ! echo "$EXISTING_WINDOWS" | grep -q "^Genie$"; then
            echo "Adding Genie window (W2) to existing session..."
            launch_genie_window
            reorder_windows
        else
            echo "  Genie window already exists."
        fi
    fi

    # Jacques (W3) — add to a running session if missing. Also the install path.
    if [[ "${JAQUES:-on}" != "off" ]]; then
        EXISTING_WINDOWS=$("$TMUX_BIN" list-windows -t "$SESSION_NAME" -F '#{window_name}' 2>/dev/null)
        if ! echo "$EXISTING_WINDOWS" | grep -q "^Jacques$"; then
            echo "Adding Jacques window (W3) to existing session..."
            launch_jaques_window
            reorder_windows
        else
            echo "  Jacques window already exists."
        fi
    fi

    # Fleming (W4) — add to a running session if missing. Also the install path.
    if [[ "${FLEMING:-on}" != "off" ]]; then
        EXISTING_WINDOWS=$("$TMUX_BIN" list-windows -t "$SESSION_NAME" -F '#{window_name}' 2>/dev/null)
        if ! echo "$EXISTING_WINDOWS" | grep -q "^Fleming$"; then
            echo "Adding Fleming window (W4) to existing session..."
            launch_fleming_window
            reorder_windows
        else
            echo "  Fleming window already exists."
        fi
    fi

    # Fielding (W6) — add to a running session if missing. Also the install path.
    if [[ "${FIELDING:-on}" != "off" ]]; then
        EXISTING_WINDOWS=$("$TMUX_BIN" list-windows -t "$SESSION_NAME" -F '#{window_name}' 2>/dev/null)
        if ! echo "$EXISTING_WINDOWS" | grep -q "^Fielding$"; then
            echo "Adding Fielding window (W6) to existing session..."
            launch_fielding_window
            reorder_windows
        else
            echo "  Fielding window already exists."
        fi
    fi

    # Urist (W5) — add to a running session if missing. Added 2026-10-26: the top-up path
    # covered every conversational lane EXCEPT Urist and W0, so after a crash took those
    # windows down there was no supported way to bring them back short of a full relaunch,
    # which would kill every lane still alive.
    EXISTING_WINDOWS=$("$TMUX_BIN" list-windows -t "$SESSION_NAME" -F '#{window_name}' 2>/dev/null)
    if ! echo "$EXISTING_WINDOWS" | grep -q "^Urist$"; then
        echo "Adding Urist window (W5) to existing session..."
        launch_urist_window
        reorder_windows
    else
        echo "  Urist window already exists."
    fi

    # Protos (W8) — the chain seed; add to a running session if missing.
    if [[ "${PROTOS:-on}" != "off" ]]; then
        EXISTING_WINDOWS=$("$TMUX_BIN" list-windows -t "$SESSION_NAME" -F '#{window_name}' 2>/dev/null)
        if ! echo "$EXISTING_WINDOWS" | grep -q "^Protos$"; then
            echo "Adding Protos window (W8) to existing session..."
            launch_protos_window
            reorder_windows
        else
            echo "  Protos window already exists."
        fi
    fi

    # W0:Jarvis — cannot be added here: its command is built further down (the cold path
    # builds it inline, then hands it to new-session). Flag it, skip the attach below, and
    # fall through; the new-session call site checks the flag and adds a window instead.
    EXISTING_WINDOWS=$("$TMUX_BIN" list-windows -t "$SESSION_NAME" -F '#{window_name}' 2>/dev/null)
    AION_TOPUP_W0=false
    echo "$EXISTING_WINDOWS" | grep -q "^Jarvis$" || AION_TOPUP_W0=true

    # Add missing service windows to existing session
    EXISTING_WINDOWS=$("$TMUX_BIN" list-windows -t "$SESSION_NAME" -F '#{window_name}' 2>/dev/null)
    if ! echo "$EXISTING_WINDOWS" | grep -q "^MLX-Embed$"; then
        echo "Adding MLX-Embed window to existing session..."
        MLX_EMBED_DIR="$PROJECT_DIR/infrastructure/qwen3-embeddings-mlx"
        "$TMUX_BIN" new-window -t "$SESSION_NAME" -n "MLX-Embed" -d \
            "cd '$MLX_EMBED_DIR' && bash start-server.sh; echo 'MLX-Embed stopped.'; read"
        "$TMUX_BIN" set-window-option -t "${SESSION_NAME}:MLX-Embed" automatic-rename off 2>/dev/null || true
        echo -e "  ${GREEN}✓${NC} MLX-Embed window added"
    fi
    if ! echo "$EXISTING_WINDOWS" | grep -q "^LiteLLM$"; then
        echo "Adding LiteLLM window to existing session..."
        "$TMUX_BIN" new-window -t "$SESSION_NAME" -n "LiteLLM" -d \
            "cd '$PROJECT_DIR/infrastructure' && .venv/bin/litellm --config litellm-config.yaml --port 4000; echo 'LiteLLM stopped.'; read"
        "$TMUX_BIN" set-window-option -t "${SESSION_NAME}:LiteLLM" automatic-rename off 2>/dev/null || true
        echo -e "  ${GREEN}✓${NC} LiteLLM window added"
    fi
    if ! echo "$EXISTING_WINDOWS" | grep -q "^Ollama$"; then
        echo "Adding Ollama monitor window to existing session..."
        OLLAMA_MONITOR='while true; do clear; echo "Ollama Model Monitor (:11434)"; echo ""; if curl -sf --max-time 2 http://localhost:11434/api/version >/dev/null 2>&1; then echo "Status: ONLINE"; echo ""; echo "── Loaded ──"; ollama ps 2>/dev/null; echo ""; echo "── Available ──"; ollama list 2>/dev/null; else echo "Status: OFFLINE"; fi; echo ""; echo "Refresh: 30s"; sleep 30; done'
        "$TMUX_BIN" new-window -t "$SESSION_NAME" -n "Ollama" -d "bash -c '$OLLAMA_MONITOR'; read"
        "$TMUX_BIN" set-window-option -t "${SESSION_NAME}:Ollama" automatic-rename off 2>/dev/null || true
        echo -e "  ${GREEN}✓${NC} Ollama monitor added"
    fi
    HUD_SCRIPT="$PROJECT_DIR/.claude/scripts/jicm-watcher-hud.sh"
    # The HUD runs INSIDE the Watcher window since 2026-08-20, so a present Watcher window
    # means the HUD is already up. Checking only for a window named HUD added a stray
    # second copy on every top-up.
    # 2026-12-17: this added a window named HUD, which window_target_index() does not know, with
    # none of the cold path's exports, so re-running the launcher after the Watcher console was
    # quit (its `q` closes the window) never restored W9. Now it rebuilds the Watcher window with
    # the cold path's exact command and lets reorder_windows() pin it to its index.
    if [[ -x "$HUD_SCRIPT" ]] && ! echo "$EXISTING_WINDOWS" | grep -qE "^(HUD|Watcher)$"; then
        echo "Adding Watcher console window to existing session..."
        "$TMUX_BIN" new-window -t "$SESSION_NAME" -n "Watcher" -d \
            "cd '$PROJECT_DIR' && export TMUX_SESSION='$SESSION_NAME' TMUX_BIN='$TMUX_BIN' CLAUDE_PROJECT_DIR='$PROJECT_DIR' && bash '$HUD_SCRIPT'; echo 'Watcher console stopped.'; read"
        "$TMUX_BIN" set-window-option -t "${SESSION_NAME}:Watcher" automatic-rename off 2>/dev/null || true
        reorder_windows
        echo -e "  ${GREEN}✓${NC} Watcher console window added"
    fi
    if [[ "$AION_TOPUP_W0" == "true" ]]; then
        echo "Jarvis window (W0) missing — building it via the cold-path W0 block..."
    elif [[ ! -t 0 || ! -t 1 ]]; then
        # Run from a script or an agent: there is no terminal to attach, and the exec
        # would only fail with "open terminal failed".
        echo "Top-up complete (no terminal; not attaching)."
        exit 0
    elif [[ "$ITERM2_MODE" == "true" ]]; then
        echo "Attaching with iTerm2 integration..."
        exec "$TMUX_BIN" -CC attach-session -t "$SESSION_NAME"
    else
        echo "Attaching..."
        exec "$TMUX_BIN" attach-session -t "$SESSION_NAME"
    fi
fi

# Ensure project directory exists
if [[ ! -d "$PROJECT_DIR" ]]; then
    echo -e "${RED}ERROR: Project directory not found: $PROJECT_DIR${NC}"
    exit 1
fi

echo -e "  ${CYAN}Project:${NC} $PROJECT_DIR"
echo -e "  ${CYAN}Launch dir:${NC} $CLAUDE_LAUNCH_DIR"
echo -e "  ${CYAN}Session:${NC} $SESSION_NAME"
echo -e "  ${CYAN}Watcher:${NC} $([ "$WATCHER_ENABLED" = true ] && echo "${GREEN}ENABLED${NC}" || echo "${YELLOW}DISABLED${NC}")"
echo ""
echo "Starting Aion..."

# Set TERM for best compatibility with Claude's ink UI
export TERM=xterm-256color


# Context management environment variables
# - ENABLE_TOOL_SEARCH: Enable MCP tool search to reduce context usage
# - CLAUDE_CODE_MAX_OUTPUT_TOKENS: Set max output to 20K (affects effective context budget)
# - Native autocompact is a LAST-RESORT backstop, set by AION_AUTOCOMPACT (900K, top of this file).
#   JICM owns the normal clear+resume cycle and must always fire first.
#
#   ORDERING INVARIANT — re-derive this whenever EITHER side moves:
#       JICM soft 550K  <  JICM hard 600K  <<  native autocompact 900K   (jicm-config.sh)
#   The CLI keeps a 33K buffer, so it actually compacts near 867K. If it ever fires, that is a
#   signal JICM failed to act, not a success.
#
#   HISTORY (2026-08-01) — the backstop was once a PERCENTAGE (50%, =500K) while JICM moved to
#   550K/600K, so it preempted every cycle it was meant to catch. Both sides are absolute tokens
#   now, but nothing enforces the ordering except this comment.
# Determine session type
if [[ "$W0_FRESH" == "true" ]]; then
    JARVIS_SESSION_TYPE="fresh"
else
    JARVIS_SESSION_TYPE="resume"
fi

# Usage proxy: route Anthropic API through local proxy for telemetry capture
# Proxy captures rate-limit headers + token usage per request → PostgreSQL
# See: projects/aifred-usage-tracking/anthropic-api-headers-reference.md
USAGE_PROXY_URL="${ANTHROPIC_BASE_URL:-http://localhost:9800}"

# x-aion-* attribution headers per reverse-proxy-paradigm-2026-05-05.md §8.5.
# Claude Code reads ANTHROPIC_CUSTOM_HEADERS at session start (Name: Value pairs,
# comma- or newline-separated). proxy.py:_parse_request_body falls back to these
# when body metadata is absent — they survive the SDK's body-redaction layer.
# Single UUID for both windows so cross-window calls correlate by session_id.
JARVIS_SESSION_UUID="${JARVIS_SESSION_UUID:-$(uuidgen)}"
W0_HEADERS="x-aion-project: project-aion\nx-aion-agent-name: jarvis-w0\nx-aion-session-id: $JARVIS_SESSION_UUID"
# NOTE: DEV_HEADERS is currently UNUSED — the dev lane builds its own `dev_headers` at line ~288.
# Kept (and fixed) so it is correct if ever wired up, rather than a comma-joined trap in waiting.
DEV_HEADERS="x-aion-project: project-aion\nx-aion-agent-name: jarvis-dev-w5\nx-aion-session-id: $JARVIS_SESSION_UUID"

#CLAUDE_ENV="ENABLE_TOOL_SEARCH=true CLAUDE_CODE_MAX_OUTPUT_TOKENS=40000 CLAUDE_AUTOCOMPACT_PCT_OVERRIDE=80 JARVIS_SESSION_TYPE=$JARVIS_SESSION_TYPE JARVIS_WINDOW=0 ANTHROPIC_BASE_URL=$USAGE_PROXY_URL"
CLAUDE_ENV="ENABLE_TOOL_SEARCH=true CLAUDE_CODE_MAX_OUTPUT_TOKENS=64000 JARVIS_SESSION_TYPE=$JARVIS_SESSION_TYPE JARVIS_WINDOW=0 ANTHROPIC_BASE_URL=$USAGE_PROXY_URL"

# Create new tmux session with Claude in the main pane
# W0 runs in a restart loop: first launch per mode, then --resume on re-entry
# W0: bypass permissions, full Opus 5 (1M) context, exclude dynamic system prompts
# Permission bypass: two complementary flags
#   --dangerously-skip-permissions: skips workspace trust dialog + enables bypass
#   --permission-mode bypassPermissions: explicitly sets session permission mode
#CLAUDE_BASE="claude --dangerously-skip-permissions --permission-mode bypassPermissions --effort max --exclude-dynamic-system-prompt-sections --model 'claude-opus-4-7[1M]' --add-dir .claude/personas/jarvis --verbose --debug --debug-file $PROJECT_DIR/.claude/logs/debug.log"
# --add-dir loads .claude/personas/jarvis/CLAUDE.md with @-import processing.
# Jarvis identity, psyche, and force-loaded context are in that persona CLAUDE.md,
# NOT in the root CLAUDE.md (which is shared with Alfred to avoid external-import conflicts).
CLAUDE_BASE="claude --dangerously-skip-permissions --permission-mode bypassPermissions --effort ${AION_EFFORT} --autocompact ${AION_AUTOCOMPACT} --chrome --exclude-dynamic-system-prompt-sections --model '${AION_MODEL}' --mcp-config '$PROJECT_DIR/.mcp.json' --add-dir .claude/personas/jarvis --verbose --debug --debug-file $PROJECT_DIR/.claude/logs/debug.log"

# Cross-project workspace dirs (Pyright LSP + cross-repo awareness).
# Each path in .claude/context/.active-projects (one per line; blanks/#comments OK)
# becomes a `--add-dir <path>` so the LSP discovers per-project pyrightconfig.json
# and treats the dir as a workspace folder. ~ is expanded; missing dirs are skipped.
ACTIVE_PROJECTS_FILE="$PROJECT_DIR/.claude/context/.active-projects"
if [[ -f "$ACTIVE_PROJECTS_FILE" ]]; then
    while IFS= read -r _line || [[ -n "$_line" ]]; do
        [[ -z "$_line" || "$_line" =~ ^[[:space:]]*# ]] && continue
        _line="${_line/#\~/$HOME}"
        if [[ -d "$_line" ]]; then
            CLAUDE_BASE="$CLAUDE_BASE --add-dir '$_line'"
        fi
    done < "$ACTIVE_PROJECTS_FILE"
fi

# W0 session file rotation — archive if > 5MB to prevent unbounded growth
W0_SESSION_MAX_BYTES=5242880  # 5MB
W0_SESSION_ARCHIVE_DIR="$PROJECT_DIR/.claude/exports/w0/sessions"
if [[ -f "$JARVIS_W0_SESSION_FILE" ]]; then
    W0_FILE_SIZE=$(stat -f%z "$JARVIS_W0_SESSION_FILE" 2>/dev/null || echo 0)
    if [[ "$W0_FILE_SIZE" -gt "$W0_SESSION_MAX_BYTES" ]]; then
        mkdir -p "$W0_SESSION_ARCHIVE_DIR"
        ARCHIVE_NAME="w0-session-$(date +%Y%m%d-%H%M%S).jsonl"
        mv "$JARVIS_W0_SESSION_FILE" "$W0_SESSION_ARCHIVE_DIR/$ARCHIVE_NAME"
        echo -e "  ${YELLOW}W0 session file rotated ($(( W0_FILE_SIZE / 1024 ))KB > 5MB) → $ARCHIVE_NAME${NC}"
        ls -t "$W0_SESSION_ARCHIVE_DIR"/w0-session-*.jsonl 2>/dev/null | tail -n +6 | xargs rm -f 2>/dev/null
    fi
fi

# Determine W0 first-run command based on mode
# Primary: --resume <UUID> (preserves session identity across relaunches).
# Fallback: --continue (if resume fails due to busy/stale session index).
# ~/.claude/sessions/<pid>.json tracks active sessions — --resume rejects
# sessions marked "busy". Exit the old Claude session before relaunching.
if [[ "$W0_FRESH" == "true" ]]; then
    if [[ -f "$JARVIS_W0_SESSION_FILE" ]]; then
        mkdir -p "$W0_SESSION_ARCHIVE_DIR"
        ARCHIVE_NAME="w0-session-$(date +%Y%m%d-%H%M%S).jsonl"
        mv "$JARVIS_W0_SESSION_FILE" "$W0_SESSION_ARCHIVE_DIR/$ARCHIVE_NAME"
        echo -e "  ${YELLOW}W0 session archived for --fresh → $ARCHIVE_NAME${NC}"
    fi
    CLAUDE_FIRST="$CLAUDE_BASE --session-id $JARVIS_W0_SESSION_ID"
    # A fresh W0 has no thread to resume, so a RESTART HANDOFF rides in as its first turn.
    # W0 loads its persona through --add-dir, so the prompt names only the handoff.
    if [[ -s "$PROJECT_DIR/.claude/context/restart-handoff/w0.md" ]]; then
        CLAUDE_FIRST="$CLAUDE_FIRST '$(lane_init_prompt w0 "$PROJECT_DIR/.claude/personas/jarvis/CLAUDE.md")'"
        echo -e "  ${CYAN}W0 handoff:${NC} restart-handoff/w0.md will be injected (stop-and-wait)"
    fi
    echo "$JARVIS_W0_SESSION_ID" > "$W0_UUID_FILE"
    echo -e "  ${CYAN}W0 Mode:${NC} ${YELLOW}FRESH${NC} (new session $JARVIS_W0_SESSION_ID)"
else
    # Find the most recent W0 session to resume.
    # Two-stage trust: (1) check cached UUID via session_resumable; (2) on
    # cache invalidation, scan filesystem via find_latest_w0_session (which
    # itself uses session_resumable). This prevents caching stale UUIDs whose
    # recorded cwd no longer matches the launcher's CLAUDE_LAUNCH_DIR, which
    # was the failure mode in the 2026-06-04 launcher v3.0 incident.
    LATEST_W0=""
    if [[ -f "$W0_UUID_FILE" ]]; then
        CACHED_W0=$(cat "$W0_UUID_FILE" | tr -d '[:space:]')
        if session_resumable "$CACHED_W0"; then
            LATEST_W0="$CACHED_W0"
            echo -e "  ${CYAN}W0 UUID:${NC} $LATEST_W0 (from state file, validated)"
        else
            echo -e "  ${YELLOW}W0 cached UUID stale ($CACHED_W0) — rescanning${NC}"
        fi
    fi
    if [[ -z "$LATEST_W0" ]]; then
        LATEST_W0=$(find_latest_w0_session)
        if [[ -n "$LATEST_W0" ]]; then
            echo "$LATEST_W0" > "$W0_UUID_FILE"
            echo -e "  ${CYAN}W0 UUID:${NC} $LATEST_W0 (rediscovered, cwd-compatible, not in use)"
        fi
    fi

    if [[ -n "$LATEST_W0" ]]; then
        # Pre-validation (session_resumable) catches the common failure modes
        # but Claude Code's --resume can still reject for reasons outside the
        # launcher's visibility (internal index state, version drift, etc.).
        # Keep a runtime --continue fallback so a post-validation rejection
        # doesn't dump the user straight into the wait loop. If --continue
        # also fails, the wait loop prompts for manual recovery — we do NOT
        # auto-create a fresh session (preserves user's history-fidelity rule).
        CLAUDE_FIRST="$CLAUDE_BASE --resume $LATEST_W0 || (echo \"\${YELLOW}--resume rejected $LATEST_W0 at runtime — trying --continue\${NC}\"; $CLAUDE_BASE --continue)"
        echo -e "  ${CYAN}W0 Mode:${NC} ${GREEN}RESUME${NC} $LATEST_W0 (runtime fallback: --continue)"
    else
        # No resumable session found at all — fall back to deterministic UUID.
        # This creates a NEW session under JARVIS_W0_SESSION_ID. Existing
        # cwd-mismatched JSONLs remain preserved on disk (recoverable manually
        # by launching with the matching cwd) but are not auto-resumed.
        CLAUDE_FIRST="$CLAUDE_BASE --session-id $JARVIS_W0_SESSION_ID"
        echo "$JARVIS_W0_SESSION_ID" > "$W0_UUID_FILE"
        echo -e "  ${CYAN}W0 Mode:${NC} ${YELLOW}NEW${NC} (no resumable session — preserving prior JSONLs on disk)"
    fi
fi

# Propagate W0 session ID to Alfred pipeline state for extend-then-fork execution.
# Executor tasks fork from this session to inherit Jarvis's warm cache prefix.
JARVIS_SESSION_ID_FOR_PIPELINE=$(cat "$W0_UUID_FILE" 2>/dev/null | tr -d '[:space:]')
if [[ -n "$JARVIS_SESSION_ID_FOR_PIPELINE" ]]; then
    PIPELINE_STATE_DIR="$ALFRED_DIR/.claude/jobs/state"
    mkdir -p "$PIPELINE_STATE_DIR"
    echo "$JARVIS_SESSION_ID_FOR_PIPELINE" > "$PIPELINE_STATE_DIR/jarvis-session-id"
    # Publish W0's model so Alfred executors fork tasks on the SAME model
    # (prefix-cache match with the warm seed). Read by executor.py / pipeline-watcher.py.
    printf '%s' "$AION_MODEL" > "$PIPELINE_STATE_DIR/seed-model"
fi

# Restart loop: --continue is safe here because W0's JSONL was the most recently
# modified file (it just exited). Dev-lane contamination only affects initial launch.
CLAUDE_RESUME="$CLAUDE_BASE --continue"
W0_WRAPPER="export $CLAUDE_ENV && export ANTHROPIC_CUSTOM_HEADERS=$'$W0_HEADERS' && $CLAUDE_FIRST; while true; do echo ''; echo 'Claude exited. Press Enter to --resume, or Ctrl-C to close window.'; read; $CLAUDE_RESUME; done"

# Top-up of a running session whose W0 window died (flag set in the has-session branch):
# add W0 as a window with the SAME wrapper a cold launch would use, then stop. Nothing
# below this point may run against a live session — it would recreate every window.
if [[ "${AION_TOPUP_W0:-false}" == "true" ]]; then
    "$TMUX_BIN" new-window -d -t "$SESSION_NAME" -n "Jarvis" -c "$CLAUDE_LAUNCH_DIR" "$W0_WRAPPER"
    "$TMUX_BIN" set-window-option -t "${SESSION_NAME}:Jarvis" automatic-rename off 2>/dev/null || true
    reorder_windows
    echo -e "  ${GREEN}✓${NC} Jarvis window (W0) added"
    exit 0
fi

"$TMUX_BIN" new-session -d -s "$SESSION_NAME" -n "Jarvis" -c "$CLAUDE_LAUNCH_DIR" "$W0_WRAPPER"

# Give Claude a moment to start
sleep 2

# Launch watcher in a tmux window (terminal-agnostic)
if [[ "$WATCHER_ENABLED" = true ]]; then
    echo "Launching Watcher console in tmux window..."

    # Set environment for the console
    export TMUX_BIN="$TMUX_BIN"
    export TMUX_SESSION="$SESSION_NAME"
    export CLAUDE_PROJECT_DIR="$PROJECT_DIR"

    # W9 "Watcher" — the console. reorder_windows() pins it to its index BY NAME
    # (window_target_index: Watcher -> 9), so the index follows the name, not this
    # block's position in the file.
    #
    # HISTORY, because this window changed meaning twice and the old comment here
    # documented a process that no longer exists:
    #   - Through 2026-08-12 this window ran the v7.9 singleton, which cycled W0.
    #   - The W0 cutover moved cycling to the multi-session daemon; this window was left
    #     running with CYCLE_ENABLED=false / MAINT_ENABLED=false, doing exactly one thing:
    #     refreshing W0's state between turns.
    #   - 2026-08-17: the PostToolUse sampler superseded even that, the process was killed,
    #     and the window became a TOMBSTONE — it sat here for three days still "launching"
    #     a dead script, and the HUD's health panel reported "Watcher: DOWN" because of it.
    #   - 2026-08-20: the daemon took the name `watcher`, and this window became its
    #     read-only console. TMUX_SESSION is still passed inline (not via tmux set-env) so
    #     jicm-config.sh resolves JICM_TMUX_SESSION correctly; the old 'jarvis' default made
    #     every inject fail with "session not found".
    # The DAEMON is started by launchd (com.aion.jicm-watcher), never from here — see the
    # WATCHER_SCRIPT block above for why that separation is load-bearing.
    "$TMUX_BIN" new-window -t "$SESSION_NAME" -n "Watcher" -d \
        "cd '$PROJECT_DIR' && export TMUX_SESSION='$SESSION_NAME' TMUX_BIN='$TMUX_BIN' CLAUDE_PROJECT_DIR='$PROJECT_DIR' && bash '$WATCHER_SCRIPT'; echo 'Watcher console stopped.'; read"
    "$TMUX_BIN" set-window-option -t "${SESSION_NAME}:Watcher" automatic-rename off 2>/dev/null || true
fi

# RETIRED 2026-09-07 — Ennoia (old W6), Virgil (old W7) and Commands (old W9).
# All three launched a pane that idled: none had driven live work in months, and the
# session-orchestration / signal-injection jobs they were written for are now done by
# the JICM watcher (W7) and the inbox (aion-inbox.sh). Their scripts are left on disk
# (.claude/scripts/{ennoia,virgil,command-handler}.sh) — this removes only the automatic
# launch, so any of them can still be run by hand. Removing them freed 6, 7 and 9, which
# is what let the Archon lanes group contiguously at 3-6.

# W7: Jarvis-dev (developer's seat — named session for deterministic resumption)
# Uses a deterministic UUID so --resume always picks up the same conversation.
# UUID v5 of "project_aion_jarvis_dev" in NAMESPACE_URL = fbd7528a-c1bd-414a-bdaa-c3cc23f53215
if [[ "$DEV_MODE" == "true" ]]; then
    echo "Launching Jarvis-dev (developer's seat) in tmux window..."
    launch_dev_window
fi

# W1: Alfred (Operations Archon). Permanent, not flag-gated; self-skips if ~/Claude/Alfred-Dev
# is absent, and ALFRED=off suppresses it for a lean launch.
if [[ "${ALFRED:-on}" != "off" ]]; then
    echo "Launching Alfred (Operations Archon) in tmux window..."
    launch_alfred_window
fi

# W2: Genie (Research Archon). Unlike Jarvis-dev this is NOT flag-gated — Genie is a
# permanent Archon, not an on-demand test driver. It self-skips if Projects/WVU is absent,
# and GENIE=off suppresses it for a lean launch.
if [[ "${GENIE:-on}" != "off" ]]; then
    echo "Launching Genie (Research Archon) in tmux window..."
    launch_genie_window
fi

# W3: Jacques (Contract Archon). Permanent, not flag-gated; self-skips if SnorkelTasks
# is absent, and JAQUES=off suppresses it for a lean launch.
if [[ "${JAQUES:-on}" != "off" ]]; then
    echo "Launching Jacques (Contract Archon) in tmux window..."
    launch_jaques_window
fi

# W4: Fleming (Contract Archon, micro1). Permanent, not flag-gated; self-skips if
# Projects/micro1 is absent, and FLEMING=off suppresses it for a lean launch.
if [[ "${FLEMING:-on}" != "off" ]]; then
    echo "Launching Fleming (Contract Archon) in tmux window..."
    launch_fleming_window
fi

# W6: Fielding (Literary & Theological Archon). Permanent, not flag-gated; self-skips if
# Projects/Fielding is absent, and FIELDING=off suppresses it for a lean launch.
if [[ "${FIELDING:-on}" != "off" ]]; then
    echo "Launching Fielding (Literary & Theological Archon) in tmux window..."
    launch_fielding_window
fi

# W5: Urist (Dwarf Fortress Archon). Permanent, not flag-gated; self-skips if
# Projects/DwarfCron is absent, and URIST=off suppresses it for a lean launch.
if [[ "${URIST:-on}" != "off" ]]; then
    echo "Launching Urist (Dwarf Fortress Archon) in tmux window..."
    launch_urist_window
fi

# MLX-Embed window — always present; starts server if not already running
MLX_EMBED_DIR="$PROJECT_DIR/infrastructure/qwen3-embeddings-mlx"
if [[ -d "$MLX_EMBED_DIR" ]]; then
    echo "Launching MLX-Embed window..."
    if [[ "$MLX_STARTED_BY_PREFLIGHT" == "true" ]]; then
        "$TMUX_BIN" new-window -t "$SESSION_NAME" -n "MLX-Embed" -d \
            "cd '$MLX_EMBED_DIR' && bash start-server.sh; echo 'MLX-Embed stopped.'; read"
        WAITED=0
        while [[ $WAITED -lt 15 ]]; do
            curl -sf --max-time 1 http://localhost:8000/health &>/dev/null && break
            sleep 1; WAITED=$((WAITED + 1))
        done
        [[ $WAITED -lt 15 ]] && echo -e "  ${GREEN}✓${NC} MLX Embedding Server started (${WAITED}s)" \
            || echo -e "  ${YELLOW}⚠${NC} MLX Embedding Server still loading model"
    else
        "$TMUX_BIN" new-window -t "$SESSION_NAME" -n "MLX-Embed" -d \
            "cd '$MLX_EMBED_DIR' && echo 'MLX Embedding Server already running on :8000'; echo 'Restart: bash start-server.sh'; echo ''; bash start-server.sh; echo 'MLX-Embed stopped.'; read"
        echo -e "  ${GREEN}✓${NC} MLX-Embed window (server already running on :8000)"
    fi
    "$TMUX_BIN" set-window-option -t "${SESSION_NAME}:MLX-Embed" automatic-rename off 2>/dev/null || true
fi

# LiteLLM window — always present; starts proxy if not already running
LITELLM_DIR="$PROJECT_DIR/infrastructure"
if [[ -f "$LITELLM_DIR/litellm-config.yaml" ]]; then
    echo "Launching LiteLLM window..."
    if [[ "$LITELLM_STARTED_BY_PREFLIGHT" == "true" ]]; then
        "$TMUX_BIN" new-window -t "$SESSION_NAME" -n "LiteLLM" -d \
            "cd '$LITELLM_DIR' && .venv/bin/litellm --config litellm-config.yaml --port 4000; echo 'LiteLLM stopped.'; read"
        WAITED=0
        while [[ $WAITED -lt 10 ]]; do
            curl -sf --max-time 1 http://localhost:4000/v1/models &>/dev/null && break
            sleep 1; WAITED=$((WAITED + 1))
        done
        [[ $WAITED -lt 10 ]] && echo -e "  ${GREEN}✓${NC} LiteLLM Proxy started (${WAITED}s)" \
            || echo -e "  ${YELLOW}⚠${NC} LiteLLM Proxy still starting"
    else
        "$TMUX_BIN" new-window -t "$SESSION_NAME" -n "LiteLLM" -d \
            "cd '$LITELLM_DIR' && echo 'LiteLLM Proxy already running on :4000'; echo 'Restart: .venv/bin/litellm --config litellm-config.yaml --port 4000'; echo ''; .venv/bin/litellm --config litellm-config.yaml --port 4000; echo 'LiteLLM stopped.'; read"
        echo -e "  ${GREEN}✓${NC} LiteLLM window (proxy already running on :4000)"
    fi
    "$TMUX_BIN" set-window-option -t "${SESSION_NAME}:LiteLLM" automatic-rename off 2>/dev/null || true
fi

# Ollama window — live model status monitor
echo "Launching Ollama model monitor window..."
OLLAMA_MONITOR='while true; do
    clear
    echo "╔═══════════════════════════════════════════════╗"
    echo "║          Ollama Model Monitor (:11434)        ║"
    echo "╚═══════════════════════════════════════════════╝"
    echo ""
    if curl -sf --max-time 2 http://localhost:11434/api/version >/dev/null 2>&1; then
        echo "Status: ONLINE"
        echo ""
        echo "── Loaded Models (in VRAM) ──────────────────"
        ollama ps 2>/dev/null || echo "  (none running)"
        echo ""
        echo "── Available Models ─────────────────────────"
        ollama list 2>/dev/null || echo "  (ollama CLI not found)"
    else
        echo "Status: OFFLINE"
        echo ""
        echo "Ollama is not reachable on localhost:11434."
        echo "Start via: open -a Ollama (macOS) or ollama serve"
    fi
    echo ""
    echo "─────────────────────────────────────────────"
    echo "Refreshing every 30s. Press Ctrl-C to exit."
    sleep 30
done'
"$TMUX_BIN" new-window -t "$SESSION_NAME" -n "Ollama" -d "bash -c '$OLLAMA_MONITOR'; read"
"$TMUX_BIN" set-window-option -t "${SESSION_NAME}:Ollama" automatic-rename off 2>/dev/null || true
echo -e "  ${GREEN}✓${NC} Ollama model monitor window created"

# HUD window — RETIRED 2026-08-20, folded into the Watcher window, which runs the same
# jicm-watcher-hud.sh. window_target_index() gives HUD no index.

# Styx (Host Executor) — NO LONGER A TMUX WINDOW (2026-12-17).
# It is the launchd agent com.aion.styx. The bridge only ever talks to tmux as a CLIENT
# (new-window / send-keys / capture-pane), so a pane bought it nothing — and cost it two
# things it now has: survival across `tmux kill-server`, and automatic restart on crash.
# The launcher therefore only REPORTS on it; it never starts it.
#   status : launchctl print gui/$(id -u)/com.aion.styx
#   restart: launchctl kickstart -k gui/$(id -u)/com.aion.styx
BRIDGE_SCRIPT="$ALFRED_DIR/.claude/jobs/lib/host-executor-bridge.sh"
if [[ -f "$BRIDGE_SCRIPT" ]]; then
    if launchctl print "gui/$(id -u)/com.aion.styx" >/dev/null 2>&1; then
        echo -e "  ${GREEN}✓${NC} Styx (Host Executor) — launchd agent loaded"
    else
        echo -e "  ${YELLOW}⚠${NC} Styx (Host Executor) — launchd agent com.aion.styx NOT loaded;"
        echo -e "      chain dispatch is DOWN until: launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/com.aion.styx.plist"
    fi
fi

# W8: Protos (chain seed). Not flag-gated; PROTOS=off suppresses it for a lean launch.
if [[ "${PROTOS:-on}" != "off" ]]; then
    launch_protos_window
fi

# Set tmux options for better experience
"$TMUX_BIN" set-option -t "$SESSION_NAME" mouse on 2>/dev/null || true
"$TMUX_BIN" set-option -t "$SESSION_NAME" history-limit 10000 2>/dev/null || true
# Ensure chain windows (created later by bridge fork-resume) stack at 14+
"$TMUX_BIN" set-option -t "$SESSION_NAME" -g renumber-windows off 2>/dev/null || true

# Reorder all windows to their assigned indices
reorder_windows

echo ""
echo -e "${GREEN}╔═══════════════════════════════════════════════════════════════╗${NC}"
echo -e "${GREEN}║                    Aion is ready!                             ║${NC}"
echo -e "${GREEN}╚═══════════════════════════════════════════════════════════════╝${NC}"
echo ""
# Indices are READ FROM window_target_index(), never retyped. A hand-maintained copy
# of this list is how the summary came to claim chain windows start at W12 — which was
# GENIE's old window (Genie is now W4, Jacques W5). Chain windows genuinely start at 14.
echo -e "${CYAN}Tmux Windows:${NC}"
_w() { printf '  W%-3s %-13s %s\n' "$(window_target_index "$1")" "$1" "$2"; }
_w Jarvis      "Master Archon ($([ "$W0_FRESH" == "true" ] && echo "fresh" || echo "resumed"))"
[[ "${ALFRED:-on}" != "off" ]] && _w Alfred "Operations Archon (cwd ~/Claude/Alfred-Dev)"
[[ "${GENIE:-on}" != "off" ]] && _w Genie "Research Archon (cwd Projects/WVU)"
[[ "${JAQUES:-on}" != "off" ]] && _w Jacques "Contract Archon (cwd Projects/SnorkelTasks)"
[[ "${FLEMING:-on}" != "off" ]] && _w Fleming "Contract Archon (cwd Projects/micro1)"
[[ "${URIST:-on}" != "off" ]] && _w Urist "Dwarf Fortress Archon (cwd Projects/DwarfCron)"
[[ "${FIELDING:-on}" != "off" ]] && _w Fielding "Literary & Theological Archon"
[[ "$DEV_MODE" == "true" ]] && _w Jarvis-dev "Developer test driver"
[[ "${PROTOS:-on}" != "off" ]] && _w Protos "Chain seed (fork cache, model=${AION_MODEL})"
_w Watcher     "JICM context monitor + console"
_w Ollama      "Local model monitor (:11434)"
_w MLX-Embed   "Qwen3-Embedding-4B server (:8000)"
_w LiteLLM     "Model proxy (:4000)"
echo "  W14+              Chain windows (Alfred fork-resume tasks)"
echo "       (the HUD has no window of its own: it runs inside W$(window_target_index Watcher) Watcher)"
echo ""
echo -e "${CYAN}Archon Service Summary:${NC}"
echo -n "  Jarvis Infra : "; check_port 5432 && check_port 6333 "/collections" && check_port 7474 && echo -e "${GREEN}PG+Qdrant+Neo4j ✓${NC}" || echo -e "${YELLOW}partial${NC}"
echo -n "  Alfred Pulse : "; check_port 8800 "/api/v1/health" && echo -e "${GREEN}:8800 ✓${NC}" || echo -e "${YELLOW}⚠${NC}"
echo -n "  Dashboard    : "; check_port 8701 && echo -e "${GREEN}:8701 ✓${NC}" || echo -e "${YELLOW}⚠${NC}"
echo -n "  Usage Proxy  : "
if check_port 9800 "/health"; then
    echo -e "${GREEN}:9800 ✓${NC}"
else
    echo -e "${RED}OFFLINE — lanes are running UNTELEMETERED${NC}"
fi
echo -n "  AI Services  : "; check_port 11434 "/api/version" && echo -n -e "${GREEN}Ollama${NC} " || echo -n -e "${YELLOW}Ollama?${NC} "
check_port 8000 "/health" && echo -n -e "${GREEN}MLX${NC} " || echo -n -e "${YELLOW}MLX…${NC} "
check_port 4000 "/v1/models" && echo -e "${GREEN}LiteLLM${NC}" || echo -e "${YELLOW}LiteLLM…${NC}"
echo ""

# PROXY_OFFLINE used to be set and read by nothing. It is now the last thing
# printed, because a defect the operator scrolled past is a defect nobody has.
if [[ "$PROXY_OFFLINE" == "true" ]]; then
    echo -e "${RED}╔══════════════════════════════════════════════════════════════════╗${NC}"
    echo -e "${RED}║  TELEMETRY IS OFF FOR THIS RUN                                   ║${NC}"
    echo -e "${RED}║  The usage proxy did not come up. Lanes route direct to the API. ║${NC}"
    echo -e "${RED}║  Cost, cache and rate-limit data are NOT being recorded.         ║${NC}"
    echo -e "${RED}║  Restore: docker start aifred-dev-usage-proxy, then relaunch.    ║${NC}"
    echo -e "${RED}╚══════════════════════════════════════════════════════════════════╝${NC}"
    echo ""
fi

# Attach on Jarvis, never on whichever window the build happened to leave active. Cold path only:
# a top-up exits or attaches above, so this never moves an already-attached client.
"$TMUX_BIN" select-window -t "${SESSION_NAME}:Jarvis" 2>/dev/null || true

if [[ "$ITERM2_MODE" == "true" ]]; then
    echo "iTerm2 Integration Mode:"
    echo "  - tmux windows will appear as native iTerm2 tabs"
    echo "  - Switch windows: Cmd+[Number] or Cmd+Shift+[/]"
    echo "  - Dashboard: Shell > tmux > Dashboard"
    echo ""
    echo "Attaching with iTerm2 integration..."
    exec "$TMUX_BIN" -CC attach-session -t "$SESSION_NAME"
else
    echo "Keyboard shortcuts:"
    # Derived from window_target_index(). Ctrl+b <n> only reaches single-digit windows,
    # so anything above 9 is listed with the by-name form instead of a wrong digit.
    echo "  Ctrl+b then 0-9 - Jarvis ($(window_target_index Jarvis)), Alfred ($(window_target_index Alfred)), Genie ($(window_target_index Genie)), Jacques ($(window_target_index Jacques)), Jarvis-dev ($(window_target_index Jarvis-dev)), Protos ($(window_target_index Protos)), Watcher ($(window_target_index Watcher))"
    echo "  Ctrl+b then '   - Then type an index above 9 (Ollama $(window_target_index Ollama), MLX-Embed $(window_target_index MLX-Embed), LiteLLM $(window_target_index LiteLLM), Lit-Miner $(window_target_index Lit-Miner))"
    echo "  Watcher HUD: leave it with Ctrl+b <n>. Its q QUITS the console and closes the window."
    echo "  Ctrl+b then d     - Detach (leave running)"
    echo "  Ctrl+b then x     - Close current window"
    echo ""
    echo "Attaching to session..."
    exec "$TMUX_BIN" attach-session -t "$SESSION_NAME"
fi
