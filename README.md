# Discord — LAN-Isolation via nftables

**English summary:** see [README.en.md](README.en.md).

**Ziel:** Discord darf ins Internet + DNS, aber **nicht ins LAN**.
**Garantie:** Strata, Firefox, Steam, Syncthing, KDE Connect, Konsole u.a.
bleiben unberührt — gematcht wird ausschließlich auf die Cgroup-IDs
(kernfs-Inodes) der Discord-Scopes/Units (Flatpak:
`app-flatpak-com.discordapp.Discord-*.scope`; nativ:
`app-discord@*.service` / `app-discord-*.scope`).

## Installation (einmalig, braucht sudo)

```bash
sudo bash /home/dickj/Documents/Strata/Workspace/discord-sandbox/apply.sh
```

Danach Test:

```bash
sudo bash /home/dickj/Documents/Strata/Workspace/discord-sandbox/test.sh
```

## Wie es funktioniert

| Datei | Zweck |
|---|---|
| `flatpak-lan-isolate.sh` | Helper (läuft als systemd-Dienst): pollt alle 2 s die Discord-Scope-Verzeichnisse, liest deren Inode (`stat -c %i` = Cgroup-ID im kernelinternen Sinn) und schreibt `/etc/nftables.conf` + lädt sie — aber nur bei echter Änderung, atomar. |
| `flatpak-lan-isolate.service` | systemd-Unit für den Helper (startet beim Booten). |
| `apply.sh` | Installer: Voraussetzungs-Check, Backup der alten Config, erster Sync, Service aktivieren. |
| `test.sh` | Verifikation: Ruleset-Display, Sicherheitscheck (keine andere app-Cgroup darf in den Regeln stehen), Sandbox-Sonde (LAN/Internet/DNS), Host-LAN-Check. |
| `setup.sh`, `finalize.sh` | **Veralteter Versuch** (blockierte app.slice komplett → hätte Strata etc. aus dem LAN geworfen). Nicht mehr ausführen! `finalize.sh` hat die kaputte `/etc/nftables.conf` erzeugt; apply.sh ersetzt sie (mit Backup). |

## Portabilität (anderes System)

Alles Wesentliche wird **zur Laufzeit dynamisch ermittelt** — keine Annahmen
über UID, Slice-Tiefe oder DNS-Server:

- **Scopes/Units** werden per `find` unter `/sys/fs/cgroup` gesucht (Liste
  `PATTERNS` oben in `flatpak-lan-isolate.sh`), nicht über einen festen
  User-Pfad. Abgedeckt sind beide Installationsformen:
  - **Flatpak:** `app-flatpak-<APP_ID>-*.scope`
  - **Nativ (pacman/AUR):** Plasma-6-KRun startet Menu-Apps als transiente
    Units/Scopes unter `app.slice`: `app-discord@<hash>.service` und
    `app-discord-<pid>.scope` (verifiziert auf CachyOS/Plasma 6.8).
- **Cgroup-Level** = Tiefe des jeweiligen Verzeichnisses
  (wird pro Scope/Unit einzeln in die Regel geschrieben, meist 5).
- **DNS-Ziel** = erster Nameserver aus `/etc/resolv.conf`
  (funktioniert mit systemd-resolved, dnsmasq, Router-DNS …).
- **App** = Variable `APP_ID` + `PATTERNS` oben in `flatpak-lan-isolate.sh`
  (für eine andere App einfach anpassen).
- `test.sh` ermittelt app.slice und Standard-Gateway ebenfalls dynamisch;
  die Sandbox-Sonde nutzt bei nativer Installation einen transienten
  `app-discord-probe-*.scope` statt `flatpak run`.

Voraussetzungen auf dem Zielsystem (apply.sh prüft das und bricht ab,
wenn etwas fehlt):

1. **cgroup v2** (unified hierarchy; Standard bei allen aktuellen Distros).
2. **Kernel ≥ ~5.13** mit `socket cgroupv2`-Support in nftables
   (die Sonde in apply.sh testet das direkt und meldet Inkompatibilität sauber).
3. **nftables ≥ 0.9** (`destroy table`-Support).
4. **systemd** (User-Slices/Scopes). Discord als **Flatpak** (User-Installation)
   ODER **nativ** installiert — beides wird über `PATTERNS` abgedeckt. Ohne
   systemd-Session (z.B. reiner TTY-Start ohne Portal/KRun) gibt es keine
   `app-*`-Namen → dann greift die Isolierung nicht (fail-open).
5. Der Helper **besitzt `/etc/nftables.conf`** — passt auf, wenn auf dem
   Zielsystem woanders eine Firewall diese Datei generiert (Konflikt!).
6. Getestet auf dem Host-System; in Containern/VMs mit eigener
   Cgroup-Hierarchie kann sich die Tiefenlogik verschieben.

## Technische Details (verifiziert gegen Kernel-7.3.9-Quellen)

- `socket cgroupv2 level <Tiefe> == <id>` matcht die Cgroup-Identität des
  sendenden Sockets auf der Scope-Ebene selbst
  (`cgroup_ancestor()` → `ancestors[level]`, Tiefe ab Wurzel; die Tiefe wird
  pro Scope aus dem Pfad ermittelt, auf diesem System z.B. 5 unter
  `/user.slice/…/app.slice/`).
- Der Vergleich ist **identitätsbasiert** (`== <id>`), kein Level-Bereich:
  Andere Cgroups auf Level 5 (z.B. Strata, Firefox, Steam — alle liegen in
  `app.slice`) matchen nie, solange ihre IDs nicht in den Regeln stehen.
- `stat -c %i` auf ein cgroup-v2-Verzeichnis liefert exakt die vom Kernel
  verwendete Cgroup-ID (`kn->id` via `kernfs_id_ino()` bei 64-bit `ino_t`).
- Discord-Scopes/Units bekommen bei jedem Start eine **neue** ID
  (Flatpak: `app-flatpak-com.discordapp.Discord-<zufall>.scope`;
  nativ: `app-discord@<hash>.service` / `app-discord-<pid>.scope`)
  → statische Regeln unmöglich, daher der dynamische Helper.
- DNS: Accept auf den ersten Nameserver aus `/etc/resolv.conf`
  (hier `127.0.0.53`, systemd-resolved-Stub), vor der 127.0.0.0/8-Drop-Regel.
- Geblockte v4-Bereiche: 10/8, 172.16/12, 192.168/16, 127/8, 169.254/16,
  224/4, 240/4. v6: ::1/128, fc00::/7, fe80::/10, ff00::/8.

## Rückgängig machen

```bash
sudo systemctl disable --now flatpak-lan-isolate.service
sudo rm /usr/local/sbin/flatpak-lan-isolate.sh /etc/systemd/system/flatpak-lan-isolate.service
sudo nft -f /etc/nftables.conf.backup-apply-<timestamp>   # oder: sudo nft flush ruleset
```