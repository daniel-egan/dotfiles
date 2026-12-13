#!/usr/bin/env bash

set -uo pipefail

scan_targets=()
suspend_after=0
full_system=0
while (($#)); do
    case "$1" in
        -h|--help)
            cat <<'EOF'
Usage: clamav-scan.sh [--suspend-after] [--full-system | PATH ...]

Without options or paths, perform a quick scan of your home directory and
common temporary-file locations (/tmp, /var/tmp, and /dev/shm, when present).
Use --full-system to scan the root filesystem tree, excluding virtual
filesystems and common external/removable mount locations (/media, /mnt, and
/run, which includes /run/media on Fedora).

Shows estimated progress and ETA, saves a scan log under
${XDG_STATE_HOME:-$HOME/.local/state}/clamav/, and reports files associated
with compressed-data size-limit warnings at the end. Manual scans send a
desktop notification when finished, including scans run by systemd.

Options:
  --full-system    Scan the system-wide root tree instead of quick-scan locations.
  --suspend-after  Suspend the laptop after the scan completes successfully.
                   Automatic sleep is inhibited while a scan is running.
  -h, --help       Show this help and exit.

Examples:
  clamav-scan.sh
  clamav-scan.sh /home/dan/Downloads
  clamav-scan.sh --full-system
  clamav-scan.sh --suspend-after
EOF
            exit 0
            ;;
        --full-system)
            full_system=1
            shift
            ;;
        --suspend-after)
            suspend_after=1
            shift
            ;;
        --)
            shift
            scan_targets+=("$@")
            break
            ;;
        *)
            scan_targets+=("$1")
            shift
            ;;
    esac
done
set -- "${scan_targets[@]}"

if ((full_system)) && (($# > 0)); then
    printf 'Error: --full-system cannot be combined with explicit paths.\n' >&2
    exit 2
fi

if [[ ${CLAMAV_SCAN_INHIBITED:-0} != 1 ]]; then
    wrapper_args=()
    if ((full_system)); then
        wrapper_args+=(--full-system)
    fi
    if ((suspend_after)); then
        wrapper_args+=(--suspend-after)
    fi
    wrapper_args+=("$@")

    if command -v systemd-inhibit >/dev/null 2>&1; then
        if systemd-inhibit --what=sleep --mode=block --why="ClamAV scan in progress" \
            env CLAMAV_SCAN_INHIBITED=1 "$0" "${wrapper_args[@]}"; then
            scan_status=0
        else
            scan_status=$?
        fi
    else
        printf 'Warning: systemd-inhibit is unavailable; automatic sleep will not be blocked.\n' >&2
        if CLAMAV_SCAN_INHIBITED=1 "$0" "${wrapper_args[@]}"; then
            scan_status=0
        else
            scan_status=$?
        fi
    fi

    if ((suspend_after)) && ((scan_status == 0 || scan_status == 1)); then
        printf 'Scan finished; suspending the laptop now.\n'
        if ! systemctl suspend; then
            printf 'Error: scan finished, but system suspend failed.\n' >&2
            exit 2
        fi
    fi
    exit "$scan_status"
fi

if ! command -v clamscan >/dev/null 2>&1; then
    printf 'Error: clamscan is not installed.\n' >&2
    exit 2
fi

if ! command -v sudo >/dev/null 2>&1; then
    printf 'Error: sudo is required to scan protected files.\n' >&2
    exit 2
fi

quick_scan=0
if ((full_system)); then
    set -- /
elif (($# == 0)); then
    set -- "$HOME" /tmp /var/tmp /dev/shm
    quick_scan=1
fi

requested_targets=("$@")
scan_targets=()
for target in "${requested_targets[@]}"; do
    if [[ -e "$target" || -L "$target" ]]; then
        scan_targets+=("$target")
    elif ((full_system == 0)); then
        printf 'Skipping unavailable scan location: %s\n' "$target"
    fi
done
set -- "${scan_targets[@]}"
if (($# == 0)); then
    printf 'Error: none of the requested scan locations exist.\n' >&2
    exit 2
fi

if ! sudo -v; then
    printf 'Error: sudo authorization failed; nothing was scanned.\n' >&2
    exit 2
fi

umask 077
state_dir="${XDG_STATE_HOME:-"$HOME/.local/state"}/clamav"
if ! mkdir -p -- "$state_dir"; then
    printf 'Error: cannot create log directory: %s\n' "$state_dir" >&2
    exit 2
fi

log_file="$state_dir/scan-$(date +%Y%m%d-%H%M%S).log"
if [[ -n ${CLAMAV_SCAN_LOG_OWNER:-} ]]; then
    if ! chown -- "$CLAMAV_SCAN_LOG_OWNER" "$state_dir"; then
        printf 'Error: could not assign scan log directory to %s.\n' "$CLAMAV_SCAN_LOG_OWNER" >&2
        exit 2
    fi
fi
cleanup_log_owner() {
    if [[ -n ${CLAMAV_SCAN_LOG_OWNER:-} && -f ${log_file:-} ]]; then
        chown -- "$CLAMAV_SCAN_LOG_OWNER" "$log_file" ||
            printf 'Warning: could not assign scan log to %s: %s\n' "$CLAMAV_SCAN_LOG_OWNER" "$log_file" >&2
    fi
}
trap cleanup_log_owner EXIT
excluded_dirs=("$state_dir")
if ((full_system)); then
    excluded_dirs+=(/proc /sys /dev /run /var/run /var/lock /media /mnt)
fi
find_args=()
clamav_excludes=()
for excluded_dir in "${excluded_dirs[@]}"; do
    find_args+=(-path "$excluded_dir" -prune -o)
    escaped_dir=$(printf '%s' "$excluded_dir" | sed -E 's/[][\\.^$*+?{}|()]/\\&/g')
    clamav_excludes+=(--exclude-dir="^${escaped_dir}(/.*)?$")
done
scan_mode=quick
if ((full_system)); then
    scan_mode=full-system
elif ((quick_scan == 0)); then
    scan_mode=custom
fi
printf 'Starting ClamAV scan at %s\nTargets: %s\nScan mode: %s\nCounting files to estimate progress (unreadable paths are reported; total may be approximate)...\nLog: %s\n\n' \
    "$(date)" "$*" "$scan_mode" "$log_file" | tee "$log_file"

total_files=$(sudo find "$@" "${find_args[@]}" \( -type f -o -type l \) -printf '.\n' \
    2> >(tee -a "$log_file" >&2) | wc -l)

printf 'Found %s files. Starting scan...\n' "$total_files" | tee -a "$log_file"

scan_started=$(date +%s)
sudo clamscan --recursive --verbose "${clamav_excludes[@]}" -- "$@" 2>&1 |
    awk -v total="$total_files" -v logfile="$log_file" -v started="$scan_started" '
        BEGIN {
            last_update = started
            last_count = 0
        }

        function duration(seconds, days, hours, minutes) {
            days = int(seconds / 86400)
            seconds %= 86400
            hours = int(seconds / 3600)
            seconds %= 3600
            minutes = int(seconds / 60)
            seconds %= 60
            if (days) return sprintf("%dd %02d:%02d:%02d", days, hours, minutes, seconds)
            return sprintf("%02d:%02d:%02d", hours, minutes, seconds)
        }

        {
            print >> logfile
            fflush(logfile)

            if ($0 ~ /LibClamAV Warning:.*decompress file size exceeds limits/) {
                pending_limit_warning = 1
                limit_warning_count++
            }

            if ($0 ~ /: (OK|.* FOUND|Empty file|Symbolic link|Not supported[^:]*|Permission denied|Access denied|Can.t open|Can.t stat|Exceeds size limit|File size limit exceeded)/) {
                if (pending_limit_warning) {
                    path = substr($0, 1, index($0, ": ") - 1)
                    limit_files[++limit_file_count] = path
                    pending_limit_warning = 0
                }
                scanned++
                now = systime()
                if (scanned - last_count >= 100 || now - last_update >= 2 || scanned == total) {
                    elapsed = now - started
                    if (elapsed < 1) elapsed = 1
                    percent = total > 0 ? int(scanned * 100 / total) : 0
                    if (percent > 100) percent = 100
                    remaining = int(elapsed * (total - scanned) / scanned + 0.999999)
                    printf "\r[%3d%%] %d/%d files | elapsed %s | ETA %s", percent, scanned, total, duration(elapsed), duration(remaining)
                    fflush()
                    last_count = scanned
                    last_update = now
                }
                if ($0 ~ / FOUND$/) printf "\nDETECTION: %s\n", $0
                next
            }

            if ($0 !~ /^Scanning /) {
                if (scanned > 0) printf "\n"
                print
            }
        }
        END {
            if (scanned > 0) printf "\n"
            if (limit_warning_count > 0) {
                printf "Files with compressed-data size-limit warnings (%d warning(s)):\n", limit_warning_count
                print "Files with compressed-data size-limit warnings:" >> logfile
                for (i = 1; i <= limit_file_count; i++) {
                    printf "  %s\n", limit_files[i]
                    printf "  %s\n", limit_files[i] >> logfile
                }
                if (pending_limit_warning) {
                    print "  Could not associate the last warning with a file path."
                    print "  Could not associate the last warning with a file path." >> logfile
                }
            } else {
                print "No compressed-data size-limit warnings reported."
                print "No compressed-data size-limit warnings reported." >> logfile
            }
        }
    '
scan_status=${PIPESTATUS[0]}

case "$scan_status" in
    0)
        printf '\nScan completed: no detections reported.\n' | tee -a "$log_file"
        ;;
    1)
        printf '\nScan completed: one or more detections reported. Review the log; ClamAV did not quarantine or remove files.\n' \
            | tee -a "$log_file"
        ;;
    *)
        printf '\nScan did not complete successfully (clamscan exit status %s). Review the log for errors.\n' \
            "$scan_status" | tee -a "$log_file" >&2
        ;;
esac

if command -v notify-send >/dev/null 2>&1; then
    case "$scan_status" in
        0)
            notification_body="Scan completed with no detections. Log: $log_file"
            ;;
        1)
            notification_body="ClamAV reported detections. Review the scan log: $log_file"
            ;;
        *)
            notification_body="Scan failed with status $scan_status. Review the scan log: $log_file"
            ;;
    esac
    if ((EUID == 0)); then
        notify_user=${CLAMAV_SCAN_NOTIFY_USER:-}
        if [[ -z "$notify_user" && -n ${HOME:-} && "$HOME" != /root ]]; then
            notify_user=$(stat -c '%U' -- "$HOME")
        fi
        if [[ -n "$notify_user" ]]; then
            notify_uid=$(id -u "$notify_user") || notify_uid=
            if [[ -n "$notify_uid" ]] &&
                runuser -u "$notify_user" -- env \
                    XDG_RUNTIME_DIR="/run/user/$notify_uid" \
                    DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$notify_uid/bus" \
                    notify-send --app-name=ClamAV --urgency=normal \
                    "ClamAV scan finished" "$notification_body"; then
                :
            else
                printf 'Warning: desktop notification could not be sent to %s.\n' "$notify_user" >&2
            fi
        else
            printf 'Warning: no desktop user was found; no notification was sent.\n' >&2
        fi
    elif ! notify-send --app-name=ClamAV --urgency=normal "ClamAV scan finished" "$notification_body"; then
        printf 'Warning: desktop notification could not be sent.\n' >&2
    fi
else
    printf 'Warning: notify-send is unavailable; no desktop notification was sent.\n' >&2
fi

exit "$scan_status"
