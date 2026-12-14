#!/bin/sh
set -eu

script_dir="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
. "$script_dir/common.sh"

inventory="$project_dir/config/public-listeners.tsv"
candidate=false
case "${1:-}" in
    '') ;;
    --print-candidate) candidate=true ;;
    *) die "usage: $0 [--print-candidate]" ;;
esac

temporary_dir="$(mktemp -d "${TMPDIR:-/tmp}/mobile-wireguard-audit.XXXXXX")"
cleanup() {
    rm -f -- "$temporary_dir/actual" "$temporary_dir/expected" "$temporary_dir/ruleset" \
        "$temporary_dir/docker-nat" "$temporary_dir/docker-nat-expected"
    rmdir -- "$temporary_dir"
}
trap cleanup EXIT HUP INT TERM

# ss emits LOCAL as the fifth field for both TCP and UDP with these options.
# Keep the literal bind address because 127.0.0.1 and 0.0.0.0 are materially
# different security boundaries. Only IPv4 and IPv6 loopback are exempt.
ss -H -lntu | awk '
    {
        protocol = $1
        local = $5
        port = local
        sub(/^.*:/, "", port)
        address = substr(local, 1, length(local) - length(port) - 1)
        if (address ~ /^127\./ || address == "[::1]" || address == "::1") next
        printf "%s\t%s\t%s\n", protocol, address, port
    }
' | LC_ALL=C sort -u > "$temporary_dir/actual"

if [ "$candidate" = true ]; then
    printf '# protocol\tbind-address\tport\towner\n'
    while IFS="$(printf '\t')" read -r protocol address port; do
        if [ "$protocol" = udp ] && [ "$address" = 0.0.0.0 ] && [ "$port" = 443 ]; then
            owner=this-project
        else
            owner=external:REVIEW-AND-NAME-OWNER
        fi
        printf '%s\t%s\t%s\t%s\n' "$protocol" "$address" "$port" "$owner"
    done < "$temporary_dir/actual"
    exit 0
fi

[ -f "$inventory" ] || die "missing local listener inventory: copy config/public-listeners.example.tsv to config/public-listeners.tsv, review every row, then rerun"

: > "$temporary_dir/expected"
own_rows=0
line_number=0
while IFS="$(printf '\t')" read -r protocol address port owner extra; do
    line_number=$((line_number + 1))
    case "$protocol" in ''|'#'*) continue ;; esac
    [ -z "${extra:-}" ] || die "$inventory:$line_number has extra columns"
    case "$protocol" in tcp|udp) ;; *) die "$inventory:$line_number has invalid protocol" ;; esac
    [ -n "$address" ] || die "$inventory:$line_number has an empty bind address"
    case "$port" in ''|*[!0-9]*) die "$inventory:$line_number has an invalid port" ;; esac
    [ "$port" -ge 1 ] && [ "$port" -le 65535 ] || die "$inventory:$line_number has an out-of-range port"
    case "$owner" in
        this-project)
            [ "$protocol" = udp ] && [ "$address" = 0.0.0.0 ] && [ "$port" = 443 ] || \
                die "$inventory:$line_number may attribute only 0.0.0.0:443/udp to this project"
            own_rows=$((own_rows + 1))
            ;;
        external:[A-Za-z0-9]*)
            case "$owner" in *[!A-Za-z0-9._:/-]*) die "$inventory:$line_number has an invalid external owner label" ;; esac
            ;;
        *) die "$inventory:$line_number must name this-project or an external:<owner>" ;;
    esac
    printf '%s\t%s\t%s\n' "$protocol" "$address" "$port" >> "$temporary_dir/expected"
done < "$inventory"

[ "$own_rows" -eq 1 ] || die "$inventory must contain exactly one this-project row"
LC_ALL=C sort -u -o "$temporary_dir/expected" "$temporary_dir/expected"

if ! diff -u "$temporary_dir/expected" "$temporary_dir/actual"; then
    die "non-loopback listener surface differs from the reviewed inventory; use --print-candidate for a non-authoritative snapshot"
fi

container_id="$(running_container_id)"
[ -n "$container_id" ] || die "VPN container is not running"

[ "$(docker inspect --format '{{.Name}}' "$container_id")" = /mobile-wireguard ] || \
    die "the VPN container has an unexpected name"
[ "$(docker inspect --format '{{.Config.Image}}' "$container_id")" = "$runtime_image" ] || \
    die "the VPN container uses an unexpected image tag"
[ "$(docker inspect --format '{{.Image}}' "$container_id")" = \
  "$(docker image inspect --format '{{.Id}}' "$runtime_image")" ] || \
    die "the running VPN container does not use the locally pinned image"

# Images built by Compose carry the project labels too, so an ad-hoc
# "docker run" of them looks like a project container. Only Compose itself sets
# the oneoff label, so count every container that has it with any value: the
# service container and any "compose run" one-off, which gets the service's
# capabilities and mount. Ad-hoc runs, such as the boot test's, are excluded.
project_containers="$(docker ps --all --filter label=com.docker.compose.project=mobile-wireguard --filter label=com.docker.compose.oneoff --format '{{.Names}}' | LC_ALL=C sort)"
[ "$project_containers" = mobile-wireguard ] || \
    die "the Compose project must contain exactly the VPN container: $(printf '%s' "$project_containers" | tr '\n' ' ')"

runtime_policy="$(docker inspect --format '{{.State.Running}}|{{.HostConfig.ReadonlyRootfs}}|{{.HostConfig.Privileged}}|{{.HostConfig.NetworkMode}}|{{.HostConfig.PidMode}}|{{json .HostConfig.CapDrop}}|{{json .HostConfig.CapAdd}}|{{json .HostConfig.SecurityOpt}}|{{.HostConfig.PidsLimit}}' "$container_id")"
[ "$runtime_policy" = 'true|true|false|mobile-wireguard-egress||["ALL"]|["CAP_DAC_READ_SEARCH","CAP_NET_ADMIN","CAP_SETGID","CAP_SETUID"]|["no-new-privileges:true"]|32' ] || \
    die "the VPN container hardening policy drifted: $runtime_policy"

mount_policy="$(docker inspect --format '{{len .Mounts}}|{{range .Mounts}}{{.Type}}|{{.Destination}}|{{.RW}}{{end}}' "$container_id")"
[ "$mount_policy" = '1|bind|/run/secrets/wg0.conf|false' ] || \
    die "the VPN container mount boundary drifted: $mount_policy"

[ "$(docker port "$container_id" 443/udp)" = '0.0.0.0:443' ] || \
    die "the VPN container publication is not exactly 0.0.0.0:443/udp"
[ "$(docker port "$container_id" | grep -c .)" -eq 1 ] || \
    die "the VPN container publishes more than 443/udp"

network_policy="$(docker inspect --format '{{len .NetworkSettings.Networks}}|{{with index .NetworkSettings.Networks "mobile-wireguard-egress"}}{{.IPAddress}}/{{.IPPrefixLen}}|{{.Gateway}}|{{.GwPriority}}|{{index .DriverOpts "com.docker.network.endpoint.ifname"}}{{end}}' "$container_id")"
[ "$network_policy" = '1|172.30.77.2/29|172.30.77.1|1|outer0' ] || \
    die "the VPN network attachment drifted: $network_policy"
[ "$(docker network inspect --format '{{json .IPAM.Config}}' mobile-wireguard-egress)" = \
  '[{"Subnet":"172.30.77.0/29","Gateway":"172.30.77.1"}]' ] || \
    die "the egress network IPAM drifted"
[ "$(docker exec "$container_id" ip -4 route show default)" = 'default via 172.30.77.1 dev outer0 ' ] || \
    die "the VPN default route is not exclusively outer0"
live_interfaces="$(docker exec "$container_id" ip -o link show | awk -F': ' '{ sub(/@.*/, "", $2); print $2 }' | LC_ALL=C sort | tr '\n' ' ')"
[ "$live_interfaces" = 'lo outer0 wg0 ' ] || \
    die "the VPN namespace must contain exactly lo, outer0, and wg0: $live_interfaces"

pid1_policy="$(docker exec "$container_id" sh -ec '
    awk '\''
        /^Uid:/ { print "uid=" $2 "," $3 "," $4 "," $5 }
        /^Gid:/ { print "gid=" $2 "," $3 "," $4 "," $5 }
        /^CapPrm:/ { print "permitted=" $2 }
        /^CapEff:/ { print "effective=" $2 }
        /^NoNewPrivs:/ { print "no-new-privs=" $2 }
    '\'' /proc/1/status
')"
printf '%s\n' "$pid1_policy" | grep -Fx 'uid=65534,65534,65534,65534' >/dev/null
printf '%s\n' "$pid1_policy" | grep -Fx 'gid=65534,65534,65534,65534' >/dev/null
printf '%s\n' "$pid1_policy" | grep -Fx 'permitted=0000000000000000' >/dev/null
printf '%s\n' "$pid1_policy" | grep -Fx 'effective=0000000000000000' >/dev/null
printf '%s\n' "$pid1_policy" | grep -Fx 'no-new-privs=1' >/dev/null

[ "$(docker exec "$container_id" wg show wg0 listen-port)" = 443 ] || \
    die "WireGuard is not listening on its one configured port"

docker exec "$container_id" sh -c 'nft list table inet vpn_filter; nft list table ip vpn_nat' \
    > "$temporary_dir/ruleset"
diff -u "$project_dir/tests/expected-ruleset.txt" "$temporary_dir/ruleset" || \
    die "the live firewall differs from the reviewed tests/expected-ruleset.txt"

# Besides the two project tables, Docker keeps its own iptables-nft "ip nat"
# table for the embedded DNS resolver of user-defined networks: base chains
# only on the output and postrouting hooks, and only rules that concern
# 127.0.0.11. A tunnel peer cannot reach that address, because the kernel drops
# a peer's packets to it as martians. The table must equal the reviewed listing
# below exactly once the resolver's two random source ports and the packet
# counters are masked, so any other hook, chain, rule, or verdict fails. The
# listing is written by the host's Docker and iptables-nft and printed in the
# pinned nftables format; if any of those changes it, review and update it here.
[ "$(docker exec "$container_id" nft list tables | LC_ALL=C sort | tr '\n' ' ')" = 'table inet vpn_filter table ip nat table ip vpn_nat ' ] || \
    die "the VPN namespace must contain exactly the two project tables and Docker's DNS table"
docker_nat="$(docker exec "$container_id" nft list table ip nat)"
printf '%s\n' "$docker_nat" | sed \
    -e 's/ sport [0-9][0-9]* / sport N /' \
    -e 's/ counter packets [0-9][0-9]* bytes [0-9][0-9]* / counter packets N bytes N /' \
    > "$temporary_dir/docker-nat"
cat > "$temporary_dir/docker-nat-expected" <<'EOF'
table ip nat {
	chain DOCKER_OUTPUT {
		ip daddr 127.0.0.11 tcp dport 53 counter packets N bytes N xt target "DNAT"
		ip daddr 127.0.0.11 udp dport 53 counter packets N bytes N xt target "DNAT"
	}

	chain OUTPUT {
		type nat hook output priority dstnat; policy accept;
		ip daddr 127.0.0.11 counter packets N bytes N jump DOCKER_OUTPUT
	}

	chain DOCKER_POSTROUTING {
		ip saddr 127.0.0.11 tcp sport N counter packets N bytes N xt target "SNAT"
		ip saddr 127.0.0.11 udp sport N counter packets N bytes N xt target "SNAT"
	}

	chain POSTROUTING {
		type nat hook postrouting priority srcnat; policy accept;
		ip daddr 127.0.0.11 counter packets N bytes N jump DOCKER_POSTROUTING
	}
}
EOF
diff -u "$temporary_dir/docker-nat-expected" "$temporary_dir/docker-nat" || \
    die "Docker's namespace NAT table differs from the reviewed embedded-DNS listing"

printf 'Host listener inventory: exact match (%s non-loopback socket(s)).\n' \
    "$(wc -l < "$temporary_dir/actual" | tr -d ' ')"
printf 'VPN container boundary: exact match; steady-state UID/GID 65534, zero capabilities.\n'
printf 'Endpoint: %s:443/udp\n' "$(endpoint_host)"
