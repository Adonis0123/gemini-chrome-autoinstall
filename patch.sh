#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
LAUNCH_AGENTS_DIR="$HOME/Library/LaunchAgents"
BOOT_LABEL="com.gemini-chrome-autoinstall.boot"
WATCHER_LABEL="com.gemini-chrome-autoinstall.watcher"
RETRY_LABEL="com.gemini-chrome-autoinstall.retry"
FALLBACK_LABEL="com.gemini-chrome-autoinstall.fallback"
BOOT_PLIST="$BOOT_LABEL.plist"
WATCHER_PLIST="$WATCHER_LABEL.plist"
RETRY_PLIST="$RETRY_LABEL.plist"
FALLBACK_PLIST="$FALLBACK_LABEL.plist"
INSTALL_DIR="${GEMINI_INSTALL_DIR:-$SCRIPT_DIR}"
PENDING_FILE="$INSTALL_DIR/pending"
PATCHED_VERSION_FILE="$INSTALL_DIR/patched-version.txt"
LAST_RESULT_FILE="$INSTALL_DIR/last-result"
ACTIVE_LOCK_DIR="/tmp/gemini-chrome-autoinstall.active.lock"
WATCHER_PID_FILE="$INSTALL_DIR/watcher.pid"
LOG_FILE="${GEMINI_LOG_FILE:-$HOME/Library/Logs/gemini-chrome-autoinstall.log}"
LOCAL_STATE_FILE="${GEMINI_LOCAL_STATE_PATH:-$HOME/Library/Application Support/Google/Chrome/Local State}"
CHROME_USER_DATA_DIR="$(dirname "$LOCAL_STATE_FILE")"
# Chrome 153+ keeps the session/permanent consistency country in these zstd-compressed
# protobuf files and no longer honors the Local State copies the core install patches.
VARIATIONS_SEED_FILES=("VariationsSeedV2" "VariationsSafeSeedV2")
TOOL_VERSION_FILE="${SCRIPT_DIR}/VERSION"
CORE_INSTALL_CMD="${GEMINI_CORE_INSTALL_CMD:-}"
CORE_INSTALL_URL="${GEMINI_CORE_INSTALL_URL:-https://raw.githubusercontent.com/appsail/Gemini-in-Chrome/main/install.sh}"
# Last good copy of the upstream install script, used when the network is not ready yet
# (e.g. right after login, before DNS resolves).
CORE_INSTALL_CACHE_FILE="$INSTALL_DIR/core-install.sh"
CORE_INSTALL_TMP_FILE=""
PROCESS_NAME="gemini-chrome-autopatch"
LAUNCH_EXECUTABLE="${SCRIPT_DIR}/${PROCESS_NAME}"
NEEDS_PATCH_CHROME_VERSION=""
PLIST_VERSION="3"
REPO="Adonis0123/gemini-chrome-autoinstall"
BRANCH="master"
RAW_BASE="${GEMINI_RAW_BASE:-https://raw.githubusercontent.com/$REPO/$BRANCH}"
# launchd starts agents with PATH=/usr/bin:/bin:/usr/sbin:/sbin, which hides Homebrew's zstd.
EXTRA_PATH="${GEMINI_EXTRA_PATH-/opt/homebrew/bin:/usr/local/bin}"
if [ -n "$EXTRA_PATH" ]; then
    PATH="$PATH:$EXTRA_PATH"
fi

log() {
    mkdir -p "$(dirname "$LOG_FILE")"
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" >> "$LOG_FILE"
}

timestamp_now() {
    date -u '+%Y-%m-%dT%H:%M:%SZ'
}

get_tool_version() {
    if [ -f "$TOOL_VERSION_FILE" ]; then
        tr -d '\n' < "$TOOL_VERSION_FILE"
    else
        echo "unknown"
    fi
}

get_metadata_field() {
    local file_path="$1"
    local key="$2"
    [ -f "$file_path" ] || return 1
    sed -n "s/^${key}=//p" "$file_path" | head -n 1
}

get_last_result_field() {
    local key="$1"
    get_metadata_field "$LAST_RESULT_FILE" "$key" || true
}

write_pending_metadata() {
    local reason="$1"
    local patch_reason="$2"
    local first_seen_at="$3"
    local last_attempt_at="$4"
    local retry_count="$5"
    local detected_version="$6"

    mkdir -p "$(dirname "$PENDING_FILE")"
    cat > "$PENDING_FILE" <<EOF
pending
reason=${reason}
patch_reason=${patch_reason}
first_seen_at=${first_seen_at}
last_attempt_at=${last_attempt_at}
retry_count=${retry_count}
detected_version=${detected_version}
platform=macos
EOF
}

get_pending_field() {
    local key="$1"
    get_metadata_field "$PENDING_FILE" "$key" || true
}

get_pending_retry_count() {
    local retry_count
    retry_count=$(get_pending_field "retry_count")
    if [[ "$retry_count" =~ ^[0-9]+$ ]]; then
        echo "$retry_count"
    else
        echo "0"
    fi
}

get_pending_patch_reason() {
    local patch_reason
    patch_reason=$(get_pending_field "patch_reason")
    if [ -n "$patch_reason" ]; then
        echo "$patch_reason"
        return 0
    fi

    local pending_reason
    pending_reason=$(get_pending_field "reason")
    echo "${pending_reason:-unknown}"
}

calculate_pending_age() {
    if [ ! -f "$PENDING_FILE" ]; then
        echo "n/a"
        return 0
    fi

    local first_seen_at
    first_seen_at=$(get_pending_field "first_seen_at")
    if [ -z "$first_seen_at" ]; then
        echo "unknown"
        return 0
    fi

    local first_seen_epoch
    first_seen_epoch=$(date -u -j -f "%Y-%m-%dT%H:%M:%SZ" "$first_seen_at" "+%s" 2>/dev/null || true)
    if [ -z "$first_seen_epoch" ]; then
        echo "unknown"
        return 0
    fi

    local now_epoch
    now_epoch=$(date -u "+%s")
    if [ "$now_epoch" -lt "$first_seen_epoch" ]; then
        echo "0s"
        return 0
    fi

    echo "$((now_epoch - first_seen_epoch))s"
}

write_last_result() {
    local status="$1"
    local reason="$2"
    local chrome_version="$3"
    local hint="$4"

    mkdir -p "$(dirname "$LAST_RESULT_FILE")"
    cat > "$LAST_RESULT_FILE" <<EOF
status=${status}
reason=${reason}
timestamp=$(timestamp_now)
chrome_version=${chrome_version}
tool_version=$(get_tool_version)
hint=${hint}
EOF
}

get_chrome_version_or_unknown() {
    local chrome_ver
    chrome_ver=$(get_chrome_version)
    if [ -z "$chrome_ver" ]; then
        chrome_ver="unknown"
    fi
    printf '%s' "$chrome_ver"
}

get_target_chrome_pids() {
    local target_dir="${CHROME_USER_DATA_DIR%/}"
    local default_dir="${HOME}/Library/Application Support/Google/Chrome"
    local pid args
    for pid in $(pgrep -x "Google Chrome" 2>/dev/null || true); do
        args=$(ps -ww -p "$pid" -o args= 2>/dev/null || true)
        [ -n "$args" ] || continue
        case " $args " in
            *" --user-data-dir="*|*" --user-data-dir "*)
                case " $args " in
                    *" --user-data-dir=${target_dir} "*|*" --user-data-dir=${target_dir}/ "*|*" --user-data-dir ${target_dir} "*|*" --user-data-dir ${target_dir}/ "*)
                        echo "$pid"
                        ;;
                esac
                ;;
            *)
                if [ -z "$target_dir" ] || [ "$target_dir" = "$default_dir" ]; then
                    echo "$pid"
                fi
                ;;
        esac
    done
}

is_chrome_running() {
    if [ -n "${GEMINI_CHROME_RUNNING_FILE:-}" ] && [ -f "$GEMINI_CHROME_RUNNING_FILE" ]; then
        local val
        val=$(cat "$GEMINI_CHROME_RUNNING_FILE" 2>/dev/null)
        [ "$val" = "1" ]
        return $?
    fi
    if [ -n "${GEMINI_CHROME_RUNNING:-}" ]; then
        [ "${GEMINI_CHROME_RUNNING}" = "1" ]
        return $?
    fi

    [ -n "$(get_target_chrome_pids)" ]
}

get_local_state_version() {
    if [ ! -f "$LOCAL_STATE_FILE" ]; then
        return 1
    fi

    grep -o '"last_version"[[:space:]]*:[[:space:]]*"[^"]*"' "$LOCAL_STATE_FILE" 2>/dev/null \
        | head -n 1 \
        | sed -E 's/.*"([^"]*)".*/\1/'
}

acquire_active_lock() {
    if mkdir "$ACTIVE_LOCK_DIR" 2>/dev/null; then
        echo $$ > "$ACTIVE_LOCK_DIR/pid"
        return 0
    fi

    # Check if the lock holder is still alive
    local stale=false
    local pid_file="$ACTIVE_LOCK_DIR/pid"
    if [ -f "$pid_file" ]; then
        local old_pid
        old_pid=$(cat "$pid_file" 2>/dev/null)
        if [ -n "$old_pid" ] && ! kill -0 "$old_pid" 2>/dev/null; then
            stale=true
        fi
    else
        # Lock dir exists but no pid file — stale from old version
        stale=true
    fi

    if [ "$stale" = true ]; then
        log "Removing stale active lock (previous run did not clean up)."
        release_active_lock
        if mkdir "$ACTIVE_LOCK_DIR" 2>/dev/null; then
            echo $$ > "$ACTIVE_LOCK_DIR/pid"
            return 0
        fi
    fi

    log "Skipped: another run is already in progress."
    return 1
}

release_active_lock() {
    rm -f "$ACTIVE_LOCK_DIR/pid" 2>/dev/null
    rmdir "$ACTIVE_LOCK_DIR" 2>/dev/null || rm -rf "$ACTIVE_LOCK_DIR" 2>/dev/null || true
}

cleanup_on_exit() {
    if [ -n "${CORE_INSTALL_TMP_FILE:-}" ]; then
        rm -f "$CORE_INSTALL_TMP_FILE" 2>/dev/null || true
        CORE_INSTALL_TMP_FILE=""
    fi
    release_active_lock
}

arm_active_lock_cleanup() {
    trap 'cleanup_on_exit' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
}

disarm_active_lock_cleanup() {
    trap - INT TERM EXIT
}

file_has_non_whitespace() {
    local target="$1"
    [ -f "$target" ] && [ -s "$target" ] && grep -q '[^[:space:]]' "$target"
}

run_core_install() {
    log "Chrome is closed. Running Gemini-in-Chrome install script..."
    if [ -n "$CORE_INSTALL_CMD" ]; then
        if [ ! -f "$CORE_INSTALL_CMD" ]; then
            log "Install failed: GEMINI_CORE_INSTALL_CMD target '$CORE_INSTALL_CMD' does not exist."
            return 1
        fi

        if [ ! -x "$CORE_INSTALL_CMD" ]; then
            log "Install failed: GEMINI_CORE_INSTALL_CMD target '$CORE_INSTALL_CMD' is not executable."
            return 1
        fi

        "$CORE_INSTALL_CMD"
        local rc=$?
        if [ "$rc" -eq 0 ]; then
            log "Install completed successfully."
            return 0
        fi
        log "Install failed with exit code $rc."
        return 1
    fi

    local script_to_run=""
    local tmp_file=""
    local curl_rc=0

    mkdir -p "$INSTALL_DIR" 2>/dev/null || true
    # Callers hold the active lock, so any leftover temp file is from a killed run.
    rm -f "$INSTALL_DIR"/core-install.sh.?????? 2>/dev/null || true

    if tmp_file=$(mktemp "$INSTALL_DIR/core-install.sh.XXXXXX" 2>/dev/null); then
        CORE_INSTALL_TMP_FILE="$tmp_file"
        local http_code=""
        http_code=$(curl -fsSL --connect-timeout 5 --max-time 15 -w '%{http_code}' "$CORE_INSTALL_URL" -o "$tmp_file") || curl_rc=$?

        if [ "$curl_rc" -eq 0 ] && [ "$http_code" != "206" ] && file_has_non_whitespace "$tmp_file"; then
            if mv -f "$tmp_file" "$CORE_INSTALL_CACHE_FILE" 2>/dev/null; then
                CORE_INSTALL_TMP_FILE=""
                script_to_run="$CORE_INSTALL_CACHE_FILE"
            else
                log "Warning: cannot update cached install script $CORE_INSTALL_CACHE_FILE; executing downloaded copy directly."
                script_to_run="$tmp_file"
            fi
        else
            rm -f "$tmp_file" 2>/dev/null || true
            CORE_INSTALL_TMP_FILE=""
            local fetch_problem="exit $curl_rc"
            if [ "$curl_rc" -eq 0 ]; then
                if [ "$http_code" = "206" ]; then
                    fetch_problem="partial HTTP 206 response"
                else
                    fetch_problem="empty response"
                fi
            fi
            if file_has_non_whitespace "$CORE_INSTALL_CACHE_FILE"; then
                log "Upstream install script fetch failed ($fetch_problem); falling back to cached script."
                script_to_run="$CORE_INSTALL_CACHE_FILE"
            else
                log "Install failed: upstream install script fetch failed ($fetch_problem) and no cached script is available."
                return 1
            fi
        fi
    else
        if file_has_non_whitespace "$CORE_INSTALL_CACHE_FILE"; then
            log "Warning: cannot create temp file in $INSTALL_DIR; falling back to cached script."
            script_to_run="$CORE_INSTALL_CACHE_FILE"
        else
            log "Install failed: cannot create temp file in $INSTALL_DIR and no cached script is available."
            return 1
        fi
    fi

    local rc=0
    local pgrep_shim_dir=""
    if pgrep_shim_dir=$(mktemp -d "${TMPDIR:-/tmp}/gemini-chrome-pgrep.XXXXXX" 2>/dev/null); then
        # Scope upstream core-install.sh's `pgrep -x "Google Chrome"` to CHROME_USER_DATA_DIR
        # so separate debug/test --user-data-dir instances (e.g. :9222) do not block patching.
        cat > "$pgrep_shim_dir/pgrep" <<'SHIM'
#!/usr/bin/env bash
if [ "$#" -eq 2 ] && [ "$1" = "-x" ] && [ "$2" = "Google Chrome" ]; then
    target_dir="${GEMINI_TARGET_USER_DATA_DIR%/}"
    default_dir="${HOME}/Library/Application Support/Google/Chrome"
    found=1
    for pid in $(/usr/bin/pgrep -x "Google Chrome" 2>/dev/null || true); do
        args=$(/bin/ps -ww -p "$pid" -o args= 2>/dev/null || true)
        [ -n "$args" ] || continue
        case " $args " in
            *" --user-data-dir="*|*" --user-data-dir "*)
                case " $args " in
                    *" --user-data-dir=${target_dir} "*|*" --user-data-dir=${target_dir}/ "*|*" --user-data-dir ${target_dir} "*|*" --user-data-dir ${target_dir}/ "*)
                        echo "$pid"
                        found=0
                        ;;
                esac
                ;;
            *)
                if [ -z "$target_dir" ] || [ "$target_dir" = "$default_dir" ]; then
                    echo "$pid"
                    found=0
                fi
                ;;
        esac
    done
    exit "$found"
fi
exec /usr/bin/pgrep "$@"
SHIM
        chmod +x "$pgrep_shim_dir/pgrep"
        GEMINI_TARGET_USER_DATA_DIR="$CHROME_USER_DATA_DIR" PATH="$pgrep_shim_dir:$PATH" bash "$script_to_run" </dev/null || rc=$?
        rm -rf "$pgrep_shim_dir" 2>/dev/null || true
    else
        bash "$script_to_run" </dev/null || rc=$?
    fi
    if [ -n "$CORE_INSTALL_TMP_FILE" ]; then
        rm -f "$CORE_INSTALL_TMP_FILE" 2>/dev/null || true
        CORE_INSTALL_TMP_FILE=""
    fi
    if [ "$rc" -eq 0 ]; then
        log "Install completed successfully."
        return 0
    fi
    log "Install failed with exit code $rc."
    return 1
}

has_variations_seed_files() {
    local name
    for name in "${VARIATIONS_SEED_FILES[@]}"; do
        if [ -f "$CHROME_USER_DATA_DIR/$name" ]; then
            return 0
        fi
    done
    return 1
}

# Usage: variations_seed_country <check|patch>
# check prints: none | ok | drifted|<country> | error|<reason>
# patch prints: none | patched|<count> | error|<reason>
variations_seed_country() {
    local mode="$1"
    local seed_paths=()
    local name
    for name in "${VARIATIONS_SEED_FILES[@]}"; do
        if [ -f "$CHROME_USER_DATA_DIR/$name" ]; then
            seed_paths+=("$CHROME_USER_DATA_DIR/$name")
        fi
    done

    if [ "${#seed_paths[@]}" -eq 0 ]; then
        echo "none"
        return 0
    fi

    python3 - "$mode" "${seed_paths[@]}" <<'PY'
import os
import shutil
import subprocess
import sys

ZSTD_MAGIC = b"\x28\xb5\x2f\xfd"
# Top-level fields of Chrome's stored seed record: 6 = session country, 7 = permanent country.
COUNTRY_FIELDS = (6, 7)
TARGET = b"us"


def zstd(data, decompress):
    try:
        from compression import zstd as zstd_module  # Python 3.14+
        return zstd_module.decompress(data) if decompress else zstd_module.compress(data)
    except ImportError:
        pass
    if shutil.which("zstd") is None:
        raise RuntimeError("zstd_unavailable")
    args = ["zstd", "-dc"] if decompress else ["zstd", "-qc"]
    return subprocess.run(args, input=data, stdout=subprocess.PIPE, check=True).stdout


def read_varint(data, i):
    result = shift = 0
    while True:
        byte = data[i]
        i += 1
        result |= (byte & 0x7F) << shift
        shift += 7
        if byte < 0x80:
            return result, i


def country_spans(data):
    spans = []
    i = 0
    while i < len(data):
        key, i = read_varint(data, i)
        field, wire = key >> 3, key & 7
        if wire == 0:
            _, i = read_varint(data, i)
        elif wire == 1:
            i += 8
        elif wire == 2:
            length, i = read_varint(data, i)
            if field in COUNTRY_FIELDS and length == 2:
                spans.append((i, bytes(data[i:i + 2])))
            i += length
        elif wire == 5:
            i += 4
        else:
            raise ValueError("bad_wire_type")
    return spans


def main():
    mode, paths = sys.argv[1], sys.argv[2:]
    drifted = []
    patched = 0
    for path in paths:
        with open(path, "rb") as handle:
            raw = handle.read()
        compressed = raw.startswith(ZSTD_MAGIC)
        payload = bytearray(zstd(raw, True) if compressed else raw)
        spans = [(pos, value) for pos, value in country_spans(payload) if value != TARGET]
        if not spans:
            continue
        if mode == "check":
            drifted.append(spans[0][1].decode("ascii", "replace"))
            continue
        for pos, _ in spans:
            payload[pos:pos + 2] = TARGET
        output = zstd(bytes(payload), False) if compressed else bytes(payload)
        shutil.copy2(path, path + ".bak")
        tmp_path = path + ".tmp"
        with open(tmp_path, "wb") as handle:
            handle.write(output)
        os.chmod(tmp_path, os.stat(path).st_mode & 0o777)
        os.replace(tmp_path, path)
        patched += 1

    if mode == "check":
        print("drifted|" + drifted[0] if drifted else "ok")
    else:
        print("patched|%d" % patched)


try:
    main()
except RuntimeError as error:
    print("error|seed_" + str(error))
except Exception:
    print("error|seed_unreadable")
PY
}

patch_variations_seed_country() {
    local result
    result=$(variations_seed_country patch)
    case "$result" in
        none) ;;
        patched\|0) ;;
        patched\|*) log "Variations seed country set to us (${result#patched|} file(s))." ;;
        *)
            log "Variations seed patch failed: ${result#error|}. Install zstd (brew install zstd) and retry."
            return 1
            ;;
    esac
}

get_chrome_version() {
    if [ -n "${GEMINI_CHROME_VERSION:-}" ]; then
        printf '%s' "$GEMINI_CHROME_VERSION"
        return 0
    fi

    local chrome_ver=""
    chrome_ver=$(/usr/libexec/PlistBuddy -c "Print :KSVersion" \
        "/Applications/Google Chrome.app/Contents/Info.plist" 2>/dev/null || true)
    if [ -n "$chrome_ver" ]; then
        printf '%s' "$chrome_ver"
        return 0
    fi

    chrome_ver=$(get_local_state_version || true)
    if [ -n "$chrome_ver" ]; then
        printf '%s' "$chrome_ver"
    fi
}

detect_patch_state() {
    if [ ! -f "$LOCAL_STATE_FILE" ]; then
        echo "unknown|local_state_missing"
        return 0
    fi

    if ! command -v python3 >/dev/null 2>&1; then
        echo "unknown|python3_not_found"
        return 0
    fi

    if ! plutil -lint "$LOCAL_STATE_FILE" >/dev/null 2>&1; then
        if ! python3 -c 'import json, sys; json.load(open(sys.argv[1], "r", encoding="utf-8"))' "$LOCAL_STATE_FILE" >/dev/null 2>&1; then
            echo "unknown|invalid_json"
            return 0
        fi
    fi

    local parsed_fields
    parsed_fields=$(python3 - "$LOCAL_STATE_FILE" <<'PY'
import json
import sys

with open(sys.argv[1], "r", encoding="utf-8") as handle:
    data = json.load(handle)

variations_country = data.get("variations_country") or ""
permanent_values = data.get("variations_permanent_consistency_country")
permanent_country = ""
if isinstance(permanent_values, list) and permanent_values and isinstance(permanent_values[-1], str):
    permanent_country = permanent_values[-1].strip()

has_true = False
has_false = False
info_cache = ((data.get("profile") or {}).get("info_cache") or {})
if isinstance(info_cache, dict):
    for profile_value in info_cache.values():
        if isinstance(profile_value, dict) and "is_glic_eligible" in profile_value:
            if profile_value["is_glic_eligible"] is True:
                has_true = True
            elif profile_value["is_glic_eligible"] is False:
                has_false = True

print(variations_country)
print(permanent_country)
print("1" if has_true else "0")
print("1" if has_false else "0")
PY
)

    local variations_country
    variations_country=$(printf '%s\n' "$parsed_fields" | sed -n '1p')

    local permanent_country
    permanent_country=$(printf '%s\n' "$parsed_fields" | sed -n '2p')

    local has_glic_true
    has_glic_true=$(printf '%s\n' "$parsed_fields" | sed -n '3p')

    local has_glic_false
    has_glic_false=$(printf '%s\n' "$parsed_fields" | sed -n '4p')

    # Chrome 153+ keeps the permanent country in V2 seed files, so Local State may omit it.
    # Legacy installs without V2 seed files still require it.
    if [ -z "$variations_country" ] \
        || { [ -z "$permanent_country" ] && ! has_variations_seed_files; } \
        || { [ "$has_glic_true" = "0" ] && [ "$has_glic_false" = "0" ]; }; then
        echo "unknown|missing_required_fields"
    elif [ "$variations_country" != "us" ]; then
        echo "drifted|variations_country=$variations_country"
    elif [ -n "$permanent_country" ] && [ "$permanent_country" != "us" ]; then
        echo "drifted|variations_permanent_consistency_country=$permanent_country"
    elif [ "$has_glic_false" = "1" ]; then
        echo "drifted|glic_not_eligible"
    else
        local seed_result
        seed_result=$(variations_seed_country check)
        case "$seed_result" in
            none|ok) echo "healthy|ok" ;;
            drifted\|*) echo "drifted|variations_seed_country=${seed_result#drifted|}" ;;
            *) echo "unknown|${seed_result#error|}" ;;
        esac
    fi
}

resolve_state_mapping() {
    local detect_state="$1"
    local has_pending="$2"

    local result_status
    case "$detect_state" in
        healthy) result_status="healthy" ;;
        drifted) result_status="drifted" ;;
        *) result_status="detect_error" ;;
    esac

    local current_state
    if [ "$has_pending" = "1" ]; then
        current_state="pending"
    elif [ "$detect_state" = "healthy" ]; then
        current_state="healthy"
    elif [ "$detect_state" = "drifted" ]; then
        current_state="drifted"
    else
        current_state="unknown"
    fi

    echo "${result_status}|${current_state}"
}

get_patched_version() {
    cat "$PATCHED_VERSION_FILE" 2>/dev/null || true
}

save_patched_version() {
    mkdir -p "$(dirname "$PATCHED_VERSION_FILE")"
    printf '%s' "$1" > "$PATCHED_VERSION_FILE"
}

upsert_pending_record() {
    local reason="$1"
    local patch_reason="$2"
    local now
    now=$(timestamp_now)
    local first_seen_at
    first_seen_at=$(get_pending_field "first_seen_at")
    if [ -z "$first_seen_at" ]; then
        first_seen_at="$now"
    fi
    local retry_count
    retry_count=$(( $(get_pending_retry_count) + 1 ))
    local detected_version
    detected_version="${NEEDS_PATCH_CHROME_VERSION:-$(get_chrome_version)}"
    if [ -z "$detected_version" ]; then
        detected_version="unknown"
    fi
    write_pending_metadata "$reason" "$patch_reason" "$first_seen_at" "$now" "$retry_count" "$detected_version"
}

is_watcher_running() {
    if [ ! -f "$WATCHER_PID_FILE" ]; then
        return 1
    fi
    local saved_pid saved_ts
    read -r saved_pid saved_ts < "$WATCHER_PID_FILE" 2>/dev/null || return 1
    if [ -z "$saved_pid" ] || [ -z "$saved_ts" ]; then
        return 1
    fi
    if ! kill -0 "$saved_pid" 2>/dev/null; then
        return 1
    fi
    # Guard against PID reuse: check process start time
    local proc_start
    proc_start=$(ps -p "$saved_pid" -o lstart= 2>/dev/null) || return 1
    local proc_epoch
    proc_epoch=$(date -j -f "%a %b %d %T %Y" "$proc_start" "+%s" 2>/dev/null) || return 1
    # Allow 2s tolerance for start time rounding
    local diff=$(( proc_epoch - saved_ts ))
    if [ "$diff" -lt -2 ] || [ "$diff" -gt 2 ]; then
        return 1
    fi
    return 0
}

kill_watcher() {
    if is_watcher_running; then
        local watcher_pid
        read -r watcher_pid _ < "$WATCHER_PID_FILE" 2>/dev/null || true
        if [ -n "$watcher_pid" ]; then
            kill "$watcher_pid" 2>/dev/null || true
            log "Killed watcher process (PID $watcher_pid)."
        fi
    fi
    rm -f "$WATCHER_PID_FILE"
}

remove_pending() {
    rm -f "$PENDING_FILE"
}

perform_patch_and_verify() {
    local patch_reason="$1"
    local chrome_ver
    chrome_ver=$(get_chrome_version_or_unknown)

    if ! acquire_active_lock; then
        upsert_pending_record "active_lock_busy" "$patch_reason"
        write_last_result "blocked" "active_lock_busy" "$chrome_ver" "another run in progress"
        return 0
    fi
    arm_active_lock_cleanup

    if ! run_core_install || ! patch_variations_seed_country; then
        upsert_pending_record "patch_failed" "$patch_reason"
        write_last_result "patch_failed" "$patch_reason" "$chrome_ver" "Run $INSTALL_DIR/patch.sh manual"
        disarm_active_lock_cleanup
        release_active_lock
        return 1
    fi

    local verify_result
    verify_result=$(detect_patch_state)
    local verify_state="${verify_result%%|*}"
    local verify_reason="${verify_result#*|}"

    if [ "$verify_state" != "healthy" ]; then
        upsert_pending_record "verify_failed" "$verify_reason"
        write_last_result "verify_failed" "$verify_reason" "$chrome_ver" "Run $INSTALL_DIR/patch.sh manual"
        disarm_active_lock_cleanup
        release_active_lock
        return 1
    fi

    local installed_chrome_ver
    installed_chrome_ver=$(get_chrome_version_or_unknown)
    if [ "$installed_chrome_ver" != "unknown" ]; then
        save_patched_version "$installed_chrome_ver"
    fi
    remove_pending
    write_last_result "healthy" "$verify_reason" "$installed_chrome_ver" ""

    disarm_active_lock_cleanup
    release_active_lock
    return 0
}

reconcile_patch_state() {
    local trigger="$1"
    local patch_state patch_reason
    IFS='|' read -r patch_state patch_reason <<< "$(detect_patch_state)"

    local chrome_ver
    chrome_ver=$(get_chrome_version_or_unknown)
    NEEDS_PATCH_CHROME_VERSION="$chrome_ver"

    case "$patch_state" in
        healthy)
            if [ "$chrome_ver" != "unknown" ]; then
                save_patched_version "$chrome_ver"
            fi
            remove_pending
            write_last_result "healthy" "$patch_reason" "$chrome_ver" ""
            return 0
            ;;
        unknown)
            if [ "$trigger" = "manual" ]; then
                perform_patch_and_verify "$patch_reason"
                return $?
            fi
            if [ "$trigger" = "retry" ] && [ -f "$PENDING_FILE" ]; then
                local pending_patch_reason
                pending_patch_reason=$(get_pending_patch_reason)
                perform_patch_and_verify "$pending_patch_reason"
                return $?
            fi
            write_last_result "detect_error" "$patch_reason" "$chrome_ver" "Run $INSTALL_DIR/patch.sh manual"
            return 1
            ;;
        drifted)
            if is_chrome_running; then
                upsert_pending_record "blocked" "$patch_reason"
                write_last_result "blocked" "$patch_reason" "$chrome_ver" "Will auto-fix after Chrome closes"
                spawn_watcher
                return 0
            fi
            perform_patch_and_verify "$patch_reason"
            return $?
            ;;
        *)
            write_last_result "detect_error" "unknown_patch_state:$patch_state" "$chrome_ver" "Run $INSTALL_DIR/patch.sh manual"
            return 1
            ;;
    esac
}

ensure_plists_current() {
    # Only refresh if agents are currently installed
    if [ ! -f "$LAUNCH_AGENTS_DIR/$RETRY_PLIST" ]; then
        return 0
    fi
    local installed_version
    installed_version=$(cat "$INSTALL_DIR/plist-version" 2>/dev/null || echo "0")
    if [ "$installed_version" = "$PLIST_VERSION" ]; then
        return 0
    fi
    # Prevent reentry: RunAtLoad/PathState agents fire immediately on load
    # and would re-enter this function before plist-version is written.
    if [ -f "$INSTALL_DIR/plist-refreshing" ]; then
        local marker_ts now
        marker_ts=$(cat "$INSTALL_DIR/plist-refreshing" 2>/dev/null || echo "0")
        now=$(date +%s)
        if [ $(( now - marker_ts )) -lt 120 ]; then
            return 0
        fi
        rm -f "$INSTALL_DIR/plist-refreshing"
    fi
    log "LaunchAgent plists outdated (v${installed_version} -> v${PLIST_VERSION}), refreshing..."
    date +%s > "$INSTALL_DIR/plist-refreshing"
    # Best-effort: never block the main patch/retry flow on plist refresh.
    # Trap SIGTERM so we survive launchd's process-group cleanup during
    # agent reload. Errors are logged but do not abort run/retry.
    trap '' TERM
    cmd_enable > /dev/null 2>&1 || log "Warning: plist refresh failed, will retry next cycle."
    trap - TERM
    rm -f "$INSTALL_DIR/plist-refreshing"
}

cmd_enable() {
    mkdir -p "$LAUNCH_AGENTS_DIR"

    # Unload existing agents first (idempotent re-install)
    launchctl unload "$LAUNCH_AGENTS_DIR/$BOOT_PLIST" 2>/dev/null || true
    launchctl unload "$LAUNCH_AGENTS_DIR/$WATCHER_PLIST" 2>/dev/null || true
    launchctl unload "$LAUNCH_AGENTS_DIR/$RETRY_PLIST" 2>/dev/null || true
    launchctl unload "$LAUNCH_AGENTS_DIR/$FALLBACK_PLIST" 2>/dev/null || true

    cat > "$LAUNCH_AGENTS_DIR/$BOOT_PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>${BOOT_LABEL}</string>
	<key>ProgramArguments</key>
	<array>
		<string>${LAUNCH_EXECUTABLE}</string>
		<string>run</string>
	</array>
	<key>RunAtLoad</key>
	<true/>
	<key>AbandonProcessGroup</key>
	<true/>
	<key>StandardErrorPath</key>
	<string>${LOG_FILE}</string>
</dict>
</plist>
EOF

    cat > "$LAUNCH_AGENTS_DIR/$WATCHER_PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>${WATCHER_LABEL}</string>
	<key>ProgramArguments</key>
	<array>
		<string>${LAUNCH_EXECUTABLE}</string>
		<string>run</string>
	</array>
	<key>WatchPaths</key>
	<array>
		<string>/Applications/Google Chrome.app/Contents/Info.plist</string>
	</array>
	<key>AbandonProcessGroup</key>
	<true/>
	<key>StandardErrorPath</key>
	<string>${LOG_FILE}</string>
</dict>
</plist>
EOF

    cat > "$LAUNCH_AGENTS_DIR/$RETRY_PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>${RETRY_LABEL}</string>
	<key>ProgramArguments</key>
	<array>
		<string>${LAUNCH_EXECUTABLE}</string>
		<string>retry</string>
	</array>
	<key>KeepAlive</key>
	<dict>
		<key>PathState</key>
		<dict>
			<key>${PENDING_FILE}</key>
			<true/>
		</dict>
	</dict>
	<key>ThrottleInterval</key>
	<integer>1800</integer>
	<key>AbandonProcessGroup</key>
	<true/>
	<key>StandardErrorPath</key>
	<string>${LOG_FILE}</string>
</dict>
</plist>
EOF

    cat > "$LAUNCH_AGENTS_DIR/$FALLBACK_PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>${FALLBACK_LABEL}</string>
	<key>ProgramArguments</key>
	<array>
		<string>${LAUNCH_EXECUTABLE}</string>
		<string>run</string>
	</array>
	<key>StartInterval</key>
	<integer>1800</integer>
	<key>AbandonProcessGroup</key>
	<true/>
	<key>StandardErrorPath</key>
	<string>${LOG_FILE}</string>
</dict>
</plist>
EOF

    launchctl load "$LAUNCH_AGENTS_DIR/$BOOT_PLIST"
    launchctl load "$LAUNCH_AGENTS_DIR/$WATCHER_PLIST"
    launchctl load "$LAUNCH_AGENTS_DIR/$RETRY_PLIST"
    launchctl load "$LAUNCH_AGENTS_DIR/$FALLBACK_PLIST"

    # Write version stamp AFTER loading: if any load fails above,
    # the version stays old so ensure_plists_current retries next cycle.
    # Reentry from RunAtLoad/PathState is blocked by the plist-refreshing
    # marker in ensure_plists_current, not by this stamp.
    printf '%s' "$PLIST_VERSION" > "$INSTALL_DIR/plist-version"
    log "Enabled: boot/watcher/retry/fallback LaunchAgents loaded."
    echo "Done. Boot/Watcher/Retry/Fallback LaunchAgents are now enabled."
}

cmd_disable() {
    if [ -f "$LAUNCH_AGENTS_DIR/$BOOT_PLIST" ]; then
        launchctl unload "$LAUNCH_AGENTS_DIR/$BOOT_PLIST" 2>/dev/null || true
        rm -f "$LAUNCH_AGENTS_DIR/$BOOT_PLIST"
    fi

    if [ -f "$LAUNCH_AGENTS_DIR/$WATCHER_PLIST" ]; then
        launchctl unload "$LAUNCH_AGENTS_DIR/$WATCHER_PLIST" 2>/dev/null || true
        rm -f "$LAUNCH_AGENTS_DIR/$WATCHER_PLIST"
    fi

    if [ -f "$LAUNCH_AGENTS_DIR/$RETRY_PLIST" ]; then
        launchctl unload "$LAUNCH_AGENTS_DIR/$RETRY_PLIST" 2>/dev/null || true
        rm -f "$LAUNCH_AGENTS_DIR/$RETRY_PLIST"
    fi

    if [ -f "$LAUNCH_AGENTS_DIR/$FALLBACK_PLIST" ]; then
        launchctl unload "$LAUNCH_AGENTS_DIR/$FALLBACK_PLIST" 2>/dev/null || true
        rm -f "$LAUNCH_AGENTS_DIR/$FALLBACK_PLIST"
    fi

    kill_watcher
    log "Disabled: boot/watcher/retry/fallback LaunchAgents unloaded and removed."
    echo "Done. Boot/Watcher/Retry/Fallback LaunchAgents are now disabled."
}

cmd_status() {
    local chrome_ver
    chrome_ver=$(get_chrome_version_or_unknown)

    local patched_ver
    patched_ver=$(get_patched_version)
    if [ -z "$patched_ver" ]; then
        patched_ver="never"
    fi

    local detect_result
    detect_result=$(detect_patch_state)
    local detect_state="${detect_result%%|*}"

    local has_pending="0"
    if [ -f "$PENDING_FILE" ]; then
        has_pending="1"
    fi

    local chrome_running="0"
    if is_chrome_running; then
        chrome_running="1"
    fi

    local state_mapping
    state_mapping=$(resolve_state_mapping "$detect_state" "$has_pending")
    local current_state="${state_mapping#*|}"

    local pending_reason
    pending_reason=$(get_pending_field "reason")
    if [ -z "$pending_reason" ]; then
        pending_reason="none"
    fi

    local pending_patch_reason
    pending_patch_reason=$(get_pending_field "patch_reason")
    if [ -z "$pending_patch_reason" ]; then
        pending_patch_reason="none"
    fi

    local pending_age
    pending_age=$(calculate_pending_age)

    local pending_retry_count
    pending_retry_count=$(get_pending_retry_count)

    local last_attempt
    last_attempt=$(get_pending_field "last_attempt_at")
    if [ -z "$last_attempt" ]; then
        last_attempt=$(get_last_result_field "timestamp")
    fi
    if [ -z "$last_attempt" ]; then
        last_attempt="never"
    fi

    local fallback_agent_state="disabled"
    if [ -f "$LAUNCH_AGENTS_DIR/$FALLBACK_PLIST" ]; then
        fallback_agent_state="enabled"
    fi

    local watcher_state="not running"
    if is_watcher_running; then
        local watcher_pid
        read -r watcher_pid _ < "$WATCHER_PID_FILE" 2>/dev/null || true
        watcher_state="running (PID $watcher_pid)"
    fi

    echo "Tool version: $(get_tool_version)"
    echo "Chrome version: ${chrome_ver}"
    echo "Last healthy version: ${patched_ver}"
    echo "Current state: ${current_state}"
    echo "Pending reason: ${pending_reason}"
    echo "Pending patch reason: ${pending_patch_reason}"
    echo "Pending retry count: ${pending_retry_count}"
    echo "Pending age: ${pending_age}"
    echo "Last attempt: ${last_attempt}"
    echo "Chrome running: $( [ "$chrome_running" = "1" ] && echo yes || echo no )"
    echo "Fallback agent: ${fallback_agent_state} (30m interval)"
    echo "Watcher process: ${watcher_state}"
}

cmd_uninstall() {
    cmd_disable
    rm -rf "$ACTIVE_LOCK_DIR" 2>/dev/null || true
    rm -rf "$INSTALL_DIR"
    log "Uninstalled: all files removed."
    echo "Done. gemini-chrome-autoinstall has been completely removed."
}

check_self_update() {
    mkdir -p "$INSTALL_DIR"
    local check_file="$INSTALL_DIR/last-update-check"
    local now=$(date +%s)

    # 24h cooldown
    if [ -f "$check_file" ]; then
        local last=$(cat "$check_file")
        if [ $((now - last)) -lt 86400 ]; then
            return 0
        fi
    fi

    # Fetch remote version
    local remote_ver
    remote_ver=$(curl -fsSL --max-time 5 "$RAW_BASE/VERSION" 2>/dev/null) || {
        log "Self-update check failed: network error"
        return 0
    }
    remote_ver=$(echo "$remote_ver" | tr -d '\n')
    local local_ver=$(get_tool_version)

    # Update timestamp before download — intentional: if download fails,
    # we still wait 24h before retrying to avoid hammering the network.
    # Natural retry happens on the next day's trigger cycle.
    echo "$now" > "$check_file"

    [ "$remote_ver" = "$local_ver" ] && return 0

    # Download to temp, then move
    local tmp=$(mktemp -d)
    curl -fsSL --max-time 10 "$RAW_BASE/patch.sh" -o "$tmp/patch.sh" &&
    curl -fsSL --max-time 5  "$RAW_BASE/VERSION" -o "$tmp/VERSION" || {
        log "Self-update download failed"
        rm -rf "$tmp"
        return 0
    }
    chmod +x "$tmp/patch.sh"
    mv "$tmp/patch.sh" "$INSTALL_DIR/patch.sh"
    mv "$tmp/VERSION"  "$INSTALL_DIR/VERSION"
    rm -rf "$tmp"
    log "Self-updated from $local_ver to $remote_ver"
}

has_real_python3() {
    local py
    py=$(command -v python3 2>/dev/null) || return 1
    # On macOS without Xcode CLT, /usr/bin/python3 is a stub that opens an install dialog.
    if [ "$py" = "/usr/bin/python3" ] && ! xcode-select -p >/dev/null 2>&1; then
        return 1
    fi
    return 0
}

cmd_watcher() {
    local pid_file="$WATCHER_PID_FILE"
    if is_watcher_running; then
        log "Watcher: another instance already running, exiting."
        return 0
    fi

    local my_ts
    my_ts=$(date +%s)
    echo "$$ $my_ts" > "$pid_file"

    local wait_child_pid=""
    cleanup_watcher() {
        if [ -n "${wait_child_pid:-}" ]; then
            kill "$wait_child_pid" 2>/dev/null || true
            wait_child_pid=""
        fi
        rm -f "$pid_file"
    }
    trap 'cleanup_watcher' EXIT
    trap 'cleanup_watcher; exit 0' TERM INT

    log "Watcher started (PID=$$), waiting for Chrome to close..."

    while is_chrome_running; do
        if [ -z "${GEMINI_CHROME_RUNNING_FILE:-}" ] && [ -z "${GEMINI_CHROME_RUNNING:-}" ] && has_real_python3; then
            local chrome_pid
            chrome_pid=$(get_target_chrome_pids | head -n 1 || true)
            if [ -n "$chrome_pid" ]; then
                python3 - "$chrome_pid" <<'PY' >/dev/null 2>&1 &
import errno, select, sys
pid = int(sys.argv[1])
kq = select.kqueue()
try:
    ev = select.kevent(
        pid,
        filter=select.KQ_FILTER_PROC,
        flags=select.KQ_EV_ADD | select.KQ_EV_ONESHOT,
        fflags=select.KQ_NOTE_EXIT,
    )
    kq.control([ev], 1, None)
except OSError as exc:
    if exc.errno != errno.ESRCH:
        sys.exit(2)
finally:
    kq.close()
PY
                wait_child_pid=$!
                local py_rc=0
                wait "$wait_child_pid" 2>/dev/null || py_rc=$?
                wait_child_pid=""
                if [ "$py_rc" -eq 0 ]; then
                    # Allow Chrome brief time to finish flushing Local State before re-checking.
                    sleep 0.2 &
                    wait_child_pid=$!
                    wait "$wait_child_pid" 2>/dev/null || true
                    wait_child_pid=""
                    continue
                fi
            fi
        fi
        sleep 3 &
        wait_child_pid=$!
        wait "$wait_child_pid" 2>/dev/null || true
        wait_child_pid=""
    done

    log "Watcher: Chrome closed, triggering reconcile."
    rm -f "$pid_file"
    trap - EXIT TERM INT

    NEEDS_PATCH_CHROME_VERSION="$(get_chrome_version_or_unknown)"
    reconcile_patch_state "watcher" || true
}

spawn_watcher() {
    if is_watcher_running; then
        log "Watcher already running, skipping spawn."
        return 0
    fi
    "$0" watcher >> "$LOG_FILE" 2>&1 &
    disown
    log "Watcher spawned (PID=$!)."
}

cmd_run() {
    check_self_update
    ensure_plists_current
    log "Run triggered."
    reconcile_patch_state "run" || true

    return 0
}

cmd_retry() {
    if [ ! -f "$PENDING_FILE" ]; then
        return 0
    fi
    ensure_plists_current

    if is_chrome_running && is_watcher_running; then
        return 0
    fi

    log "Retry: pending install found."
    NEEDS_PATCH_CHROME_VERSION="$(get_chrome_version_or_unknown)"

    local pending_patch_reason
    pending_patch_reason=$(get_pending_patch_reason)

    if is_chrome_running; then
        upsert_pending_record "blocked" "$pending_patch_reason"
        write_last_result "blocked" "$pending_patch_reason" "${NEEDS_PATCH_CHROME_VERSION:-unknown}" "Will auto-fix after Chrome closes"
        spawn_watcher
        log "Retry: Chrome still running. Watcher spawned."
        return 0
    fi

    reconcile_patch_state "retry" || true
    return 0
}

active_lock_held_by_live_process() {
    if [ ! -d "$ACTIVE_LOCK_DIR" ]; then
        return 1
    fi
    local pid_file="$ACTIVE_LOCK_DIR/pid"
    if [ ! -f "$pid_file" ]; then
        return 0
    fi
    local old_pid
    old_pid=$(cat "$pid_file" 2>/dev/null || true)
    if [ -z "$old_pid" ]; then
        return 0
    fi
    kill -0 "$old_pid" 2>/dev/null
}

wait_for_active_lock() {
    # Manual must not reopen Chrome while another run still holds the lock:
    # that run may still be writing the variations seed, and Chrome would
    # load the old country into memory for the rest of the session.
    local timeout="${GEMINI_LOCK_WAIT_SECONDS:-180}"
    local waited=0
    while active_lock_held_by_live_process; do
        if [ -n "${GEMINI_LOCK_RELEASE_CMD:-}" ]; then
            local release_command="$GEMINI_LOCK_RELEASE_CMD"
            unset GEMINI_LOCK_RELEASE_CMD
            eval "$release_command"
        fi
        if ! active_lock_held_by_live_process; then
            return 0
        fi
        if [ "$waited" -ge "$timeout" ]; then
            return 1
        fi
        sleep 1
        waited=$(( waited + 1 ))
    done
    return 0
}

start_chrome() {
    if [ -n "${GEMINI_CHROME_START_LOG:-}" ]; then
        echo start >> "$GEMINI_CHROME_START_LOG"
        return 0
    fi
    open -a "Google Chrome"
}

cmd_manual() {
    log "Manual install triggered."
    local reopen_chrome=false

    if is_chrome_running; then
        local response
        if [ "${GEMINI_ASSUME_CHROME_CLOSE:-}" = "1" ]; then
            response="Y"
        else
            printf "Chrome is running. Close it to continue? (Y/N): "
            read -r response < /dev/tty
        fi
        if [ "$response" = "Y" ] || [ "$response" = "y" ]; then
            log "Closing Chrome (user confirmed)..."
            reopen_chrome=true
            # Tests set these so a manual run must not kill the real browser.
            if [ -n "${GEMINI_CHROME_RUNNING:-}" ] || [ -n "${GEMINI_CHROME_RUNNING_FILE:-}" ]; then
                GEMINI_CHROME_RUNNING=0
                if [ -n "${GEMINI_CHROME_RUNNING_FILE:-}" ]; then
                    printf '0' > "$GEMINI_CHROME_RUNNING_FILE"
                fi
            else
                # Stage 1: graceful AppleScript quit (like Cmd+Q)
                osascript -e 'quit app "Google Chrome"' 2>/dev/null || true
                local waited=0
                while is_chrome_running; do
                    if [ "$waited" -ge 30 ]; then
                        echo "Chrome did not exit in time. Please close it manually and retry."
                        return 1
                    fi
                    # Stage 2: SIGTERM after 10s
                    if [ "$waited" -eq 10 ]; then
                        log "Chrome still running after graceful quit, sending SIGTERM..."
                        killall "Google Chrome" 2>/dev/null || true
                    fi
                    # Stage 3: SIGKILL after 20s
                    if [ "$waited" -eq 20 ]; then
                        log "Chrome still running after SIGTERM, sending SIGKILL..."
                        killall -9 "Google Chrome" 2>/dev/null || true
                    fi
                    sleep 2
                    waited=$(( waited + 2 ))
                done
            fi
        else
            echo "Cancelled."
            return 0
        fi
    fi

    # Wait for filesystem to flush after Chrome exit. Simulated runs skip this.
    if [ -z "${GEMINI_CHROME_START_LOG:-}" ]; then
        sleep 2
    fi

    reconcile_patch_state "manual" || true

    if [ "$reopen_chrome" = true ]; then
        if [ -d "$ACTIVE_LOCK_DIR" ]; then
            log "Manual: waiting for the in-progress patch to finish before reopening Chrome."
            if ! wait_for_active_lock; then
                log "Manual: leaving Chrome closed because another patch is still running."
                return 0
            fi
        fi

        local state_line state
        state_line=$(detect_patch_state)
        state="${state_line%%|*}"
        if [ "$state" != "healthy" ] && ! is_chrome_running; then
            reconcile_patch_state "manual" || true
            state_line=$(detect_patch_state)
            state="${state_line%%|*}"
        fi
        if [ "$state" = "healthy" ]; then
            if [ -z "${GEMINI_CHROME_START_LOG:-}" ]; then
                sleep 2
            fi
            log "Reopening Chrome..."
            start_chrome
        else
            log "Manual: leaving Chrome closed because state is ${state}."
        fi
    fi

    return 0
}

# Main
case "${1:-help}" in
    enable)    cmd_enable ;;
    disable)   cmd_disable ;;
    uninstall) cmd_uninstall ;;
    status)    cmd_status ;;
    run)       cmd_run ;;
    retry)     cmd_retry ;;
    watcher)   cmd_watcher ;;
    manual)    cmd_manual ;;
    *)
        echo "Usage: $0 {enable|disable|uninstall|status|run|retry|watcher|manual}"
        echo ""
        echo "Commands:"
        echo "  enable      Install and load boot/watcher/retry/fallback LaunchAgents"
        echo "  disable     Unload and remove all LaunchAgents"
        echo "  uninstall   Disable and remove all installed files"
        echo "  status      Show current status"
        echo "  run         Reconcile local state (creates/updates pending if blocked)"
        echo "  retry       Retry pending reconcile (called by KeepAlive agent)"
        echo "  watcher     Watch for Chrome to close and patch immediately (internal)"
        echo "  manual      Re-install immediately after you close Chrome"
        exit 1
        ;;
esac
