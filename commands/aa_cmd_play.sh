#!/bin/bash
# FPP Command: Announcement Assistant - Play
#
# Args:  $1 = slot index (0-5, passed from descriptions.json contentListUrl keys)
# Env:   MEDIADIR, FPPDIR, SCRIPTDIR set by FPP command runner

SLOT="${1}"
LOGFILE="${MEDIADIR:-/home/fpp/media}/logs/plugin-fpp-AnnouncementAssistant.log"
CONFIG="${MEDIADIR:-/home/fpp/media}/config/announcementassistant.json"
PLUGIN_DIR="$(dirname "$(dirname "$0")")"
PLAY_SCRIPT="${PLUGIN_DIR}/scripts/aa_play.sh"

log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] [fpp-cmd] $*" >> "$LOGFILE"; }

if [[ -z "$SLOT" ]]; then
    log "ERROR: no slot argument provided"
    exit 1
fi

if [[ ! -f "$CONFIG" ]]; then
    log "ERROR: config not found: $CONFIG"
    exit 1
fi

if [[ ! -f "$PLAY_SCRIPT" ]]; then
    log "ERROR: play script not found: $PLAY_SCRIPT"
    exit 1
fi

# Extract file and duck for the given slot index using python3
read -r FILE DUCK < <(python3 - <<PYEOF
import json, sys

try:
    cfg  = json.load(open("$CONFIG"))
    idx  = int("$SLOT")
    btns = cfg.get("buttons", [])
    btn  = btns[idx] if idx < len(btns) else {}
    f    = btn.get("file", "").strip()
    d    = btn.get("duck", cfg.get("duck", "25%"))
    d    = str(d).rstrip("%") + "%"
    print(f, d)
except Exception as e:
    print("", "25%")
PYEOF
)

if [[ -z "$FILE" ]]; then
    log "ERROR: no audio file configured for slot $SLOT"
    exit 1
fi

log "PLAY slot=$SLOT file=$FILE duck=$DUCK"
# Hand the announcement to a detached process and return at once.
#
# fppd runs this command on one of its HTTP worker threads, and a worker that
# is busy serves nothing: any request that lands on it waits until this
# command returns. aa_play.sh sends several requests back to fppd (slot
# status, duck, Play Media, restore) while it plays, so running it in the
# foreground for the length of the announcement made some of them stall for
# 10-35 seconds - dropping or delaying the announcement and, via the retry,
# sometimes playing it twice. www/trigger.php already starts it this way.
#
# Pass slot as 3rd arg so aa_play.sh can apply per-slot interrupt policy.
# stdin/stdout/stderr are all redirected so fppd is not left waiting on them.
if command -v setsid >/dev/null 2>&1; then
    setsid bash "$PLAY_SCRIPT" "$FILE" "$DUCK" "$SLOT" </dev/null >>"$LOGFILE" 2>&1 &
else
    nohup bash "$PLAY_SCRIPT" "$FILE" "$DUCK" "$SLOT" </dev/null >>"$LOGFILE" 2>&1 &
fi
exit 0
