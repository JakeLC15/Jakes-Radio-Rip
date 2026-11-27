#!/bin/bash

echo "========================================"
echo "JAKE'S STATION RIPPER STARTING"
echo "BUILD TEST: 2026-11-27-1"
echo "========================================"

set -uo pipefail

echo "Streamripper:"
streamripper --version || true

echo "========================================"

CONFIG_PATH="/data/options.json"
MAX_RETRIES=5
RETRY_DELAY=10

LOGGING_ENABLED="false"
BASE_OUTPUT_DIR="/media/stationripper"
CONTINUOUS_RECORDING="false"
MIN_FILE_SIZE_MB="1.0"
MUSICBRAINZ_TAGGING="true"
PURGE_DUPLICATES="true"

# Universal storage configuration defaults
NAS_MOUNT_CHECK="false"
NAS_STATUS_ENTITY=""
NAS_STATE_FILE="/tmp/jakes_station_ripper_nas_state"
NAS_MONITOR_PID=""
STREAM_PID_DIR="/tmp/jakes_station_ripper_pids"
mkdir -p "$STREAM_PID_DIR"
echo "online" > "$NAS_STATE_FILE"

STREAM_URLS=()

if [ -f "$CONFIG_PATH" ]; then
    BASE_OUTPUT_DIR=$(jq --raw-output '.output_dir // "/media/stationripper"' "$CONFIG_PATH")
    LOGGING_ENABLED=$(jq --raw-output '.logging // false' "$CONFIG_PATH")
    MIN_FILE_SIZE_MB=$(jq --raw-output '.min_file_size_mb // 1' "$CONFIG_PATH")
    CONTINUOUS_RECORDING=$(jq --raw-output '.continuous_recording // false' "$CONFIG_PATH")
    MUSICBRAINZ_TAGGING=$(jq --raw-output '.musicbrainz_tagging // true' "$CONFIG_PATH")
    PURGE_DUPLICATES=$(jq --raw-output '.purge_duplicates // true' "$CONFIG_PATH")
    NAS_MOUNT_CHECK=$(jq --raw-output '.nas_mount_check // ""' "$CONFIG_PATH")
    NAS_STATUS_ENTITY=$(jq --raw-output '.nas_status_entity // ""' "$CONFIG_PATH")

    mapfile -t STREAM_URLS < <(jq --raw-output '.streams[] // empty' "$CONFIG_PATH")
fi

ADS_REMOVED_FILE="${BASE_OUTPUT_DIR}/ads_removed.json"
ADS_REMOVED_LOCK="${BASE_OUTPUT_DIR}/ads_removed.lock"
DUPLICATES_REMOVED_FILE="${BASE_OUTPUT_DIR}/duplicates_removed.json"
DUPLICATES_REMOVED_LOCK="${BASE_OUTPUT_DIR}/duplicates_removed.lock"
STATUS_FILE="${BASE_OUTPUT_DIR}/status.json"
STATUS_LOCK="${BASE_OUTPUT_DIR}/status.lock"

export STATUS_FILE
export STATUS_LOCK
export ADS_REMOVED_FILE
export ADS_REMOVED_LOCK
export DUPLICATES_REMOVED_FILE
export DUPLICATES_REMOVED_LOCK

# NAS state is shared with the Python Ingress server. The HA entity is the source
# of truth when checking is enabled; API failures fail closed (offline).
export NAS_MOUNT_CHECK NAS_STATUS_ENTITY NAS_STATE_FILE
nas_state_is_online() {
    [ "$NAS_MOUNT_CHECK" != "true" ] || [ "$(cat "$NAS_STATE_FILE" 2>/dev/null)" = "online" ]
}
query_nas_state() {
    local response state
    response=$(curl -fsS --connect-timeout 2 --max-time 4 \
        -H "Authorization: Bearer ${SUPERVISOR_TOKEN:-}" \
        -H "Content-Type: application/json" \
        "http://supervisor/core/api/states/${NAS_STATUS_ENTITY}" 2>/dev/null) || { echo offline; return; }
    state=$(printf '%s' "$response" | jq -r '.state // "unknown"' 2>/dev/null)
    [ "$state" = "on" ] && { echo online; return; }
    echo offline
}
prepare_storage() {
    # Called only after the HA NAS sensor reports ON (or monitoring is disabled).
    # Create the output directory and first-run JSON files before publishing NAS=online.
    mkdir -p "$BASE_OUTPUT_DIR" || {
        echo "ERROR: Cannot create output directory: $BASE_OUTPUT_DIR"
        return 1
    }

    if [ ! -f "$STATUS_FILE" ]; then
        printf '{}\n' > "$STATUS_FILE" || {
            echo "ERROR: Cannot initialize status file: $STATUS_FILE"
            return 1
        }
    fi
    if [ ! -f "$ADS_REMOVED_FILE" ]; then
        printf '{"count":0}\n' > "$ADS_REMOVED_FILE" || return 1
    fi
    if [ ! -f "$DUPLICATES_REMOVED_FILE" ]; then
        printf '{"count":0}\n' > "$DUPLICATES_REMOVED_FILE" || return 1
    fi

    # Verify that status.json is valid JSON. If it is empty/corrupt, repair it
    # before any recording worker is allowed to call jq against it.
    if ! jq -e 'type == "object"' "$STATUS_FILE" >/dev/null 2>&1; then
        printf '{}\n' > "$STATUS_FILE" || return 1
    fi
    return 0
}
monitor_nas() {
    local previous current pidfile pid
    previous="$(cat "$NAS_STATE_FILE" 2>/dev/null || echo offline)"
    while true; do
        if [ "$NAS_MOUNT_CHECK" = "true" ]; then
            current=$(query_nas_state)
        else
            current=online
        fi
        if [ "$current" != "$previous" ]; then
            if [ "$current" = "offline" ]; then
                # Publish offline first so no wrapper can start a new write.
                printf 'offline\n' > "$NAS_STATE_FILE"
                echo "⚠️ NAS sensor is not ON. Pausing recording and file operations."
                for pidfile in "$STREAM_PID_DIR"/*.pid; do
                    [ -f "$pidfile" ] || continue
                    pid=$(cat "$pidfile" 2>/dev/null || true)
                    case "$pid" in ''|*[!0-9]*) continue ;; esac
                    kill -TERM "$pid" 2>/dev/null || true
                done
            else
                echo "NAS sensor is ON. Preparing storage before resuming recording..."
                if prepare_storage; then
                    # Publish online only after status.json and counters are ready.
                    printf 'online\n' > "$NAS_STATE_FILE"
                    echo "🧹 Cleaning old incomplete files..."
                    find "$BASE_OUTPUT_DIR" -type f -path "*/incomplete/*" -delete 2>/dev/null || true
                    echo "✅ Storage ready. Recording may resume."
                else
                    current=offline
                    printf 'offline\n' > "$NAS_STATE_FILE"
                    echo "⚠️ Could not initialize NAS output directory; remaining paused."
                fi
            fi
            previous="$current"
        fi
        sleep 10
    done
}
if [ "$NAS_MOUNT_CHECK" = "true" ]; then
    printf 'offline\n' > "$NAS_STATE_FILE"
    echo "NAS monitoring enabled for entity: $NAS_STATUS_ENTITY"
    monitor_nas &
    NAS_MONITOR_PID=$!
else
    if prepare_storage; then
        printf 'online\n' > "$NAS_STATE_FILE"
    else
        echo "ERROR: Could not initialize output directory: $BASE_OUTPUT_DIR"
        exit 1
    fi
    echo "🧹 Cleaning old incomplete files..."
    find "$BASE_OUTPUT_DIR" -type f -path "*/incomplete/*" -delete 2>/dev/null || true
fi

# Status function
update_status() {
    nas_state_is_online || return 0
    local station="$1"
    local status="$2"
    local reconnects="${3:-0}"
    local error="${4:-}"
    local status_dir
    status_dir=$(dirname "$STATUS_FILE")
    mkdir -p "$status_dir" 2>/dev/null || return 0

    (
        flock 200 || exit 0
        # First-run safeguard: create the JSON file while holding the same lock
        # used by all status writers, so concurrent stream workers cannot race.
        if [ ! -f "$STATUS_FILE" ] || ! jq -e 'type == "object"' "$STATUS_FILE" >/dev/null 2>&1; then
            printf '{}\n' > "$STATUS_FILE" || exit 0
        fi

        local tmp_file="${STATUS_FILE}.$$"
        if jq \
            --arg station "$station" \
            --arg status "$status" \
            --argjson reconnects "$reconnects" \
            --arg error "$error" \
            '. + {($station): {status: $status, reconnects: $reconnects, last_error: $error}}' \
            "$STATUS_FILE" > "$tmp_file"; then
            mv "$tmp_file" "$STATUS_FILE"
        else
            rm -f "$tmp_file"
            echo "⚠️ Failed to update status for $station"
        fi
    ) 200>"$STATUS_LOCK"
}

# Purge button function
run_duplicate_cleanup() {
    echo "🧹 Starting manual duplicate purge..."
    find "$BASE_OUTPUT_DIR" -type f -name "*.mp3" | grep -E "\([0-9]+\)\.mp3$" | tr '\n' '\0' | xargs -0 rm -f
    echo "✅ Duplicate purge complete!"
}

increment_ads_removed() {
    local count="$1"

    (
        flock 200

        local current
        current=$(jq -r '.count // 0' "$ADS_REMOVED_FILE" 2>/dev/null) || current=0
        [[ "$current" =~ ^[0-9]+$ ]] || current=0
        current=$((current + count))

        local tmp_file="${ADS_REMOVED_FILE}.$$"

        if jq --argjson count "$current" '.count = $count' \
            "$ADS_REMOVED_FILE" > "$tmp_file" 2>/dev/null; then
            mv -f "$tmp_file" "$ADS_REMOVED_FILE"
        else
            rm -f "$tmp_file"
            echo "{\"count\": $current}" > "$ADS_REMOVED_FILE"
        fi
    ) 200>"$ADS_REMOVED_LOCK"
}

# Auto-increment duplicate tracker file function
increment_duplicates_removed() {
    local count="$1"
    (
        flock 200
        local current
        current=$(jq -r '.count // 0' "$DUPLICATES_REMOVED_FILE" 2>/dev/null) || current=0
        [[ "$current" =~ ^[0-9]+$ ]] || current=0
        current=$((current + count))

        local tmp_file="${DUPLICATES_REMOVED_FILE}.$$"
        if jq --argjson count "$current" '.count = $count' \
            "$DUPLICATES_REMOVED_FILE" > "$tmp_file" 2>/dev/null; then
            mv -f "$tmp_file" "$DUPLICATES_REMOVED_FILE"
        else
            rm -f "$tmp_file"
            echo "{\"count\": $current}" > "$DUPLICATES_REMOVED_FILE"
        fi
    ) 200>"$DUPLICATES_REMOVED_LOCK"
}

# File monitor
# inotifywait writes "Watches established." to stderr only after its recursive
# watches are active. The startup code waits for this marker before launching
# Streamripper, preventing the first completed tracks from racing the watcher.
WATCHER_READY_FILE="/tmp/jakes_station_ripper_watcher_ready_$$"
watch_all_completed_files() {
    echo "👀 MP3 monitoring and cleanup started: $BASE_OUTPUT_DIR"
    while true; do
      while ! nas_state_is_online; do sleep 5; done
      inotifywait \
        --monitor \
        --recursive \
        --event close_write \
        --event moved_to \
        --format '%w%f' \
        "$BASE_OUTPUT_DIR" \
        2> >(while IFS= read -r WATCH_LOG; do
            case "$WATCH_LOG" in
                *"Watches established."*)
                    touch "$WATCHER_READY_FILE"
                    ;;
                *)
                    printf '%s\n' "$WATCH_LOG" >&2
                    ;;
            esac
        done) |
    while IFS= read -r REAL_PATH; do
        nas_state_is_online || continue

        case "$REAL_PATH" in
            *.mp3|*.MP3) ;;
            *) continue ;;
        esac

        case "$REAL_PATH" in
            */incomplete/*) continue ;;
        esac

        RAW_TITLE=$(basename "$REAL_PATH" .mp3)

        # FIX: Corrected wildcards to look for text ending with " (1)"
        if [[ "$RAW_TITLE" == *" (1)" ]]; then
            if [ "${PURGE_DUPLICATES}" = "true" ]; then
                echo "🧹 [Watcher] Native Bash Purge catching duplicate rip file: ${RAW_TITLE}.mp3"
                rm -f -- "$REAL_PATH" 2>/dev/null || true
                increment_duplicates_removed 1
            else
                echo "⏭️ [Watcher] Duplicate tracking detected but automatic purge is disabled: ${RAW_TITLE}.mp3"
            fi
            continue # Hard break: completely blocks background thread execution for this file!
        fi

        (
            # Deduplicate close_write/moved_to and tagger-generated inotify events.
            # The lock is non-blocking: if this path is already being processed,
            # discard this duplicate event rather than queueing another tagger.
            mkdir -p /tmp/jakes_station_ripper_tagger_locks
            LOCK_KEY=$(printf '%s' "$REAL_PATH" | sha256sum | awk '{print $1}')
            exec 9>"/tmp/jakes_station_ripper_tagger_locks/${LOCK_KEY}.lock"
            flock -n 9 || exit 0

            # Allow Streamripper to cleanly finish file write ops
            sleep 2

            # FIX: Fast safety exit. If another concurrent process or loop step deleted this file, stop now!
            nas_state_is_online || exit 0
            [ -f "$REAL_PATH" ] || exit 0
            
            FILE_SIZE=$(stat -c%s "$REAL_PATH" 2>/dev/null) || exit 0
            # Convert minimum file size from MB to bytes
            MIN_FILE_SIZE_BYTES=$(awk -v mb="$MIN_FILE_SIZE_MB" 'BEGIN { printf "%.0f", mb * 1024 * 1024 }')

            # 1. RUN AD CLEANUP PURGE CHECKS
            if [ "$FILE_SIZE" -le 0 ] || [ "$FILE_SIZE" -lt "$MIN_FILE_SIZE_BYTES" ]; then
                sleep 3
                [ -f "$REAL_PATH" ] || exit 0
                CURRENT_SIZE=$(stat -c%s "$REAL_PATH" 2>/dev/null) || exit 0
                if nas_state_is_online && [ "$CURRENT_SIZE" -eq "$FILE_SIZE" ] ; then
                    STREAM_SOURCE=$(basename "$(dirname "$REAL_PATH")")
                    echo "🧹 [$STREAM_SOURCE] Removing small advertisement MP3: $REAL_PATH"
                    if rm -f -- "$REAL_PATH"; then
                        increment_ads_removed 1
                    fi
                fi
                exit 0
            fi

            # 2. FILE IS VALID -> EXECUTE MUSICBRAINZ AUTO-TAGGING NATIVELY
            if [ "${MUSICBRAINZ_TAGGING}" = "true" ]; then
                if nas_state_is_online && [ -f "$REAL_PATH" ]; then
                    # The tagger itself writes the MP3, which creates another
                    # inotify close_write event. Check its MBID before launching
                    # another full tagger process for that self-generated event.
                    if python3 /tagger.py --is-tagged "$REAL_PATH" >/dev/null 2>&1; then
                        echo "⏭️ [Watcher] Already MusicBrainz-tagged; ignoring repeat event: $RAW_TITLE"
                        exit 0
                    fi
                    echo "🎵 [Watcher] Passing completed track to tagger: $RAW_TITLE"
                    python3 /tagger.py "$REAL_PATH" "$RAW_TITLE"
                fi
            fi
        ) &

      done
      sleep 2
    done
}

STREAM_URLS_JSON=$(printf '%s\n' "${STREAM_URLS[@]}" |
    jq -Rsc 'split("\n") | map(select(length > 0))')
export STREAM_URLS_JSON

if nas_state_is_online && [ -f "$STATUS_FILE" ]; then
    ACTIVE_STATIONS_JSON=$(printf '%s\n' "${STREAM_URLS[@]}" |
        awk -F/ 'NF >= 3 { name=$3; if (name != "") print name }' |
        jq -Rsc 'split("\n") | map(select(length > 0))')
    (
        flock 200 || exit 0
        if jq --argjson active "$ACTIVE_STATIONS_JSON" '
            with_entries(select(.key as $name | ($active | index($name)) != null))
        ' "$STATUS_FILE" > "${STATUS_FILE}.$$"; then
            mv "${STATUS_FILE}.$$" "$STATUS_FILE"
        else
            rm -f "${STATUS_FILE}.$$"
            echo "⚠️ Could not remove inactive stream statuses"
        fi
    ) 200>"$STATUS_LOCK"
fi

# Pre-create all configured stream folders BEFORE starting inotifywait
if nas_state_is_online; then
    for URL in "${STREAM_URLS[@]}"; do
        FOLDER_NAME=$(echo "$URL" | awk -F/ '{print $3}')
        [ -z "$FOLDER_NAME" ] && FOLDER_NAME="stream"
        mkdir -p "${BASE_OUTPUT_DIR}/${FOLDER_NAME}" 2>/dev/null || true
    done
fi

# Now start watcher after all stream folders already exist
GLOBAL_WATCHER_PID=""
if [ "${CONTINUOUS_RECORDING}" != "true" ]; then
    rm -f "$WATCHER_READY_FILE"
    watch_all_completed_files &
    GLOBAL_WATCHER_PID=$!

    echo "⏳ Waiting for the recursive MP3 watcher to finish setting up..."
    # If NAS monitoring is enabled, this intentionally waits until the NAS is
    # online and inotifywait has successfully attached its watches.
    while [ ! -f "$WATCHER_READY_FILE" ]; do
        sleep 0.2
    done
    echo "✅ MP3 watcher is ready. Starting stream recordings."
fi

# Track Background
RIPPER_PIDS=()
PYTHON_PID=""

# Background rip threads
for URL in "${STREAM_URLS[@]}"; do
    FOLDER_NAME=$(echo "$URL" | awk -F/ '{print $3}')
    [ -z "$FOLDER_NAME" ] && FOLDER_NAME="stream"
    STREAM_DIR="${BASE_OUTPUT_DIR}/${FOLDER_NAME}"

    (
        RECONNECTS=0
    
        for ((attempt=1; attempt<=MAX_RETRIES; attempt++)); do
            # Wait without touching the output path while the NAS is unavailable.
            while ! nas_state_is_online; do
                sleep 5
            done
            echo "Starting Streamripper for $FOLDER_NAME..."
            mkdir -p "$STREAM_DIR" || { sleep 5; continue; }
            update_status "$FOLDER_NAME" "Ripping" "$RECONNECTS" ""

            if [ "${CONTINUOUS_RECORDING}" = "true" ]; then
                echo "📻 Continuous recording enabled for $FOLDER_NAME"
            
                RIPPER_ARGS=(
                    "$URL"
                    -d "$STREAM_DIR"
                    -a "continuous.mp3"
                    -A
                    -i
                    --xs-none
                    -u "WinampMPEG/5.0"
                    --no-cue
                )
            else
                RIPPER_ARGS=(
                    "$URL"
                    -d "$STREAM_DIR"
                    -u "WinampMPEG/5.0"
                    --no-cue
                )
            fi
            
            if [ "${LOGGING_ENABLED}" != "true" ]; then
                RIPPER_ARGS+=(--quiet)
            fi

           CLEANUP_PID=""
            
            streamripper "${RIPPER_ARGS[@]}" &
            STREAM_PID=$!
            PID_FILE="$STREAM_PID_DIR/${BASHPID}.pid"
            echo "$STREAM_PID" > "$PID_FILE"
            wait "$STREAM_PID"
            RC=$?
            rm -f "$PID_FILE"
            if ! nas_state_is_online; then
                echo "NAS went offline during recording for $FOLDER_NAME; waiting to resume."
                attempt=$((attempt - 1))
                continue
            fi
            
            # Stop the file watcher after Streamripper exits
            if [ -n "$CLEANUP_PID" ]; then
                kill "$CLEANUP_PID" 2>/dev/null || true
                wait "$CLEANUP_PID" 2>/dev/null || true
            fi

            [ "$RC" -eq 0 ] && {
                update_status "$FOLDER_NAME" "Offline" "$RECONNECTS" ""
                break
            }

            RECONNECTS=$((RECONNECTS + 1))
            update_status "$FOLDER_NAME" "Offline" "$RECONNECTS" "Streamripper exited with code $RC"

            sleep "$RETRY_DELAY"
        done
    ) &
    RIPPER_PIDS+=("$!")
done

# Python Ingress - Web UI
echo "🚀 Starting Ingress Web UI engine on configured port..."

cat << 'EOF' > /tmp/server.py
import os
import subprocess
import json
import time
import fcntl
import shutil
import html
import threading
import urllib.request
import urllib.error
import musicbrainzngs

from urllib.parse import parse_qs, urlparse, urlencode
from datetime import datetime
from http.server import BaseHTTPRequestHandler, HTTPServer
from socketserver import ThreadingMixIn
from threading import Lock, Thread
import re
from mutagen.id3 import ID3, ID3NoHeaderError, TXXX, UFID, TIT2, TPE1, TALB, TDRC, TCON

musicbrainzngs.set_useragent("JakesStationRipper", "2026.11", "https://github.com/JakeLC15/Jakes-Radio-Rip")

def update_download_state(status, message):
    with DOWNLOAD_STATE_LOCK:
        DOWNLOAD_STATE.update({"status": status, "message": str(message)[:500], "updated": time.time()})

def is_youtube_url(url):
    try:
        parsed = urlparse(url)
        host = (parsed.hostname or "").lower()
        return parsed.scheme == "https" and (host in YOUTUBE_HOSTS or host.endswith(".youtube.com"))
    except Exception:
        return False

def run_youtube_download(url, playlist):
    global DOWNLOAD_PROCESS
    if not nas_is_online():
        update_download_state("Paused", "NAS is offline. Reconnect the NAS before downloading.")
        return
    if not DOWNLOAD_LOCK.acquire(blocking=False):
        update_download_state("Busy", "A YouTube download is already running. Please wait.")
        return
    try:
        # YouTube may require an authenticated browser session. Export a Netscape-format
        # cookies.txt to /share/youtube_cookies.txt; never bake credentials into the image.
        cookies_file = "/share/youtube_cookies.txt"
        cookie_args = ["--cookies", cookies_file] if os.path.isfile(cookies_file) and os.path.getsize(cookies_file) > 0 else []

        # Put each playlist into a descriptive, date-stamped folder. Re-downloading the
        # same playlist on the same day reuses that folder instead of scattering files.
        if playlist:
            update_download_state("Running", "Reading playlist title…")
            metadata_cmd = ["yt-dlp", "--no-warnings", "--flat-playlist", "--dump-single-json", "--skip-download"]
            metadata_cmd.extend(cookie_args)
            metadata_cmd.extend(["--yes-playlist", url])
            try:
                metadata = subprocess.run(metadata_cmd, capture_output=True, text=True, timeout=90, check=False)
                playlist_title = json.loads(metadata.stdout).get("title", "") if metadata.returncode == 0 and metadata.stdout.strip() else ""
            except Exception:
                playlist_title = ""
            # Keep names portable and prevent URL metadata from creating nested paths.
            safe_title = re.sub(r'[\\/:*?"<>|]+', "", playlist_title)
            safe_title = re.sub(r"\s+", " ", safe_title).strip(" .-_")[:100]
            if not safe_title:
                safe_title = "Playlist"
            batch_name = safe_title + " - " + datetime.now().strftime("%Y-%m-%d")
            download_dir = os.path.join(YOUTUBE_DIR, "Batch", batch_name)
        else:
            download_dir = YOUTUBE_DIR

        if not nas_is_online():
            update_download_state("Paused", "NAS went offline before the download could start.")
            return
        os.makedirs(download_dir, exist_ok=True)
        update_download_state(
            "Running",
            ("Preparing batch download in " + os.path.relpath(download_dir, YOUTUBE_DIR) + "…") if playlist else "Preparing audio download…"
        )
        output_template = os.path.join(download_dir, "%(title).180B.%(ext)s")
        command = ["yt-dlp", "--no-warnings", "--newline"]
        command.extend(cookie_args)
        # Keep individual-video mode from expanding a URL into its playlist.
        command.append("--yes-playlist" if playlist else "--no-playlist")
        if playlist:
            command.append("--ignore-errors")
        command.extend([
            "--extract-audio", "--audio-format", "mp3", "--audio-quality", "0",
            "--replace-in-metadata", "title", "_", " ",
            "--output", output_template, url
        ])
        log_path = os.path.join(download_dir, "download.log")
        with open(log_path, "a", encoding="utf-8") as log:
            log.write("\n--- Download started: " + datetime.now().isoformat(timespec="seconds") + " ---\n")
            log.flush()
            proc = subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, bufsize=1)
            DOWNLOAD_PROCESS = proc
            tail = []
            for line in proc.stdout:
                if not nas_is_online():
                    proc.terminate()
                    try:
                        proc.wait(timeout=5)
                    except subprocess.TimeoutExpired:
                        proc.kill()
                        proc.wait()
                    update_download_state("Paused", "NAS went offline; the download was stopped.")
                    DOWNLOAD_PROCESS = None
                    return
                log.write(line)
                log.flush()
                stripped = line.strip()
                if stripped:
                    tail.append(stripped)
                    tail = tail[-4:]
                    if "[download]" in stripped or "ExtractAudio" in stripped or "Destination:" in stripped:
                        update_download_state("Running", stripped)
            code = proc.wait()
        DOWNLOAD_PROCESS = None
        if code == 0:
            update_download_state("Completed", ("Batch download finished. Files saved in " + os.path.relpath(download_dir, YOUTUBE_DIR) + ".") if playlist else "Download finished. Files saved in the YouTube library folder.")
        else:
            update_download_state("Failed", "yt-dlp exited with code " + str(code) + (" — " + " | ".join(tail[-2:]) if tail else ". Check download.log."))
    except Exception as exc:
        DOWNLOAD_PROCESS = None
        update_download_state("Failed", str(exc))
    finally:
        DOWNLOAD_LOCK.release()

BASE_OUTPUT_DIR = os.environ.get("BASE_OUTPUT_DIR", "/media/stationripper")
NAS_MOUNT_CHECK = os.environ.get("NAS_MOUNT_CHECK", "false").lower() == "true"
NAS_STATE_FILE = os.environ.get("NAS_STATE_FILE", "/tmp/jakes_station_ripper_nas_state")
def nas_is_online():
    if not NAS_MOUNT_CHECK:
        return True
    try:
        with open(NAS_STATE_FILE, "r", encoding="utf-8") as state_file:
            return state_file.read().strip() == "online"
    except OSError:
        return False

def require_nas_online():
    if not nas_is_online():
        raise RuntimeError("NAS is offline. File operations are paused until the NAS sensor returns to ON.")

STATUS_FILE = os.environ.get("STATUS_FILE", f"{BASE_OUTPUT_DIR}/status.json")
START_TIME = int(os.environ.get("START_TIME", time.time()))
ADS_REMOVED_FILE = os.environ.get(
    "ADS_REMOVED_FILE",
    f"{BASE_OUTPUT_DIR}/ads_removed.json"
)

DUPLICATES_REMOVED_FILE = os.environ.get(
    "DUPLICATES_REMOVED_FILE",
    f"{BASE_OUTPUT_DIR}/duplicates_removed.json"
)

MIN_FILE_SIZE_MB = float(os.environ.get("MIN_FILE_SIZE_MB", "1"))
CONFIG_PATH = "/data/options.json"
SAVED_STREAMS_FILE = "/data/saved_streams.json"
SUPERVISOR_URL = "http://supervisor"
ADDON_SLUG = "self"
YOUTUBE_DIR = os.path.join(BASE_OUTPUT_DIR, "YouTube")
DOWNLOAD_LOCK = Lock()
DOWNLOAD_STATE_LOCK = Lock()
DOWNLOAD_STATE = {"status": "Idle", "message": "Ready for a YouTube URL", "updated": time.time()}
DOWNLOAD_PROCESS = None
YOUTUBE_HOSTS = {"youtube.com", "www.youtube.com", "m.youtube.com", "music.youtube.com", "youtu.be", "www.youtube-nocookie.com", "youtube-nocookie.com"}

def supervisor_request(method, endpoint, payload=None):
    """Make an authenticated request to the Supervisor API."""
    token = os.environ.get("SUPERVISOR_TOKEN")

    if not token:
        raise RuntimeError(
            "SUPERVISOR_TOKEN is missing. Check add-on API permissions."
        )

    body = None
    headers = {"Authorization": f"Bearer {token}", "Content-Type": "application/json",}

    if payload is not None:
        body = json.dumps(payload).encode("utf-8")

    request = urllib.request.Request(
        f"{SUPERVISOR_URL}{endpoint}",
        data=body,
        headers=headers,
        method=method,
    )

    try:
        with urllib.request.urlopen(request, timeout=20) as response:
            raw = response.read().decode("utf-8")
    except urllib.error.HTTPError as e:
        details = e.read().decode("utf-8", errors="replace")
        raise RuntimeError(
            f"Supervisor HTTP {e.code} for {endpoint}: {details}"
        ) from e
    except urllib.error.URLError as e:
        raise RuntimeError(
            f"Cannot reach Supervisor at {SUPERVISOR_URL}: {e}"
        ) from e
    try:
        result = json.loads(raw)
    except json.JSONDecodeError:
        raise RuntimeError(
            f"Supervisor returned non-JSON data for {endpoint}: {raw[:500]}"
        )

    if result.get("result") == "error":
        raise RuntimeError(
            result.get("message", "Supervisor API error")
        )

    if result.get("result") not in (None, "ok"):
        raise RuntimeError(f"Unexpected Supervisor response: {result}")

    return result.get("data", result)

def get_addon_options():
    """Read the authoritative options stored by Home Assistant."""
    data = supervisor_request("GET", f"/addons/{ADDON_SLUG}/info",)
    options = data.get("options")

    if not isinstance(options, dict):
        raise RuntimeError(
            "Supervisor did not return the add-on options"
        )

    return options

def get_configured_streams():
    """Return the configured stream URLs."""
    options = get_addon_options()
    streams = options.get("streams", [])

    if not isinstance(streams, list):
        return []

    return list(dict.fromkeys(
        url.strip()
        for url in streams
        if isinstance(url, str) and url.strip()
    ))

def load_saved_streams():
    """Load bookmarked stations, independently of active streams."""
    try:
        with open(SAVED_STREAMS_FILE, "r", encoding="utf-8") as f:
            data = json.load(f)

        if not isinstance(data, list):
            return []

        return [
            item for item in data
            if isinstance(item, dict)
            and isinstance(item.get("url"), str)
            and item["url"].strip()
        ]

    except FileNotFoundError:
        return []
    except (json.JSONDecodeError, OSError) as e:
        print(f"⚠️ Could not read saved streams: {e}", flush=True)
        return []

def save_saved_streams(streams):
    """Persist bookmarks without modifying Home Assistant options."""
    temp_file = SAVED_STREAMS_FILE + ".tmp"

    with open(temp_file, "w", encoding="utf-8") as f:
        json.dump(streams, f, indent=2)
        f.flush()
        os.fsync(f.fileno())

    os.replace(temp_file, SAVED_STREAMS_FILE)

def save_configured_streams(stream_urls):
    """Update the add-on options without overwriting other settings."""
    options = get_addon_options()
    options["streams"] = list(dict.fromkeys(
        url.strip()
        for url in stream_urls
        if isinstance(url, str) and url.strip()
    ))

    supervisor_request("POST", f"/addons/{ADDON_SLUG}/options", {"options": options},)

def restart_addon():
    """Restart after the HTTP response has had time to return."""
    def restart_worker():
        time.sleep(4)
        try:
            supervisor_request("POST", f"/addons/{ADDON_SLUG}/restart",)
            print("🔄 Add-on restart requested successfully")

        except Exception as e:
            print(f"⚠️ Could not restart add-on: {e}")

    threading.Thread(
        target=restart_worker,
        daemon=True,
    ).start()
    
class ThreadedHTTPServer(ThreadingMixIn, HTTPServer):
    daemon_threads = True

def music_path(relative=""):
    """Resolve a user-selected path safely within the configured music directory."""
    base = os.path.realpath(BASE_OUTPUT_DIR)
    relative = (relative or "").replace("\\", "/").strip("/")
    candidate = os.path.realpath(os.path.join(base, relative))
    if candidate != base and not candidate.startswith(base + os.sep):
        raise ValueError("That path is outside the music directory.")
    if os.path.commonpath([base, candidate]) != base:
        raise ValueError("That path is outside the music directory.")
    return candidate

def music_relative(path):
    return os.path.relpath(path, os.path.realpath(BASE_OUTPUT_DIR)).replace(os.sep, "/")

def id3_frame_value(frame):
    """Convert common Mutagen frame values to display-safe text."""
    if hasattr(frame, "text"):
        value = getattr(frame, "text", [])
        if isinstance(value, (list, tuple)):
            return " / ".join(str(v) for v in value)
        return str(value)
    if hasattr(frame, "data"):
        return "<binary data>"
    if hasattr(frame, "url"):
        return str(frame.url)
    return str(frame)

def read_music_tags(path):
    tags = []
    mbids = []
    try:
        audio = ID3(path)
    except ID3NoHeaderError:
        return {"tags": [], "musicbrainz": [], "has_id3": False}
    for key in audio.keys():
        frame = audio[key]
        desc = getattr(frame, "desc", "")
        owner = getattr(frame, "owner", "")
        value = id3_frame_value(frame)
        label = key
        if desc:
            label = f"{key} ({desc})"
        tags.append({"key": key, "label": label, "value": value})
        if (key.startswith("TXXX:") and str(desc).lower().startswith("musicbrainz")) or (
            key == "UFID:" + str(owner) and "musicbrainz" in str(owner).lower()
        ):
            mbids.append({"key": key, "label": label, "value": value})
    tags.sort(key=lambda item: item["key"].lower())
    mbids.sort(key=lambda item: item["key"].lower())
    return {"tags": tags, "musicbrainz": mbids, "has_id3": True}

# MusicBrainz suggestion lookups are deliberately on-demand and cached.
# The API limit is one request/second per source IP; we space this UI's
# requests by at least 2 seconds and never search from the 5-second tag refresh.
MB_CACHE_FILE = os.path.join(BASE_OUTPUT_DIR, ".musicbrainz_suggestions_cache.json")
MB_CACHE_LOCK = Lock()
MB_REQUEST_LOCK_FILE = "/tmp/musicbrainz_api.lock"
MB_CACHE_TTL = 30 * 24 * 60 * 60
MB_SUGGESTION_LOCKS_GUARD = threading.Lock()
MB_SUGGESTION_LOCKS = {}
MUSICBRAINZ_REQUEST_LOCK = threading.Lock()
MUSICBRAINZ_LAST_REQUEST = [0]
MUSICBRAINZ_USER_AGENT = "JakesStationRipper/2026.11 (https://github.com/JakeLC15/Jakes-Radio-Rip)"

def musicbrainz_query_for_file(path):
    name = os.path.splitext(os.path.basename(path))[0]
    # Common ripper naming convention: Artist - Track. Otherwise search title only.
    parts = re.split(r"\s+-\s+", name, maxsplit=1)
    if len(parts) == 2 and parts[0].strip() and parts[1].strip():
        artist, title = parts[0].strip(), parts[1].strip()
        query = f'recording:"{title}" AND artist:"{artist}"'
    else:
        artist, title = "", name.strip()
        query = f'recording:"{title}"'
    return artist, title, query

def musicbrainz_suggestion_genre(recording):
    try:
        if not isinstance(recording, dict):
            return []

        raw_genres = []
        # Artist ID, used only if no recording/release genres exist.
        artist_id = None
        artist_credits = recording.get("artist-credit", [])
        
        if isinstance(artist_credits, list) and artist_credits:
            first_credit = artist_credits[0]
            
            if isinstance(first_credit, dict):
                artist = first_credit.get("artist", {})
                if isinstance(artist, dict):
                    artist_id = artist.get("id")

        recording_tags = recording.get("tag-list", [])
        if isinstance(recording_tags, list):
            raw_genres.extend(recording_tags)

        release_list = recording.get("release-list", [])
        rg_id = None

        if isinstance(release_list, list) and release_list:
            first_release = release_list[0]

            if isinstance(first_release, dict):
                release_tags = first_release.get("tag-list", [])
                if isinstance(release_tags, list):
                    raw_genres.extend(release_tags)

                release_group = first_release.get("release-group", {})
                if isinstance(release_group, dict):
                    rg_id = release_group.get("id")

                if rg_id:
                    try:
                        rg_data = musicbrainz_request(
                            musicbrainzngs.get_release_group_by_id,
                            rg_id,
                            includes=["tags"]
                        )

                        rg_tags = (
                            rg_data.get("release-group", {})
                            .get("tag-list", [])
                        )

                        if isinstance(rg_tags, list):
                            raw_genres.extend(rg_tags)

                    except Exception as e:
                        print(
                            f"[MusicBrainz] Release-group genre lookup failed: {e}",
                            flush=True
                        )

        if not raw_genres and artist_id:
            try:
                artist_data = musicbrainz_request(
                    musicbrainzngs.get_artist_by_id,
                    artist_id,
                    includes=["tags"]
                )

                artist_tags = (
                    artist_data.get("artist", {}).get("tag-list", [])
                )

                if isinstance(artist_tags, list):
                    raw_genres.extend(artist_tags)

            except Exception as e:
                print(
                    f"[MusicBrainz] Artist genre lookup failed: {e}",
                    flush=True
                )

        genre_scores = {}

        for tag in raw_genres:
            if not isinstance(tag, dict):
                continue

            name = str(tag.get("name", "")).lower().strip()
            try:
                count = int(tag.get("count", 1))
            except (TypeError, ValueError):
                count = 1

            if not name or name in [
                "rock", "pop", "american", "usa", "band", "male vocal"
            ]:
                continue

            genre_scores[name] = genre_scores.get(name, 0) + count

        sorted_genres = sorted(
            genre_scores.items(),
            key=lambda x: x[1],
            reverse=True
        )

        return [genre.title() for genre, score in sorted_genres[:3]]

    except Exception as e:
        print(f"[MusicBrainz] Genre lookup failed: {e}", flush=True)
        return []

def load_musicbrainz_cache():
    try:
        with open(MB_CACHE_FILE, "r", encoding="utf-8") as f:
            data = json.load(f)
            return data if isinstance(data, dict) else {}
    except (OSError, ValueError):
        return {}

def save_musicbrainz_cache(cache):
    temp_file = MB_CACHE_FILE + ".tmp"
    try:
        with open(temp_file, "w", encoding="utf-8") as f:
            json.dump(cache, f, ensure_ascii=False)

        os.replace(temp_file, MB_CACHE_FILE)

    except Exception as e:
        print(f"[MusicBrainz] Cache save failed: {e}", flush=True)

def musicbrainz_request(function, *args, **kwargs):
    with MUSICBRAINZ_REQUEST_LOCK:
        wait = 2 - (time.time() - MUSICBRAINZ_LAST_REQUEST[0])

        if wait > 0:
            time.sleep(wait)

        for attempt in range(3):
            try:
                # Support both musicbrainzngs functions and existing URL requests.
                if callable(function):
                    result = function(*args, **kwargs)
                else:
                    url = str(function)
                    req = urllib.request.Request(url, headers={"User-Agent": MUSICBRAINZ_USER_AGENT, "Accept": "application/json"})

                    with urllib.request.urlopen(req, timeout=25) as response:
                        raw = response.read().decode("utf-8", errors="replace")

                    if not raw.strip():
                        raise RuntimeError("MusicBrainz returned an empty response")

                    result = json.loads(raw)

                MUSICBRAINZ_LAST_REQUEST[0] = time.time()
                return result

            except Exception as e:
                MUSICBRAINZ_LAST_REQUEST[0] = time.time()

                message = str(e).lower()
                is_503 = ("503" in message or "service unavailable" in message)

                if is_503 and attempt < 2:
                    retry_after = getattr(
                        getattr(e, "headers", None),
                        "get",
                        lambda *a: "4"
                    )("Retry-After", "4")

                    try:
                        delay = int(retry_after)
                    except (TypeError, ValueError):
                        delay = 4 * (2 ** attempt)

                    print(f"[MusicBrainz] 503 error; retrying in {delay}s", flush=True)

                    time.sleep(delay)
                    continue

                raise
    with MB_CACHE_LOCK:
        cache = load_musicbrainz_cache()
        cache[cache_key] = {
            "timestamp": time.time(),
            "suggestions": suggestions
        }

        save_musicbrainz_cache(cache)

    return {"query": query, "suggestions": suggestions, "cached": False}

def _get_musicbrainz_suggestions_unlocked(path):
    artist, title, query = musicbrainz_query_for_file(path)

    if not query:
        return {
            "query": "",
            "suggestions": [],
            "cached": False,
            "error": "Could not create search query"
        }

    cache_key = query.strip().lower() + "|genre-v7"

    # Check persistent cache.
    with MB_CACHE_LOCK:
        cache = load_musicbrainz_cache()
        entry = cache.get(cache_key)
        if entry:
            if time.time() - entry.get("timestamp", 0) < MB_CACHE_TTL:
                return {
                    "query": query,
                    "suggestions": entry.get("suggestions", []),
                    "cached": True
                }

    print(f"🔍 [MusicBrainz] Searching: {query}", flush=True)

    try:
        result = musicbrainz_request(
            musicbrainzngs.search_recordings,
            artist=artist,
            recording=title,
            limit=5
        )

        recordings = result.get("recording-list", [])

        print(
            f"[MusicBrainz] Received {len(recordings)} recordings",
            flush=True
        )

        suggestions = []

        for recording in recordings[:5]:
            if not isinstance(recording, dict):
                continue

            artist_credit = recording.get("artist-credit", [])
            suggested_artist = artist

            if (
                isinstance(artist_credit, list)
                and artist_credit
                and isinstance(artist_credit[0], dict)
            ):
                suggested_artist = (
                    artist_credit[0]
                    .get("artist", {})
                    .get("name", artist)
                )

            release = ""
            release_date = ""
            release_country = ""
            release_format = ""

            release_list = recording.get("release-list", [])

            if isinstance(release_list, list) and release_list:
                first_release = release_list[0]

                if isinstance(first_release, dict):
                    release = first_release.get("title", "")
                    release_date = first_release.get("date", "")
                    release_country = first_release.get("country", "")

                    formats = first_release.get("medium-list", [])

                    if isinstance(formats, list):
                        release_format = ", ".join(
                            str(medium.get("format", ""))
                            for medium in formats
                            if isinstance(medium, dict)
                            and medium.get("format")
                        )

            # Extract any tags already present in the search response.
            raw_genres = {}

            for tag in recording.get("tag-list", []):
                if not isinstance(tag, dict):
                    continue

                name = tag.get("name", "").strip().lower()

                if not name:
                    continue

                if name in (
                    "rock",
                    "pop",
                    "american",
                    "usa",
                    "band",
                    "male vocal"
                ):
                    continue

                try:
                    count = int(tag.get("count", 1))
                except (TypeError, ValueError):
                    count = 1

                raw_genres[name] = raw_genres.get(name, 0) + count

            genres = [
                name.title()
                for name, count in sorted(
                    raw_genres.items(),
                    key=lambda item: item[1],
                    reverse=True
                )[:3]
            ]

            suggestion = {
                "id": recording.get("id", ""),
                "title": recording.get("title", ""),
                "artist": suggested_artist,
                "release": release,
                "release_date": release_date,
                "release_country": release_country,
                "release_format": release_format,
                "genres": genres
            }

            suggestions.append(suggestion)

            print(
                f"[MusicBrainz] Result: "
                f"{suggested_artist} - {recording.get('title', '')} | "
                f"Genres: {genres}",
                flush=True
            )

    except Exception as e:
        print(
            f"[MusicBrainz] Suggestion lookup failed: {e}",
            flush=True
        )
        raise

    # Save suggestions to persistent cache.
    with MB_CACHE_LOCK:
        cache = load_musicbrainz_cache()
        cache[cache_key] = {
            "timestamp": time.time(),
            "suggestions": suggestions
        }
        save_musicbrainz_cache(cache)

    return {
        "query": query,
        "suggestions": suggestions,
        "cached": False
    }
    
def get_musicbrainz_suggestions(path):
    artist, title, query = musicbrainz_query_for_file(path)
    query = str(query or "").strip()

    if not query:
        return {
            "query": "",
            "suggestions": [],
            "cached": False,
            "error": "Could not create search query"
        }

    lock_key = query.lower() + "|genre-v6"

    with MB_SUGGESTION_LOCKS_GUARD:
        if lock_key not in MB_SUGGESTION_LOCKS:
            MB_SUGGESTION_LOCKS[lock_key] = threading.Lock()

        request_lock = MB_SUGGESTION_LOCKS[lock_key]

    with request_lock:
        return _get_musicbrainz_suggestions_unlocked(path)
        
def music_editor_page():
    return """<!DOCTYPE html>
<html style="background:#111;color:#eee"><head>
<meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<title>Music Tag Editor</title>
<style>
body{font-family:-apple-system,BlinkMacSystemFont,sans-serif;background:#111;color:#eee;padding:16px;max-width:1000px;margin:auto}
.card{background:#222;padding:18px;border-radius:8px;margin:0 0 16px}
h2{color:#03a9f4;margin-top:0}button,select{background:#03a9f4;color:#fff;border:0;border-radius:4px;padding:10px 14px;font-weight:bold;cursor:pointer}
button:disabled{opacity:.5}input,select{box-sizing:border-box;background:#191919;color:#fff;border:1px solid #444;border-radius:4px}
input{width:100%;padding:11px;margin:6px 0 12px}
select{padding:8px 12px;font-size:14px}
a{color:#03a9f4}.muted{color:#aaa}.row{display:flex;gap:8px;align-items:center;flex-wrap:wrap}.row button{width:auto}
#folders button,#songs button{margin:3px}.tagrow{padding:8px 0;border-bottom:1px solid #333;overflow-wrap:anywhere}.tagkey{font-weight:bold;color:#9edcf5}.tagvalue{white-space:pre-wrap;overflow-wrap:anywhere}
table{width:100%;border-collapse:collapse}td{padding:8px 4px;border-bottom:1px solid #333;overflow-wrap:anywhere}td:last-child{text-align:right;width:95px}
.notice{padding:10px;background:#263238;border-radius:5px;overflow-wrap:anywhere;margin:10px 0}
.mb-check{color:#4caf50;font-weight:bold;margin-right:6px}
</style></head><body>
<div class="card"><div class="row"><h2 style="flex:1">🏷️ Music Tag Editor</h2><button onclick="window.location.href=window.location.pathname">← Back to Station Ripper</button></div>
<p class="muted">Browse one folder at a time. Select an MP3 to inspect its tags. Save &amp; Reset renames the file in place and removes MusicBrainz identifiers; the existing watcher/tagger handles retagging.</p>
<div id="crumbs"></div><div id="folders" class="row"></div>
<div class="row" style="margin:12px 0;justify-content:space-between;align-items:center;">
  <div id="pager" class="row" style="margin:0"></div>
  <div>
    <label for="filterSelect" class="muted" style="margin-right:6px;font-size:14px">Filter:</label>
    <select id="filterSelect" onchange="changeFilter(this.value)">
      <option value="both">Show All</option>
      <option value="tagged">Tagged Only (✅)</option>
      <option value="untagged">Untagged Only</option>
    </select>
  </div>
</div>
<div id="songs"></div><div id="notice" class="notice" hidden></div></div>
<div id="editor" class="card" hidden><h2>Selected MP3</h2><div id="selectedPath" class="muted"></div>
<label for="newname">Filename (including .mp3)</label><input id="newname" maxlength="240">
<div class="row"><button id="save" onclick="saveFile()">Save Filename</button><button id="reset" onclick="saveFile(true)">Save &amp; Reset for Retagging</button></div>
<h2 style="margin-top:22px">Current ID3 Tags</h2><div id="tags"></div><h2>MusicBrainz Identifiers</h2><div id="mbids"></div><h2>MusicBrainz Suggestions</h2><div id="mbSuggestions" class="muted">Suggestions appear when an untagged track is opened.</div></div>
<script>
const basePath=window.location.pathname;
let currentDir='', page=0, selected='', currentFilter='both';
function apiUrl(params){return basePath+'?'+new URLSearchParams(params).toString();}
function notice(msg){const n=document.getElementById('notice');n.hidden=false;n.textContent=msg;}
async function getJSON(params){const r = await fetch(apiUrl(params), {credentials:'same-origin'});
    let j;
    try {j = await r.json();} catch (e) 
    {
        throw new Error(`Server returned invalid JSON (HTTP ${r.status})`);
    }
    if (!r.ok) {
        throw new Error(j && j.error ? j.error : `HTTP ${r.status}`);
    }
    if (!j || typeof j !== 'object') {
        throw new Error('Server returned an empty or invalid response.');
    }
    if (j.error) {
    throw new Error(j.error);}return j;
    }
function el(tag, text, cls){const x=document.createElement(tag);x.textContent=text;if(cls)x.className=cls;return x;}
async function loadFolder(dir='',p=0){
 currentDir=dir;page=p;document.getElementById('folders').replaceChildren();document.getElementById('songs').replaceChildren();document.getElementById('pager').replaceChildren();
 document.getElementById('editor').hidden=true;
 stopTagRefresh();
 const requestedDir=currentDir, requestedPage=page, filterModeForRefresh=currentFilter;
 try{
  const d=await getJSON({api:'music_list',dir:currentDir,page:String(page),filter:currentFilter});
  const crumbs=document.getElementById('crumbs');crumbs.replaceChildren();
  const up=el('button','⬆ Parent folder');up.onclick=()=>loadFolder(d.parent||'',0);document.getElementById('folders').append(up);
  crumbs.append(el('p','Folder: /'+(currentDir||''),'muted'));
  d.dirs.forEach(name=>{const b=el('button','📁 '+name);b.onclick=()=>loadFolder(currentDir?currentDir+'/'+name:name,0);document.getElementById('folders').append(b);});
  if(d.scanning){
   document.getElementById('songs').append(el('p',`Scanning MusicBrainz tags… ${d.scanned||0} / ${d.scan_total||d.total}`,'muted'));
   window.setTimeout(()=>{
    if(!document.hidden && document.getElementById('editor').hidden && currentDir===requestedDir && currentFilter===filterModeForRefresh){
     loadFolder(requestedDir,requestedPage);
    }
   },1200);
   return;
  }
  const table=document.createElement('table');
  d.files.forEach(f=>{
   const tr=document.createElement('tr'),td=document.createElement('td'),act=document.createElement('td');
   tr.setAttribute('data-tagged', f.has_musicbrainz ? 'true' : 'false');
   if(f.has_musicbrainz){
    const checkSpan=el('span','✅ ','mb-check');
    td.append(checkSpan);
   }
   td.append(document.createTextNode(f.name));
   const b=el('button','View');b.onclick=()=>selectFile(f.path);act.append(b);tr.append(td,act);table.append(tr);
  });
  document.getElementById('songs').append(table);
  const pager=document.getElementById('pager');
  pager.append(el('span',`${d.total} MP3 file(s) · Page ${page+1}`,'muted'));
  if(page>0){const b=el('button','Previous');b.onclick=()=>loadFolder(currentDir,page-1);pager.append(b);}
  if((page+1)*d.page_size<d.total){const b=el('button','Next');b.onclick=()=>loadFolder(currentDir,page+1);pager.append(b);}
  applyFilter(currentFilter);
 }catch(e){notice('Could not list folder: '+e.message);}
}

let folderRefreshTimer = null;
let folderRefreshInProgress = false;

function startFolderRefresh() {
 if (folderRefreshTimer !== null) {
  clearInterval(folderRefreshTimer);
 }

 folderRefreshTimer = setInterval(async () => {
  if (document.hidden || folderRefreshInProgress) return;

  folderRefreshInProgress = true;
  try {
   const d = await getJSON({
    api: 'music_list',
    dir: currentDir,
    page: String(page),
    filter: currentFilter
   });

   // Refresh the current page's checkmarks without rebuilding
   // the list or disturbing the selected file/editor.
   const rows = document.querySelectorAll('#songs table tr');

   d.files.forEach((f, i) => {
    const row = rows[i];
    if (!row) return;

    const tagged = !!f.has_musicbrainz;
    row.setAttribute('data-tagged', tagged ? 'true' : 'false');

    const firstCell = row.querySelector('td');
    if (!firstCell) return;

    const existingCheck = firstCell.querySelector('.mb-check');

    if (tagged && !existingCheck) {
     firstCell.prepend(el('span', '✅ ', 'mb-check'));
    } else if (!tagged && existingCheck) {
     existingCheck.remove();
    }
   });

   applyFilter(currentFilter);
  } catch (e) {
   console.warn('Could not refresh MusicBrainz checkmarks:', e);
  } finally {
   folderRefreshInProgress = false;
  }
 }, 10000);
}

function stopFolderRefresh() {
 if (folderRefreshTimer !== null) {
  clearInterval(folderRefreshTimer);
  folderRefreshTimer = null;
 }
}

function changeFilter(value) {
 currentFilter = value;
 applyFilter(value);
}

function applyFilter(value) {
 currentFilter = value;
 const rows = document.querySelectorAll('#songs table tr');
 rows.forEach(row => {
  const isTagged = row.getAttribute('data-tagged') === 'true';
  if (value === 'both') {
   row.hidden = false;
  } else if (value === 'tagged') {
   row.hidden = !isTagged;
  } else if (value === 'untagged') {
   row.hidden = isTagged;
  }
 });
}

async function selectFile(path){
 try{
  const d=await getJSON({api:'music_info',path});
  selected=d.path;
  document.getElementById('editor').hidden=false;
  startTagRefresh();

  document.getElementById('selectedPath').textContent=d.path;
  document.getElementById('newname').value=d.name;

  const tags=document.getElementById('tags');
  const mb=document.getElementById('mbids');

  tags.replaceChildren();
  mb.replaceChildren();

  if(!d.info.tags.length)tags.append(el('p','No ID3 tags found.'));

  d.info.tags.forEach(t=>{
   const row=el('div','');
   row.className='tagrow';
   row.append(el('div',t.label,'tagkey'),el('div',t.value||'(empty)','tagvalue'));
   tags.append(row);
  });

  if(!d.info.musicbrainz.length)mb.append(el('p','No MusicBrainz identifiers found.'));

  d.info.musicbrainz.forEach(t=>{
   const row=el('div','');
   row.className='tagrow';
   row.append(el('div',t.label,'tagkey'),el('div',t.value||'(empty)','tagvalue'));
   mb.append(row);
  });

  const suggestions=document.getElementById('mbSuggestions');
  suggestions.replaceChildren();

  if(!d.info.musicbrainz.length){
   const searchButton=el('button','Search MusicBrainz');
   searchButton.type='button';

   searchButton.onclick=async()=>{
    if(selected!==d.path)return;

    searchButton.disabled=true;
    searchButton.textContent='Searching MusicBrainz...';

    await loadMusicBrainzSuggestions(d.path);

    if(selected===d.path){
     searchButton.disabled=false;
     searchButton.textContent='Search MusicBrainz Again';
    }
   };

   suggestions.append(
    el('p','Track has no MusicBrainz identifiers.'),
    searchButton
   );
  }else{
   suggestions.textContent='Track already has MusicBrainz identifiers; suggestions are not needed.';
  }

  document.getElementById('editor').scrollIntoView({
   behavior:'smooth',
   block:'start'
  });

 }catch(e){
  notice('Could not read tags: '+e.message);
 }
}

async function loadMusicBrainzSuggestions(path) {
const box = document.getElementById('mbSuggestions');
try {
    const d = await getJSON({api: 'musicbrainz_suggestions', path});
    if (selected !== path) return;

    box.replaceChildren();
    box.append(el('p',
        `${d.suggestions.length} suggestion(s)${d.cached ? ' · cached' : ''}. Search: ${d.query}`,
        'muted'
    ));

    if (!d.suggestions.length) {
        box.append(el('p', 'No MusicBrainz matches found.'));
        return;
    }

    // Collect genres from ALL suggestions.
    const allGenres = new Map();

    d.suggestions.forEach(item => {
        const genres = item.genres || item.genre || [];
        const genreList = Array.isArray(genres)
            ? genres
            : String(genres).split(';');

        genreList.forEach(genre => {
            const name = String(genre).trim();

            if (name && !allGenres.has(name.toLowerCase())) {
                allGenres.set(name.toLowerCase(), name);
            }
        });
    });

    // Display all five suggestions.
    d.suggestions.forEach((item, i) => {
        const row = document.createElement('button');
        row.type = 'button';
        row.className = 'mb-suggestion';
        row.style.cssText = 'display:block;width:100%;text-align:left;margin:8px 0;padding:12px;background:#263238;border:1px solid #03a9f4;border-radius:6px;white-space:normal;';
        row.append(el('div',
            `${i + 1}. ${item.artist} — ${item.title}`,
            'tagkey'
        ));
        row.append(el('div', [
            item.release,
            item.release_date ? item.release_date.substring(0, 4) : '',
            item.release_country,
            item.release_format,
            item.score ? `Match ${item.score}%` : ''
        ].filter(Boolean).join(' · ') || 'No release details', 'tagvalue'));

        const genres = item.genres || item.genre || [];
        const genreList = Array.isArray(genres)
            ? genres
            : String(genres).split(';');

        row.append(el(
            'div',
            `Genres: ${genreList.filter(Boolean).join('; ') || 'No genre suggestions'}`,
            'muted'
        ));

        if (item.id) {
            row.append(el('div',
                `Recording MBID: ${item.id}`,
                'muted'
            ));
        }
        row.append(el('div',
            '▶ Select this match and choose genres',
            'muted'
        ));
        row.onclick = () => applyMusicBrainzSuggestion(path, item, row);
        box.append(row);
    });
    
    const combinedGenres = [...allGenres.values()];
    // Store combined genres invisibly for the selection panel.
    let genreStore = box.querySelector('.mb-combined-genres');

    if (!genreStore) {
        genreStore = document.createElement('div');
        genreStore.className = 'mb-combined-genres';
        genreStore.style.display = 'none';
        box.append(genreStore);
    }

    genreStore.replaceChildren();
    combinedGenres.forEach(genre => {
        const input = document.createElement('input');
        input.type = 'hidden';
        input.name = 'genres';
        input.value = genre;
        genreStore.append(input);
    });
    
} catch (e) {
    if (selected === path) {
        box.replaceChildren();
        box.append(el('p',
            'MusicBrainz suggestions unavailable: ' + e.message,
            'muted'
        ));
    }
}
}

function applyMusicBrainzSuggestion(path,item,button){
if(selected!==path)return;
if(!item.id){
    notice('This suggestion has no MusicBrainz recording ID.');
    return;
}

const box=document.getElementById('mbSuggestions');
// Collect the combined genres from all five suggestions.
const combinedGenres=new Map();

box.querySelectorAll('.mb-combined-genres input[name="genres"]').forEach(checkbox=>{
    const genre=checkbox.value.trim();
    if(genre){combinedGenres.set(genre.toLowerCase(),genre);}
});

const uniqueGenres=[...combinedGenres.values()];
// Create the genre selection panel.
const panel=document.createElement('div');
panel.className='card';
panel.style.marginTop='14px';
panel.style.background='#303030';
panel.append(el('h3','Choose Genres'));
panel.append(el('p', 'Genres gathered from all five MusicBrainz suggestions. All are selected by default.', 'muted'));

const genreContainer=document.createElement('div');
genreContainer.style.cssText='display:flex;flex-wrap:wrap;gap:8px;margin:12px 0;';

uniqueGenres.forEach(genre=>{
    const label=document.createElement('label');
    label.style.cssText='display:flex;align-items:center;gap:6px;background:#191919;border:1px solid #555;border-radius:6px;padding:9px;cursor:pointer;';

    const checkbox=document.createElement('input');
    checkbox.type='checkbox';
    checkbox.checked=true;
    checkbox.value=genre;
    checkbox.className='mb-genre-checkbox';
    checkbox.style.cssText='width:auto;margin:0;';

    label.append(checkbox);
    label.append(document.createTextNode(genre));
    genreContainer.append(label);
});

if(!uniqueGenres.length){
    genreContainer.append(el('p', 'No MusicBrainz genres were found. You can add your own below.', 'muted'));
}

panel.append(genreContainer);
panel.append(el('label','Add custom genres (separate multiple genres with semicolons)'));
const customInput=document.createElement('input');
customInput.type='text';
customInput.placeholder='e.g. Americana; Southern Rock';
customInput.id='mbCustomGenres';
panel.append(customInput);
const applyButton=el('button','Apply Selected Tags');
applyButton.style.marginTop='12px';
const cancelButton=el('button','Cancel');
cancelButton.style.cssText='margin:12px 0 0 8px;background:#555;';
applyButton.onclick=()=>saveMusicBrainzSuggestion(path,item,panel,applyButton);
cancelButton.onclick=()=>loadMusicBrainzSuggestions(path);
panel.append(applyButton,cancelButton);
const oldPanel=box.querySelector('.card');
if(oldPanel)oldPanel.remove();
box.append(panel);
panel.scrollIntoView({behavior:'smooth',block:'nearest'});
}

async function saveMusicBrainzSuggestion(path,item,panel,button){
 if(selected!==path)return;

 const selectedGenres=Array.from(
  panel.querySelectorAll('.mb-genre-checkbox:checked')
 ).map(input=>input.value);

 const custom=document.getElementById('mbCustomGenres').value;

 custom.split(';').forEach(value=>{
  const genre=value.trim();

  if(genre && !selectedGenres.some(
   existing=>existing.toLowerCase()===genre.toLowerCase()
  )){
   selectedGenres.push(genre);
  }
 });

 if(selectedGenres.length>30){
  notice('Please select no more than 30 genres.');
  return;
 }

 const description=[item.artist,item.title].filter(Boolean).join(' — ');

 if(!confirm(
  `Apply this MusicBrainz match to the MP3 tags?\n\n${description}\n\nGenres: ${selectedGenres.join('; ') || '(existing genre will be preserved)'}\n\nOther unrelated tags will be preserved.`
 )){
  return;
 }

 button.disabled=true;
 try{
  const body=new URLSearchParams();

  body.append('action','apply_musicbrainz_suggestion');
  body.append('path',path);
  body.append('artist',item.artist||'');
  body.append('title',item.title||'');
  body.append('album',item.release||'');
  body.append('date',item.release_date||'');
  body.append('recording_id',item.id);

  selectedGenres.forEach(genre=>{
   body.append('genres',genre);
  });

  const r=await fetch(basePath,{method:'POST', body, credentials:'same-origin'});
  const result=await r.json();

  if(!r.ok||!result.ok){
   throw new Error(result.error||('HTTP '+r.status));
  }

  notice(result.message);
  await refreshCurrentTags();

 }catch(e){
  console.error('Could not apply MusicBrainz suggestion:',e);
  notice('Could not apply MusicBrainz suggestion: '+e.message);

 }finally{
  button.disabled=false;
 }
}

// Automatically refresh the displayed tags for the selected MP3.
let tagRefreshTimer = null;
let tagRefreshInProgress = false;

async function refreshCurrentTags() {
    if (!selected || tagRefreshInProgress) return;
    tagRefreshInProgress = true;
    // Remember which file is selected when this request starts.
    const requestedPath = selected;
    try {
      const d = await getJSON({api: 'music_info', path: requestedPath});
        // Ignore results if the user selected another file meanwhile.
        if (selected !== requestedPath || d.path !== requestedPath) {
            return;
        }
        const tags = document.getElementById('tags');
        const mb = document.getElementById('mbids');
        tags.replaceChildren();
        mb.replaceChildren();
        if (!d.info.tags.length) {
            tags.append(el('p', 'No ID3 tags found.'));
        }
        d.info.tags.forEach(t => {
            const row = el('div', '');
            row.className = 'tagrow';
            row.append(
                el('div', t.label, 'tagkey'),
                el('div', t.value || '(empty)', 'tagvalue')
            );
            tags.append(row);
        });
        if (!d.info.musicbrainz.length) {
            mb.append(
                el('p', 'No MusicBrainz identifiers found.')
            );
        }
        d.info.musicbrainz.forEach(t => {
            const row = el('div', '');
            row.className = 'tagrow';
            row.append(
                el('div', t.label, 'tagkey'),
                el('div', t.value || '(empty)', 'tagvalue')
            );
            mb.append(row);
        });
    } catch (e) {
        console.warn('Automatic ID3 tag refresh failed:', e);
    } finally {
        tagRefreshInProgress = false;
    }
}
function startTagRefresh() {
    stopTagRefresh();
    tagRefreshTimer = setInterval(() => {
        if (!document.hidden &&
            !document.getElementById('editor').hidden) {
            refreshCurrentTags();
        }
    }, 5000);
}
function stopTagRefresh() {
    if (tagRefreshTimer !== null) {
        clearInterval(tagRefreshTimer);
        tagRefreshTimer = null;
    }
}
async function saveFile(reset=false){
 if(!selected)return;
 const name=document.getElementById('newname').value.trim();
 if(!name){notice('Enter a filename.');return;}
 if(!confirm(reset?'Rename this MP3 and remove its MusicBrainz IDs so the watcher can retag it?':'Rename this MP3?'))return;
 const buttons=[document.getElementById('save'),document.getElementById('reset')];buttons.forEach(b=>b.disabled=true);
 try{
  const body=new URLSearchParams({action:'edit_music_tags',path:selected,new_name:name,reset_musicbrainz:reset?'yes':'no'});
  const r=await fetch(basePath,{method:'POST',body,credentials:'same-origin'});
  const j=await r.json();if(!r.ok||!j.ok)throw new Error(j.error||('HTTP '+r.status));
  notice(j.message);selected=j.path;await loadFolder(currentDir,page);await selectFile(j.path);
 }catch(e){notice('Save failed: '+e.message);}
 finally{buttons.forEach(b=>b.disabled=false);}
}
loadFolder('',0);
</script></body></html>"""

MUSIC_TAG_SCAN_LOCK = Lock()
MUSIC_TAG_FILE_CACHE = {}  # (device, inode) -> (size, mtime_ns, has_musicbrainz)
MUSIC_TAG_SCAN_STATE = {}  # folder -> {signature, running, scanned, tagged_ids}

def has_musicbrainz_tags(file_path):
    try:
        audio = ID3(file_path)
        for key in audio.keys():
            frame = audio[key]
            desc = str(getattr(frame, "desc", "")).lower()
            owner = str(getattr(frame, "owner", "")).lower()
            if (key.startswith("TXXX:") and desc.startswith("musicbrainz")) or (
                key.startswith("UFID:") and "musicbrainz" in owner
            ):
                return True
    except Exception:
        # A damaged or unusual MP3 should count as untagged, not kill the scan.
        pass
    return False

def start_music_tag_scan(folder, mp3_names):
    """Build the filtered view from cache; inspect only uncached/changed MP3s."""
    folder_key = os.path.realpath(folder)
    entries = []
    for name in mp3_names:
        path = os.path.join(folder_key, name)
        try:
            st = os.stat(path)
            identity = (st.st_dev, st.st_ino)
            entries.append((name, identity, st.st_size, st.st_mtime_ns))
        except OSError:
            continue

    # Names are intentionally excluded so a rename preserves the cached result.
    signature = tuple(sorted((identity, size, mtime_ns)
                             for _, identity, size, mtime_ns in entries))
    with MUSIC_TAG_SCAN_LOCK:
        state = MUSIC_TAG_SCAN_STATE.get(folder_key)
        if state and state.get("signature") == signature:
            return state

        # Resolve every unchanged file directly from memory. Only files missing
        # from the cache, or whose size/mtime changed, enter the background scan.
        tagged_ids = set()
        pending = []
        for name, identity, size, mtime_ns in entries:
            cached = MUSIC_TAG_FILE_CACHE.get(identity)
            if cached and cached[0] == size and cached[1] == mtime_ns:
                if cached[2]:
                    tagged_ids.add(identity)
            else:
                pending.append((name, identity, size, mtime_ns))

        state = {
            "signature": signature,
            "running": bool(pending),
            "scanned": len(entries) - len(pending),
            "total": len(entries),
            "tagged_ids": tagged_ids,
        }
        MUSIC_TAG_SCAN_STATE[folder_key] = state

    if not pending:
        return state

    def worker():
        for name, identity, original_size, original_mtime_ns in pending:
            path = os.path.join(folder_key, name)
            result = None
            final_size = original_size
            final_mtime_ns = original_mtime_ns

            # Save & Reset and the watcher/tagger can both write the same MP3.
            # Retry briefly when metadata changes during a read instead of
            # completing the scan without a cache entry (which caused endless
            # rescans on subsequent UI polls).
            for attempt in range(6):
                try:
                    before = os.stat(path)
                    if (before.st_dev, before.st_ino) != identity:
                        break
                    before_meta = (before.st_size, before.st_mtime_ns)
                    tagged = has_musicbrainz_tags(path)
                    after = os.stat(path)
                    if ((after.st_dev, after.st_ino) == identity and
                            (after.st_size, after.st_mtime_ns) == before_meta):
                        result = tagged
                        final_size, final_mtime_ns = before_meta
                        break
                    # File is still being rewritten; wait and inspect its
                    # latest version on the next pass.
                    final_size, final_mtime_ns = after.st_size, after.st_mtime_ns
                    time.sleep(0.5 if attempt < 3 else 1.0)
                except OSError:
                    time.sleep(0.5)

            with MUSIC_TAG_SCAN_LOCK:
                current = MUSIC_TAG_SCAN_STATE.get(folder_key)
                if current is not state:
                    return
                if result is not None:
                    MUSIC_TAG_FILE_CACHE[identity] = (final_size, final_mtime_ns, result)
                    if result:
                        current["tagged_ids"].add(identity)
                    else:
                        current["tagged_ids"].discard(identity)
                current["scanned"] += 1

        with MUSIC_TAG_SCAN_LOCK:
            current = MUSIC_TAG_SCAN_STATE.get(folder_key)
            if current is state:
                current["running"] = False

    Thread(target=worker, daemon=True, name="music-tag-folder-scan").start()
    return state

class IngressHandler(BaseHTTPRequestHandler):
    def log_message(self, format, *args):
        # Keep routine successful GET requests (dashboard refreshes and UI API
        # polling) out of the add-on log. Preserve errors and non-GET activity.
        if format == '"%s" %s %s' and len(args) >= 2:
            try:
                status = int(args[1])
            except (TypeError, ValueError):
                status = 0

            if self.command == "GET" and 200 <= status < 400:
                return

        super().log_message(format, *args)

    def _get_files(self):
        if not nas_is_online():
            return [], 0
        files = []
        today = datetime.now().date()
        today_count = 0

        for root, dirs, names in os.walk(BASE_OUTPUT_DIR):
            dirs[:] = [d for d in dirs if d.lower() != "incomplete"]
        
            for name in names:
                if not name.lower().endswith(".mp3"):
                    continue

                path = os.path.join(root, name)

                try:
                    mtime = os.path.getmtime(path)
                    files.append((mtime, path))

                    if datetime.fromtimestamp(mtime).date() == today:
                        today_count += 1
                except:
                    pass

        files.sort(reverse=True)
        return files, today_count

    def _format_size(self, size):
        for unit in ["B", "KB", "MB", "GB", "TB"]:
            if size < 1024:
                return f"{size:.1f} {unit}"
            size /= 1024
        return f"{size:.1f} PB"

    def _format_uptime(self):
        seconds = max(0, int(time.time()) - START_TIME)
        days, seconds = divmod(seconds, 86400)
        hours, seconds = divmod(seconds, 3600)
        minutes, seconds = divmod(seconds, 60)

        if days:
            return f"{days}d {hours}h {minutes}m"
        if hours:
            return f"{hours}h {minutes}m"
        return f"{minutes}m {seconds}s"

    def _get_ads_removed(self):
        if not nas_is_online():
            return 0
        try:
            with open(ADS_REMOVED_FILE, "r") as f:
                data = json.load(f)
                return int(data.get("count", 0))
        except:
            return 0
            
    def _get_duplicates_removed(self):
        if not nas_is_online():
            return 0
        try:
            with open(DUPLICATES_REMOVED_FILE, "r") as f:
                data = json.load(f)
                return int(data.get("count", 0))
        except:
            return 0

    def _render_page(self):
        files, today_count = self._get_files()
        nas_notice = ("<div class=\"card\" style=\"border:1px solid #f90;color:#ffcc80\"><strong>NAS OFFLINE</strong><br>Recording and library file operations are paused. The interface will remain available and recording will resume when the NAS sensor returns to ON.</div>" if not nas_is_online() else "")

        current_count = len(files)
        ads_removed = self._get_ads_removed()
        duplicates_removed = self._get_duplicates_removed()

        try:
            if not nas_is_online():
                raise OSError("NAS offline")
            usage = shutil.disk_usage(BASE_OUTPUT_DIR)
            disk_used = self._format_size(usage.used)
            disk_free = self._format_size(usage.free)
            disk_total = self._format_size(usage.total)
            disk_percent = (usage.used / usage.total) * 100
        except:
            disk_used = disk_free = disk_total = "Unknown"
            disk_percent = 0

        station_rows = ""

        # Only URLs in the active add-on options are live. Bookmarks are kept
        # separately and must never appear in status or connection monitoring.
        try:
            active_urls = set(get_configured_streams())
        except Exception as e:
            print(f"⚠️ Could not load active streams: {e}", flush=True)
            active_urls = set()

        active_stations = {}
        for active_url in active_urls:
            parsed_active = urlparse(active_url)
            if parsed_active.netloc:
                active_stations[parsed_active.netloc] = active_url

        if nas_is_online() and active_stations:
            try:
                with open(STATUS_FILE, 'r') as f:
                    data = json.load(f)
                if not isinstance(data, dict):
                    data = {}

                # Iterate active stations, not every historical key in status.json.
                for station in sorted(active_stations):
                    status = data.get(station, {})
                    if isinstance(status, dict):
                        state = status.get("status", "Starting")
                        reconnects = status.get("reconnects", 0)
                        last_error = status.get("last_error", "")
                    else:
                        state = str(status) if status else "Starting"
                        reconnects = 0
                        last_error = ""

                    indicator = "🟢" if state == "Ripping" else "🟠"
                    reconnect_text = f"{reconnects} reconnects"
                    if last_error:
                        reconnect_text += f" · {last_error}"

                    station_rows += f"""
                    <li>
                        <div style="display:flex; flex-direction:column; width:100%; gap:4px;">
                            <div style="display:flex; justify-content:space-between; align-items:center; gap:12px;">
                                <span>{indicator} <strong>{html.escape(station)}</strong></span>
                                <span>{html.escape(str(state))}</span>
                            </div>
                            <small>{html.escape(reconnect_text)}</small>
                        </div>
                    </li>
                    """
            except Exception as e:
                print(f"⚠️ Could not load active stream status: {e}", flush=True)

        saved_stream_rows = ""

        try:
            configured_streams = load_saved_streams()
        except Exception as e:
            print(f"⚠️ Could not load saved streams: {e}", flush=True)
            configured_streams = []

        for stream in configured_streams:
            name = html.escape(str(stream.get("name", "Unnamed station")))
            url = str(stream.get("url", "")).strip()

            if not url:
                continue

            safe_url = html.escape(url)
            safe_url_attr = html.escape(url, quote=True)

            if url in active_urls:
                recording_controls = f"""
                    <form method="POST" style="margin-top:8px;">
                        <input type="hidden" name="action" value="stop_recording">
                        <input type="hidden" name="url" value="{safe_url_attr}">
                        <button type="submit" style="background:#ff9800;">
                            ⏹ Stop Recording
                        </button>
                    </form>
                """
            else:
                recording_controls = f"""
                    <form method="POST" style="margin-top:8px;">
                        <input type="hidden" name="action" value="start_recording">
                        <input type="hidden" name="url" value="{safe_url_attr}">
                        <button type="submit" style="background:#4caf50;">
                            ▶ Start Recording
                        </button>
                    </form>
                """

            saved_stream_rows += f"""
            <li>
                <div style="display:flex;flex-direction:column;width:100%;">
                    <strong>{name}</strong>
                    <small style="margin-top:3px;overflow-wrap:anywhere;white-space:normal;">
                        {safe_url}
                    </small>

                    <div class="saved-stream-actions">
                        {recording_controls.replace(
                            '<form method="POST" style="margin-top:8px;">',
                            '<form method="POST">'
                        ).replace(
                            '</form>',
                            '</form>'
                        )}
                        <form method="POST">
                            <input type="hidden" name="action" value="remove_saved_stream">
                            <input type="hidden" name="url" value="{safe_url_attr}">
                            <button type="submit" style="background:#d32f2f;">
                                Remove
                            </button>
                        </form>
                    </div>

                    {('<small style="color:#4caf50;">● Active recording</small>' if url in active_urls else '<small style="color:#999;">Not recording</small>')}
                </div>
            </li>
            """

        if not saved_stream_rows:
            saved_stream_rows = "<li>No saved streams yet</li>"
            
        if not station_rows:
            station_rows = "<li>No active streams found</li>"

        current_song = "No tracks yet"

        if files:
            current_song = os.path.basename(files[0][1])
            current_song = os.path.splitext(current_song)[0]

        recent_rows = ""
        for mtime, path in files[:10]:
            name = os.path.splitext(os.path.basename(path))[0]
            rel_folder = os.path.relpath(os.path.dirname(path), BASE_OUTPUT_DIR)
            when = datetime.fromtimestamp(mtime).strftime("%Y-%m-%d %H:%M:%S")

            recent_rows += f"""
                    <li>
                        <div style="display: flex; flex-direction: column; width: 100%;">
                            <span style="font-weight: 500; color: #fff; word-break: break-all;">{html.escape(name)}</span>
                            <small style="color: #999; margin-top: 3px;">📁 {html.escape(rel_folder)} · ⏱️ {when}</small>
                        </div>
                    </li>
            """

        if not recent_rows:
            recent_rows = "<li>No tracks yet</li>"

        clean_sub_path = BASE_OUTPUT_DIR.replace("/media/", "", 1).strip("/")

        if not clean_sub_path:
            target_media_url = "/media-browser/browser/app,media-source:%2F%2Fmedia_source%2Flocal%2F."
        else:
            url_safe_subfolders = clean_sub_path.replace("/", "%2F")
            target_media_url = f"/media-browser/browser/app,media-source:%2F%2Fmedia_source%2Flocal%2F{url_safe_subfolders}"

        return f"""<!DOCTYPE html>
<html style="background-color: #111;">
<head>
    <title>Jake's Station Ripper</title>
    <style>
        body {{ font-family: -apple-system, BlinkMacSystemFont, sans-serif; background: #111; color: #eee; padding: 20px; }}
        .card {{ background: #222; padding: 20px; border-radius: 8px; max-width: 650px; margin-bottom: 20px; box-shadow: 0 4px 6px rgba(0,0,0,0.3); }}
        h2 {{ margin-top: 0; color: #03a9f4; }}
        ul {{ list-style: none; padding: 0; margin-bottom: 0; }}
        li {{ padding: 10px 0; border-bottom: 1px solid #333; display: flex; justify-content: space-between; gap: 15px; }}
        li:last-child {{ border-bottom: none; }}
        button {{ display: block; text-align: center; color: white; border: none; padding: 12px 20px; font-weight: bold; border-radius: 4px; cursor: pointer; width: 100%; font-size: 14px; margin-bottom: 16px; box-sizing: border-box; }}
        .btn-refresh {{ background: #03a9f4; }}
        .btn-refresh:hover {{ background: #0288d1; }}
        .btn-media {{ background: #4caf50; }}
        .btn-media:hover {{ background: #43a047; }}
        .btn-purge {{ background: #ff9800; margin-bottom: 0; }}
        .btn-purge:hover {{ background: #e68a00; }}
        .count {{ font-size: 24px; font-weight: bold; color: #4caf50; margin: 10px 0 20px 0; }}
        .current {{ font-size: 20px; font-weight: bold; color: #fff; margin: 10px 0 20px 0; word-break: break-word; }}
        .stats {{ display: grid; grid-template-columns: 1fr 1fr; gap: 12px; }}
        .stat {{ background: #191919; padding: 14px; border-radius: 6px; }}
        .stat-value {{ font-size: 20px; font-weight: bold; margin-top: 5px; }}
        small {{ color: #999; white-space: nowrap; }}
        .form-container {{ display: block; margin-top: 16px; }}
        .saved-stream-actions {{ display: flex; flex-direction: row; align-items: center; gap: 8px; margin-top: 8px; }}
        .saved-stream-actions form {{ flex: 1; min-width: 0; margin: 0; }}
        .saved-stream-actions button {{ width: 100%; margin: 0; padding: 10px 8px; font-size: 13px; }}
    </style>
</head>
<body>
    {nas_notice}
    <div class="card">
        <h2>📻 Live Stream Status</h2>
        <ul id="station-list">{station_rows}</ul>
    </div>

    <div class="card">
        <h2>🎵 Current Track</h2>
        <div class="current" id="current-song">{current_song}</div>
    </div>

    <div class="card">
        <h2>📊 Library</h2>

        <div class="stats">
            <div class="stat">
                Total Tracks
                <div class="stat-value" id="stat-total">{current_count}</div>
            </div>

            <div class="stat">
                Tracks Today ({datetime.now().strftime("%Y-%m-%d")})
                <div class="stat-value" id="stat-today">{today_count}</div>
            </div>

            <div class="stat">
                Ads Removed
                <div class="stat-value" id="stat-ads-removed">{ads_removed}</div>
                <small>Files less than {MIN_FILE_SIZE_MB} MB</small>
            </div>
            
            <div class="stat">
                Duplicates Removed
                <div class="stat-value" id="stat-duplicates-removed">{duplicates_removed}</div>
                <smalleDuplicate files removed</small>
            </div>
            
            <div class="stat">
                Disk Used
                <div class="stat-value" id="stat-used">{disk_used}</div>
            </div>

            <div class="stat">
                Disk Free
                <div class="stat-value" id="stat-free">{disk_free}</div>
            </div>

            <div class="stat">
                Disk Total
                <div class="stat-value" id="stat-total-disk">{disk_total}</div>
            </div>

            <div class="stat">
                Disk Usage
                <div class="stat-value" id="stat-percent">{disk_percent:.1f}%</div>
            </div>

            <div class="stat">
                Uptime
                <div class="stat-value" id="stat-uptime">{self._format_uptime()}</div>
            </div>
        </div>
    </div>

    <div class="card">
        <h2>🏷️ Music Tag Editor</h2>
        <p style="color:#aaa;">Browse music folders, inspect ID3 tags, rename MP3 files, and clear MusicBrainz IDs for retagging.</p>
        <button class="btn-refresh" onclick="window.location.href=window.location.pathname+'?page=tags';">Open Music Tag Editor</button>
    </div>

    <div class="card">
        <h2>🕘 Recent Tracks</h2>
        <ul id="recent-list">{recent_rows}</ul>
    </div>

    <div class="card">
        <h2>📚 Saved Streams</h2>

        <p style="color:#aaa;">
            Save stations for later. Only stations you start recording will
            be added to Home Assistant's active stream configuration.
        </p>

        <form method="POST" class="form-container">
            <input type="hidden" name="action" value="save_stream">

            <label for="stream-name">Station Name</label>
            <input id="stream-name" name="name"
                   type="text" required
                   placeholder="My Favorite Radio Station"
                   style="width:100%;box-sizing:border-box;padding:12px;
                          margin:8px 0 16px;background:#191919;
                          color:#fff;border:1px solid #444;border-radius:4px;">

            <label for="stream-url">Stream URL</label>
            <input id="stream-url" name="url"
                   type="url" required
                   placeholder="https://example.com/radio"
                   style="width:100%;box-sizing:border-box;padding:12px;
                          margin:8px 0 16px;background:#191919;
                          color:#fff;border:1px solid #444;border-radius:4px;">

            <button type="submit" style="background:#4caf50;">
                ➕ Save Stream
            </button>
        </form>

        <ul>{saved_stream_rows}</ul>
    </div>

    <div class="card">
        <h2>⬇️ YouTube Audio Download</h2>
        <p style="color:#aaa;">Download audio from videos you own or are authorized to download. Individual videos are the default; tick playlist mode to process a playlist. If YouTube asks you to sign in, place a Netscape-format cookies export at <code>/share/youtube_cookies.txt</code> and restart the download. Keep this file private; it grants access to your signed-in session.</p>
        <form method="POST" class="form-container">
            <input type="hidden" name="action" value="youtube_download">
            <label for="youtube-url">YouTube video or playlist URL</label>
            <input id="youtube-url" name="url" type="url" required
                   placeholder="https://www.youtube.com/watch?v=…"
                   style="width:100%;box-sizing:border-box;padding:12px;margin:8px 0 12px;background:#191919;color:#fff;border:1px solid #444;border-radius:4px;">
            <label style="display:flex;align-items:center;gap:8px;margin:0 0 12px;">
                <input type="checkbox" name="playlist" value="yes"> Download playlist (batch mode)
            </label>
            <button type="submit" style="background:#03a9f4;">Download Audio</button>
        </form>
        <div style="background:#191919;padding:12px;border-radius:6px;margin-top:8px;">
            <strong id="youtube-status">{html.escape(DOWNLOAD_STATE.get("status", "Idle"))}</strong>
            <p id="youtube-message" style="overflow-wrap:anywhere;margin-bottom:0;">{html.escape(DOWNLOAD_STATE.get("message", "Ready"))}</p>
            <small>Output: {html.escape(YOUTUBE_DIR)}</small>
        </div>
    </div>

    <div class="card">
        <button class="btn-refresh" onclick="window.location.reload();">🔄 Refresh Live Data</button>

        <button class="btn-media" onclick="window.parent.history.pushState(null, '', '{target_media_url}'); window.parent.dispatchEvent(new PopStateEvent('popstate'));">📁 Open Media Browser</button>

        <form method="POST" class="form-container">
            <button type="submit" class="btn-purge">🧹 Purge Numbered Duplicates</button>
        </form>
    </div>

    <script>
        // Submit Ingress forms without navigating the Home Assistant frontend.
        document.addEventListener("submit", async (event) => {{
            const form = event.target;

            if (!(form instanceof HTMLFormElement)) return;
            if (form.method.toLowerCase() !== "post") return;

            event.preventDefault();

            const submitButton = event.submitter;
            const originalText = submitButton ? submitButton.textContent : "";

            if (submitButton) {{
                submitButton.disabled = true;
                submitButton.textContent = "Please wait...";
            }}

            let notice = document.getElementById("form-notice");

            if (!notice) {{
                notice = document.createElement("div");
                notice.id = "form-notice";
                notice.style.cssText =
                    "position:sticky;top:0;background:#263238;color:#fff;" +
                    "padding:14px;margin-bottom:16px;border-radius:6px;" +
                    "z-index:9999;overflow-wrap:anywhere;";
                document.body.prepend(notice);
            }}

            const formData = new FormData(form);
            const action = formData.get("action") || "purge_duplicates";

            try {{
                notice.textContent = "Submitting request...";

                const response = await fetch(form.action || window.location.href, {{
                    method: "POST",
                    body: new URLSearchParams(formData),
                    credentials: "same-origin",
                    redirect: "follow"
                }});

                if (!response.ok) {{
                    const details = await response.text();
                    throw new Error(
                        "HTTP " + response.status + ": " + details.slice(0, 500)
                    );
                }}

                if (action === "save_stream") {{
                    notice.textContent =
                        "Station saved. Updating the saved station list...";

                    // Refresh the page data without navigating away from Ingress.
                    const pageResponse = await fetch(window.location.href, {{
                        credentials: "same-origin"
                    }});

                    if (pageResponse.ok) {{
                        const pageText = await pageResponse.text();
                        const parser = new DOMParser();
                        const newDoc = parser.parseFromString(pageText, "text/html");
                        const newCard = Array.from(
                            newDoc.querySelectorAll(".card")
                        ).find(card =>
                            card.querySelector("h2")?.textContent.includes("Saved Streams")
                        );
                        const oldCard = Array.from(
                            document.querySelectorAll(".card")
                        ).find(card =>
                            card.querySelector("h2")?.textContent.includes("Saved Streams")
                        );

                        if (newCard && oldCard) {{
                            oldCard.replaceWith(newCard);
                        }}
                    }}

                    notice.textContent = "Station saved successfully.";
                }} else if (action === "remove_saved_stream") {{
                    notice.textContent = "Saved station removed.";

                    const pageResponse = await fetch(window.location.href, {{
                        credentials: "same-origin"
                    }});

                    if (pageResponse.ok) {{
                        const pageText = await pageResponse.text();
                        const parser = new DOMParser();
                        const newDoc = parser.parseFromString(pageText, "text/html");
                        const newCard = Array.from(
                            newDoc.querySelectorAll(".card")
                        ).find(card =>
                            card.querySelector("h2")?.textContent.includes("Saved Streams")
                        );
                        const oldCard = Array.from(
                            document.querySelectorAll(".card")
                        ).find(card =>
                            card.querySelector("h2")?.textContent.includes("Saved Streams")
                        );

                        if (newCard && oldCard) {{
                            oldCard.replaceWith(newCard);
                        }}
                    }}
                }} else if (
                    action === "start_recording" ||
                    action === "stop_recording"
                ) {{
                    notice.textContent =
                        "Configuration saved. The add-on is restarting. " +
                        "Wait for it to come back online before refreshing this page.";
                }} else {{
                    notice.textContent = "Request completed.";
                }}
            }} catch (error) {{
                notice.textContent =
                    "Request failed: " + (error?.message || String(error));
            }} finally {{
                if (submitButton && document.contains(submitButton)) {{
                    submitButton.disabled = false;
                    submitButton.textContent = originalText;
                }}
            }}
        }});
        
        setInterval(async () => {{
            try {{
                const res = await fetch(window.location.href);
                const text = await res.text();
                
                // Parse the incoming text cleanly into a hidden document framework
                const parser = new DOMParser();
                const doc = parser.parseFromString(text, 'text/html');

                const elementsToUpdate = [
                    'station-list', 'current-song', 'stat-total', 'stat-today', 
                    'stat-used', 'stat-free', 'stat-total-disk', 'stat-percent',
                    'stat-ads-removed',
                    'stat-uptime', 'recent-list', 'youtube-status', 'youtube-message'
                ];

                // Swap out the full contents exactly as they appear on the server
                elementsToUpdate.forEach(id => {{
                    const newEl = doc.getElementById(id);
                    const oldEl = document.getElementById(id);
                    if (newEl && oldEl) {{
                        oldEl.innerHTML = newEl.innerHTML;
                    }}
                }});
            }} catch (e) {{
                console.log("Silent sync background check skipped:", e);
            }}
        }}, 10000);
    </script>
</body>
</html>"""

    def do_POST(self):
        try:
            content_length = int(self.headers.get("Content-Length", 0))
            body = self.rfile.read(content_length).decode("utf-8")
            form = parse_qs(body)
            action = form.get("action", ["purge_duplicates"])[0]

            if action == "apply_musicbrainz_suggestion":
                try:
                    require_nas_online()
                    relative = form.get("path", [""])[0]
                    target = music_path(relative)
                    if not os.path.isfile(target) or not target.lower().endswith(".mp3"):
                        raise ValueError("Select an existing MP3 file.")

                    artist = form.get("artist", [""])[0].strip()
                    title = form.get("title", [""])[0].strip()
                    album = form.get("album", [""])[0].strip()
                    date = form.get("date", [""])[0].strip()
                    # Accept multiple selected genres, while supporting the old single-genre field.
                    genres = form.get("genres", [])
                    if not genres:
                        genres = form.get("genre", [])

                    selected_genres = []
                    seen_genres = set()

                    for value in genres:
                        for item in str(value).split(";"):
                            item = item.strip()
                            key = item.casefold()

                            if item and key not in seen_genres:
                                selected_genres.append(item)
                                seen_genres.add(key)

                    genre = "; ".join(selected_genres)
                    recording_id = form.get("recording_id", [""])[0].strip()

                    if not recording_id or not re.fullmatch(r"[0-9a-fA-F-]{36}", recording_id):
                        raise ValueError("The MusicBrainz recording ID is missing or invalid.")
                    if not artist or not title:
                        raise ValueError("The suggestion must include both artist and title.")
                    if any(len(value) > 1000 for value in (artist, title, album, date, genre)):
                        raise ValueError("One or more suggested tag values are too long.")
                    if len(selected_genres) > 30:
                        raise ValueError("Too many genres selected.")

                    try:
                        audio = ID3(target)
                    except ID3NoHeaderError:
                        audio = ID3()

                    # Replace only the standard fields supplied by this match.
                    # All unrelated ID3 frames are retained.
                    audio.delall("TPE1")
                    audio.delall("TIT2")
                    if album:
                        audio.delall("TALB")
                    if date:
                        audio.delall("TDRC")
                    if genre:
                        audio.delall("TCON")

                    audio.add(TPE1(encoding=3, text=[artist]))
                    audio.add(TIT2(encoding=3, text=[title]))
                    if album:
                        audio.add(TALB(encoding=3, text=[album]))
                    if date:
                        audio.add(TDRC(encoding=3, text=[date]))
                    if genre:
                        audio.add(TCON(encoding=3, text=[genre]))

                    # Replace the MusicBrainz recording identifier only.
                    for key in list(audio.keys()):
                        frame = audio[key]
                        desc = str(getattr(frame, "desc", ""))
                        owner = str(getattr(frame, "owner", ""))
                        if (key.startswith("TXXX:") and desc.lower() in
                                ("musicbrainz track id", "musicbrainz recording id")) or (
                                key.startswith("UFID:") and "musicbrainz.org" in owner.lower()
                        ):
                            del audio[key]
                    audio.add(TXXX(encoding=3, desc="MusicBrainz Recording Id", text=[recording_id.lower()]))
                    audio.save(target)

                    result = {
                        "ok": True,
                        "message": "Applied MusicBrainz match: Artist, Title" +
                                   (", Album" if album else "") +
                                   (", Year" if date else "") +
                                   (", Genre" if genre else "") +
                                   " and Recording ID. Other tags were preserved."
                    }
                    payload = json.dumps(result).encode("utf-8")
                    self.send_response(200)
                    self.send_header("Content-Type", "application/json; charset=UTF-8")
                    self.send_header("Content-Length", str(len(payload)))
                    self.end_headers()
                    self.wfile.write(payload)
                except Exception as exc:
                    payload = json.dumps({"ok": False, "error": str(exc)}).encode("utf-8")
                    self.send_response(400)
                    self.send_header("Content-Type", "application/json; charset=UTF-8")
                    self.send_header("Content-Length", str(len(payload)))
                    self.end_headers()
                    self.wfile.write(payload)
                return

            if action == "edit_music_tags":
                try:
                    require_nas_online()
                    relative = form.get("path", [""])[0]
                    new_name = form.get("new_name", [""])[0].strip()
                    reset_mb = form.get("reset_musicbrainz", ["no"])[0] == "yes"
                    old_path = music_path(relative)
                    if not os.path.isfile(old_path) or not old_path.lower().endswith(".mp3"):
                        raise ValueError("Select an existing MP3 file.")
                    if not new_name or new_name in (".", "..") or "/" in new_name or "\\" in new_name:
                        raise ValueError("Enter a filename only, without folder paths.")
                    if not new_name.lower().endswith(".mp3"):
                        new_name += ".mp3"
                    if len(new_name) > 240 or any(ord(ch) < 32 for ch in new_name):
                        raise ValueError("The filename is too long or contains invalid characters.")
                    new_path = os.path.join(os.path.dirname(old_path), new_name)
                    if os.path.realpath(new_path) != os.path.join(os.path.realpath(os.path.dirname(old_path)), new_name):
                        raise ValueError("Invalid filename.")
                    if os.path.exists(new_path) and os.path.realpath(new_path) != os.path.realpath(old_path):
                        raise ValueError("A file with that name already exists.")
                    if os.path.realpath(new_path) != os.path.realpath(old_path):
                        os.rename(old_path, new_path)
                    removed = 0
                    if reset_mb:
                        try:
                            audio = ID3(new_path)
                        except ID3NoHeaderError:
                            audio = ID3()
                        for key in list(audio.keys()):
                            frame = audio[key]
                            desc = str(getattr(frame, "desc", ""))
                            owner = str(getattr(frame, "owner", ""))
                            if (key.startswith("TXXX:") and desc.lower().startswith("musicbrainz")) or (
                                key.startswith("UFID:") and "musicbrainz" in owner.lower()
                            ):
                                del audio[key]
                                removed += 1
                        audio.save(new_path)
                    result = {
                        "ok": True,
                        "path": music_relative(new_path),
                        "message": ("Renamed file and removed " + str(removed) +
                                    " MusicBrainz identifier frame(s). The existing watcher should pass it to tagger.py.")
                                   if reset_mb else "Filename saved."
                    }
                    payload = json.dumps(result).encode("utf-8")
                    self.send_response(200)
                    self.send_header("Content-Type", "application/json; charset=UTF-8")
                    self.send_header("Content-Length", str(len(payload)))
                    self.end_headers()
                    self.wfile.write(payload)
                except Exception as exc:
                    payload = json.dumps({"ok": False, "error": str(exc)}).encode("utf-8")
                    self.send_response(400)
                    self.send_header("Content-Type", "application/json; charset=UTF-8")
                    self.send_header("Content-Length", str(len(payload)))
                    self.end_headers()
                    self.wfile.write(payload)
                return

            if action == "youtube_download":
                require_nas_online()
                url = form.get("url", [""])[0].strip()
                playlist = form.get("playlist", [""])[0] == "yes"
                if not is_youtube_url(url):
                    raise ValueError("Enter an HTTPS URL from youtube.com or youtu.be")
                if DOWNLOAD_LOCK.locked():
                    raise ValueError("A YouTube download is already running. Please wait for it to finish.")
                update_download_state("Queued", "Download queued.")
                Thread(target=run_youtube_download, args=(url, playlist), daemon=True).start()
                self.send_response(303)
                self.send_header("Location", "/")
                self.send_header("Content-Length", "0")
                self.end_headers()
                return

            if action in ("save_stream", "remove_saved_stream"):
                url = form.get("url", [""])[0].strip()
                saved = load_saved_streams()

                if action == "save_stream":
                    name = form.get("name", [""])[0].strip()

                    if not name:
                        raise ValueError("Station name is required")

                    if not url:
                        raise ValueError("Stream URL is required")

                    parsed = urlparse(url)
                    if parsed.scheme not in ("http", "https") or not parsed.netloc:
                        raise ValueError("Enter a valid HTTP or HTTPS stream URL")

                    # Update the name if this URL is already bookmarked.
                    existing = next(
                        (item for item in saved if item.get("url") == url),
                        None,
                    )

                    if existing:
                        existing["name"] = name
                    else:
                        saved.append({"name": name, "url": url})

                    save_saved_streams(saved)
                    print(f"📚 Saved station: {name} ({url})", flush=True)

                elif action == "remove_saved_stream":
                    saved = [
                        item for item in saved
                        if item.get("url") != url
                    ]
                    save_saved_streams(saved)
                    print(f"🗑️ Removed bookmark: {url}", flush=True)

                # Bookmark changes never restart the add-on.
                self.send_response(303)
                self.send_header("Location", "/")
                self.send_header("Content-Length", "0")
                self.end_headers()
                return

            elif action in ("start_recording", "stop_recording"):
                url = form.get("url", [""])[0].strip()

                if not url:
                    raise ValueError("Stream URL is required")

                parsed = urlparse(url)
                if parsed.scheme not in ("http", "https") or not parsed.netloc:
                    raise ValueError("Enter a valid HTTP or HTTPS stream URL")

                urls = get_configured_streams()
                changed = False

                if action == "start_recording":
                    if url not in urls:
                        urls.append(url)
                        changed = True

                elif action == "stop_recording":
                    if url in urls:
                        urls = [item for item in urls if item != url]
                        changed = True

                if not changed:
                    self.send_response(303)
                    self.send_header("Location", "/")
                    self.send_header("Content-Length", "0")
                    self.end_headers()
                    return

                # Save the live configuration before requesting a restart.
                save_configured_streams(urls)

                action_text = (
                    "Recording started"
                    if action == "start_recording"
                    else "Recording stopped"
                )

                page = f"""<!DOCTYPE html>
<html>
<head>
    <meta charset="utf-8">
    <meta name="viewport" content="width=device-width, initial-scale=1">
    <title>{action_text}</title>
    <style>
        body {{
            font-family: sans-serif;
            background: #111;
            color: #eee;
            padding: 30px;
            text-align: center;
        }}
        a {{
            color: #03a9f4;
        }}
    </style>
</head>
<body>
    <h2>{action_text}</h2>
    <p>The configuration has been saved.</p>
    <p>The add-on will restart shortly to apply the change.</p>
    <p>Wait for the add-on to come back online, then return to the Saved Streams page.</p>
    <p><a href="/">Return to Saved Streams</a></p>
</body>
</html>""".encode("utf-8")

                self.send_response(200)
                self.send_header("Content-Type", "text/html; charset=UTF-8")
                self.send_header("Content-Length", str(len(page)))
                self.end_headers()
                self.wfile.write(page)
                self.wfile.flush()

                print(f"🔄 {action_text}; requesting add-on restart", flush=True,)
                restart_addon()
                return

            elif action == "purge_duplicates":
                require_nas_online()
                subprocess.run(
                    [
                        "bash", "-c",
                        """
                        find "$1" -type f -name '*.mp3' \
                            -regextype posix-extended \
                            -regex '.*\\([0-9]+\\)\\.mp3' \
                            -delete
                        """,
                        "purge",
                        BASE_OUTPUT_DIR,
                    ],
                    check=False,
                )

            self.send_response(303)
            self.send_header("Location", "/")
            self.send_header("Content-Length", "0")
            self.end_headers()

        except Exception as e:
            import traceback

            print(
                f"❌ Web action failed: {type(e).__name__}: {e}",
                flush=True,
            )
            traceback.print_exc()

            message = (
                f"Action failed: {type(e).__name__}: {e}"
            ).encode("utf-8")

            try:
                self.send_response(500)
                self.send_header(
                    "Content-Type",
                    "text/plain; charset=UTF-8",
                )
                self.send_header("Content-Length", str(len(message)))
                self.end_headers()
                self.wfile.write(message)
            except Exception:
                pass

    def do_GET(self):
        parsed = urlparse(self.path)
        params = parse_qs(parsed.query)
        api = params.get("api", [""])[0]
        try:
            if api == "music_list":
                require_nas_online()
                relative = params.get("dir", [""])[0]
                folder = music_path(relative)
                if not os.path.isdir(folder):
                    raise ValueError("Folder does not exist.")
                dirs, mp3_names = [], []
                # First collect lightweight directory entries only. Do not open
                # every MP3 while scanning a large folder; tag inspection is
                # limited to the visible page below.
                with os.scandir(folder) as entries:
                    for entry in entries:
                        name = entry.name
                        if name.lower() == "incomplete":
                            continue
                        try:
                            if entry.is_dir(follow_symlinks=False):
                                dirs.append(name)
                            elif entry.is_file(follow_symlinks=False) and name.lower().endswith(".mp3"):
                                mp3_names.append(name)
                        except OSError:
                            continue

                dirs.sort(key=str.lower)
                mp3_names.sort(key=str.lower)
                page_size = 25
                page = max(0, int(params.get("page", ["0"])[0]))
                filter_mode = params.get("filter", ["both"])[0]
                if filter_mode not in ("both", "tagged", "untagged"):
                    filter_mode = "both"

                # Always return the normal page with its existing tagged checkmarks.
                # Tagged/Untagged is a browser-side visibility filter only; changing
                # it must never trigger a folder scan or another ID3 read.
                total = len(mp3_names)
                page_names = mp3_names[page * page_size:(page + 1) * page_size]
                scanning = False
                scanned = total
                scan_total = total

                files = []
                for name in page_names:
                    file_path = os.path.join(folder, name)
                    has_mb = has_musicbrainz_tags(file_path)
                    files.append({
                        "name": name,
                        "path": music_relative(file_path),
                        "has_musicbrainz": has_mb
                    })
                result = {
                    "dir": music_relative(folder) if folder != os.path.realpath(BASE_OUTPUT_DIR) else "",
                    "parent": music_relative(os.path.dirname(folder)) if folder != os.path.realpath(BASE_OUTPUT_DIR) else "",
                    "dirs": dirs,
                    "files": files,
                    "total": total,
                    "page_size": page_size,
                    "scanning": scanning,
                    "scanned": scanned,
                    "scan_total": scan_total
                }
                payload = json.dumps(result).encode("utf-8")
                self.send_response(200)
                self.send_header("Content-Type", "application/json; charset=UTF-8")
                self.send_header("Content-Length", str(len(payload)))
                self.end_headers()
                self.wfile.write(payload)
                return
            elif api == "musicbrainz_suggestions":
                require_nas_online()
                path = music_path(params.get("path", [""])[0])
                if not os.path.isfile(path) or not path.lower().endswith(".mp3"):
                    raise ValueError("Select an existing MP3 file.")
                info = read_music_tags(path)
                if info.get("musicbrainz"):
                    result = {"cached": True, "query": "", "suggestions": []}
                else:
                    result = get_musicbrainz_suggestions(path)
                payload = json.dumps(result).encode("utf-8")
                self.send_response(200)
                self.send_header("Content-Type", "application/json; charset=UTF-8")
                self.send_header("Content-Length", str(len(payload)))
                self.end_headers()
                self.wfile.write(payload)
                return
            elif api == "music_info":
                require_nas_online()
                path = music_path(params.get("path", [""])[0])
                if not os.path.isfile(path) or not path.lower().endswith(".mp3"):
                    raise ValueError("Select an existing MP3 file.")
                result = {"path": music_relative(path), "name": os.path.basename(path), "info": read_music_tags(path)}
                payload = json.dumps(result).encode("utf-8")
                self.send_response(200)
                self.send_header("Content-Type", "application/json; charset=UTF-8")
                self.send_header("Content-Length", str(len(payload)))
                self.end_headers()
                self.wfile.write(payload)
                return
            elif api:
                raise ValueError("Unknown API action.")
        except Exception as exc:
            payload = json.dumps({"error": str(exc)}).encode("utf-8")
            self.send_response(400)
            self.send_header("Content-Type", "application/json; charset=UTF-8")
            self.send_header("Content-Length", str(len(payload)))
            self.end_headers()
            self.wfile.write(payload)
            return

        if params.get("page", [""])[0] == "tags":
            page = music_editor_page()
        else:
            page = self._render_page()
        payload = page.encode("utf-8")
        self.send_response(200)
        self.send_header("Content-Type", "text/html; charset=UTF-8")
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)

if __name__ == '__main__':
    server = ThreadedHTTPServer(('0.0.0.0', 8099), IngressHandler)
    server.serve_forever()
EOF

# Export environment paths to python sub-process scope
export BASE_OUTPUT_DIR STATUS_FILE START_TIME ADS_REMOVED_FILE DUPLICATES_REMOVED_FILE MIN_FILE_SIZE_MB MUSICBRAINZ_TAGGING PURGE_DUPLICATES NAS_MOUNT_CHECK NAS_STATUS_ENTITY NAS_STATE_FILE

# Shutdown function
shutdown_handler() {
    echo "Shutting down Jakes Station Ripper..."

    if nas_state_is_online; then
        for URL in "${STREAM_URLS[@]}"; do
            FOLDER_NAME=$(echo "$URL" | awk -F/ '{print $3}')
            [ -z "$FOLDER_NAME" ] && FOLDER_NAME="stream"
            update_status "$FOLDER_NAME" "Offline" "0" ""
        done
    fi

    if [ -n "${GLOBAL_WATCHER_PID:-}" ]; then
        kill "$GLOBAL_WATCHER_PID" 2>/dev/null || true
    fi
    rm -f "${WATCHER_READY_FILE:-/tmp/jakes_station_ripper_watcher_ready_unused}"
    if [ -n "${NAS_MONITOR_PID:-}" ]; then
        kill "$NAS_MONITOR_PID" 2>/dev/null || true
    fi

    # Stop Python server
    if [ -n "$PYTHON_PID" ]; then
        kill "$PYTHON_PID" 2>/dev/null || true
    fi

    # Stop all ripper wrapper processes
    for PID in "${RIPPER_PIDS[@]}"; do
        kill "$PID" 2>/dev/null || true
    done

    # Give a sec to exit but not take 10 and trip supervisor
    sleep 1

    # Force anything still running
    if [ -n "$PYTHON_PID" ]; then
        kill -9 "$PYTHON_PID" 2>/dev/null || true
    fi

    for PID in "${RIPPER_PIDS[@]}"; do
        kill -9 "$PID" 2>/dev/null || true
    done

    echo "Done. Safe exit."
    exit 0
}

# Register shutdown
trap 'shutdown_handler' SIGINT SIGTERM

# Run the python server in the foreground to keep the container alive
python3 /tmp/server.py &

# Save Python PID
PYTHON_PID=$!

# Wait for Python server

wait "$PYTHON_PID"
