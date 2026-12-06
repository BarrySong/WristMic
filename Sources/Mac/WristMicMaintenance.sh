#!/bin/sh
set -eu

app=/Applications/WristMicMac.app
driver=/Library/Audio/Plug-Ins/HAL/WristMicAudio.driver
service=system/com.apple.audio.coreaudiod

if [ "$(/usr/bin/id -u)" -ne 0 ]; then
    /usr/bin/printf '%s\n' "Administrator authorization is required." >&2
    exit 1
fi

matches_bundle() {
    path="$1"
    identifier="$2"
    if [ ! -e "$path" ] && [ ! -L "$path" ]; then
        return 0
    fi
    [ -d "$path" ] && [ ! -L "$path" ] &&
        [ "$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$path/Contents/Info.plist" 2>/dev/null)" = "$identifier" ]
}

reload_audio() {
    description="$(/bin/launchctl print "$service" 2>/dev/null)" || return 1
    pid="$(/usr/bin/printf '%s\n' "$description" | /usr/bin/awk '/^[[:space:]]+pid = [0-9]+$/ { print $3; exit }')"
    # launchd will load the updated driver when Core Audio starts.
    if [ -z "$pid" ]; then
        return 0
    fi
    if /bin/launchctl kill SIGTERM "$service" 2>/dev/null; then
        return 0
    fi
    # Some releases restrict launchctl signals to system jobs.
    [ "$(/bin/ps -p "$pid" -o comm=)" = "/usr/sbin/coreaudiod" ] &&
        /bin/kill -TERM "$pid"
}

case "${1:-}" in
    reload)
        reload_audio
        ;;
    uninstall)
        if ! matches_bundle "$app" com.wristmic.mac ||
           ! matches_bundle "$driver" com.wristmic.audio.driver; then
            /usr/bin/printf '%s\n' "An installed bundle did not match WristMic." >&2
            exit 1
        fi
        /bin/rm -rf -- "$driver" "$app"
        /usr/sbin/pkgutil --forget com.wristmic.mac.installer >/dev/null 2>&1 || true
        if reload_audio; then
            /usr/bin/printf '%s\n' "removed"
        else
            /usr/bin/printf '%s\n' "removed-audio-reload-pending"
        fi
        ;;
    *)
        /usr/bin/printf '%s\n' "Unknown maintenance action." >&2
        exit 2
        ;;
esac
