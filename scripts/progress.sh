#!/usr/bin/env bash
# scripts/progress.sh — live build progress message for Telegram (reusable by any workflow).
#
# One message is posted and then edited in place with live stats. It has a
# "🔄 Refresh" button (tap to update immediately) and refreshes on a timer.
#
# Usage:
#   progress.sh start <state-dir> <title> <device> <variant> <log-file>
#   progress.sh set   <state-dir> <current> <total>       # optional: drives the progress bar
#   progress.sh stop  <state-dir> <final-status-html>     # kills listener, finalises message
#
# Environment:
#   TELEGRAM_BOT_TOKEN, TELEGRAM_CHAT_ID   required; if unset the script does nothing
#   PROGRESS_TICK                          seconds between timer refreshes (default 60)
#   PROGRESS_RUN_ID                        id used in the button callback (default: derived)
#
# State lives in <state-dir>: msg_id, started, meta, progress, listener.pid, run_id.
# Callback buttons carry "refresh:<run_id>", so a listener only reacts to its own run.
# Note: all listeners share one bot's getUpdates queue, so only run one progress
# message per bot at a time (parallel jobs will race for taps).

set -uo pipefail

API="https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN:-}"
TICK="${PROGRESS_TICK:-60}"

enabled() {
    [ -n "${TELEGRAM_BOT_TOKEN:-}" ] && [ -n "${TELEGRAM_CHAT_ID:-}" ]
}

# html_escape: keeps log lines and names from breaking HTML parse mode.
html_escape() {
    sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g'
}

fmt_dur() {
    local s=$1 h m
    h=$(( s / 3600 )); m=$(( (s % 3600) / 60 )); s=$(( s % 60 ))
    if [ "$h" -gt 0 ]; then printf '%dh %dm %ds' "$h" "$m" "$s"
    else printf '%dm %ds' "$m" "$s"; fi
}

# tg <method> [curl args...]  — returns the JSON body; non-2xx returns non-zero.
tg() {
    local method=$1; shift
    curl -sf --max-time 40 -X POST "$API/$method" "$@"
}

# build_keyboard <run_id>  — the inline Refresh button (empty keyboard when finished)
build_keyboard() {
    if [ -n "${1:-}" ]; then
        jq -cn --arg d "refresh:$1" '{inline_keyboard:[[{text:"🔄 Refresh",callback_data:$d}]]}'
    else
        echo '{"inline_keyboard":[]}'
    fi
}

# system_block — compact host stats (CPU, RAM, disk, load, uptime)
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

# progress_block — bar + counts if `set` was called, otherwise nothing.
progress_block() {
    local dir=$1
    [ -f "$dir/progress" ] || return 0
    local cur total pct filled bar i
    read -r cur total < "$dir/progress"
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

# render <state-dir> — prints the full HTML message for the current moment.
render() {
    local dir=$1
    local title device variant log started now elapsed last_line
    IFS='|' read -r title device variant log < "$dir/meta"
    started=$(cat "$dir/started")
    now=$(date +%s)
    elapsed=$(( now - started ))
    last_line=""
    if [ -f "$log" ]; then
        last_line=$(tail -n 1 "$log" 2>/dev/null | sed -e 's/\x1b\[[0-9;]*[A-Za-z]//g' | cut -c1-180 | html_escape)
    fi
    echo "<b>${title}</b>"
    echo
    echo "🔄 Status: <b>Building</b>"
    echo "📱 Device: <code>$(echo "$device" | html_escape)</code>"
    echo "🏷 Variant: <code>$(echo "$variant" | html_escape)</code>"
    echo "🕛 Elapsed: <code>$(fmt_dur "$elapsed")</code>"
    progress_block "$dir"
    [ -n "$last_line" ] && echo "📝 Latest: <code>${last_line}</code>"
    echo
    echo "<b>System</b>"
    system_block
    echo "<i>Updated $(TZ=Africa/Lagos date '+%H:%M:%S WAT') · tap Refresh for an instant update</i>"
}

# push <state-dir> [keyboard-run-id] — edits the progress message with the current render.
push() {
    local dir=$1 run_id=${2:-}
    local msg_id text kb
    msg_id=$(cat "$dir/msg_id")
    text=$(render "$dir")
    kb=$(build_keyboard "$run_id")
    tg editMessageText \
        -d chat_id="$TELEGRAM_CHAT_ID" \
        -d message_id="$msg_id" \
        -d parse_mode="HTML" \
        -d disable_web_page_preview="true" \
        --data-urlencode "text=${text}" \
        --data-urlencode "reply_markup=${kb}" >/dev/null 2>&1 || true
}

# listen <state-dir> <run_id> — background loop: answers Refresh taps and ticks the timer.
listen() {
    local dir=$1 run=$2
    local offset=0 last_tick now resp u id data cbid
    last_tick=$(date +%s)
    while true; do
        resp=$(curl -s --max-time 35 "$API/getUpdates?timeout=20&offset=${offset}&allowed_updates=%5B%22callback_query%22%5D") || resp=""
        while IFS= read -r u; do
            [ -z "$u" ] && continue
            id=$(jq -r '.update_id' <<<"$u")
            offset=$(( id + 1 ))
            data=$(jq -r '.callback_query.data // empty' <<<"$u")
            [ "$data" = "refresh:${run}" ] || continue
            cbid=$(jq -r '.callback_query.id' <<<"$u")
            tg answerCallbackQuery -d callback_query_id="$cbid" -d text="Refreshed" >/dev/null 2>&1 || true
            push "$dir" "$run"
            last_tick=$(date +%s)
        done <<< "$(jq -c '.result[]?' <<<"$resp" 2>/dev/null)"

        now=$(date +%s)
        if [ $(( now - last_tick )) -ge "$TICK" ]; then
            push "$dir" "$run"
            last_tick=$now
        fi
    done
}

cmd_start() {
    local dir=$1 title=$2 device=$3 variant=$4 log=$5
    enabled || return 0
    mkdir -p "$dir"
    local run=${PROGRESS_RUN_ID:-${GITHUB_RUN_ID:-$(date +%s)}-${GITHUB_RUN_ATTEMPT:-1}}
    printf '%s\n' "$run" > "$dir/run_id"
    printf '%s|%s|%s|%s\n' "$title" "$device" "$variant" "$log" > "$dir/meta"
    date +%s > "$dir/started"
    local text kb resp
    text=$(render "$dir")
    kb=$(build_keyboard "$run")
    resp=$(tg sendMessage \
        -d chat_id="$TELEGRAM_CHAT_ID" \
        -d parse_mode="HTML" \
        -d disable_web_page_preview="true" \
        --data-urlencode "text=${text}" \
        --data-urlencode "reply_markup=${kb}") || { echo "::warning::Progress message not sent" >&2; return 0; }
    jq -r '.result.message_id' <<<"$resp" > "$dir/msg_id"
    # Detach so the listener survives the step that started it.
    setsid nohup bash "$0" _listen "$dir" "$run" >"$dir/listener.log" 2>&1 < /dev/null &
    echo $! > "$dir/listener.pid"
}

cmd_set() {
    local dir=$1 cur=$2 total=$3
    printf '%s %s\n' "$cur" "$total" > "$dir/progress"
}

cmd_stop() {
    local dir=$1 final=$2
    enabled || return 0
    [ -f "$dir/listener.pid" ] && kill "$(cat "$dir/listener.pid")" 2>/dev/null
    [ -f "$dir/msg_id" ] || return 0
    local msg_id now started elapsed
    msg_id=$(cat "$dir/msg_id")
    IFS='|' read -r title device variant log < "$dir/meta"
    started=$(cat "$dir/started")
    now=$(date +%s)
    elapsed=$(( now - started ))
    tg editMessageText \
        -d chat_id="$TELEGRAM_CHAT_ID" \
        -d message_id="$msg_id" \
        -d parse_mode="HTML" \
        -d disable_web_page_preview="true" \
        --data-urlencode "text=<b>${title}</b>

${final}
📱 Device: <code>$(echo "$device" | html_escape)</code>
🏷 Variant: <code>$(echo "$variant" | html_escape)</code>
🕛 Total time: <code>$(fmt_dur "$elapsed")</code>
<i>Finished $(TZ=Africa/Lagos date '+%H:%M:%S WAT')</i>" \
        --data-urlencode "reply_markup=$(build_keyboard "")" >/dev/null 2>&1 || true
}

case "${1:-}" in
    start)   shift; cmd_start "$@" ;;
    set)     shift; cmd_set "$@" ;;
    stop)    shift; cmd_stop "$@" ;;
    _listen)
        shift
        enabled || exit 0
        listen "$1" "$2"
        ;;
    *)
        echo "usage: progress.sh start|set|stop ..." >&2
        exit 2
        ;;
esac
