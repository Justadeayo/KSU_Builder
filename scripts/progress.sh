#!/usr/bin/env bash
# scripts/progress.sh — one live Telegram message for a whole run, reusable by any workflow.
#
# The message is posted by the first job (before any container starts). Later jobs
# receive its IDs as outputs and keep editing it. It has a 🔄 Refresh button and a timer,
# and ends with the final status. Every value shown comes from the environment.
#
# Commands:
#   start   <kernel-name> <device> <variant> <log-file> [susfs] [nomount] [manager]
#           Posts the message. Prints msg_id, started, run_id as key=value lines
#           (append them to $GITHUB_OUTPUT). Flags are true/false; empty shows n/a.
#   listen
#           Starts the detached listener that answers Refresh and ticks the timer.
#           Needs PROGRESS_* env. Writes its pid to $RUNNER_TEMP/progress/listener.pid.
#   set     <current> <total>
#           Drives the progress bar, ETA and count.
#   unlisten
#           Stops the listener started by `listen` in this job.
#   finish  <final-status-html>
#           Edits the message with the final status, removes the button, shows total time.
#
# Environment:
#   TELEGRAM_BOT_TOKEN, TELEGRAM_CHAT_ID   required; if unset the script does nothing
#   PROGRESS_TICK                          seconds between timer refreshes (default 15)
#   PROGRESS_MSG_ID, PROGRESS_STARTED, PROGRESS_RUN_ID, PROGRESS_TITLE, PROGRESS_DEVICE,
#   PROGRESS_VARIANT, PROGRESS_SUSFS, PROGRESS_NOMOUNT, PROGRESS_MANAGER, PROGRESS_LOG
#                                          set by the job that ran `start`, passed on as outputs
#
# Note: all listeners share one bot's getUpdates queue, so only one progress message per
# bot should be live at a time. Parallel runs can lose Refresh taps; the timer still works.

set -uo pipefail

API="https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN:-}"
TICK="${PROGRESS_TICK:-15}"
STATE_DIR="${RUNNER_TEMP:-/tmp}/progress"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

enabled() {
    [ -n "${TELEGRAM_BOT_TOKEN:-}" ] && [ -n "${TELEGRAM_CHAT_ID:-}" ]
}

# banner_file — assets/banners/<device>.jpg if it exists. When it does, the message is a
# photo and the status text is its caption.
banner_file() {
    local f="$SCRIPT_DIR/../assets/banners/${PROGRESS_DEVICE:-}.jpg"
    [ -n "${PROGRESS_DEVICE:-}" ] && [ -f "$f" ] && echo "$f"
    return 0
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

# yn <value> — true/false from workflow inputs; anything else (not applicable) shows n/a
# current_task — the step the job is on right now, set by `progress.sh task`
current_task() {
    local t
    t=$(cat "$STATE_DIR/task" 2>/dev/null)
    echo "${t:-Starting}"
}

yn() {
    case "${1:-}" in
        true)  echo "Yes" ;;
        false) echo "No" ;;
        *)     echo "n/a" ;;
    esac
}

# Progress state written by `set`: "<current> <total>"
progress_values() {
    [ -f "$STATE_DIR/progress" ] || return 1
    read -r PCUR PTOTAL < "$STATE_DIR/progress"
    [ "${PTOTAL:-0}" -gt 0 ] 2>/dev/null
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

progress_line() {
    local pct filled bar i
    if progress_values; then
        pct=$(( PCUR * 100 / PTOTAL ))
        [ "$pct" -gt 100 ] && pct=100
        filled=$(( pct / 5 ))
        bar=""
        for ((i = 0; i < 20; i++)); do
            if [ "$i" -lt "$filled" ]; then bar+="█"; else bar+="░"; fi
        done
        echo "[${bar}] ${pct}% (${PCUR}/${PTOTAL})"
    else
        bar=""
        for ((i = 0; i < 20; i++)); do bar+="░"; done
        local done_steps=""
        if [ -f "$STATE_DIR/progress" ]; then
            read -r done_steps _ < "$STATE_DIR/progress"
        fi
        if [ -n "$done_steps" ] && [ "$done_steps" -gt 0 ] 2>/dev/null; then
            echo "[${bar}] 0% (${done_steps} compile steps done, total not known)"
        else
            echo "[${bar}] 0% (counting steps)"
        fi
    fi
}

eta_line() {
    local now cs
    if progress_values && [ "$PCUR" -gt 0 ] && [ -f "$STATE_DIR/compile_started" ]; then
        now=$(date +%s)
        cs=$(cat "$STATE_DIR/compile_started")
        fmt_dur $(( (now - cs) * (PTOTAL - PCUR) / PCUR ))
    else
        echo "Calculating"
    fi
}

# current_file — the source file of the most recent compile line in the log
current_file() {
    local f
    f=$(grep -E '^  +(CC|AS) ' "${PROGRESS_LOG:-/dev/null}" 2>/dev/null | tail -n 1 | awk '{print $NF}')
    [ -n "$f" ] && echo "$f" || echo "waiting for first object"
}

render() {
    local elapsed compiling=""
    elapsed=$(( $(date +%s) - PROGRESS_STARTED ))
    [ -f "$STATE_DIR/compile_started" ] && compiling=1
    cat <<EOF
<b>$(echo "$PROGRESS_TITLE" | html_escape) Kernel Build</b>
⚙️ <b>Task:</b> $(current_task | html_escape)

🔄 <b>Status</b>
📱 Device: <code>$(echo "$PROGRESS_DEVICE" | html_escape)</code>
🏷 Variant: <code>$(echo "$PROGRESS_VARIANT" | html_escape)</code>
🛡 Susfs: $(yn "${PROGRESS_SUSFS:-}")
🧩 Nomount: $(yn "${PROGRESS_NOMOUNT:-}")
📦 Manager: $(yn "${PROGRESS_MANAGER:-}")

🕛 <b>Elapsed</b>
$(fmt_dur "$elapsed")
EOF
    if [ -n "$compiling" ]; then
        cat <<EOF

🔨 <b>Compiling</b>
<code>$(current_file | html_escape)</code>

⏳ <b>ETA</b>
$(eta_line "$elapsed")

📈 <b>Progress</b>
$(progress_line | html_escape)
EOF
    fi
    cat <<EOF

🖥 <b>System</b>
$(system_block)
EOF
}

push() {
    local text
    refresh_progress
    text=$(render)
    edit_message "$text" "$(build_keyboard "$PROGRESS_RUN_ID")"
}

# edit_message <html> <reply_markup-json> — caption for photo messages, text otherwise
edit_message() {
    if [ -n "$(banner_file)" ]; then
        tg editMessageCaption \
            --form-string chat_id="$TELEGRAM_CHAT_ID" \
            --form-string message_id="$PROGRESS_MSG_ID" \
            --form-string parse_mode="HTML" \
            --form-string caption="$1" \
            --form-string reply_markup="$2" >/dev/null 2>&1 || true
    else
        tg editMessageText \
            -d chat_id="$TELEGRAM_CHAT_ID" \
            -d message_id="$PROGRESS_MSG_ID" \
            -d parse_mode="HTML" \
            -d disable_web_page_preview="true" \
            --data-urlencode "text=$1" \
            --data-urlencode "reply_markup=$2" >/dev/null 2>&1 || true
    fi
}

cmd_start() {
    local title=$1 device=$2 variant=$3 log=$4 susfs=${5:-} nomount=${6:-} manager=${7:-}
    enabled || return 0
    local started run_id
    started=$(date +%s)
    run_id=${GITHUB_RUN_ID:-$started}-${GITHUB_RUN_ATTEMPT:-1}-${GITHUB_JOB:-job}
    export PROGRESS_TITLE="$title" PROGRESS_DEVICE="$device" PROGRESS_VARIANT="$variant"
    export PROGRESS_SUSFS="$susfs" PROGRESS_NOMOUNT="$nomount" PROGRESS_MANAGER="$manager"
    export PROGRESS_LOG="$log" PROGRESS_STARTED="$started" PROGRESS_RUN_ID="$run_id"
    local text resp msg_id banner
    text=$(render)
    banner=$(banner_file)
    if [ -n "$banner" ]; then
        resp=$(tg sendPhoto \
            --form-string chat_id="$TELEGRAM_CHAT_ID" \
            --form-string parse_mode="HTML" \
            -F photo=@"$banner" \
            --form-string caption="$text" \
            --form-string reply_markup="$(build_keyboard "$run_id")") || { echo "::warning::Progress message not sent" >&2; return 0; }
    else
    resp=$(tg sendMessage \
        -d chat_id="$TELEGRAM_CHAT_ID" \
        -d parse_mode="HTML" \
        -d disable_web_page_preview="true" \
        --data-urlencode "text=${text}" \
        --data-urlencode "reply_markup=$(build_keyboard "$run_id")") || { echo "::warning::Progress message not sent" >&2; return 0; }
    fi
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

# begin-compile <total> — called when the real compile starts, with the dry-run count
cmd_begin_compile() {
    mkdir -p "$STATE_DIR"
    printf '%s\n' "$1" > "$STATE_DIR/total"
    date +%s > "$STATE_DIR/compile_started"
    printf '0 %s\n' "$1" > "$STATE_DIR/progress"
    return 0
}

# refresh_progress — reads finished compile steps from the log (lines like "  CC  file.o")
refresh_progress() {
    [ -f "$STATE_DIR/compile_started" ] || return 0
    local total cur
    total=$(cat "$STATE_DIR/total" 2>/dev/null || echo 0)
    cur=$(grep -c -E '^  (CC|AS) ' "${PROGRESS_LOG:-/dev/null}" 2>/dev/null || true)
    printf '%s %s\n' "${cur:-0}" "${total:-0}" > "$STATE_DIR/progress"
}

cmd_task() {
    mkdir -p "$STATE_DIR"
    printf '%s\n' "$1" > "$STATE_DIR/task"
    # Show the new task now, without waiting for the next tick.
    if enabled && [ -n "${PROGRESS_MSG_ID:-}" ]; then push; fi
    return 0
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
    local elapsed text
    elapsed=$(( $(date +%s) - PROGRESS_STARTED ))
    text=$(cat <<EOF
<b>$(echo "$PROGRESS_TITLE" | html_escape) Kernel Build</b>

🔄 <b>Status</b>
${final}
📱 Device: <code>$(echo "$PROGRESS_DEVICE" | html_escape)</code>
🏷 Variant: <code>$(echo "$PROGRESS_VARIANT" | html_escape)</code>
🛡 Susfs: $(yn "${PROGRESS_SUSFS:-}")
🧩 Nomount: $(yn "${PROGRESS_NOMOUNT:-}")
📦 Manager: $(yn "${PROGRESS_MANAGER:-}")

🕛 <b>Total time</b>
$(fmt_dur "$elapsed")
EOF
)
    edit_message "$text" "$(build_keyboard "")"
}

case "${1:-}" in
    start)    shift; cmd_start "$@" ;;
    listen)   cmd_listen ;;
    set)      shift; cmd_set "$@" ;;
    task)     shift; cmd_task "$@" ;;
    begin-compile) shift; cmd_begin_compile "$@" ;;
    unlisten) cmd_unlisten ;;
    finish)   shift; cmd_finish "$@" ;;
    _loop)    enabled || exit 0; loop ;;
    *)
        echo "usage: progress.sh start|listen|set|task|unlisten|finish ..." >&2
        exit 2
        ;;
esac
