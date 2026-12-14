# Apdatifier Pro — Noctalia Plugin (Hyprland / CachyOS)

**Apdatifier Pro** (`local/apdatifier-pro`) combines our full native Noctalia v5 port of **Apdatifier** with **Arch Audit** (`arch-audit`) in one unified, separate plugin — leaving `local/apdatifier` untouched as a safe backup.

## What's New in Apdatifier Pro

- **Integrated Arch Security Audit Tab**:
  - Accessible directly via the **Audit** button positioned **between Updates and News** in the panel's bottom tab bar (`Updates | Audit | News | Rules`).
  - The **advisory count appears ONLY on the Audit button** (`Audit (N)`), keeping your bar widget focused solely on pending system updates.
  - Full Arch Security Team triage view: severity filter (`Critical`, `High`, `Medium`, `Low`, `Unknown`), **With fix** filter toggle, CVE listing, installed vs fixed versions, one-click link to `security.archlinux.org`, **Copy `sudo pacman -Syu`**, and direct **Upgrade** launch in terminal.
  - Runs in its own isolated background service (`audit_service.luau`) with configurable interval, minimum severity notification threshold, ignored packages list, wake-from-sleep network protection, and automatic re-audit right after upgrades complete.
- **Complete Isolation**:
  - Separate plugin ID: `local/apdatifier-pro`
  - Separate config & cache: `~/.config/apdatifier-pro` & `~/.cache/apdatifier-pro`
  - Separate tmux session (`ApdatifierPro`) and upgrade tracker (`apdatifier-pro.*upgrade`).

## Install & Enable

Requires `pacman`, `fakeroot`, `curl`, and `arch-audit` (`sudo pacman -S arch-audit`).

1. Clone and run the installer (symlinks into `~/.local/share/noctalia/plugins/apdatifier-pro` and enables `local/apdatifier-pro`):
   ```bash
   gh repo clone gtwsingh/noctalia-apdatifier-pro ~/noctalia-apdatifier-pro
   cd ~/noctalia-apdatifier-pro
   ./install.sh
   ```
2. Add the bar widget `local/apdatifier-pro:apdatifier` in **Settings → Bar** (and disable the standalone `arch-audit` / `local/apdatifier` widgets whenever you're ready to switch over).
3. *(Optional)* Hyprland keybind:
   ```ini
   bind = $mainMod, U, exec, noctalia msg panel-toggle local/apdatifier-pro:panel
   ```

To pull future updates:
```bash
cd ~/noctalia-apdatifier-pro && git pull
```
