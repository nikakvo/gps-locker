#!/system/bin/sh
# GPS Locker - cleanup when the module is removed
#
# The root manager runs this early in the boot, before settings, pm and am
# exist, and removes the module folder right after. So the helpers are loaded
# first and the work is done in the background, once the system answers.

MODDIR=${0%/*}
. "$MODDIR/common.sh"

# The settings and package services cannot read files of /data/adb as stdin
exec </dev/null

services_ready() {
    [ "$(getprop sys.boot_completed)" = "1" ] || return 1
    get_setting global "$THROTTLE_KEY" >/dev/null || return 1
    pm list packages >/dev/null 2>&1
}

# Installed again while we were waiting? Then nothing may be cleaned.
installed_again() {
    [ -d /data/adb/modules_update/gps-locker ] && return 0
    [ -f /data/adb/modules/gps-locker/module.prop ] && [ ! -f /data/adb/modules/gps-locker/remove ]
}

# Safe to run more than once. FAILED names what is still there.
cleanup() {
    FAILED=""
    remove_from_millet || FAILED="$FAILED millet"
    unlock_in_recents || FAILED="$FAILED recents"
    restore_nav_apps || FAILED="$FAILED throttle"
    if is_installed; then
        am force-stop "$PKG" >/dev/null 2>&1
        dumpsys deviceidle whitelist -"$PKG" >/dev/null 2>&1
        pm uninstall "$PKG" >/dev/null 2>&1
        is_installed && FAILED="$FAILED app"
    fi
    [ -z "$FAILED" ]
}

(
    # The first boot after a system update can take many minutes
    i=0
    until services_ready; do
        [ $i -ge 1800 ] && { log "uninstall: the system never answered, nothing cleaned"; exit 1; }
        sleep 2
        i=$((i + 2))
    done

    i=0
    while [ $i -lt 5 ]; do
        installed_again && { log "uninstall: module installed again, cleanup skipped"; exit 0; }
        if cleanup; then
            # last, and only when everything above was read back
            rm -rf "$DATA_DIR"
            exit 0
        fi
        sleep 5
        i=$((i + 1))
    done
    log "uninstall: not cleaned:$FAILED"
) </dev/null >/dev/null 2>&1 &

exit 0
