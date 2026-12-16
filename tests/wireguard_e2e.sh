#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."
COMPOSE=(docker compose -p "qbt-wg-e2e-$$" -f tests/docker-compose-wg-e2e.yml)
# shellcheck source=tests/vpn_e2e_common.sh
source tests/vpn_e2e_common.sh

check_tunnel() {
    "${COMPOSE[@]}" exec -T qbittorrentvpn ping -I wg0 -c 1 -w 3 10.13.13.1
    "${COMPOSE[@]}" exec -T qbittorrentvpn wg show wg0 latest-handshakes | \
        awk '$2 > 0 { found = 1 } END { exit !found }'
    "${COMPOSE[@]}" exec -T qbittorrentvpn wg show wg0 transfer | \
        awk '$2 > 0 && $3 > 0 { found = 1 } END { exit !found }'
    request "$API/api/v2/app/preferences" | \
        jq -e '.current_network_interface == "wg0"' > /dev/null
    if "${COMPOSE[@]}" exec -T qbittorrentvpn ping -I eth0 -c 1 -w 1 10.13.13.1; then
        echo "Kill switch allowed traffic to bypass the VPN" >&2
        return 1
    fi
}

echo "Starting WireGuard server..."
"${COMPOSE[@]}" up -d wireguard
wait_for "WireGuard configuration" "${COMPOSE[@]}" exec -T wireguard \
    test -f /config/peer1/peer1.conf
wait_for "WireGuard server interface" "${COMPOSE[@]}" exec -T wireguard wg show wg0

# Copy into a persistent config volume, rather than bind-mounting a file that
# dos2unix cannot replace. This also works with older Compose volume support.
"${COMPOSE[@]}" run --rm --no-deps --entrypoint /bin/sh qbittorrentvpn -c \
    'mkdir -p /config/wireguard; cp /vpn/peer1/peer1.conf /config/wireguard/wg0.conf; chmod 600 /config/wireguard/wg0.conf'

echo "Starting qBittorrent..."
"${COMPOSE[@]}" up -d qbittorrentvpn
refresh_api
check_tunnel
check_persistence

echo "Checking kill switch with the tunnel down..."
"${COMPOSE[@]}" exec -T qbittorrentvpn ip link set wg0 down
if "${COMPOSE[@]}" exec -T qbittorrentvpn ping -c 1 -w 1 10.13.13.1; then
    echo "Traffic escaped after the tunnel went down" >&2
    exit 1
fi
if "${COMPOSE[@]}" exec -T qbittorrentvpn ping -I eth0 -c 1 -w 1 10.13.13.1; then
    echo "Direct Docker-network traffic escaped after the tunnel went down" >&2
    exit 1
fi

echo "WireGuard E2E test completed successfully"
