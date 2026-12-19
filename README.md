# happ-only

Kernel-enforced per-app kill-switch for **Ubuntu / Debian** that confines selected desktop apps (Electron, AppImage, `.deb` packages) and CLI tools to the **Happ** tunnel — blocking all IPv4, IPv6, and DNS leaks when Happ disconnects or when other VPNs/interfaces are active.

## How It Works

```mermaid
flowchart TD
    A["Desktop Icon / URL Handler / Terminal"] --> B["happ-only / happ-only-electron"]
    B -->|"Sets HTTP_PROXY, HTTPS_PROXY, ALL_PROXY=socks5h://..."| C["/usr/local/libexec/happ-only-exec (setgid happ-only)"]
    C -->|"setregid(happ-only) + execvp"| D["Target App & All Child Processes"]
    D --> E{"nftables: table inet happ_only_killswitch\n(meta skgid == happ-only)"}
    E -->|"oifname happ-*"| F["ALLOW: Happ TUN"]
    E -->|"oifname lo, 127.0.0.53/54:53"| G["REJECT: Blocks ISP DNS Leak"]
    E -->|"oifname lo (Happ proxy, OAuth, IPC, MCP)"| H["ALLOW: Loopback"]
    E -->|"Wi-Fi, Ethernet, Tailscale, other VPNs"| I["REJECT: admin-prohibited"]
```

### Why `nftables` + `meta skgid` + `dpkg-divert`?

- **Dual-stack in one table**: Uses native `table inet happ_only_killswitch` so both IPv4 and IPv6 leaks are blocked with one ruleset (unlike maintaining separate `iptables` and `ip6tables` rules).
- **Safe with Docker, Tailscale, and UFW**: Never calls `nft flush ruleset`; operates in its own isolated table and only jumps for sockets owned by the `happ-only` group (socket-less kernel packets are untouched).
- **Reboot-proof**: Unlike `socket cgroupv2` rules (which bind to cgroup inodes), `meta skgid` matches persistently across reboots and app restarts.
- **Upgrade-proof & AppArmor-safe**: `dpkg-divert` wraps `.deb` launch paths (e.g., `/usr/bin/claude-desktop`) so wrappers survive `apt upgrade` while leaving `/usr/lib/...` binaries matching their AppArmor profiles.
- **No `sg`/`newgrp` dependency**: Ships a tiny ~20-line setgid C helper that preserves Wayland/X11/D-Bus environment variables and works immediately without logging out.
- **Electron-aware**: `happ-only-electron` pins Chromium proxy flags (`--proxy-server="socks5://..."` and `--proxy-bypass-list`), relies on Chromium's remote DNS over SOCKS5 plus the kernel `nftables` DNS block (avoiding `--host-resolver-rules`, which hardened Electron apps like Claude Desktop reject at startup), and automatically skips Chromium flags when `ELECTRON_RUN_AS_NODE` is set (so VS Code / Cursor CLI and extension hosts keep working).

---

## Prerequisites

- Ubuntu / Debian with `systemd` and `nftables`
- `gcc` (to compile the small setgid launcher)
- `dpkg-divert` (pre-installed on Debian/Ubuntu)
- `curl` (for `./scripts/verify.sh`)
- **Happ Proxy Client** configured with TUN mode enabled and local proxy ports (defaults: SOCKS5 `10808`, HTTP `10809`)

Install missing build tools if needed:

```bash
sudo apt update && sudo apt install -y nftables gcc curl
```

---

## Setup

```bash
git clone https://github.com/s-diaco/happ-only.git
cd happ-only
sudo ./scripts/install.sh
```

The installer:
1. Creates `/etc/happ-only.conf` with your settings.
2. Ensures the `happ-only` group exists and adds `$SUDO_USER` to it.
3. Renders `/etc/nftables.d/happ-only-killswitch.nft` and enables `happ-only-killswitch.service` at boot.
4. Compiles `/usr/local/libexec/happ-only-exec` (`root:happ-only`, mode `2755`).
5. Installs `happ-only` and `happ-only-electron` to `/usr/local/bin/`, and `happ-only-wrap` to `/usr/local/sbin/`.

### Optional Install Flags

```bash
sudo ./scripts/install.sh [options]

  --user <username>        User to add to the confined group (default: $SUDO_USER)
  --group <name>           Linux system group name (default: happ-only)
  --iface-pattern <glob>   nftables interface glob for Happ TUN (default: happ-*)
  --socks-port <port>      Happ local SOCKS5 port on 127.0.0.1 (default: 10808)
  --http-port <port>       Happ local HTTP port on 127.0.0.1 (default: 10809)
  --allow-local-dns        Allow 127.0.0.53/54 port 53 (disables strict DNS-leak block)
```

---

## Verify Installation

While **Happ is connected**, run:

```bash
./scripts/verify.sh
```

Optional flags:

```bash
./scripts/verify.sh --iface wlp2s0 --url https://api.anthropic.com/
```

It checks:
1. `happ-only-killswitch.service` is `active`
2. `happ-only id` uses the configured `happ-only` group
3. Happ HTTP proxy (`127.0.0.1:10809`) works
4. Happ TUN (`happ-*`) works directly without proxy env vars
5. Direct traffic on your physical interface (e.g., `wlp2s0` / `enp*`) is blocked immediately
6. Local stub DNS (`127.0.0.53`/`127.0.0.54` port `53`) is blocked (when strict DNS blocking is enabled)

---

## Running Commands

Prefix any CLI command with `happ-only`:

```bash
happ-only curl https://ifconfig.me
happ-only id
```

You can also add shell aliases in `~/.bashrc` or `~/.zshrc`:

```bash
alias mycli='happ-only mycli'
```

---

## Adding Apps

You never need to edit firewall rules again. Any app launched through `happ-only` or `happ-only-electron` (and every child process it spawns) is confined automatically.

### 1. `.deb` / System Apps (Recommended: `happ-only-wrap`)

Find the binary launched by the app's `.desktop` entry:

```bash
grep -ri "App Name" /usr/share/applications ~/.local/share/applications
```

Then wrap it with `dpkg-divert`:

```bash
# Electron / Chromium apps
sudo happ-only-wrap --electron /usr/bin/claude-desktop
sudo happ-only-wrap --electron /usr/share/cursor/cursor

# Non-Electron apps
sudo happ-only-wrap /path/to/binary
```

> **AppArmor tip:** If the `.desktop` entry calls a symlink under `/usr/bin/...` (like `/usr/bin/claude-desktop`), wrap that symlink rather than the real binary under `/usr/lib/...` so existing AppArmor profiles keep matching.

### 2. AppImage / Custom `.desktop` Apps

Edit the app's `.desktop` file under `~/.local/share/applications/` and prefix its `Exec=` line with `/usr/local/bin/happ-only-electron ` (for Electron apps) or `/usr/local/bin/happ-only ` (for non-Electron apps):

```ini
# Before
Exec=/home/user/Applications/MyApp.AppImage --no-sandbox -- %U

# After
Exec=/usr/local/bin/happ-only-electron /home/user/Applications/MyApp.AppImage --no-sandbox -- %U
```

Refresh the desktop cache:

```bash
update-desktop-database ~/.local/share/applications/
```

### Confirm an App Is Confined

1. Close any already-running instance of the app first (otherwise launching it may reuse the old unconfined process).
2. Start it normally and inspect process groups:
   ```bash
   ps -eo pid,user,group,comm | grep -i <app-name>
   ```
   The `GROUP` column should show `happ-only` for the app and its children.
3. Optional: disconnect Happ and watch the reject counters rise:
   ```bash
   sudo nft list table inet happ_only_killswitch
   ```

---

## Removing Apps

### List Wrapped `.deb` Apps

```bash
sudo happ-only-wrap --list
```

### Unwrap a `.deb` App

```bash
sudo happ-only-wrap --unwrap /usr/bin/claude-desktop
```

### Unwrap an AppImage / `.desktop` App

Remove `/usr/local/bin/happ-only-electron ` (or `/usr/local/bin/happ-only `) from its `Exec=` line in `~/.local/share/applications/*.desktop` and run:

```bash
update-desktop-database ~/.local/share/applications/
```

---

## Uninstall Completely

```bash
sudo ./scripts/uninstall.sh
```

This unwraps all `local-happ-only` diversions, stops/disables/deletes `happ-only-killswitch.service`, deletes the `nftables` table and config, and removes all installed binaries and source files.

To also delete the `happ-only` system group:

```bash
sudo ./scripts/uninstall.sh --remove-group
```

*(Manually edited user `.desktop` files should be reverted separately.)*

---

## Notes & Limitations

- **AppImage auto-updates:** If an AppImage updater rewrites its `.desktop` file, re-prefix its `Exec=` line with `/usr/local/bin/happ-only-electron `.
- **File group ownership:** Files created by confined apps are owned by `<user>:happ-only` instead of `<user>:<user>` (owner permissions remain unchanged).
- **Strict DNS blocking:** Blocking `127.0.0.53`/`127.0.0.54` stops ISP DNS leaks completely. Proxy-aware apps and tools resolve DNS remotely over `socks5h://` / HTTP proxy; proxy-unaware CLI tools spawned inside a confined app will fail DNS instead of leaking. Re-run `install.sh --allow-local-dns` if you need local stub DNS.
- **Snap / Flatpak:** Apps running inside Snap or Flatpak sandboxes cannot be wrapped cleanly with `happ-only-wrap`; prefer `.deb` or AppImage builds.
- **macOS:** Linux `nftables` + `setgid` does not map directly to macOS (dynamic `utunN` names, code-signed `.app` bundles, `mDNSResponder`). On macOS, use [LuLu](https://github.com/objective-see/LuLu), [FreeSnitch](https://github.com/isaaclins/freesnitch), or Little Snitch to restrict apps to `127.0.0.1:10808`/`10809` only.

## License

MIT — see [LICENSE](LICENSE).
