#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

HAPP_GROUP="happ-only"
HAPP_IFACE_PATTERN="happ-*"
HAPP_SOCKS_PORT="10808"
HAPP_HTTP_PORT="10809"
BLOCK_LOCAL_DNS="1"
TARGET_USER="${SUDO_USER:-}"

usage() {
    cat <<USAGE
Usage: sudo ./scripts/install.sh [options]

Options:
  --user <username>        User to add to the confined group (default: \$SUDO_USER)
  --group <name>           Linux system group name (default: happ-only)
  --iface-pattern <glob>   nftables interface glob for Happ TUN (default: happ-*)
  --socks-port <port>      Happ local SOCKS5 port on 127.0.0.1 (default: 10808)
  --http-port <port>       Happ local HTTP port on 127.0.0.1 (default: 10809)
  --allow-local-dns        Allow 127.0.0.53/54 port 53 (disables strict DNS-leak block)
  -h, --help               Show this help message
USAGE
}

while [[ "$#" -gt 0 ]]; do
    case "$1" in
        --user)
            [[ "$#" -ge 2 ]] || { echo "Error: --user requires a value" >&2; exit 2; }
            TARGET_USER="$2"
            shift 2
            ;;
        --group)
            [[ "$#" -ge 2 ]] || { echo "Error: --group requires a value" >&2; exit 2; }
            HAPP_GROUP="$2"
            shift 2
            ;;
        --iface-pattern)
            [[ "$#" -ge 2 ]] || { echo "Error: --iface-pattern requires a value" >&2; exit 2; }
            HAPP_IFACE_PATTERN="$2"
            shift 2
            ;;
        --socks-port)
            [[ "$#" -ge 2 ]] || { echo "Error: --socks-port requires a value" >&2; exit 2; }
            HAPP_SOCKS_PORT="$2"
            shift 2
            ;;
        --http-port)
            [[ "$#" -ge 2 ]] || { echo "Error: --http-port requires a value" >&2; exit 2; }
            HAPP_HTTP_PORT="$2"
            shift 2
            ;;
        --allow-local-dns)
            BLOCK_LOCAL_DNS="0"
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "Unknown option: $1" >&2
            usage >&2
            exit 2
            ;;
    esac
done

if [[ "${EUID}" -ne 0 ]]; then
    echo "Error: install.sh must be run as root (use sudo)." >&2
    exit 1
fi

for cmd in nft systemctl gcc dpkg-divert; do
    if ! command -v "${cmd}" >/dev/null 2>&1; then
        echo "Error: required command not found: ${cmd}" >&2
        exit 1
    fi
done

echo "=== [1/6] Writing /etc/happ-only.conf ==="
cat > /etc/happ-only.conf <<EOF
# Managed by happ-only install.sh
HAPP_GROUP="${HAPP_GROUP}"
HAPP_IFACE_PATTERN="${HAPP_IFACE_PATTERN}"
HAPP_SOCKS_PORT="${HAPP_SOCKS_PORT}"
HAPP_HTTP_PORT="${HAPP_HTTP_PORT}"
BLOCK_LOCAL_DNS="${BLOCK_LOCAL_DNS}"
EOF
chown root:root /etc/happ-only.conf
chmod 0644 /etc/happ-only.conf

echo "=== [2/6] Ensuring group '${HAPP_GROUP}' and user membership ==="
if ! getent group "${HAPP_GROUP}" >/dev/null; then
    groupadd --system "${HAPP_GROUP}"
fi
if [[ -n "${TARGET_USER}" && "${TARGET_USER}" != "root" ]]; then
    if id "${TARGET_USER}" >/dev/null 2>&1; then
        if ! id -nG "${TARGET_USER}" | grep -qw "${HAPP_GROUP}"; then
            usermod -aG "${HAPP_GROUP}" "${TARGET_USER}"
        fi
    else
        echo "Warning: user '${TARGET_USER}' not found; skipping group membership." >&2
    fi
fi

echo "=== [3/6] Rendering /etc/nftables.d/happ-only-killswitch.nft ==="
install -d -m 0755 -o root -g root /etc/nftables.d
if [[ "${BLOCK_LOCAL_DNS}" == "1" ]]; then
    DNS_BLOCK_RULE='# 2. Prevent ISP DNS leaks via systemd-resolved stub (127.0.0.53 / 127.0.0.54)
        oifname "lo" ip daddr { 127.0.0.53, 127.0.0.54 } meta l4proto { udp, tcp } th dport 53 counter reject with icmp type admin-prohibited'
else
    DNS_BLOCK_RULE='# Local stub DNS (127.0.0.53/54) allowed per install configuration'
fi

TMPL_CONTENT="$(<"${REPO_DIR}/nftables/happ-only-killswitch.nft.tmpl")"
TMPL_CONTENT="${TMPL_CONTENT//@GROUP@/${HAPP_GROUP}}"
TMPL_CONTENT="${TMPL_CONTENT//@IFACE_PATTERN@/${HAPP_IFACE_PATTERN}}"
TMPL_CONTENT="${TMPL_CONTENT//@DNS_BLOCK_RULE@/${DNS_BLOCK_RULE}}"
printf '%s\n' "${TMPL_CONTENT}" > /etc/nftables.d/happ-only-killswitch.nft
chown root:root /etc/nftables.d/happ-only-killswitch.nft
chmod 0644 /etc/nftables.d/happ-only-killswitch.nft

echo "=== [4/6] Installing and enabling happ-only-killswitch.service ==="
install -m 0644 -o root -g root \
    "${REPO_DIR}/systemd/happ-only-killswitch.service" \
    /etc/systemd/system/happ-only-killswitch.service
systemctl daemon-reload
if systemctl is-active --quiet happ-only-killswitch.service; then
    systemctl reload happ-only-killswitch.service
else
    systemctl enable --now happ-only-killswitch.service
fi
systemctl enable happ-only-killswitch.service >/dev/null 2>&1 || true

echo "=== [5/6] Compiling /usr/local/libexec/happ-only-exec ==="
install -d -m 0755 -o root -g root /usr/local/src /usr/local/libexec
install -m 0644 -o root -g root "${REPO_DIR}/src/happ-only-exec.c" /usr/local/src/happ-only-exec.c
gcc -O2 -Wall -Wextra -Werror /usr/local/src/happ-only-exec.c -o /usr/local/libexec/happ-only-exec
chown root:"${HAPP_GROUP}" /usr/local/libexec/happ-only-exec
chmod 2755 /usr/local/libexec/happ-only-exec

echo "=== [6/6] Installing wrapper commands ==="
install -m 0755 -o root -g root "${REPO_DIR}/bin/happ-only" /usr/local/bin/happ-only
install -m 0755 -o root -g root "${REPO_DIR}/bin/happ-only-electron" /usr/local/bin/happ-only-electron
install -m 0755 -o root -g root "${REPO_DIR}/bin/happ-only-wrap" /usr/local/sbin/happ-only-wrap

echo ""
echo "=== Active nftables table ==="
nft list table inet happ_only_killswitch
echo ""
cat <<NEXT
Installation complete!

Next steps:
  1. Verify the kill-switch (while Happ is connected):
       ./scripts/verify.sh
  2. Confine a .deb / system app:
       sudo happ-only-wrap --electron /usr/bin/claude-desktop
       sudo happ-only-wrap --electron /usr/share/cursor/cursor
       sudo happ-only-wrap /path/to/non-electron-app
  3. Run any CLI command inside the kill-switch:
       happ-only curl https://ifconfig.me
NEXT
