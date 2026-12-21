#!/usr/bin/env bash
# bd-lane-wrapper.sh — auto-tag `bd create` with the session's lane.
#
# Source from your shell init:
#   [ -f /path/to/interline/scripts/bd-lane-wrapper.sh ] && \
#     source /path/to/interline/scripts/bd-lane-wrapper.sh
#
# Resolves a lane in this order, stops at first hit:
#   1. Sideband file: $HOME/.interband/interphase/lane/${CLAUDE_SESSION_ID}.json
#   2. Tmux session name parse (same rules as interline statusline)
#   3. Haiku 4.5 classification of title (only when title is present)
#
# Skips injection when:
#   - User passes --labels / -l (respects explicit intent)
#   - User passes --no-lane (escape hatch; flag is stripped before forwarding)
#   - No lane resolved from any source
#
# Env knobs:
#   BD_LANE_DEBUG=1      Print "auto-tag: lane=X (source)" to stderr
#   BD_LANE_VOCAB="..."  Override Haiku candidate list (comma-separated)
#   BD_LANE_DISABLE=1    Bypass entirely; forward to real bd

_il_bd_real() { command bd "$@"; }

_il_bd_log() { [ "${BD_LANE_DEBUG:-0}" = "1" ] && echo "bd-lane: $*" >&2 || true; }

# Source shared lane helpers. Resolved relative to this file so both
# direct-source from .bashrc and arbitrary install locations work.
_il_bd_libdir="$(dirname "${BASH_SOURCE[0]}")"
if [ -f "${_il_bd_libdir}/lib-lane.sh" ]; then
  source "${_il_bd_libdir}/lib-lane.sh"
else
  echo "bd-lane: missing required helper ${_il_bd_libdir}/lib-lane.sh — wrapper inert" >&2
fi
unset _il_bd_libdir

# Check if a lane has at least one existing bead. Returns 0 if real, 1 if phantom.
# Phantom = the resolved lane name has no labeled beads anywhere in the project,
# which usually means a typo'd tmux session name or an unbootstrapped workstream.
_il_bd_lane_has_beads() {
  local lane="$1"
  [ -z "$lane" ] && return 1
  command -v bd > /dev/null 2>&1 || return 0  # No bd → can't verify; assume real
  # timeout uses PATH lookup (not shell function lookup), so this hits the
  # bd binary directly, not the wrapper function. `command` would be wrong
  # here because timeout can't run shell builtins.
  local out
  out=$(timeout 2 bd list --label="$lane" --limit 1 --json --quiet 2>/dev/null)
  local rc=$?
  # If bd failed (no db reachable from cwd, timeout, etc.) we can't verify —
  # treat as inconclusive and return success so the wrapper doesn't false-positive
  # phantom warnings when running from a nested git repo without BEADS_DIR set.
  [ "$rc" -ne 0 ] && return 0
  local count
  count=$(echo "$out" | jq 'length' 2>/dev/null)
  [ "${count:-0}" -gt 0 ]
}

# List up to 5 existing labels sharing a prefix with the input.
# Used in phantom-lane suggestions to catch typos like interlyze→interspect.
_il_bd_lane_suggestions() {
  local input="$1"
  local prefix="${input:0:5}"
  [ -z "$prefix" ] && return 1
  command -v bd > /dev/null 2>&1 || return 1
  timeout 3 bd list --json --quiet 2>/dev/null \
    | jq -r '[.[].labels[]?] | unique | .[]' 2>/dev/null \
    | grep -E "^${prefix}" \
    | grep -v -F -x "$input" \
    | head -5 \
    | tr '\n' ' '
}

# Print a stderr warning when a resolved lane appears to be a phantom.
# Always prints (not gated by BD_LANE_DEBUG) — phantoms are exceptional.
_il_bd_warn_phantom() {
  local lane="$1" source="$2"
  echo "bd-lane: WARNING: lane='${lane}' (from ${source}) has 0 existing beads — possible phantom (typo? unbootstrapped lane?)" >&2
  local suggestions
  suggestions=$(_il_bd_lane_suggestions "$lane" 2>/dev/null)
  if [ -n "$suggestions" ]; then
    echo "bd-lane: did you mean: ${suggestions% }" >&2
  fi
  echo "bd-lane: applying anyway — pass --no-lane to skip, or BD_LANE_STRICT=1 to fall through to Haiku" >&2
}

# Detect lane from sideband file, then tmux. Echoes lane and source name.
# Thin wrapper around the shared resolver in lib-lane.sh.
_il_bd_detect_lane_local() {
  _il_lane_resolve
}

# Build the candidate-lane vocabulary for Haiku classification.
# Combines tmux-derived lanes with BD_LANE_VOCAB if set.
_il_bd_lane_vocab() {
  if [ -n "${BD_LANE_VOCAB:-}" ]; then
    echo "$BD_LANE_VOCAB"
    return 0
  fi
  local lanes=""
  if command -v tmux > /dev/null 2>&1; then
    while IFS= read -r sn; do
      local cand
      if cand=$(_il_lane_parse_session_name "$sn"); then
        lanes="${lanes}${cand},"
      fi
    done < <(tmux list-sessions -F '#S' 2>/dev/null | sort -u)
  fi
  # Strip trailing comma; fall back to a hardcoded default if empty.
  lanes="${lanes%,}"
  echo "${lanes:-graph,interflux,strategy,usability,interlyze,interweave,orchestration,ux}"
}

# Classify a title via Haiku 4.5; echoes a lane name on success.
_il_bd_classify_haiku() {
  local title="$1"
  [ -z "$title" ] && return 1
  command -v claude > /dev/null 2>&1 || return 1
  local vocab
  vocab=$(_il_bd_lane_vocab)
  local prompt="Classify this task into exactly one of these lanes: ${vocab}, or 'none' if no lane fits.
Reply with ONLY the lane name in lowercase. No prose, no punctuation, no markdown.

Title: ${title}"
  local out
  out=$(timeout 10 claude -p --model claude-haiku-4-5 "$prompt" 2>/dev/null \
    | tr -d '[:space:]' | tr '[:upper:]' '[:lower:]')
  [ -z "$out" ] || [ "$out" = "none" ] && return 1
  case ",${vocab}," in
    *",${out},"*) echo "$out"; return 0 ;;
  esac
  return 1
}

# Scan create args for: --labels presence, --no-lane flag, title, description.
# Outputs a tab-separated record: HAS_LABELS\tHAS_NO_LANE\tTITLE\tDESCRIPTION
_il_bd_scan_args() {
  local has_labels=0 has_no_lane=0 title="" desc=""
  local capture_next="" past_doubledash=0
  local a _il_s _il_i _il_ch
  for a in "$@"; do
    if [ "$past_doubledash" = "1" ]; then
      [ -z "$title" ] && title="$a"
      continue
    fi
    if [ "$capture_next" = "desc" ]; then
      desc="$a"
      capture_next=""
      continue
    fi
    if [ "$capture_next" = "skip" ]; then
      capture_next=""
      continue
    fi
    case "$a" in
      --) past_doubledash=1 ;;
      --no-lane) has_no_lane=1 ;;
      --labels) has_labels=1; capture_next="skip" ;;
      --labels=*) has_labels=1 ;;
      --description) capture_next="desc" ;;
      --description=*) desc="${a#*=}" ;;
      --dry-run|--ephemeral|--force|--help|--no-history|--no-inherit-labels|--silent|--stdin|--validate|--global|--ignore-schema-skew|--json|--profile|--quiet|--readonly|--sandbox|--verbose)
        capture_next="" ;;
      --*=*) capture_next="" ;;
      --*) capture_next="skip" ;;
      -?*)
        _il_s="${a#-}"
        for (( _il_i = 0; _il_i < ${#_il_s}; _il_i++ )); do
          _il_ch="${_il_s:_il_i:1}"
          case "$_il_ch" in
            h|q|v) ;;
            l)
              has_labels=1
              if [ $(( _il_i + 1 )) -eq ${#_il_s} ]; then
                capture_next="skip"
              fi
              break
              ;;
            d)
              if [ $(( _il_i + 1 )) -eq ${#_il_s} ]; then
                capture_next="desc"
              else
                local _il_rest="${_il_s:_il_i+1}"
                desc="${_il_rest#=}"
              fi
              break
              ;;
            *)
              if [ $(( _il_i + 1 )) -eq ${#_il_s} ]; then
                capture_next="skip"
              fi
              break
              ;;
          esac
        done
        ;;
      *)
        if [ -z "$title" ]; then
          title="$a"
        fi
        ;;
    esac
  done
  printf '%s\t%s\t%s\t%s\n' "$has_labels" "$has_no_lane" "$title" "$desc"
}

bd() {
  if [ "${BD_LANE_DISABLE:-0}" = "1" ]; then
    command bd "$@"
    return $?
  fi
  if [ "$#" -eq 0 ] || { [ "$1" != "create" ] && [ "$1" != "new" ]; }; then
    command bd "$@"
    return $?
  fi

  # A shell restored from a function snapshot may carry `bd` without all
  # direct and transitive helpers below. Forward untagged rather than fail
  # or emit missing-function diagnostics.
  local _il_h
  for _il_h in \
    _il_bd_scan_args _il_bd_log _il_bd_detect_lane_local _il_bd_classify_haiku \
    _il_bd_lane_vocab _il_bd_lane_has_beads _il_bd_lane_suggestions _il_bd_warn_phantom \
    _il_lane_resolve _il_lane_parse_session_name _il_lane_tmux_session_name; do
    if ! declare -F "$_il_h" > /dev/null 2>&1; then
      local _il_sub="$1"; shift
      local _il_fb=() _il_a _il_skip_next=0 _il_past_dd=0 _il_s _il_i _il_ch
      for _il_a in "$@"; do
        if [ "$_il_past_dd" = "1" ]; then
          _il_fb+=("$_il_a")
          continue
        fi
        if [ "$_il_skip_next" = "1" ]; then
          _il_fb+=("$_il_a")
          _il_skip_next=0
          continue
        fi
        case "$_il_a" in
          --)
            _il_past_dd=1
            _il_fb+=("$_il_a")
            ;;
          --no-lane)
            ;;
          --dry-run|--ephemeral|--force|--help|--no-history|--no-inherit-labels|--silent|--stdin|--validate|--global|--ignore-schema-skew|--json|--profile|--quiet|--readonly|--sandbox|--verbose)
            _il_fb+=("$_il_a")
            ;;
          --*=*)
            _il_fb+=("$_il_a")
            ;;
          --*)
            _il_fb+=("$_il_a")
            _il_skip_next=1
            ;;
          -?*)
            _il_fb+=("$_il_a")
            _il_s="${_il_a#-}"
            for (( _il_i = 0; _il_i < ${#_il_s}; _il_i++ )); do
              _il_ch="${_il_s:_il_i:1}"
              case "$_il_ch" in
                h|q|v) ;;
                *)
                  if [ $(( _il_i + 1 )) -eq ${#_il_s} ]; then
                    _il_skip_next=1
                  fi
                  break
                  ;;
              esac
            done
            ;;
          *)
            _il_fb+=("$_il_a")
            ;;
        esac
      done
      command bd "$_il_sub" "${_il_fb[@]}"
      return $?
    fi
  done

  local sub="$1"; shift
  local scan
  scan=$(_il_bd_scan_args "$@")
  local has_labels has_no_lane title desc
  IFS=$'\t' read -r has_labels has_no_lane title desc <<<"$scan"

  # Strip --no-lane flag (preserving option values, clustered short flags, and args after --).
  if [ "$has_no_lane" = "1" ]; then
    local args=() _il_skip_next=0 _il_past_dd=0 _il_s _il_i _il_ch a
    for a in "$@"; do
      if [ "$_il_past_dd" = "1" ]; then
        args+=("$a")
        continue
      fi
      if [ "$_il_skip_next" = "1" ]; then
        args+=("$a")
        _il_skip_next=0
        continue
      fi
      case "$a" in
        --)
          _il_past_dd=1
          args+=("$a")
          ;;
        --no-lane)
          ;;
        --dry-run|--ephemeral|--force|--help|--no-history|--no-inherit-labels|--silent|--stdin|--validate|--global|--ignore-schema-skew|--json|--profile|--quiet|--readonly|--sandbox|--verbose)
          args+=("$a")
          ;;
        --*=*)
          args+=("$a")
          ;;
        --*)
          args+=("$a")
          _il_skip_next=1
          ;;
        -?*)
          args+=("$a")
          _il_s="${a#-}"
          for (( _il_i = 0; _il_i < ${#_il_s}; _il_i++ )); do
            _il_ch="${_il_s:_il_i:1}"
            case "$_il_ch" in
              h|q|v) ;;
              *)
                if [ $(( _il_i + 1 )) -eq ${#_il_s} ]; then
                  _il_skip_next=1
                fi
                break
                ;;
            esac
          done
          ;;
        *)
          args+=("$a")
          ;;
      esac
    done
    _il_bd_log "skipped (--no-lane)"
    command bd "$sub" "${args[@]}"
    return $?
  fi

  if [ "$has_labels" = "1" ]; then
    _il_bd_log "skipped (--labels supplied)"
    command bd "$sub" "$@"
    return $?
  fi

  local lane="" source=""
  local detected
  if detected=$(_il_bd_detect_lane_local); then
    lane="${detected% *}"
    source="${detected##* }"
  elif [ -n "$title" ]; then
    if lane=$(_il_bd_classify_haiku "$title"); then
      source="haiku"
    fi
  fi

  # Phantom-lane check: warn if the resolved lane has no existing beads.
  # Default = warn but still apply (don't break new-lane bootstrap).
  # BD_LANE_STRICT=1 = warn + drop the lane and fall through to Haiku/no-tag.
  if [ -n "$lane" ] && ! _il_bd_lane_has_beads "$lane"; then
    _il_bd_warn_phantom "$lane" "$source"
    if [ "${BD_LANE_STRICT:-0}" = "1" ]; then
      _il_bd_log "strict mode: dropping phantom lane, retrying with Haiku"
      lane=""
      if [ -n "$title" ] && lane=$(_il_bd_classify_haiku "$title"); then
        source="haiku-fallback"
        # Re-check the Haiku result (Haiku vocab can also include phantom names)
        if ! _il_bd_lane_has_beads "$lane"; then
          _il_bd_warn_phantom "$lane" "$source"
          lane=""
        fi
      fi
    fi
  fi

  if [ -n "$lane" ]; then
    _il_bd_log "lane=${lane} (${source})"
    # Insert --labels="$lane" before a real '--' terminator so it stays a flag;
    # otherwise append at the end to preserve existing argument order.
    local _il_out=() _il_inserted=0 _il_skip_next=0 _il_s _il_i _il_ch _il_a
    for _il_a in "$@"; do
      if [ "$_il_inserted" = "1" ]; then
        _il_out+=("$_il_a")
        continue
      fi
      if [ "$_il_skip_next" = "1" ]; then
        _il_out+=("$_il_a")
        _il_skip_next=0
        continue
      fi
      case "$_il_a" in
        --)
          _il_out+=("--labels=${lane}" "--")
          _il_inserted=1
          ;;
        --dry-run|--ephemeral|--force|--help|--no-history|--no-inherit-labels|--silent|--stdin|--validate|--global|--ignore-schema-skew|--json|--profile|--quiet|--readonly|--sandbox|--verbose)
          _il_out+=("$_il_a")
          ;;
        --*=*)
          _il_out+=("$_il_a")
          ;;
        --*)
          _il_out+=("$_il_a")
          _il_skip_next=1
          ;;
        -?*)
          _il_out+=("$_il_a")
          _il_s="${_il_a#-}"
          for (( _il_i = 0; _il_i < ${#_il_s}; _il_i++ )); do
            _il_ch="${_il_s:_il_i:1}"
            case "$_il_ch" in
              h|q|v) ;;
              *)
                if [ $(( _il_i + 1 )) -eq ${#_il_s} ]; then
                  _il_skip_next=1
                fi
                break
                ;;
            esac
          done
          ;;
        *)
          _il_out+=("$_il_a")
          ;;
      esac
    done
    if [ "$_il_inserted" = "0" ]; then
      _il_out+=("--labels=${lane}")
    fi
    command bd "$sub" "${_il_out[@]}"
    return $?
  fi
  _il_bd_log "no lane resolved"
  command bd "$sub" "$@"
}

# Export functions so child non-interactive shells (e.g. Claude Code's Bash tool,
# scripts spawned via `bash -c`) inherit the wrapper. Bash propagates exported
# functions through the BASH_FUNC_<name>%% env vars.
export -f bd \
  _il_bd_real _il_bd_log \
  _il_bd_detect_lane_local \
  _il_bd_lane_vocab _il_bd_classify_haiku \
  _il_bd_scan_args \
  _il_bd_lane_has_beads _il_bd_lane_suggestions _il_bd_warn_phantom \
  _il_lane_parse_session_name _il_lane_tmux_session_name _il_lane_resolve 2>/dev/null || true
