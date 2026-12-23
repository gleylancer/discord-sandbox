#!/usr/bin/env bash
# test.sh — verifies the Discord LAN isolation.
#
#     bash test.sh          # checks without root (partial)
#     sudo bash test.sh     # additionally checks the active ruleset
#
# The "sandbox probe" starts a throwaway shell in the Discord Flatpak.
# Expected result: LAN=BLOCKED, Internet=OK, DNS=OK.

set -u

APP_ID="com.discordapp.Discord"
# Muss zu PATTERNS in flatpak-lan-isolate.sh passen:
PATTERNS=(
    "app-flatpak-${APP_ID}-*.scope"
    "app-discord@*.service"
    "app-discord-*.scope"
)

# dynamisch: app.slice unter user@<UID>.service finden (UID-agnostisch)
APP_SLICE="$(find /sys/fs/cgroup -maxdepth 5 -type d -path '*/user@*.service/app.slice' 2>/dev/null | head -n1)"
[ -n "$APP_SLICE" ] || APP_SLICE="/sys/fs/cgroup/user.slice/user-1000.slice/user@1000.service/app.slice"

# dynamisch: Standard-Gateway als LAN-Testziel
ROUTER="$(ip route 2>/dev/null | awk '/^default/ { print $3; exit }')"
[ -n "$ROUTER" ] || ROUTER="192.168.0.1"

echo "== 1) Active Discord scopes/units (Cgroup-IDs) =="
found=0
for pat in "${PATTERNS[@]}"; do
    for d in $(find /sys/fs/cgroup -maxdepth 8 -type d -name "$pat" 2>/dev/null); do
        [ -d "$d" ] || continue
        found=1
        echo "  ID $(stat -c %i "$d")  $(basename "$d")"
    done
done
[ "$found" = 1 ] || echo "  (none — start Discord first)"

echo
echo "== 2) Active ruleset =="
if [ "$(id -u)" -eq 0 ]; then
    nft list ruleset
    echo
    echo "-- Safety check: no other app's Cgroup-ID may be in the ruleset --"
    rs="$(nft list ruleset 2>/dev/null)"
    bad=0
    for d in "$APP_SLICE"/*/; do
        [ -d "$d" ] || continue
        name="$(basename "$d")"
        skip=0
        for pat in "${PATTERNS[@]}"; do
            case "$name" in $pat) skip=1; break ;; esac
        done
        [ "$skip" = 0 ] || continue                     # Discord selbst ist erlaubt
        ino="$(stat -c %i "$d" 2>/dev/null)" || continue
        if printf '%s\n' "$rs" | grep -qw "$ino"; then
            echo "  DANGER: $name (ID $ino) IS in the ruleset!"
            bad=1
        fi
    done
    [ "$bad" = 0 ] && echo "  OK: no non-Discord app cgroup is matched."
else
    echo "  (skipped — rerun with sudo to display)"
fi

echo
echo "== 3) Sandbox probe =="
echo "   Die Probe erzeugt einen WEGWERFenden Scope unter app.slice, dessen Name"
echo "   auf die Discord-Muster passt (app-discord-probe-*.scope) — der Helper"
echo "   muss ihn per Poll (~2 s) in die Regeln aufnehmen."
echo "   => LAN wird bis zu ~20 s wiederholt getestet."
echo "   Flatpak-Installation: die Probe laeuft INSIDE der Discord-Flatpak."
echo "   Native Installation:   die Probe laeuft in einem transienten Scope"
echo "   (systemd-run --user --scope --slice=app.slice)."
echo "   WICHTIG: die ProbeMUSS als normaler User laufen (user@1000-Slice)."
echo "   Laeuft das Skript mit sudo, wird die Probe automatisch per"
echo "   'sudo -u <User>' zurueck in die User-Sitzung geschockt."

PROBE_SCRIPT='
    own=$(grep -m1 "^0::" /proc/self/cgroup | cut -d: -f3)
    echo "   Eigener Scope: $own"
    blocked_at=""
    for i in $(seq 1 10); do
        lan=$(timeout 1 bash -c "exec 3<>/dev/tcp/__ROUTER__/80" 2>/dev/null && echo OPEN || echo BLOCKED)
        echo "   t+$((i*2))s  LAN(__ROUTER__:80): $lan"
        if [ "$lan" = "BLOCKED" ]; then blocked_at="$((i*2))s"; break; fi
        sleep 1
    done
    net=$(timeout 3 bash -c "exec 3<>/dev/tcp/1.1.1.1/443" 2>/dev/null && echo OK || echo FAIL)
    dns=$(getent hosts discord.com >/dev/null 2>&1 && echo OK || echo FAIL)
    echo "   Internet(1.1.1.1:443): $net   (expected: OK)"
    echo "   DNS(discord.com): $dns   (expected: OK)"
    if [ -n "$blocked_at" ]; then
        echo "   VERDICT: PASS — LAN is blocked (after ~$blocked_at)"
    else
        echo "   VERDICT: FAIL — LAN stayed reachable for ~20 s!"
    fi
'
PROBE_SCRIPT="${PROBE_SCRIPT//__ROUTER__/$ROUTER}"

probe_failed() { echo "   Probe could not start — laeuft Discord? (flatpak ODER nativ installiert?)"; }

# Fuehrt $1 (Kommando) als normalen Sitzungs-User aus, auch unter sudo.
run_as_session_user() {
    if [ "$(id -u)" -eq 0 ]; then
        if [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != "root" ]; then
            local UID_N; UID_N="$(id -u "$SUDO_USER")"
            sudo -u "$SUDO_USER" -H \
                "XDG_RUNTIME_DIR=/run/user/$UID_N" \
                "DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/$UID_N/bus" \
                "$@" 2>/dev/null && return 0 || return 1
        else
            echo "   (Sonderfall root ohne SUDO_USER: bitte einmal ohne sudo ausfuehren: bash test.sh)"
            return 1
        fi
    else
        "$@" 2>/dev/null
    fi
}

if flatpak info "$APP_ID" >/dev/null 2>&1; then
    # Discord als Flatpak installiert -> Probe INSIDE der Flatpak.
    run_as_session_user flatpak run --command=bash "$APP_ID" -c "$PROBE_SCRIPT" || probe_failed
else
    # Native Installation -> transienter Scope unter app.slice, dessen Name
    # auf das Discord-Muster passt; der Helper muss ihn aufnehmen.
    run_as_session_user systemd-run --user --scope --quiet \
        --slice=app.slice --unit="app-discord-probe-$$" \
        -- /bin/bash -c "$PROBE_SCRIPT" || probe_failed
fi

echo
echo "== 4) Host/LAN check (Strata & co. must NOT be affected) =="
code=$(curl -m 3 -s -o /dev/null -w '%{http_code}' "http://$ROUTER/" 2>/dev/null || echo "FAIL")
echo "   Host -> $ROUTER:80 HTTP: $code   (expected: anything other than FAIL)"
pgrep -af "Strata" >/dev/null && echo "   Strata process: running" || echo "   Strata process: not running (fine)"