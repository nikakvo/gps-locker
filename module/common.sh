#!/system/bin/sh
# GPS Locker - shared helpers, sourced by the other scripts

PKG=io.github.nikakvo.gpslocker
SVC=$PKG/.LockService
TRAMPOLINE=$PKG/.ToggleActivity
DATA_DIR=/data/adb/gps-locker
CONFIG=$DATA_DIR/config.conf
LOG=$DATA_DIR/gps-locker.log
THROTTLE_KEY=location_background_throttle_package_whitelist
# The entries this module added to that list. Only these are ever removed.
THROTTLE_ADDED=$DATA_DIR/throttle_added
# v1.0.0 - v1.0.3 kept a copy of the whole list instead
THROTTLE_ORIG=$DATA_DIR/throttle_whitelist.orig
LOCKED_KEY=locked_apps
MILLET_KEY=MILLET_NO_RESTRICT_APP

# Default navigation apps exempted from Android's background location throttling
DEFAULT_NAV_APPS="net.osmand.plus net.osmand com.waze com.sygic.aura com.google.android.apps.maps"

# Navigation apps the WebUI offers when they are installed
KNOWN_NAV_APPS="net.osmand.plus net.osmand app.organicmaps app.comaps com.waze com.google.android.apps.maps com.sygic.aura com.here.app.maps com.generalmagic.magicearth menion.android.locus menion.android.locus.pro com.tomtom.gplay.navapp ru.yandex.yandexnavi com.huawei.maps.app"

log() {
    mkdir -p "$DATA_DIR" && chmod 700 "$DATA_DIR"
    echo "$(date '+%Y-%m-%d %H:%M:%S') $*" >> "$LOG"
    # keep the log small
    if [ "$(wc -l < "$LOG" 2>/dev/null)" -gt 500 ] 2>/dev/null; then
        tail -n 300 "$LOG" > "$LOG.tmp" && mv "$LOG.tmp" "$LOG"
    fi
}

ensure_config() {
    mkdir -p "$DATA_DIR" && chmod 700 "$DATA_DIR"
    if [ ! -f "$CONFIG" ]; then
        cat > "$CONFIG" <<EOF
# GPS Locker settings
# Lock the GPS automatically after boot (0/1)
BOOT_LOCK=0
# Navigation apps that keep getting GPS updates in the background (space separated)
NAV_APPS="$DEFAULT_NAV_APPS"
EOF
    fi
}

# The file is read, not sourced: a broken line in it cannot stop the scripts.
load_config() {
    ensure_config
    BOOT_LOCK=0
    [ "$(config_value BOOT_LOCK)" = "1" ] && BOOT_LOCK=1
    NAV_APPS="$DEFAULT_NAV_APPS"
    grep -q '^NAV_APPS=' "$CONFIG" && NAV_APPS=$(config_value NAV_APPS)
    return 0
}

config_value() {
    sed -n "s/^$1=//p" "$CONFIG" | tail -n 1 | sed 's/#.*//' | tr -cd 'A-Za-z0-9._ '
}

set_config() {
    # set_config KEY VALUE
    ensure_config
    if grep -q "^$1=" "$CONFIG"; then
        sed -i "s|^$1=.*|$1=$2|" "$CONFIG"
    else
        echo "$1=$2" >> "$CONFIG"
    fi
}

# has_word "a b c" b
has_word() {
    case " $1 " in *" $2 "*) return 0 ;; esac
    return 1
}

# get_setting <namespace> <key>: prints the value, nothing if the key is not set.
# Returns 1 when the value could not be read, so nobody mistakes a failed read
# for an empty list and overwrites what the user has there.
get_setting() {
    gs_v=$(settings get "$1" "$2" 2>/dev/null </dev/null) || return 1
    case "$gs_v" in
        null) return 0 ;;
        "") settings list "$1" 2>/dev/null </dev/null | grep -qx "$2="; return ;;
        "Failed transaction"*|"cmd: "*|*Exception*) return 1 ;;
    esac
    printf '%s\n' "$gs_v"
}

# put_setting <namespace> <key> <value>: writes it (empty: deletes the key) and
# reads it back. Returns 1 if the system did not take it.
put_setting() {
    if [ -n "$3" ]; then
        settings put "$1" "$2" "$3" >/dev/null 2>&1 </dev/null
    else
        settings delete "$1" "$2" >/dev/null 2>&1 </dev/null
    fi
    ps_v=$(get_setting "$1" "$2") && [ "$ps_v" = "$3" ]
}

is_xiaomi() {
    [ -n "$(getprop ro.miui.ui.version.name)$(getprop ro.mi.os.version.name)" ]
}

is_installed() {
    pm path "$PKG" >/dev/null 2>&1
}

# install_app <apk>: install or update the companion app as a normal app
install_app() {
    tmp=/data/local/tmp/gpslocker-install.apk
    cp "$1" "$tmp" && chmod 644 "$tmp" || return 1
    out=$(pm install -r -g "$tmp" 2>&1)
    rm -f "$tmp"
    case "$out" in *Success*) return 0 ;; *) log "install failed: $out"; return 1 ;; esac
}

# Opens the app's system settings page (HyperOS keeps its own permission state
# that only this screen can change)
open_permissions() {
    am start -a android.settings.APPLICATION_DETAILS_SETTINGS -d "package:$PKG" >/dev/null 2>&1
}

PERMISSION_HINT="Allow Location \"All the time\" and Notifications, then come back."

# Runtime permissions, app ops, battery and HyperOS exemptions.
# Safe to run any number of times.
grant_all() {
    for p in ACCESS_FINE_LOCATION ACCESS_COARSE_LOCATION ACCESS_BACKGROUND_LOCATION POST_NOTIFICATIONS; do
        pm grant "$PKG" "android.permission.$p" 2>/dev/null
    done
    for op in COARSE_LOCATION FINE_LOCATION POST_NOTIFICATION RUN_IN_BACKGROUND RUN_ANY_IN_BACKGROUND; do
        appops set "$PKG" "$op" allow 2>/dev/null
    done
    # HyperOS keeps UID-level modes too; the UID mode wins over the package mode
    for op in COARSE_LOCATION FINE_LOCATION POST_NOTIFICATION; do
        appops set --uid "$PKG" "$op" allow 2>/dev/null
    done
    # MIUI autostart
    appops set "$PKG" 10008 allow 2>/dev/null

    dumpsys deviceidle whitelist +"$PKG" >/dev/null 2>&1

    # HyperOS / MIUI: lock the app like "lock in recents", so "Clear all" leaves it alone
    lock_in_recents

    # Xiaomi Millet: never freeze the app in the background
    add_to_millet
}

# After an update HyperOS puts its own permission set over ours, a few seconds
# after pm install is done. So keep looking for 10 s and grant again.
# Returns 1 if the app is still blocked in the end.
settle_access() {
    if is_xiaomi; then
        sa_i=0
        while [ $sa_i -lt 10 ]; do
            sleep 1
            [ "$(check_access)" = "ok" ] || grant_all
            sa_i=$((sa_i + 1))
        done
    fi
    # battery and autostart too, they can be put back without a sign in check_access
    grant_all
    sleep 1
    [ "$(check_access)" = "ok" ]
}

location_blocked() {
    case "$(check_access)" in *FINE_LOCATION*) return 0 ;; esac
    return 1
}

add_to_millet() {
    cur=$(get_setting system "$MILLET_KEY") || { log "$MILLET_KEY could not be read, left alone"; return 1; }
    case "$cur" in
        *"$PKG"*) return 0 ;;
        "") is_xiaomi || return 0; new=$PKG ;;
        *) new="$cur, $PKG" ;;
    esac
    put_setting system "$MILLET_KEY" "$new" || { log "$MILLET_KEY was not changed by the system"; return 1; }
}

remove_from_millet() {
    cur=$(get_setting system "$MILLET_KEY") || return 1
    case "$cur" in *"$PKG"*) ;; *) return 0 ;; esac
    new=$(printf '%s\n' "$cur" | sed "s/, *$PKG//; s/$PKG, *//; s/$PKG//")
    put_setting system "$MILLET_KEY" "$new"
}

# HyperOS / MIUI keep the apps locked in recents in "settings system locked_apps":
#   [{"u":0,"pkgs":["com.termux"]},{"u":-100,"pkgs":[...]}]
# ProcessManager reads the list at boot; "Clear all" (OneKeyClean) skips those apps.
lock_in_recents() {
    cur=$(get_setting system "$LOCKED_KEY") || { log "$LOCKED_KEY could not be read, left alone"; return 1; }
    case "$cur" in
        *"\"$PKG\""*) return 0 ;;
        "") is_xiaomi || return 0; new="[{\"u\":0,\"pkgs\":[\"$PKG\"]}]" ;;
        "[]") new="[{\"u\":0,\"pkgs\":[\"$PKG\"]}]" ;;
        *'{"u":0,"pkgs":[]}'*) new=$(printf '%s\n' "$cur" | sed "s|{\"u\":0,\"pkgs\":\\[\\]}|{\"u\":0,\"pkgs\":[\"$PKG\"]}|") ;;
        *'{"u":0,"pkgs":['*) new=$(printf '%s\n' "$cur" | sed "s|{\"u\":0,\"pkgs\":\\[|{\"u\":0,\"pkgs\":[\"$PKG\",|") ;;
        *'"u":0,'*|*'"u":0}'*) new= ;;
        "[{"*"}]") new=$(printf '%s\n' "$cur" | sed "s|^\\[|[{\"u\":0,\"pkgs\":[\"$PKG\"]},|") ;;
        *) new= ;;
    esac
    [ -n "$new" ] || { log "$LOCKED_KEY has an unknown format, left alone"; return 1; }
    put_setting system "$LOCKED_KEY" "$new" || { log "$LOCKED_KEY was not changed by the system"; return 1; }
}

unlock_in_recents() {
    cur=$(get_setting system "$LOCKED_KEY") || return 1
    case "$cur" in *"\"$PKG\""*) ;; *) return 0 ;; esac
    new=$(printf '%s\n' "$cur" | sed "s|\"$PKG\",||; s|,\"$PKG\"||; s|\"$PKG\"||")
    put_setting system "$LOCKED_KEY" "$new"
}

# Is the app in ProcessManager's live locked list (survives "Clear all")?
# Prints yes, no, or n/a when the ROM has no such list.
recents_locked() {
    lo=$(dumpsys ProcessManager 2>/dev/null | sed -n '/^LO:/,/^[A-Z]/p')
    if [ -z "$lo" ]; then echo n/a
    elif echo "$lo" | grep -q "^ *$PKG\$"; then echo yes
    else echo no
    fi
}

# Reports which permissions are really effective: "ok" or a list of problems
check_access() {
    problems=""
    for op in FINE_LOCATION POST_NOTIFICATION; do
        m="$(appops get --uid "$PKG" "$op" 2>/dev/null) $(appops get "$PKG" "$op" 2>/dev/null)"
        case "$m" in
            *ignore*|*deny*|*errored*) problems="$problems $op" ;;
        esac
    done
    [ -z "$problems" ] && echo ok || echo "blocked:$problems"
}

# load_added "<list now, space separated>": sets ADDED, the entries that are ours.
# Without our own record (first run, or an update from v1.0.0 - v1.0.3) it is
# worked out once from the list. The copy those versions saved can hold their
# own entries, so it does not say what is ours when it names a navigation app.
load_added() {
    if [ -f "$THROTTLE_ADDED" ]; then
        # left by a step back to an older version
        rm -f "$THROTTLE_ORIG"
        ADDED=$(tr '\n' ' ' < "$THROTTLE_ADDED" | tr -cd 'A-Za-z0-9._ ')
        return 0
    fi
    la_ours="$NAV_APPS"
    la_orig=""
    if [ -f "$THROTTLE_ORIG" ]; then
        la_ours="$NAV_APPS $KNOWN_NAV_APPS"
        la_orig=$(tr ',\n' '  ' < "$THROTTLE_ORIG")
    fi
    ADDED=""
    for app in $1; do
        has_word "$la_ours" "$app" || continue
        has_word "$la_orig" "$app" && ! has_word "$KNOWN_NAV_APPS" "$app" && continue
        ADDED="${ADDED:+$ADDED }$app"
    done
    save_added "$ADDED" && rm -f "$THROTTLE_ORIG"
}

save_added() {
    mkdir -p "$DATA_DIR" && printf '%s\n' "$1" > "$THROTTLE_ADDED"
}

# sync_throttle "<apps that should be in the list>": adds what is missing and
# removes what we added and nobody wants any more. Entries of others stay.
sync_throttle() {
    cur=$(get_setting global "$THROTTLE_KEY") || { log "throttle list could not be read, left alone"; return 1; }
    cur_w=$(printf '%s\n' "$cur" | tr ',' ' ')
    load_added "$cur_w"

    list=""
    changed=0
    for app in $cur_w; do
        if has_word "$ADDED" "$app" && ! has_word "$1" "$app"; then changed=1; continue; fi
        list="${list:+$list,}$app"
    done
    keep=""
    for app in $1; do
        if has_word "$cur_w" "$app"; then
            has_word "$ADDED" "$app" && keep="${keep:+$keep }$app"
        else
            list="${list:+$list,}$app"
            keep="${keep:+$keep }$app"
            changed=1
        fi
    done
    if [ $changed = 1 ]; then
        save_added "$ADDED $keep"
        put_setting global "$THROTTLE_KEY" "$list" || { log "throttle list was not changed by the system"; return 1; }
    fi
    save_added "$keep"
}

# Put the configured nav apps into Android's background throttle whitelist
apply_nav_apps() {
    load_config
    want=""
    for app in $NAV_APPS; do
        pm path "$app" >/dev/null 2>&1 </dev/null && want="${want:+$want }$app"
    done
    # none installed, or did the package manager not answer?
    if [ -z "$want" ] && [ -n "$NAV_APPS" ] && ! pm path android >/dev/null 2>&1 </dev/null; then
        log "package manager did not answer, navigation apps left alone"
        return 1
    fi
    sync_throttle "$want"
}

# set_nav_apps "a b": replaces the configured list. An app that is switched off
# leaves the throttle list, whoever put it there.
set_nav_apps() {
    case "$1" in *[!A-Za-z0-9._\ ]*) echo "Not changed: use package names separated by spaces" >&2; return 2 ;; esac
    load_config
    cur=$(get_setting global "$THROTTLE_KEY") || { echo "Not changed: the system list could not be read" >&2; return 1; }
    cur_w=$(printf '%s\n' "$cur" | tr ',' ' ')
    load_added "$cur_w"
    for app in $NAV_APPS; do
        has_word "$1" "$app" && continue
        has_word "$cur_w" "$app" && ! has_word "$ADDED" "$app" && ADDED="${ADDED:+$ADDED }$app"
    done
    save_added "$ADDED" || return 1
    # shellcheck disable=SC2086,SC2116 # one space between the names
    set_config NAV_APPS "\"$(echo $1)\"" || return 1
    apply_nav_apps || { echo "Saved, but the system list was not changed" >&2; return 1; }
}

restore_nav_apps() {
    load_config
    sync_throttle ""
}

status_json() {
    out=$(dumpsys activity service "$SVC" 2>/dev/null | grep -o '{.*}' | tail -n1)
    [ -n "$out" ] && echo "$out" || echo '{"running":false}'
}

is_running() {
    status_json | grep -q '"running":true'
}

# start_lock: starts the lock and waits until the app reports it.
# Returns 1 with the reason in START_ERR.
start_lock() {
    START_ERR=""
    if location_blocked; then
        grant_all
        sleep 1
        if location_blocked; then
            START_ERR="the system blocks location for the app, allow it in the app settings"
            return 1
        fi
    fi
    if ! is_running; then
        out=$(am start -n "$TRAMPOLINE" -a "$PKG.START" 2>&1 </dev/null)
        case "$out" in
            *Error*|*Exception*)
                START_ERR=$(printf '%s\n' "$out" | grep -E -m1 'Error|Exception' | cut -c1-200)
                return 1
                ;;
        esac
        wait_running 0 && return 0
        START_ERR="the app did not start the lock, access: $(check_access)"
        return 1
    fi
}

stop_lock() {
    is_running || return 0
    am start -n "$TRAMPOLINE" -a "$PKG.STOP" >/dev/null 2>&1 </dev/null
    wait_running 1
}

# wait_running <0|1>: up to 6 s for is_running to return that code
wait_running() {
    wr_i=0
    while [ $wr_i -lt 12 ]; do
        is_running; [ $? = "$1" ] && return 0
        sleep 0.5
        wr_i=$((wr_i + 1))
    done
    return 1
}

# Before the first unlock after a boot no app can be started
user_unlocked() {
    case "$(dumpsys user 2>/dev/null | grep -m1 -oE 'State: [A-Z_]+')" in
        ""|*RUNNING_UNLOCKED) return 0 ;;
    esac
    return 1
}
