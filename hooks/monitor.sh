#!/usr/bin/env bash
# Heartbeat + change-detection + watch-ping delivery. Wired to UserPromptSubmit
# and PostToolUse. On each fire it:
#   1. refreshes our heartbeat and purges stale entries,
#   2. drains any /mw-watch pings addressed to us and injects them,
#   3. compares the current set of OTHER sessions to the set we last reported
#      and, when it changed, injects the delta plus each sibling's self-summary
#      and native name (what Claude Code's SendMessage addresses it by).
# Summaries are GENERATED only when someone runs /mw-status (read-time, cached);
# this hook just reads whatever siblings' entries currently hold.
set -uo pipefail
export MW_HOOK=monitor

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../lib/registry.sh
source "$SCRIPT_DIR/../lib/registry.sh" || exit 0
mw_init

# Claude Code waits for this hook before every prompt, so forks are the budget (each costs ~10 ms
# on a loaded machine). The quiet path is: one jq for the input with the repo lookup running beside
# it, one jq + mv for the registry (mw_scan). Do not add a fork to it.
exec 3< <(mw_repo_key "$PWD" </dev/null)   # hooks start in the session's cwd; checked below

session_id=""; cwd=""; transcript_path=""; event_name=""; t0=0
eval "$(jq -r 'now as $t | @sh "session_id=\(.session_id // "") cwd=\(.cwd // "") transcript_path=\(.transcript_path // "") event_name=\(.hook_event_name // "UserPromptSubmit") t0=\($t) MW_TICK_EPOCH=\($t | floor) MW_TICK_ISO=\($t | floor | todate)"' 2>/dev/null)"

[ -z "$session_id" ] && exit 0
[ -z "$cwd" ] && cwd="$(pwd)"
if [ "$cwd" = "$PWD" ]; then repo_key=""; IFS= read -r -d '' repo_key <&3; repo_key="${repo_key%$'\n'}"; else repo_key="$(mw_repo_key "$cwd")"; fi
exec 3<&-

MW_ELAPSED_MS=0
if mw_scan "$session_id" "$cwd" "$transcript_path" "monitor" "$repo_key" "$t0"; then
  baseline_saved=1
  mw_purge_orphan_inboxes
else
  baseline_saved=0
  mw_write_session "$session_id" "$cwd" "$transcript_path" "monitor" "$repo_key"
  mw_purge_stale  # before scanning, so departed sessions register as "left"
  MW_OTHERS_JSON="$(mw_active_for_repo "$repo_key" "$session_id")"
  MW_CURRENT_CSV="$(printf '%s' "$MW_OTHERS_JSON" | jq -r 'map(.session_id) | sort | join(",")' 2>/dev/null || printf '')"
  MW_PREV_CSV="$(jq -r '.known_others_csv // ""' "$MW_SESSIONS_DIR/$session_id.json" 2>/dev/null || printf '')"
fi
others_json="$MW_OTHERS_JSON"; current_csv="$MW_CURRENT_CSV"; prev_csv="$MW_PREV_CSV"
[ "$MW_ELAPSED_MS" -ge 100 ] && mw_log "slow monitor event=$event_name ${MW_ELAPSED_MS}ms"

# --- watch pings addressed to us (checked every fire, independent of roster) ---
msg_block=""; msg_count=0
[ -d "$MW_MESSAGES_DIR/$session_id" ] && msg_block="$(mw_drain_inbox "$session_id")"
[ -n "$msg_block" ] && msg_count="$(printf '%s\n' "$msg_block" | grep -c '✉' || printf 0)"

roster_changed=0
[ "$current_csv" != "$prev_csv" ] && roster_changed=1

# Nothing new to report (roster unchanged AND no pings) -> stay quiet.
if [ "$roster_changed" -eq 0 ] && [ -z "$msg_block" ]; then
  exit 0
fi

delta_block=""
joined_count=0; left_count=0
if [ "$roster_changed" -eq 1 ]; then
  # The baseline is persisted before reporting, so later hook fires don't re-emit.
  [ "$baseline_saved" -eq 1 ] || mw_set_known_others "$session_id" "$current_csv"

  named_json="$(printf '%s' "$others_json" | mw_add_native_names 2>/dev/null)" || named_json="$others_json"
  delta_block="multi-agent-watch UPDATE: registry changed for repo $repo_key"  # if the jq below ever fails
  eval "$(printf '%s' "$named_json" | jq -r --arg cur "$current_csv" --arg prev "$prev_csv" --arg repo "$repo_key" '
    def ids: split(",") | map(select(. != "")) | unique;
    def tag: "session=\(.session_id[0:8])"
      + (if (.native_name // "") != "" then " name=\(.native_name)" else "" end)
      + (if (.native_status // "") != "" then " [\(.native_status)]" else "" end)
      + " host=\(.host) pid=\(.pid) cwd=\(.cwd)";
    def doing($pad): if (.summary // "") != "" then "\n\($pad)doing: \(.summary)" else "" end;
    . as $all
    | (($cur | ids) - ($prev | ids)) as $joined
    | (($prev | ids) - ($cur | ids)) as $left
    | ([$joined[] as $s | $all[] | select(.session_id == $s) | "  + joined: \(tag) started=\(.started_at)\(doing("      "))\n"]
       + [$left[] | "  - left:   session=\(.[0:8])\n"]
       + ["  now active: \($all | length) other session(s)"]
       + [$all[] | "\n    - \(tag) hb=\(.last_heartbeat)\(doing("        "))"]
       + (if any($all[]; (.native_name // "") != "")
          then ["\n  To coordinate with a sibling, message it with the SendMessage tool, addressed by its name=."] else [] end)
      | add) as $text
    | @sh "joined_count=\($joined | length) left_count=\($left | length) delta_block=\("multi-agent-watch UPDATE: registry changed for repo \($repo)\n" + $text)"
  ' 2>/dev/null)"
fi

# --- assemble injected context ---
ctx=""
if [ -n "$msg_block" ]; then
  ctx="multi-agent-watch: $msg_count watch notification(s) for you:
${msg_block%$'\n'}"
fi
if [ -n "$delta_block" ]; then
  if [ -n "$ctx" ]; then ctx="${ctx}

${delta_block}"; else ctx="$delta_block"; fi
fi

{
  printf '\n!! multi-agent-watch: %s\n%s\n\n' \
    "$([ -n "$msg_block" ] && printf 'watch notification(s) + ' ; printf 'state')" "$ctx"
} >&2

notify_short=""
if [ "$msg_count" -gt 0 ]; then
  notify_short="${msg_count} watch notification(s) on $(basename "$repo_key")"
elif [ "$joined_count" -gt 0 ] && [ "$left_count" -gt 0 ]; then
  notify_short="${joined_count} joined / ${left_count} left $(basename "$repo_key")"
elif [ "$joined_count" -gt 0 ]; then
  notify_short="${joined_count} session(s) joined $(basename "$repo_key")"
elif [ "$left_count" -gt 0 ]; then
  notify_short="${left_count} session(s) left $(basename "$repo_key")"
fi
[ -n "$notify_short" ] && mw_notify_desktop "Claude Code: multi-agent" "$notify_short"

case "$ctx" in *"doing: "*|*"🔔"*) ctx="$ctx"$'\n\n'"$MW_SUMMARY_NOTE" ;; esac   # model context only, not stderr

mw_log "monitor event=$event_name repo=$repo_key pings=$msg_count joined=$joined_count left=$left_count roster_changed=$roster_changed"

jq -n \
  --arg ev "$event_name" \
  --arg ctx "$ctx" \
  '{
    hookSpecificOutput: {
      hookEventName: $ev,
      additionalContext: $ctx
    }
  }'

exit 0
