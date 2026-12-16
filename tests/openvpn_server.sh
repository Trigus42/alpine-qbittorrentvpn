#!/bin/bash
set -euo pipefail

mkdir -p /dev/net
if [[ ! -c /dev/net/tun ]]; then
    mknod /dev/net/tun c 10 200
fi
cd /vpn
umask 077

# Generate fresh certificates per test run; never commit private keys.
openssl req -x509 -newkey rsa:2048 -nodes -keyout ca.key -out ca.crt \
    -days 1 -subj /CN=e2e-ca > /dev/null 2>&1
for role in server client; do
    if [[ "$role" == server ]]; then usage=serverAuth; else usage=clientAuth; fi
    openssl req -new -newkey rsa:2048 -nodes -keyout "$role.key" \
        -out "$role.csr" -subj "/CN=e2e-$role" > /dev/null 2>&1
    printf 'basicConstraints=CA:FALSE\nkeyUsage=digitalSignature,keyEncipherment\nextendedKeyUsage=%s\n' "$usage" > extensions
    openssl x509 -req -in "$role.csr" -CA ca.crt -CAkey ca.key \
        -CAcreateserial -out "$role.crt" -days 1 -extfile extensions > /dev/null 2>&1
done

cat > auth.sh <<'AUTH'
#!/bin/sh
IFS= read -r username < "$1"
password=$(sed -n '2p' "$1")
[ "$username" = e2e ] && [ "$password" = e2e-password ]
AUTH
chmod 700 auth.sh

cat > client.ovpn <<'CLIENT'
client
dev tun
proto udp
remote openvpn 1194
nobind
ca ca.crt
cert client.crt
key client.key
remote-cert-tls server
verify-x509-name e2e-server name
auth-user-pass
redirect-gateway def1
CLIENT

exec openvpn --dev tun --proto udp --port 1194 \
    --server 10.8.0.0 255.255.255.0 --ca ca.crt --cert server.crt \
    --key server.key --dh none --script-security 2 \
    --auth-user-pass-verify /vpn/auth.sh via-file --status /vpn/status.log 1 \
    --log /vpn/server.log
