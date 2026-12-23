#!/usr/bin/env bash
# apply.sh — installiert die Discord-LAN-Isolation. Einmalig als root:
#
#     sudo bash /home/dickj/Documents/Strata/Workspace/discord-sandbox/apply.sh
#
# Was passiert:
#   1. Pruefung: nft vorhanden + Kernel kann 'socket cgroupv2'
#   2. Helper + systemd-Unit installieren
#   3. Alte /etc/nftables.conf sichern (sie ist kaputt: blockiert app.slice
#      komplett -> wuerde Strata/Firefox/Steam/Syncthing/KDE-Connect kappen)
#   4. Ersten Sync: Config fuer die LAUFENDEN Discord-Scopes erzeugen + laden
#   5. flatpak-lan-isolate.service aktivieren + starten (uebernimmt die
#      Pflege bei Discord-Neustarts)
#
# nftables.service bleibt aktiviert — künftig laedt es damit die KORREKTE
# /etc/nftables.conf beim Booten (statt der kaputten app.slice-Blockade).

set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"

if [ "$(id -u)" -ne 0 ]; then
    echo "Bitte als root ausführen:  sudo bash $0" >&2
    exit 1
fi

echo "== 1/6: Voraussetzungen pruefen =="
command -v nft >/dev/null 2>&1 || { echo "FEHLER: nft nicht gefunden." >&2; exit 1; }
if ! printf 'table inet nft_cgroupv2_probe {\n  chain probe {\n    type filter hook output priority filter; policy accept;\n    socket cgroupv2 level 1 == 999 counter accept;\n  }\n}\n' | nft -c -f -; then
    echo "FEHLER: Kernel/nft unterstuetzt 'socket cgroupv2' nicht — abgebrochen, es wurde nichts geaendert." >&2
    exit 1
fi
echo "OK: $(nft --version | head -1), Kernel unterstuetzt socket cgroupv2."

echo "== 2/6: Helper + Service installieren =="
install -m 755 "$DIR/flatpak-lan-isolate.sh" /usr/local/sbin/flatpak-lan-isolate.sh
install -m 644 "$DIR/flatpak-lan-isolate.service" /etc/systemd/system/flatpak-lan-isolate.service

echo "== 3/6: Alte /etc/nftables.conf sichern =="
if [ -f /etc/nftables.conf ]; then
    BACKUP="/etc/nftables.conf.backup-apply-$(date +%F-%H%M%S)"
    cp -a /etc/nftables.conf "$BACKUP"
    echo "Backup: $BACKUP"
fi

echo "== 4/6: Ersten Sync ausfuehren (Config erzeugen + laden) =="
/usr/local/sbin/flatpak-lan-isolate.sh --once
if ! head -2 /etc/nftables.conf | grep -q "Generiert von flatpak-lan-isolate.sh"; then
    echo "FEHLER: /etc/nftables.conf wurde nicht vom Helper ueberschrieben — abgebrochen." >&2
    echo "Die alte (gesicherte) Config ist unangetastet. Ausgabe des Syncs oben prüfen." >&2
    exit 1
fi

echo "== 5/6: Service aktivieren + (neu) starten =="
systemctl daemon-reload
systemctl enable flatpak-lan-isolate.service
# WICHTIG: restart statt "enable --now" — laeuft der Helper schon (mit
# alter Code-Version), würde --now ihn NICHT neu starten, und die alte
# Instanzueberschriebe die Regeln gleich wieder mit ihren alten Mustern.
systemctl restart flatpak-lan-isolate.service
systemctl --no-pager --lines=0 status flatpak-lan-isolate.service || true

echo "== 6/6: nftables-Service-Zustand (Landmine entschärft) =="
echo "nftables.service: $(systemctl is-enabled nftables 2>/dev/null)/$(systemctl is-active nftables 2>/dev/null)"
echo "  (enabled ist korrekt — die Config auf der Platte ist jetzt die richtige)"

echo
echo "FERTIG. Teste mit:   bash $DIR/test.sh"