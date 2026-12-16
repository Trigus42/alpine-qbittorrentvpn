#!/bin/bash
# shellcheck shell=bash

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
    local description=$1 attempt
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
    # Verify the resulting session, not an API-version-specific response body.
    request --data-urlencode "username=admin" \
        --data-urlencode "password=$WEBUI_TEST_PASSWORD" "$API/api/v2/auth/login"
    request "$API/api/v2/app/version"
    echo
}

refresh_api() {
    API="http://$("${COMPOSE[@]}" port qbittorrentvpn 8080)"
    wait_for "qBittorrent WebUI" webui_ready
    login
}

check_persistence() {
    # Valid magnet; stopped so this test does not depend on public peers.
    local hash=4d3f2a1b0c9d8e7f6a5b4c3d2e1f001122334455
    request --data-urlencode "urls=magnet:?xt=urn:btih:$hash&dn=vpn-e2e" \
        --data "stopped=true" "$API/api/v2/torrents/add"
    wait_for "added torrent" torrent_present "$hash"

    # A saved password must not be reset to the WEBUI_PASSWORD environment value.
    request --data-urlencode 'json={"web_ui_password":"persisted-e2e-password"}' \
        "$API/api/v2/app/setPreferences"
    WEBUI_TEST_PASSWORD=persisted-e2e-password

    echo "Checking restart with persisted configuration and torrent..."
    "${COMPOSE[@]}" restart qbittorrentvpn
    refresh_api
    check_tunnel
    torrent_present "$hash"
}

torrent_present() {
    request "$API/api/v2/torrents/info?hashes=$1" | \
        jq -e --arg hash "$1" 'any(.[]; .hash == $hash and (.save_path | rtrimstr("/")) == "/downloads")' > /dev/null
}
