#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."
COMPOSE=(docker compose -p "qbt-wg-e2e-$$" -f tests/docker-compose-wg-e2e.yml)
API="http://127.0.0.1"
WEBUI_TEST_PASSWORD=adminadmin
WORKDIR=$(mktemp -d)

cleanup() {
    result=$?
    trap - EXIT
    if (( result != 0 )); then
        "${COMPOSE[@]}" logs --no-color || true
    fi
    "${COMPOSE[@]}" down --volumes --remove-orphans || true
    rm -rf "$WORKDIR"
    exit "$result"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

if [[ "${1:-}" == "--build" ]]; then
    echo "Building qbittorrentvpn:test"
    docker build --pull -t qbittorrentvpn:test .
elif [[ -n "${1:-}" ]]; then
    echo "Usage: $0 [--build]" >&2
    exit 2
fi

wait_for() {
    description=$1
    shift
    for ((attempt=0; attempt<30; attempt++)); do
        if "$@"; then
            return 0
        fi
        sleep 1
    done
    echo "Timeout waiting for $description" >&2
    return 1
}

request() {
    curl --fail --silent --show-error --connect-timeout 2 --max-time 5 \
        --cookie "$WORKDIR/cookies" --cookie-jar "$WORKDIR/cookies" \
        --header "Referer: $API" "$@"
}

webui_ready() {
    # New versions require authentication even for the version endpoint.
    curl --fail --silent --connect-timeout 1 --max-time 2 "$API/" > /dev/null
}

login() {
    # qBittorrent >= 5.2 returns 204 with no body on success. Verify the
    # resulting session with an authenticated endpoint, not a response string.
    request --data-urlencode "username=admin" \
        --data-urlencode "password=$WEBUI_TEST_PASSWORD" "$API/api/v2/auth/login"
    request "$API/api/v2/app/version"
    echo
}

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
API="http://$("${COMPOSE[@]}" port qbittorrentvpn 8080)"
wait_for "qBittorrent WebUI" webui_ready
login
check_tunnel

# Valid magnet; keep it stopped so this test does not depend on public peers.
HASH=4d3f2a1b0c9d8e7f6a5b4c3d2e1f001122334455
request --data-urlencode "urls=magnet:?xt=urn:btih:$HASH&dn=wireguard-e2e" \
    --data "stopped=true" "$API/api/v2/torrents/add"
torrent_present() {
    request "$API/api/v2/torrents/info?hashes=$HASH" | \
        jq -e --arg hash "$HASH" 'any(.[]; .hash == $hash and (.save_path | rtrimstr("/")) == "/downloads")' > /dev/null
}
wait_for "added torrent" torrent_present

# A password saved through the WebUI must not be reset to WEBUI_PASSWORD.
request --data-urlencode 'json={"web_ui_password":"persisted-e2e-password"}' \
    "$API/api/v2/app/setPreferences"
WEBUI_TEST_PASSWORD=persisted-e2e-password

echo "Checking restart with persisted configuration and torrent..."
"${COMPOSE[@]}" restart qbittorrentvpn
API="http://$("${COMPOSE[@]}" port qbittorrentvpn 8080)"
wait_for "restarted qBittorrent WebUI" webui_ready
login
check_tunnel
torrent_present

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
