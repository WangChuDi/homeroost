#!/bin/bash
# Optional, session-only APNs relay. Only the scoped PF anchor is ours.
set -euo pipefail
export PATH=/usr/bin:/bin:/usr/sbin:/sbin
export LC_ALL=C
unset PERL5LIB PERL5OPT PERLLIB
umask 022
label=dev.anhpham.homeroost.apns
dir="/private/var/db/$label"
anchor=com.apple/homeroost-apns
job="system/$label"
source_dir="$(cd "$(dirname "$0")" && pwd)"

running() {
    launchctl print "$job" 2>/dev/null | grep -E '^[[:space:]]*state = running$' >/dev/null
}

status() {
    if running && [[ -f "$dir/ready" && -f "$dir/status" ]]; then
        cat "$dir/status"
    elif [[ -d "$dir" ]]; then
        echo "APNs keepalive inactive or starting. Stop to clean up."
    else
        echo "APNs keepalive off"
    fi
}

clear_rules() {
    [[ -s "$dir/token" ]] || return 0
    local token
    token="$(cat "$dir/token")"
    [[ "$token" =~ ^[0-9]+$ ]] || return 1
    if [[ "$(cat "$dir/boot")" == "$(sysctl -n kern.bootsessionuuid)" ]]; then
        pfctl -q -a "$anchor" -f /dev/null || return 1
        pfctl -q -X "$token" || return 1
    fi
    rm -f "$dir/token"
}

finish_relay() {
    trap - EXIT
    # Keep PF enabled while existing redirected sockets send their FINs.
    # New connections can go direct as soon as the anchor is emptied.
    if [[ -s token ]]; then
        pfctl -q -a "$anchor" -f /dev/null || true
    fi
    kill "$relay" 2>/dev/null || true
    wait "$relay" 2>/dev/null || true
    sleep 0.5
    clear_rules
    rm -f ready
}

supervise() {
    cd "$dir"
    /usr/bin/perl ./apns-relay.pl "$1" &
    relay=$!
    trap 'exit 0' INT TERM HUP
    trap finish_relay EXIT
    for ((i=0; i<50; i++)); do
        [[ -f status ]] && break
        kill -0 "$relay"
        sleep 0.1
    done
    [[ -f status ]]
    # Match new root connections only. The unprivileged worker connects
    # directly. Keeping state also leaves pre-existing sessions alone.
    cat > rules <<'PF'
rdr pass on lo0 inet proto tcp from any to 17.0.0.0/8 port 5223 -> 127.0.0.1 port 15223
pass out quick on ! lo0 route-to lo0 inet proto tcp from any to 17.0.0.0/8 port 5223 user root flags S/SA keep state
PF
    pfctl -qn -a "$anchor" -f rules
    pfctl -sr 2>/dev/null | grep -F 'anchor "com.apple/*"' >/dev/null
    pfctl -sn 2>/dev/null | grep -F 'rdr-anchor "com.apple/*"' >/dev/null
    # An empty anchor can persist until earlier TCP states expire.
    if [[ -n "$(pfctl -a "$anchor" -sr 2>/dev/null || true)" ||
          -n "$(pfctl -a "$anchor" -sn 2>/dev/null || true)" ]]; then
        echo "PF anchor already in use" >&2
        exit 1
    fi
    umask 077
    sysctl -n kern.bootsessionuuid > boot
    pfctl -E 2>&1 | awk '/Token/ {print $NF}' > token
    grep -Eq '^[0-9]+$' token
    pfctl -q -a "$anchor" -f rules
    touch ready
    wait "$relay"
}

stop() {
    if launchctl print "$job" >/dev/null 2>&1; then
        # The job may already have disappeared between print and bootout.
        if ! launchctl bootout "$job" && launchctl print "$job" >/dev/null 2>&1; then
            echo "Could not unload the APNs relay. Retry Stop." >&2
            return 1
        fi
    fi
    [[ -d "$dir" ]] || return 0
    for ((i=0; i<80; i++)); do
        [[ ! -e "$dir/token" && ! -e "$dir/ready" ]] && break
        sleep 0.1
    done
    clear_rules
    rm -f "$dir"/{apns-relay.pl,keepalive.sh,job.plist,token,ready,rules,status,status.new,boot,error}
    rmdir "$dir"
}

start() {
    local idle="$1"
    if [[ ! "$idle" =~ ^([3-5][0-9]|60)$ ]]; then
        echo "Idle time must be 30 through 60 seconds." >&2
        exit 2
    fi
    if [[ -e /tmp/homeroost.disable || "${HOMEROOST_DISABLE:-}" == 1 ]]; then
        echo "HomeRoost kill switch is active." >&2
        exit 1
    fi
    if [[ -e "$dir" ]] || launchctl print "$job" >/dev/null 2>&1; then
        status
        echo "Stop the current session before starting another." >&2
        exit 1
    fi
    mkdir -m 755 "$dir"
    trap 'stop' EXIT
    install -m 644 "$source_dir/apns-relay.pl" "$source_dir/keepalive.sh" "$dir/"
    /usr/bin/perl -c "$dir/apns-relay.pl"
    touch "$dir/error"
    chmod 600 "$dir/error"
    cat > "$dir/job.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>Label</key><string>$label</string>
<key>ProgramArguments</key><array>
<string>/bin/bash</string><string>$dir/keepalive.sh</string>
<string>supervise</string><string>$idle</string>
</array>
<key>RunAtLoad</key><true/>
<key>StandardErrorPath</key><string>$dir/error</string>
</dict></plist>
PLIST
    plutil -lint "$dir/job.plist" >/dev/null
    launchctl bootstrap system "$dir/job.plist"
    for ((i=0; i<100; i++)); do
        if [[ -f "$dir/ready" ]] && running; then
            trap - EXIT
            status
            return
        fi
        sleep 0.1
    done
    cat "$dir/error" >&2
    echo "APNs keepalive failed to start." >&2
    exit 1
}

if [[ "${1:-}" == status ]]; then
    status
    exit 0
fi
[[ $EUID == 0 ]] || { echo "Use sudo to start or stop keepalive." >&2; exit 1; }
case "${1:-}" in
    start) start "${2:-45}" ;;
    stop) stop; status ;;
    supervise)
        [[ "$source_dir" == "$dir" && ! -e "$dir/token" ]] || exit 1
        supervise "$2" ;;
    *) echo "Usage: $0 start [30-60] | status | stop" >&2; exit 2 ;;
esac
