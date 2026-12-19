#!/usr/bin/env bash
set -euo pipefail

BLOCK_LOCAL_DNS="1"
if [[ -r /etc/happ-only.conf ]]; then
    # shellcheck disable=SC1091
    source /etc/happ-only.conf
fi

EXPECTED_CGROUP="/happonly.slice/happ-only-slice.service"
PHYS_IFACE=""
TEST_URL="https://api.anthropic.com/"

usage() {
    cat <<USAGE
Usage: ./scripts/verify.sh [options]

Options:
  --iface <ifname>   Non-Happ physical interface to test leak blocking (default: auto-detect)
  --url <url>        URL to test through Happ HTTP proxy (default: https://api.anthropic.com/)
  -h, --help         Show this help message
USAGE
}

while [[ "$#" -gt 0 ]]; do
    case "$1" in
        --iface)
            [[ "$#" -ge 2 ]] || { echo "Error: --iface requires a value" >&2; exit 2; }
            PHYS_IFACE="$2"
            shift 2
            ;;
        --url)
            [[ "$#" -ge 2 ]] || { echo "Error: --url requires a value" >&2; exit 2; }
            TEST_URL="$2"
            shift 2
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

if [[ -z "${PHYS_IFACE}" ]]; then
    PHYS_IFACE="$(ip -o link show up | awk -F': ' '{print $2}' | cut -d@ -f1 | grep -E '^(wl|en|eth)' | head -n 1 || true)"
fi

PASS=0
FAIL=0

pass() {
    echo "[PASS] $1"
    PASS=$((PASS + 1))
}

fail() {
    echo "[FAIL] $1"
    FAIL=$((FAIL + 1))
}

# 1. Systemd services active
if [[ "$(systemctl is-active happ-only-killswitch.service 2>/dev/null || true)" == "active" ]] && \
   [[ "$(systemctl is-active happ-only-slice.service 2>/dev/null || true)" == "active" ]]; then
    pass "happ-only-killswitch.service and happ-only-slice.service are active"
else
    fail "one or both services inactive (killswitch=$(systemctl is-active happ-only-killswitch.service 2>/dev/null || true), slice=$(systemctl is-active happ-only-slice.service 2>/dev/null || true))"
fi

# 2. Cgroup v2 confinement & preserved primary GID
CALLER_GID="$(id -g)"
CGROUP_OUT="$(happ-only cat /proc/self/cgroup 2>&1 || true)"
CHILD_GID="$(happ-only id -g 2>&1 || true)"
if grep -qF "${EXPECTED_CGROUP}" <<<"${CGROUP_OUT}" && [[ "${CHILD_GID}" == "${CALLER_GID}" ]]; then
    pass "happ-only joined ${EXPECTED_CGROUP} with preserved gid=${CHILD_GID}"
else
    fail "cgroup/gid check failed (cgroup='${CGROUP_OUT}', caller_gid='${CALLER_GID}', child_gid='${CHILD_GID}')"
fi

# 3. Happ HTTP proxy connectivity
PROXY_CODE="$(happ-only curl -sS --max-time 10 "${TEST_URL}" -o /dev/null -w "%{http_code}" 2>/dev/null || echo "000")"
if [[ "${PROXY_CODE}" != "000" && -n "${PROXY_CODE}" ]]; then
    pass "Happ HTTP proxy reached ${TEST_URL} (HTTP ${PROXY_CODE})"
else
    fail "Happ HTTP proxy failed to reach ${TEST_URL} (is Happ connected?)"
fi

# 4. Happ TUN direct IP connectivity
TUN_CODE="$(happ-only curl --noproxy '*' -sS --max-time 10 https://1.1.1.1/ -o /dev/null -w "%{http_code}" 2>/dev/null || echo "000")"
if [[ "${TUN_CODE}" != "000" && -n "${TUN_CODE}" ]]; then
    pass "Happ TUN reached https://1.1.1.1/ (HTTP ${TUN_CODE})"
else
    fail "Happ TUN failed to reach https://1.1.1.1/ (is Happ TUN enabled?)"
fi

# 5. Non-Happ physical interface blocked
if [[ -n "${PHYS_IFACE}" ]]; then
    if happ-only curl --noproxy '*' --interface "${PHYS_IFACE}" --max-time 5 https://1.1.1.1/ -o /dev/null 2>/dev/null; then
        fail "Direct traffic on '${PHYS_IFACE}' was ALLOWED (leak!)"
    else
        pass "Direct traffic on '${PHYS_IFACE}' was immediately blocked"
    fi
else
    echo "[SKIP] Could not auto-detect a physical UP interface (pass --iface <ifname>)"
fi

# 6. Local stub DNS blocked when BLOCK_LOCAL_DNS=1
if [[ "${BLOCK_LOCAL_DNS}" == "1" ]]; then
    if out="$(happ-only getent ahosts example.com 2>&1)"; then
        fail "Local stub DNS (127.0.0.53/54) resolved example.com: ${out}"
    else
        pass "Local stub DNS (127.0.0.53/54) blocked"
    fi
else
    echo "[SKIP] Local stub DNS block disabled (BLOCK_LOCAL_DNS=${BLOCK_LOCAL_DNS})"
fi

# 7. XDG Document / FileTransfer portal compatibility
if command -v gdbus >/dev/null 2>&1 && [[ -n "${DBUS_SESSION_BUS_ADDRESS:-}" ]]; then
    PORTAL_OUT="$(happ-only gdbus call --session \
        --dest org.freedesktop.portal.Documents \
        --object-path /org/freedesktop/portal/documents \
        --method org.freedesktop.portal.FileTransfer.StartTransfer '{}' 2>&1 || true)"
    if grep -qE "^\('[^']+',\)$" <<<"${PORTAL_OUT}"; then
        pass "XDG FileTransfer portal works inside happ-only"
    else
        fail "XDG FileTransfer portal failed inside happ-only: ${PORTAL_OUT}"
    fi
else
    echo "[SKIP] No desktop D-Bus session or gdbus available for portal check"
fi

echo ""
echo "Summary: ${PASS} passed, ${FAIL} failed"
[[ "${FAIL}" -eq 0 ]]
