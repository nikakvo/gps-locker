#!/system/bin/sh
# GPS Locker - command line control (run as root)
#
#   su -c '/data/adb/modules/gps-locker/gpslocker.sh help'

MODDIR=${0%/*}
. "$MODDIR/common.sh"

usage() {
    cat <<EOF
GPS Locker

  start              Lock the GPS
  stop               Release the GPS
  toggle             Lock or release
  status             Live status as JSON
  agps               Refresh assistance data (XTRA orbits and time)
  reset              Cold start: delete assistance data, then refresh it
  fix                Re-apply permissions and exemptions
  check              Show whether location and notifications are really allowed
  permissions        Open the app's system settings page (HyperOS permissions)
  navapps            List the navigation apps exempt from background throttling
  navapps set "a b"  Replace that list (package names, space separated)
  bootlock on|off    Lock the GPS automatically after boot
EOF
}

# The return code only says that the system took the request
gps_command() {
    cmd location providers send-extra-command gps "$1" </dev/null
}

refresh_agps() {
    gps_command force_time_injection && gps_command force_psds_injection
}

case "$1" in
start)
    if start_lock; then
        echo "GPS lock is on"
        status_json | grep -q '"gps_on":false' && echo "Location is off, turn it on to get satellites"
        exit 0
    fi
    echo "GPS lock did not start: $START_ERR" >&2
    exit 1
    ;;
stop)
    stop_lock || { echo "GPS lock did not stop" >&2; exit 1; }
    echo "GPS lock is off"
    ;;
toggle)
    if is_running; then "$0" stop; else "$0" start; fi
    ;;
status)
    status_json
    ;;
info)
    # Settings and environment for the WebUI, as JSON
    load_config
    ver=$(sed -n 's/^version=//p' "$MODDIR/module.prop")
    pkgs=" $(pm list packages 2>/dev/null | sed 's/^package://' | tr '\n' ' ') "
    case "$pkgs" in *" $PKG "*) app=true ;; *) app=false ;; esac
    printf '{"version":"%s","access":"%s","boot_lock":%s,"app":%s,"nav":[' \
        "$ver" "$(check_access)" "${BOOT_LOCK:-0}" "$app"
    seen=" "
    first=1
    for a in $KNOWN_NAV_APPS $NAV_APPS; do
        case "$seen" in *" $a "*) continue ;; esac
        seen="$seen$a "
        case "$pkgs" in *" $a "*) inst=true ;; *) inst=false ;; esac
        case " $NAV_APPS " in *" $a "*) en=true ;; *) en=false ;; esac
        [ "$inst" = true ] || [ "$en" = true ] || continue
        [ $first = 1 ] || printf ','
        first=0
        printf '{"pkg":"%s","installed":%s,"enabled":%s}' "$a" "$inst" "$en"
    done
    printf ']}\n'
    ;;
agps)
    refresh_agps || { log "agps: refresh request failed"; echo "The system refused the request" >&2; exit 1; }
    log "agps: refresh requested"
    echo "Assistance data refresh requested"
    ;;
reset)
    gps_command delete_aiding_data || { log "reset: request failed"; echo "The system refused the request" >&2; exit 1; }
    sleep 1
    refresh_agps || { log "reset: refresh request failed"; echo "Reset requested, but the refresh was refused" >&2; exit 1; }
    log "reset: cold start requested"
    echo "Cold reset and refresh requested (next fix is a cold start)"
    ;;
fix)
    grant_all
    apply_nav_apps || { echo "The navigation app list was not applied, see $LOG" >&2; exit 1; }
    echo "access: $(check_access)"
    ;;
permissions)
    open_permissions || { echo "Could not open the settings page" >&2; exit 1; }
    echo "$PERMISSION_HINT"
    ;;
check)
    a=$(check_access)
    echo "access: $a"
    [ "$a" = "ok" ] || echo "fix: su -c '/data/adb/modules/gps-locker/gpslocker.sh permissions'"
    echo "installed: $(pm path "$PKG" 2>/dev/null | sed 's/package://')"
    echo "throttle whitelist: $(settings get global "$THROTTLE_KEY")"
    echo "locked in recents: $(recents_locked)"
    ;;
navapps)
    if [ "$2" = "set" ]; then
        set_nav_apps "$3" || exit $?
    fi
    load_config
    for app in $NAV_APPS; do
        if pm path "$app" >/dev/null 2>&1; then echo "$app installed"; else echo "$app not installed"; fi
    done
    ;;
bootlock)
    case "$2" in
        on) set_config BOOT_LOCK 1 || exit 1; echo "Boot lock on" ;;
        off) set_config BOOT_LOCK 0 || exit 1; echo "Boot lock off" ;;
        *) load_config; echo "Boot lock: $BOOT_LOCK" ;;
    esac
    ;;
*)
    usage
    ;;
esac
