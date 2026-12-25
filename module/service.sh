#!/system/bin/sh
# GPS Locker - runs at every boot

MODDIR=${0%/*}
. "$MODDIR/common.sh"

until [ "$(getprop sys.boot_completed)" = "1" ]; do sleep 2; done
# give the package manager and HyperOS security center time to settle
sleep 10

ensure_config
log "boot: module start"

# Reinstall the companion app if it was removed
if ! is_installed; then
    if install_app "$MODDIR/GPSLocker.apk"; then
        log "boot: companion app reinstalled"
    else
        log "boot: companion app missing and reinstall failed"
        exit 0
    fi
fi

grant_all
apply_nav_apps
log "boot: permissions applied, access=$(check_access)"

# HyperOS may reapply its own restrictions a bit later, so grant once more
sleep 30
grant_all
log "boot: second pass, access=$(check_access)"

load_config
[ "$BOOT_LOCK" = "1" ] || exit 0

# No app can start before the first unlock, so wait for it
if ! user_unlocked; then
    log "boot: GPS lock waits for the first unlock"
    until user_unlocked; do sleep 5; done
    sleep 5
    # switched off, or locked by hand, in the meantime?
    load_config
    [ "$BOOT_LOCK" = "1" ] || { log "boot: lock after boot was switched off"; exit 0; }
fi

i=0
while [ $i -lt 6 ]; do
    if start_lock; then
        log "boot: GPS lock is on (BOOT_LOCK=1)"
        exit 0
    fi
    # a try before the first unlock says nothing
    user_unlocked && i=$((i + 1))
    sleep 10
done
log "boot: GPS lock did not start: $START_ERR"
