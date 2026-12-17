# Arch Ultra — Noctalia Plugin (Arch / CachyOS)

**Arch Ultra** (`local/arch-ultra`) is an all-in-one update hub for [Noctalia Shell](https://github.com/noctalia-dev/noctalia-shell) on Arch Linux and CachyOS. It is a native Noctalia port of [**Apdatifier**](https://github.com/exequtic/apdatifier) by **exequtic**, extended with an Arch Security Team audit tab and a Limine Snapper Restore button.

## Features

- **Update notifier**: pacman, AUR (via your AUR helper), Flatpak and firmware (`fwupd`) updates, with a bar widget showing the pending count.
- **Upgrade in a terminal**: one-click upgrade in your terminal of choice, optionally inside a persistent `ArchUltra` tmux session, with pre/post-upgrade hooks.
- **Mirrorlist refresh**: optional refresh before upgrading (always ask, ask when older than N days, or force), using `cachyos-rate-mirrors` or the built-in Arch mirror ranker from Apdatifier.
- **Arch Security Audit**: an audit tab powered by [`arch-audit`](https://gitlab.com/ilpianista/arch-audit), with severity and "with fix" filters, CVE lists, installed vs fixed versions, and links to `security.archlinux.org`. It runs as its own background service.
- **Limine Snapper Restore**: the `LSR` button launches `limine-snapper-restore` to roll the system back to a snapshot.
- **News and rules**: an Arch news / RSS reader and a package rules manager.

The panel's tab row is `UPD | Audit | LSR | News | Rules`.

## Isolation

Arch Ultra keeps its own identity, so it can run alongside other Apdatifier ports without sharing state:

- Plugin ID: `local/arch-ultra` (bar widget `local/arch-ultra:arch-ultra`, panel `local/arch-ultra:panel`)
- Config and cache: `~/.config/arch-ultra` and `~/.cache/arch-ultra`
- Temporary sync database: `/tmp/checkup-db-arch-ultra`
- tmux session: `ArchUltra`

## Install & Enable

Requires `pacman`, `fakeroot`, `curl` and `arch-audit` (`sudo pacman -S arch-audit`). The LSR button needs `limine-snapper-restore` (from CachyOS's `limine-snapper-sync`).

1. Clone the repo and run the installer. It symlinks the repo into `~/.local/share/noctalia/plugins/arch-ultra` and enables `local/arch-ultra`:
   ```bash
   git clone https://github.com/gtwsingh/arch-ultra.git ~/arch-ultra
   cd ~/arch-ultra
   ./install.sh
   ```
2. Add the bar widget `local/arch-ultra:arch-ultra` in **Settings → Bar**.
3. *(Optional)* Hyprland keybind:
   ```ini
   bind = $mainMod, U, exec, noctalia msg panel-toggle local/arch-ultra:panel
   ```

To pull future updates:
```bash
cd ~/arch-ultra && git pull
```

## Credits & License

- [**Apdatifier**](https://github.com/exequtic/apdatifier) © 2023 exequtic, under the MIT License. Arch Ultra's update checking, upgrade, management and mirrorlist scripts derive from it.
- [`arch-audit`](https://gitlab.com/ilpianista/arch-audit) provides the security advisory data. It is a separate tool and is not bundled here.

Arch Ultra is distributed under the same MIT License. See [LICENSE.md](LICENSE.md).
