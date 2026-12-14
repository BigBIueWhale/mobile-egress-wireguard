#!/bin/sh
set -eu

# Boot the runtime image with the service's exact capabilities and mounts, but
# inside a disposable namespace that has no Docker network and a throw-away
# server key. The live service, its keys, and its egress network are never
# touched. The checks mirror the security-relevant part of audit-host.sh.

script_dir="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
. "$script_dir/../scripts/common.sh"

readonly harness="mobile-wireguard-test-harness"
readonly service="mobile-wireguard-test-boot"

fail() {
    printf 'boot-test: %s\n' "$*" >&2
    exit 1
}

for test_container in "$harness" "$service"; do
    if docker inspect "$test_container" >/dev/null 2>&1; then
        fail "refusing to remove a pre-existing container: $test_container"
    fi
done

temporary_dir="$(mktemp -d "${TMPDIR:-/tmp}/mobile-wireguard-boot.XXXXXX")"
cleanup() {
    docker rm -f "$service" "$harness" >/dev/null 2>&1 || true
    rm -f -- "$temporary_dir/wg0.conf"
    rmdir -- "$temporary_dir" 2>/dev/null || true
}
trap cleanup EXIT HUP INT TERM

# A throw-away identity that exists only for this test.
server_private="$(tool wg genkey)"
peer_private="$(tool wg genkey)"
peer_public="$(printf '%s\n' "$peer_private" | tool_stdin wg pubkey)"
old_umask="$(umask)"
umask 077
printf '[Interface]\nPrivateKey = %s\nListenPort = 443\n\n[Peer]\nPublicKey = %s\nAllowedIPs = 10.77.0.2/32\n' \
    "$server_private" "$peer_public" > "$temporary_dir/wg0.conf"
umask "$old_umask"
unset server_private peer_private

# The harness owns an isolated namespace shaped like the service's: only lo
# and an outer0 carrying the fixed address and the one default route.
docker run --detach --name "$harness" \
    --network none \
    --sysctl net.ipv4.ip_forward=1 \
    --cap-drop ALL \
    --cap-add NET_ADMIN \
    --security-opt no-new-privileges:true \
    --read-only \
    --pids-limit 8 \
    --entrypoint /bin/sh \
    "$runtime_image" -ec '
        ip link add dev outer0 type dummy
        ip address add 172.30.77.2/29 dev outer0
        ip link set dev outer0 up
        ip route add default via 172.30.77.1 dev outer0
        exec sleep 300
    ' >/dev/null

attempt=0
until [ "$(docker exec "$harness" ip -4 route show default 2>/dev/null)" = 'default via 172.30.77.1 dev outer0 ' ]; do
    attempt=$((attempt + 1))
    [ "$attempt" -lt 10 ] || fail "test namespace did not become ready"
    sleep 1
done

docker run --detach --name "$service" \
    --network "container:$harness" \
    --cap-drop ALL \
    --cap-add NET_ADMIN \
    --cap-add DAC_READ_SEARCH \
    --cap-add SETGID \
    --cap-add SETUID \
    --security-opt no-new-privileges:true \
    --read-only \
    --pids-limit 32 \
    --tmpfs /run:rw,noexec,nosuid,nodev,size=1m,mode=0755 \
    --tmpfs /tmp:rw,noexec,nosuid,nodev,size=1m,mode=1777 \
    --mount "type=bind,src=$temporary_dir/wg0.conf,dst=/run/secrets/wg0.conf,readonly" \
    "$runtime_image" >/dev/null

attempt=0
until docker logs "$service" 2>&1 | grep -Fqx 'vpn-entrypoint: WireGuard is ready on UDP/443 with 1 peer(s)'; do
    attempt=$((attempt + 1))
    if [ "$attempt" -ge 20 ] || [ "$(docker inspect --format '{{.State.Running}}' "$service")" != true ]; then
        docker logs "$service" >&2 || true
        fail "the service did not become ready"
    fi
    sleep 1
done

[ "$(docker exec "$service" wg show wg0 listen-port)" = 443 ] || \
    fail "WireGuard is not listening on UDP/443"

interfaces="$(docker exec "$service" ip -o link show | awk -F': ' '{ sub(/@.*/, "", $2); print $2 }' | LC_ALL=C sort | tr '\n' ' ')"
[ "$interfaces" = 'lo outer0 wg0 ' ] || fail "unexpected interfaces: $interfaces"
[ "$(docker exec "$service" ip -o -4 address show dev wg0 | awk '{ print $4 }')" = 10.77.0.1/24 ] || \
    fail "wg0 does not carry exactly 10.77.0.1/24"

pid1_policy="$(docker exec "$service" sh -ec '
    awk '\''
        /^Uid:/ { print "uid=" $2 "," $3 "," $4 "," $5 }
        /^Gid:/ { print "gid=" $2 "," $3 "," $4 "," $5 }
        /^CapPrm:/ { print "permitted=" $2 }
        /^CapEff:/ { print "effective=" $2 }
        /^CapBnd:/ { print "bounding=" $2 }
        /^NoNewPrivs:/ { print "no-new-privs=" $2 }
    '\'' /proc/1/status
')"
for expected in \
    'uid=65534,65534,65534,65534' \
    'gid=65534,65534,65534,65534' \
    'permitted=0000000000000000' \
    'effective=0000000000000000' \
    'no-new-privs=1'
do
    printf '%s\n' "$pid1_policy" | grep -Fx "$expected" >/dev/null || \
        fail "steady-state PID 1 is not $expected"
done
# The bounding set is exactly NET_ADMIN, DAC_READ_SEARCH, SETGID, and SETUID.
printf '%s\n' "$pid1_policy" | grep -Fx 'bounding=00000000000010c4' >/dev/null || \
    fail "unexpected capability bounding set: $(printf '%s\n' "$pid1_policy" | grep '^bounding=')"
[ "$(docker top "$service" -eo pid,comm | tail -n +2 | awk '{ print $2 }')" = sleep ] || \
    fail "the service runs more than its steady-state sleep process"

[ "$(docker exec "$service" nft list tables | LC_ALL=C sort | tr '\n' ' ')" = 'table inet vpn_filter table ip vpn_nat ' ] || \
    fail "the namespace must contain exactly the two project nftables tables"
filter_rules="$(docker exec "$service" nft list table inet vpn_filter)"
[ "$(printf '%s\n' "$filter_rules" | grep -Fc 'policy drop;')" -eq 2 ] || \
    fail "input and forward must both default to drop"
[ "$(printf '%s\n' "$filter_rules" | grep -Fc 'iifname "outer0" udp dport 443 accept')" -eq 1 ] || \
    fail "the firewall does not expose exactly UDP/443"
if printf '%s\n' "$filter_rules" | grep -Eq 'tcp dport|tcp sport'; then
    fail "the firewall unexpectedly accepts TCP"
fi
[ "$(printf '%s\n' "$filter_rules" | grep -Fc 'oifname')" -eq 2 ] || \
    fail "the firewall must contain exactly the two egress forwarding rules"
printf '%s\n' "$filter_rules" | grep -F 'iifname "wg0" oifname "outer0" ip saddr 10.77.0.0/24 accept' >/dev/null || \
    fail "the tunnel-to-egress forwarding rule is missing"
printf '%s\n' "$filter_rules" | grep -F 'iifname "outer0" oifname "wg0" ip daddr 10.77.0.0/24 ct state established,related accept' >/dev/null || \
    fail "the established-reply forwarding rule is missing"
nat_rules="$(docker exec "$service" nft list table ip vpn_nat)"
printf '%s\n' "$nat_rules" | grep -F 'oifname "outer0" ip saddr 10.77.0.0/24 masquerade' >/dev/null || \
    fail "the egress masquerade is missing"
if printf '%s\n' "$nat_rules" | grep -Eq 'dnat|snat|redirect'; then
    fail "the NAT table must contain only the egress masquerade"
fi

printf 'Boot test passed: UDP/443 only, egress-only forwarding, PID 1 nobody with zero capabilities.\n'
