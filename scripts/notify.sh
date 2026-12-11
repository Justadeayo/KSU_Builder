#!/usr/bin/env bash
# scripts/notify.sh — file delivery and start-time marker for Telegram.
#
# Status text is NOT sent here. The single live message comes from scripts/progress.sh
# (start, Refresh button, final status). This script only:
#   start   prints the start epoch (used for durations)
#   finish  uploads the build outputs as files, no status text
#   fail    no-op (progress.sh stop already reports the failure)
set -uo pipefail

API="https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN:-}"

enabled() {
    [ -n "${TELEGRAM_BOT_TOKEN:-}" ] && [ -n "${TELEGRAM_CHAT_ID:-}" ]
}

send_doc() {
    enabled || return 0
    curl -sf -X POST "$API/sendDocument" \
        -F "chat_id=${TELEGRAM_CHAT_ID}" \
        -F "caption=$2" \
        -F "document=@$1" >/dev/null && return 0
    echo "::warning::Telegram file not sent: $1" >&2
    return 1
}

case "${1:-}" in
    start)
        date +%s
        ;;
    finish)
        # finish <device> <kernel> <compiler> <start-epoch> <path:label>...
        shift 5
        shopt -s nullglob
        files=()
        for arg in "$@"; do
            pattern="${arg%:*}"
            label="${arg##*:}"
            for f in $pattern; do
                [ -f "$f" ] || continue
                files+=("$f:$label")
            done
        done
        if [ "${#files[@]}" -eq 0 ]; then
            echo "::warning::No build outputs found, nothing to send." >&2
            exit 0
        fi
        failed=0
        for entry in "${files[@]}"; do
            send_doc "${entry%:*}" "${entry##*:}" || failed=1
        done
        [ "$failed" -eq 0 ] || exit 1
        ;;
    fail)
        # Failure status is shown on the progress message by progress.sh stop.
        exit 0
        ;;
    *)
        echo "       notify.sh start" >&2
        echo "       notify.sh finish <device> <kernel> <compiler> <start-epoch> <path:label>..." >&2
        echo "       notify.sh fail" >&2
        exit 2
        ;;
esac
