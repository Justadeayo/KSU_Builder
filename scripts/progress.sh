#!/usr/bin/env bash
# scripts/progress.sh — one live Telegram message for a whole run, reusable by any workflow.
#
# The message is posted by the first job (before any container starts). Later jobs
# receive its IDs as outputs and keep editing it. It has a 🔄 Refresh button, a timer,
# and host stats, and ends with the final status.
#
# Commands:
#   start   <title> <device> <variant> <log-file>
#           Posts the message. Prints msg_id, started, run_id as key=value lines
#           (append them to $GITHUB_OUTPUT).
#   listen
#           Starts the detached listener that answers Refresh and ticks the timer.
#           Needs PROGRESS_* env (see below). Writes its pid to $RUNNER_TEMP/progress.pid.
#   set     <current> <total>
#           Optional: drives the progress bar.
#   unlisten
#           Stops the listener started by `listen` in this job.
#   finish  <final-status-html>
#           Edits the message with the final status, removes the button, shows total time.
#
# Environment:
#   TELEGRAM_BOT_TOKEN, TELEGRAM_CHAT_ID   required; if unset the script does nothing
#   PROGRESS_TICK                          seconds between timer refreshes (default 60)
#   PROGRESS_MSG_ID, PROGRESS_STARTED, PROGRESS_RUN_ID,
#   PROGRESS_TITLE, PROGRESS_DEVICE, PROGRESS_VARIANT, PROGRESS_LOG
#                                          set by the job that ran `start`, passed on as outputs
#
# Note: all listeners share one bot's getUpdates queue, so only one progress message per
# bot should be live at a time. Parallel jobs racing for taps can lose a tap.

set -uo pipefail

API="https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN:-}"
TICK="${PROGRESS_TICK:-15}"
STATE_DIR="${RUNNER_TEMP:-/tmp}/progress"

enabled() {
    [ -n "${TELEGRAM_BOT_TOKEN:-}" ] && [ -n "${TELEGRAM_CHAT_ID:-}" ]
}

html_escape() {
    sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g'
}

fmt_dur() {
    local s=$1 h m
    h=$(( s / 3600 )); m=$(( (s % 3600) / 60 )); s=$(( s % 60 ))
    if [ "$h" -gt 0 ]; then printf '%dh %dm %ds' "$h" "$m" "$s"
    else printf '%dm %ds' "$m" "$s"; fi
}

tg() {
    local method=$1; shift
    curl -sf --max-time 40 -X POST "$API/$method" "$@"
}

build_keyboard() {
    if [ -n "${1:-}" ]; then
        jq -cn --arg d "refresh:$1" '{inline_keyboard:[[{text:"🔄 Refresh",callback_data:$d}]]}'
    else
        echo '{"inline_keyboard":[]}'
    fi
}

system_block() {
    local os cores load1 cpu_pct mem_used mem_total mem_pct disk_free disk_total disk_pct uptime_s
    os=$(. /etc/os-release 2>/dev/null; echo "${PRETTY_NAME:-unknown}")
    cores=$(nproc 2>/dev/null || echo 1)
    load1=$(cut -d' ' -f1 /proc/loadavg 2>/dev/null || echo 0)
    cpu_pct=$(awk -v l="$load1" -v c="$cores" 'BEGIN{p=l/c*100; if(p>100)p=100; printf "%.1f", p}')
    read -r mem_total mem_used < <(free -m | awk '/^Mem:/{print $2, $3}')
    mem_pct=$(awk -v u="$mem_used" -v t="$mem_total" 'BEGIN{ if(t>0) printf "%.1f", u/t*100; else print 0 }')
    read -r disk_total disk_free disk_pct < <(df -BG / | awk 'NR==2{gsub("G","",$2); gsub("G","",$4); gsub("%","",$5); print $2, $4, $5}')
    uptime_s=$(cut -d' ' -f1 /proc/uptime 2>/dev/null | cut -d. -f1)
    cat <<EOF
<pre>🐧 OS: ${os}
⚙️ CPU: ${cpu_pct}% (cores: ${cores}, load: ${load1})
💾 RAM: ${mem_used} / ${mem_total} MB (${mem_pct}%)
📁 Disk: ${disk_free} GB free of ${disk_total} GB (${disk_pct}% used)
⏳ Uptime: $(fmt_dur "${uptime_s:-0}")</pre>
EOF
}

progress_block() {
    [ -f "$STATE_DIR/progress" ] || return 0
    local cur total pct filled bar i
    read -r cur total < "$STATE_DIR/progress"
    [ "${total:-0}" -gt 0 ] 2>/dev/null || return 0
    pct=$(( cur * 100 / total ))
    [ "$pct" -gt 100 ] && pct=100
    filled=$(( pct / 5 ))
    bar=""
    for ((i = 0; i < 20; i++)); do
        if [ "$i" -lt "$filled" ]; then bar+="█"; else bar+="░"; fi
    done
    echo "📈 Progress: <code>[${bar}]</code> <b>${pct}%</b>"
    echo "🛠 Actions: <code>${cur}/${total}</code>"
}

render() {
    local elapsed last_line
    elapsed=$(( $(date +%s) - PROGRESS_STARTED ))
    last_line=""
    if [ -n "${PROGRESS_LOG:-}" ] && [ -f "$PROGRESS_LOG" ]; then
        last_line=$(tail -n 1 "$PROGRESS_LOG" 2>/dev/null | sed -e 's/\x1b\[[0-9;]*[A-Za-z]//g' | cut -c1-180 | html_escape)
    fi
    echo "<b>${PROGRESS_TITLE}</b>"
    echo
    echo "🔄 Status: <b>Running</b>"
    echo "📱 Device: <code>$(echo "$PROGRESS_DEVICE" | html_escape)</code>"
    echo "🏷 Variant: <code>$(echo "$PROGRESS_VARIANT" | html_escape)</code>"
    echo "🕛 Elapsed: <code>$(fmt_dur "$elapsed")</code>"
    progress_block
    [ -n "$last_line" ] && echo "📝 Latest: <code>${last_line}</code>"
    echo
    echo "<b>System</b>"
    system_block
    echo "<i>Updated $(TZ=Africa/Lagos date '+%H:%M:%S WAT') · tap Refresh for an instant update</i>"
}

push() {
    local text
    text=$(render)
    tg editMessageText \
        -d chat_id="$TELEGRAM_CHAT_ID" \
        -d message_id="$PROGRESS_MSG_ID" \
        -d parse_mode="HTML" \
        -d disable_web_page_preview="true" \
        --data-urlencode "text=${text}" \
        --data-urlencode "reply_markup=$(build_keyboard "$PROGRESS_RUN_ID")" >/dev/null 2>&1 || true
}

cmd_start() {
    local title=$1 device=$2 variant=$3 log=$4
    enabled || return 0
    local started run_id
    started=$(date +%s)
    run_id=${GITHUB_RUN_ID:-$started}-${GITHUB_RUN_ATTEMPT:-1}-${GITHUB_JOB:-job}
    export PROGRESS_TITLE="$title" PROGRESS_DEVICE="$device" PROGRESS_VARIANT="$variant"
    export PROGRESS_LOG="$log" PROGRESS_STARTED="$started" PROGRESS_RUN_ID="$run_id"
    local text resp msg_id
    text=$(render)
    resp=$(tg sendMessage \
        -d chat_id="$TELEGRAM_CHAT_ID" \
        -d parse_mode="HTML" \
        -d disable_web_page_preview="true" \
        --data-urlencode "text=${text}" \
        --data-urlencode "reply_markup=$(build_keyboard "$run_id")") || { echo "::warning::Progress message not sent" >&2; return 0; }
    msg_id=$(jq -r '.result.message_id' <<<"$resp")
    {
        echo "msg_id=${msg_id}"
        echo "started=${started}"
        echo "run_id=${run_id}"
    }
}

cmd_listen() {
    enabled || return 0
    mkdir -p "$STATE_DIR"
    # Detach so the listener keeps running after this step ends.
    setsid nohup bash "$0" _loop >"$STATE_DIR/listener.log" 2>&1 < /dev/null &
    echo $! > "$STATE_DIR/listener.pid"
}

loop() {
    local offset=0 last_tick now resp u id data cbid
    last_tick=$(date +%s)
    while true; do
        resp=$(curl -s --max-time 35 "$API/getUpdates?timeout=20&offset=${offset}&allowed_updates=%5B%22callback_query%22%5D") || resp=""
        while IFS= read -r u; do
            [ -z "$u" ] && continue
            id=$(jq -r '.update_id' <<<"$u")
            offset=$(( id + 1 ))
            data=$(jq -r '.callback_query.data // empty' <<<"$u")
            [ "$data" = "refresh:${PROGRESS_RUN_ID}" ] || continue
            cbid=$(jq -r '.callback_query.id' <<<"$u")
            tg answerCallbackQuery -d callback_query_id="$cbid" -d text="Refreshed" >/dev/null 2>&1 || true
            push
            last_tick=$(date +%s)
        done <<< "$(jq -c '.result[]?' <<<"$resp" 2>/dev/null)"

        now=$(date +%s)
        if [ $(( now - last_tick )) -ge "$TICK" ]; then
            push
            last_tick=$now
        fi
    done
}

cmd_set() {
    mkdir -p "$STATE_DIR"
    printf '%s %s\n' "$1" "$2" > "$STATE_DIR/progress"
}

cmd_unlisten() {
    [ -f "$STATE_DIR/listener.pid" ] && kill "$(cat "$STATE_DIR/listener.pid")" 2>/dev/null
    return 0
}

cmd_finish() {
    local final=$1
    enabled || return 0
    cmd_unlisten
    [ -n "${PROGRESS_MSG_ID:-}" ] || return 0
    local elapsed
    elapsed=$(( $(date +%s) - PROGRESS_STARTED ))
    tg editMessageText \
        -d chat_id="$TELEGRAM_CHAT_ID" \
        -d message_id="$PROGRESS_MSG_ID" \
        -d parse_mode="HTML" \
        -d disable_web_page_preview="true" \
        --data-urlencode "text=<b>${PROGRESS_TITLE}</b>

${final}
📱 Device: <code>$(echo "$PROGRESS_DEVICE" | html_escape)</code>
🏷 Variant: <code>$(echo "$PROGRESS_VARIANT" | html_escape)</code>
🕛 Total time: <code>$(fmt_dur "$elapsed")</code>
<i>Finished $(TZ=Africa/Lagos date '+%H:%M:%S WAT')</i>" \
        --data-urlencode "reply_markup=$(build_keyboard "")" >/dev/null 2>&1 || true
}

case "${1:-}" in
    start)    shift; cmd_start "$@" ;;
    listen)   cmd_listen ;;
    set)      shift; cmd_set "$@" ;;
    unlisten) cmd_unlisten ;;
    finish)   shift; cmd_finish "$@" ;;
    _loop)    enabled || exit 0; loop ;;
    *)
        echo "usage: progress.sh start|listen|set|unlisten|finish ..." >&2
        exit 2
        ;;
esac
