# Discord LAN Isolation (nftables)

English summary — the detailed German documentation is in [README.md](README.md).

**Goal:** Discord may use the internet and DNS, but must not reach the local
network. Everything else (browser, Steam, Syncthing, KDE Connect, terminal,
…) stays completely unaffected.

## How it works

- Discord runs in its own cgroup under `app.slice` — as a Flatpak
  (`app-flatpak-com.discordapp.Discord-<random>.scope`) or, on Plasma 6, as a
  native app started by KRun (`app-discord@<hash>.service` /
  `app-discord-<pid>.scope`).
- The cgroup ID used by the kernel is the kernfs inode of the scope directory
  (`stat -c %i`). Discord gets a **new ID on every start**, so static firewall
  rules are impossible.
- A small root daemon (`flatpak-lan-isolate.sh`, installed as a systemd
  service) polls the Discord scope/unit directories every 2 seconds and
  rewrites `/etc/nftables.conf` + loads it with `nft -f` — atomically, and
  only when something actually changed.
- The generated rules match on cgroup identity:
  `socket cgroupv2 level <depth> == <id>`. Per matched Discord cgroup they
  - **accept** DNS to the first nameserver from `/etc/resolv.conf`
    (e.g. the systemd-resolved stub `127.0.0.53`), and
  - **drop** LAN/reserved ranges: 10/8, 172.16/12, 192.168/16, 127/8,
    169.254/16, 224/4, 240/4 (v4) and ::1/128, fc00::/7, fe80::/10,
    ff00::/8 (v6).
- Because matching is identity-based (`== <id>`), other cgroups at the same
  depth can never match — only Discord is sandboxed.
- Everything relevant is detected at runtime (UID, slice depth, resolver,
  Flatpak vs. native install) — no hardcoded assumptions about the system.

## Installation (one-time, needs sudo)

```bash
sudo bash apply.sh     # checks prerequisites, installs helper + service, first sync
sudo bash test.sh      # verify: LAN=BLOCKED, Internet=OK, DNS=OK, host unaffected
```

## Requirements

- cgroup v2 (unified hierarchy), kernel ≥ ~5.13 with `socket cgroupv2`
  support in nftables, nftables ≥ 0.9, systemd user session.
- Discord installed as Flatpak **or** natively, started from the desktop
  session (application menu) so it lands in an `app.slice` scope. If it is
  started outside a systemd session there is no scope to match (fail-open).
- The helper owns `/etc/nftables.conf` — avoid other tools generating that
  file (e.g. firewalld).

## Revert

```bash
sudo systemctl disable --now flatpak-lan-isolate.service
sudo rm /usr/local/sbin/flatpak-lan-isolate.sh /etc/systemd/system/flatpak-lan-isolate.service
sudo nft -f /etc/nftables.conf.backup-apply-<timestamp>   # or: sudo nft flush ruleset
```