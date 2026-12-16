#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."
PROJECT="qbt-ovpn-e2e-$$"
COMPOSE=(docker compose -p "$PROJECT" -f tests/docker-compose-ovpn-e2e.yml)
# shellcheck source=tests/vpn_e2e_common.sh
source tests/vpn_e2e_common.sh

prepare_client() {
    "${COMPOSE[@]}" run --rm --no-deps --entrypoint /bin/bash qbittorrentvpn -c \
        'set -e; mkdir -p /config/openvpn; cp /vpn/client.ovpn /vpn/ca.crt /vpn/client.crt /vpn/client.key /config/openvpn/; chmod 600 /config/openvpn/*; rm -f /config/openvpn/client_credentials.conf'
}

container_exited() {
    [[ "$(docker inspect -f '{{.State.Status}}' "$1")" == exited ]]
}

check_startup_failure() {
    local scenario=$1 container="$PROJECT-$1" cid logs
    prepare_client
    if [[ "$scenario" == bad-password ]]; then
        cid=$("${COMPOSE[@]}" run -d --no-deps --name "$container" \
            -e VPN_PASSWORD=wrong-password qbittorrentvpn)
    else
        # An unused local UDP port exercises the deadline without external traffic.
        cid=$("${COMPOSE[@]}" run -d --no-deps --name "$container" \
            --entrypoint /bin/bash qbittorrentvpn -c \
            'sed -i "s/remote openvpn 1194/remote openvpn 1195/" /config/openvpn/client.ovpn; exec /init')
    fi
    wait_for "$scenario container to stop" container_exited "$cid"
    [[ "$(docker inspect -f '{{.State.ExitCode}}' "$cid")" != 0 ]]
    logs=$(docker logs "$cid" 2>&1)
    if [[ "$scenario" == bad-password ]]; then
        grep -F 'AUTH_FAILED' <<< "$logs"
    else
        grep -F 'OpenVPN startup timed out after 6s' <<< "$logs"
    fi
    grep -F 'unable to start service init-vpn' <<< "$logs"
    if grep -Fq 'service service-qbittorrent: starting' <<< "$logs"; then
        echo "qBittorrent started after $scenario VPN failure" >&2
        return 1
    fi
    docker rm -v "$cid" > /dev/null
}

check_tunnel() {
    "${COMPOSE[@]}" exec -T qbittorrentvpn ping -I tun0 -c 1 -w 3 10.8.0.1
    "${COMPOSE[@]}" exec -T qbittorrentvpn test -f /tmp/openvpn_startup_finished
    "${COMPOSE[@]}" exec -T qbittorrentvpn grep -F 'Initialization Sequence Completed' /var/log/openvpn.log
    request "$API/api/v2/app/preferences" | \
        jq -e '.current_network_interface == "tun0"' > /dev/null
    if "${COMPOSE[@]}" exec -T qbittorrentvpn ping -I eth0 -c 1 -w 1 10.8.0.1; then
        echo "Kill switch allowed traffic to bypass OpenVPN" >&2
        return 1
    fi
}

echo "Starting local OpenVPN server..."
"${COMPOSE[@]}" up -d --wait openvpn

echo "Checking rejected credentials..."
check_startup_failure bad-password
echo "Checking OpenVPN startup timeout..."
check_startup_failure timeout

prepare_client
echo "Starting qBittorrent with OpenVPN..."
"${COMPOSE[@]}" up -d qbittorrentvpn
refresh_api
check_tunnel
check_persistence

echo "Checking kill switch with the OpenVPN tunnel down..."
"${COMPOSE[@]}" exec -T qbittorrentvpn ip link set tun0 down
if "${COMPOSE[@]}" exec -T qbittorrentvpn ping -c 1 -w 1 10.8.0.1; then
    echo "Traffic escaped after the OpenVPN tunnel went down" >&2
    exit 1
fi
if "${COMPOSE[@]}" exec -T qbittorrentvpn ping -I eth0 -c 1 -w 1 10.8.0.1; then
    echo "Direct Docker-network traffic escaped after the OpenVPN tunnel went down" >&2
    exit 1
fi

echo "OpenVPN E2E test completed successfully"
