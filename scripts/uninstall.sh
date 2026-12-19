#!/usr/bin/env bash
set -euo pipefail

PKG_NAME="local-happ-only"
REMOVE_GROUP="0"

usage() {
    cat <<USAGE
Usage: sudo ./scripts/uninstall.sh [options]

Options:
  --remove-group   Also delete the configured group (default: keep it)
  -h, --help       Show this help message
USAGE
}

while [[ "$#" -gt 0 ]]; do
    case "$1" in
        --remove-group)
            REMOVE_GROUP="1"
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
    echo "Error: uninstall.sh must be run as root (use sudo)." >&2
    exit 1
fi

HAPP_GROUP="happ-only"
if [[ -r /etc/happ-only.conf ]]; then
    # shellcheck disable=SC1091
    source /etc/happ-only.conf
fi

echo "=== [1/4] Unwrapping all ${PKG_NAME} diversions ==="
if [[ -x /usr/local/sbin/happ-only-wrap ]]; then
    while IFS= read -r line; do
        [[ -z "${line}" ]] && continue
        target="$(awk '{print $3}' <<<"${line}")"
        if [[ -n "${target}" ]]; then
            /usr/local/sbin/happ-only-wrap --unwrap "${target}" || true
        fi
    done < <(dpkg-divert --list | grep "by ${PKG_NAME}$" || true)
fi

echo "=== [2/4] Stopping and removing happ-only-killswitch.service ==="
if systemctl list-unit-files happ-only-killswitch.service >/dev/null 2>&1; then
    systemctl disable --now happ-only-killswitch.service || true
fi
rm -f /etc/systemd/system/happ-only-killswitch.service
rm -f /etc/nftables.d/happ-only-killswitch.nft
rm -f /etc/happ-only.conf
systemctl daemon-reload

# Ensure nft table is gone even if service had already stopped
nft delete table inet happ_only_killswitch 2>/dev/null || true

echo "=== [3/4] Removing helper binaries and source ==="
rm -f /usr/local/bin/happ-only
rm -f /usr/local/bin/happ-only-electron
rm -f /usr/local/sbin/happ-only-wrap
rm -f /usr/local/libexec/happ-only-exec
rm -f /usr/local/src/happ-only-exec.c

echo "=== [4/4] Group cleanup ==="
if [[ "${REMOVE_GROUP}" == "1" ]]; then
    if getent group "${HAPP_GROUP}" >/dev/null; then
        groupdel "${HAPP_GROUP}"
        echo "Removed group '${HAPP_GROUP}'."
    fi
else
    echo "Kept group '${HAPP_GROUP}' (pass --remove-group to delete it)."
fi

echo ""
echo "Uninstall complete."
echo "Note: If you manually prefixed any user ~/.local/share/applications/*.desktop Exec= lines,"
echo "      remove '/usr/local/bin/happ-only-electron ' or '/usr/local/bin/happ-only ' from them."
