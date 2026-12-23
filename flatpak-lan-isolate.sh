#!/usr/bin/env bash
# flatpak-lan-isolate.sh — isoliert Discord (Flatpak) vom LAN via nftables.
#
# Wirkung:  Discord bekommt Internet + DNS, aber KEINEN LAN-Zugriff.
#           Strata, Firefox, Steam, Syncthing, KDE Connect, Konsole u.a.
#           bleiben UNBEEINTRACHTET.
#
# Mechanik: Gematcht wird auf die Cgroup-ID (= kernfs-Inode, liefert
#           `stat -c %i` auf das Scope-Verzeichnis) der Flatpak-Scopes von
#           Discord. Die IDs werden bei jedem Discord-Start neu vergeben
#           (zufaellige Instance-ID im Namen + neue Inode), daher ueberwacht
#           dieses Script die Scope-Verzeichnisse und schreibt die nft-Regeln
#           bei jeder Aenderung neu (atomar, nur bei echter Änderung).
#
# Warum NUR Discord: Die Match-Muster (siehe PATTERNS) schränken auf
#           Discord-Scopes/-Units ein (Flatpak- UND native Installation).
#           Die Regeln vergleichen Cgroup-IDENTitäten (== <id>), keine
#           Level-Bereiche — andere Cgroups (auch auf gleicher Tiefe,
#           z.B. Strata) koennen nie matchen, solange ihre IDs nicht in
#           der Liste stehen.
#
# Modi:     --once  einmal synchronisieren und beenden (fuer apply.sh)
#           (kein Argument)  Dauerlauf, Poll alle $INTERVAL Sekunden
#
# Aufruf:   als root (sudo). Via systemd: flatpak-lan-isolate.service

set -u
shopt -s nullglob

CG_ROOT="/sys/fs/cgroup"
APP_ID="com.discordapp.Discord"           # Flatpak-App-ID (falls Flatpak installiert)
# Match-Muster — mehrere erlaubt. Flatpak-Scopes UND native Units abdecken:
# xdg-desktop-portal startet Menu-Apps (nativ ODER Flatpak) als
# app-<slug>@<hash>.service unter app.slice; die Scope-Form
# app-<slug>-<pid>.scope tritt bei manchen Startern auf.
PATTERNS=(
    "app-flatpak-${APP_ID}-*.scope"       # Discord als Flatpak
    "app-discord@*.service"               # Discord nativ, ueber xdg-desktop-portal
    "app-discord-*.scope"                 # Discord nativ (Scope-Form / Testsonde)
)
CONF="/etc/nftables.conf"
STATE="/run/flatpak-lan-isolate.state"
INTERVAL=2

log() { echo "[$(date '+%F %T')] $*" >&2; }

if [ "$(id -u)" -ne 0 ]; then
    log "Fehler: als root ausfuehren (sudo)."
    exit 1
fi

# Erster Nameserver aus /etc/resolv.conf (z.B. 127.0.0.53 bei systemd-resolved
# oder eine LAN-IP bei dnsmasq/Router-DNS). Fallback: 127.0.0.53.
detect_resolver() {
    local ns
    ns="$(awk '/^nameserver/ { print $2; exit }' /etc/resolv.conf 2>/dev/null)"
    [ -n "$ns" ] || ns="127.0.0.53"
    printf '%s\n' "$ns"
}

# Liefert pro laufendem Discord-Scope/Unit eine Zeile "LEVEL:ID".
# LEVEL = absolute Cgroup-Tiefe des Verzeichnisses ab der Wurzel
# (z.B. user.slice/user-1000.slice/user@1000.service/app.slice/SCOPE = 5).
# dynamisch ermittelt — keine Annahme ueber UID oder Slice-Struktur.
current_ids() {
    local d rel lvl pat
    for pat in "${PATTERNS[@]}"; do
        while IFS= read -r d; do
            [ -n "$d" ] || continue
            rel="${d#"$CG_ROOT"/}"
            lvl="$(printf '%s' "$rel" | awk -F/ '{print NF}')"
            printf '%s:%s\n' "$lvl" "$(stat -c %i "$d" 2>/dev/null)"
        done < <(find "$CG_ROOT" -maxdepth 8 -type d -name "$pat" 2>/dev/null)
    done | sort -t: -k2 -n | uniq
}

# Liest "LEVEL:ID"-Zeilen von stdin, erzeugt das komplette nft-Ruleset.
# Benötigt $RESOLVER (siehe detect_resolver).
generate() {
    cat <<'HDR'
#!/usr/bin/nft -f
# Generiert von flatpak-lan-isolate.sh — manuelle Änderungen werden überschrieben.
# Zweck: Discord (Flatpak) darf Internet + DNS, aber kein LAN.
# Match auf Cgroup-ID (= kernfs-Inode des Scope-Verzeichnisses),
# daher werden ausschliesslich Discord-Prozesse erfasst.
# Restore:  nft -f /etc/nftables.conf   (oder: systemctl restart nftables)
destroy table inet filter

table inet filter {
  chain output {
    type filter hook output priority filter; policy accept;
HDR
    local entry lvl id
    while read -r entry; do
        [ -n "$entry" ] || continue
        lvl="${entry%%:*}"
        id="${entry#*:}"
        cat <<EOF
    # ${APP_ID}-Scope (Cgroup-Tiefe $lvl, ID $id)
    socket cgroupv2 level $lvl == $id ip daddr $RESOLVER udp dport 53 counter accept comment "discord dns udp"
    socket cgroupv2 level $lvl == $id ip daddr $RESOLVER tcp dport 53 counter accept comment "discord dns tcp"
    socket cgroupv2 level $lvl == $id ip daddr { 10.0.0.0/8, 127.0.0.0/8, 169.254.0.0/16, 172.16.0.0/12, 192.168.0.0/16, 224.0.0.0/4, 240.0.0.0/4 } counter drop comment "discord lan v4"
    socket cgroupv2 level $lvl == $id meta nfproto ipv6 ip6 daddr { ::1/128, fc00::/7, fe80::/10, ff00::/8 } counter drop comment "discord lan v6"
EOF
    done
    cat <<'FTR'
  }
}
FTR
}

# Ein Sync-Lauf: nur bei echter Änderung neu generieren + laden.
sync_once() {
    local ids_new ids_old
    ids_new="$(current_ids)"
    ids_old="$(cat "$STATE" 2>/dev/null || true)"

    # Ohne State-Datei (erster Lauf) IMMER syncen — auch wenn kein Discord
    # laeuft. Sonst bliebe z.B. eine alte/kaputte /etc/nftables.conf stehen.
    if [ -f "$STATE" ] && [ "$ids_new" = "$ids_old" ]; then
        return 0
    fi

    RESOLVER="$(detect_resolver)"

    local tmp
    tmp="$(mktemp /etc/.nftables-flatpak.XXXXXX)" || return 1

    printf '%s\n' "$ids_new" | generate > "$tmp"

    if ! nft -c -f "$tmp"; then
        log "FEHLER: generiertes Ruleset ist ungültig — alte Version bleibt aktiv."
        rm -f "$tmp"
        return 1
    fi

    chmod 644 "$tmp"
    # mv ist auf derselben FS atomar (rename)
    if ! mv "$tmp" "$CONF"; then
        log "FEHLER: kann $CONF nicht schreiben."
        rm -f "$tmp"
        return 1
    fi

    if nft -f "$CONF"; then
        printf '%s\n' "$ids_new" > "$STATE"
        if [ -n "$ids_new" ]; then
            log "Rules aktualisiert. ${APP_ID}-Scopes: $(printf '%s\n' "$ids_new" | cut -d: -f2 | tr '\n' ' ')"
        else
            log "Kein Discord-Scope aktiv — Rules sind leer (Alles erlaubt)."
        fi
    else
        log "FEHLER: 'nft -f' ist fehlgeschlagen — bisherige Regeln bleiben."
    fi
    return 0
}

case "${1:-}" in
    --once)
        sync_once
        ;;
    "")
        log "flatpak-lan-isolate: Dauerlauf gestartet (Poll alle ${INTERVAL}s)."
        while :; do
            sync_once || true
            sleep "$INTERVAL"
        done
        ;;
    *)
        echo "Usage: $0 [--once]" >&2
        exit 2
        ;;
esac