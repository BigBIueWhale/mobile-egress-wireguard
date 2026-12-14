#!/bin/sh
set -eu

project_dir="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
cd "$project_dir"

# Run a search that must find nothing. A match fails, and so does any other
# exit status, so a missing or broken search tool can never pass silently.
must_not_match() {
    description="$1"
    shift
    if "$@"; then
        printf '%s\n' "$description" >&2
        exit 1
    else
        status=$?
    fi
    [ "$status" -eq 1 ] || {
        printf 'search failed with exit status %s: %s\n' "$status" "$1" >&2
        exit 1
    }
}

for script in container/*.sh scripts/*.sh tests/*.sh; do
    sh -n "$script"
done

[ "$(git branch --show-current)" = master ] || {
    printf 'the public project must remain on the master branch\n' >&2
    exit 1
}

docker compose --project-directory "$project_dir" \
    --file "$project_dir/compose.yaml" config --quiet

must_not_match 'forbidden mutable or host-privileged construct found' \
    grep -En '(^|[^[:alpha:]])(latest|privileged:[[:space:]]*true|network_mode:[[:space:]]*host|pid:[[:space:]]*host|SYS_ADMIN|/var/run/docker.sock|/run/docker.sock)' \
    Dockerfile compose.yaml

must_not_match 'Dockerfile input override found; release inputs must be literal and reviewed' \
    grep -En '^(ARG|ENV)[[:space:]]' Dockerfile

grep -Fqx '# syntax=docker/dockerfile:1.8@sha256:e87caa74dcb7d46cd820352bfea12591f3dba3ddc4285e19c7dcd13359f7cefd' Dockerfile
grep -Fq 'FROM alpine:3.24.4@sha256:f59abe656b692d901e184be3445e084786602108599d2a51d229c0f5a48c71bf AS patched-base' Dockerfile

unpinned_apks="$(awk '
    /^RUN apk add / { in_apk = 1 }
    in_apk {
        line = $0
        continued = sub(/\\$/, "", line)
        count = split(line, words, /[[:space:]]+/)
        for (i = 1; i <= count; i++) {
            word = words[i]
            if (word == "" || word == "RUN" || word == "apk" || word == "add" || word ~ /^--/) continue
            if (word !~ /^[A-Za-z0-9+_.-]+=[A-Za-z0-9+_.-]+$/) print word
        }
        if (!continued) in_apk = 0
    }
' Dockerfile)"
[ -z "$unpinned_apks" ] || {
    printf 'unpinned APK token(s):\n%s\n' "$unpinned_apks" >&2
    exit 1
}

published_count="$(docker compose --project-directory "$project_dir" \
    --file "$project_dir/compose.yaml" config --format json |
    awk 'BEGIN { count=0 } /"published": "443"/ { count++ } END { print count }')"
[ "$published_count" -eq 1 ]

compose_rendered="$(docker compose --project-directory "$project_dir" --file compose.yaml config)"
printf '%s\n' "$compose_rendered" | grep -Fq 'host_ip: 0.0.0.0'
printf '%s\n' "$compose_rendered" | grep -Fq 'protocol: udp'
printf '%s\n' "$compose_rendered" | grep -Fq 'read_only: true'
printf '%s\n' "$compose_rendered" | grep -Fq 'no-new-privileges:true'
printf '%s\n' "$compose_rendered" | grep -Fq 'interface_name: outer0'
[ "$(docker compose --project-directory "$project_dir" --file compose.yaml config --services)" = vpn ] || {
    printf 'the default Compose profile must contain exactly the vpn service\n' >&2
    exit 1
}
must_not_match 'the VPN firewall must not translate destinations; egress masquerade only' \
    grep -En 'dnat|snat|redirect' container/vpn.nft
grep -Fq 'oifname "outer0" ip saddr 10.77.0.0/24 masquerade' container/vpn.nft

# The VPN is self-contained: no companion container, borrowed network
# namespace, extra Docker attachment, reserved transit address, or raw-socket
# capability may return.
must_not_match 'a removed integration or its capability/address reappeared' \
    git grep -n -i -e haggai -e NET_RAW -e route_localnet -e '169\.254\.' \
    -e '172\.30\.77\.[3-7]' -- . ':!tests/static.sh'

(cd vendor/wireguard-tools && sha256sum --check CHECKSUMS.sha256)

git check-ignore --quiet config/endpoint
git check-ignore --quiet config/public-listeners.tsv
git check-ignore --quiet secrets/server.key
git check-ignore --quiet clients/android.conf
git check-ignore --quiet revoked/example.client.conf

tracked_local_paths="$(git ls-files -- config/endpoint config/public-listeners.tsv \
    'secrets/*' 'clients/*' 'revoked/*')"
tracked_local_state="$(printf '%s\n' "$tracked_local_paths" | awk '!/\/[.]gitkeep$/')"
[ -z "$tracked_local_state" ] || {
    printf 'deployment-local endpoint, inventory, or credential is tracked:\n%s\n' \
        "$tracked_local_state" >&2
    exit 1
}

if ./scripts/init.sh >/dev/null 2>&1; then
    printf 'initialization accepted a missing required endpoint argument\n' >&2
    exit 1
fi

if ./scripts/render-client-endpoints.sh >/dev/null 2>&1; then
    printf 'endpoint rendering accepted a missing required endpoint argument\n' >&2
    exit 1
fi

# The endpoint's resolved IPv4 addresses must not be published either. Only
# getent's "not found" status 2, which an offline host or an unknown name
# produces, skips that search: initialization and deployment run this test and
# must still work without DNS, and a name that resolves to nothing has no
# address to leak. The skip is reported, and the final line then does not
# claim a complete pass. Any other getent failure stops the test.
endpoint_address_scan=complete
if [ -f config/endpoint ]; then
    deployment_endpoint="$(sed -n '1p' config/endpoint)"
    if [ -n "$deployment_endpoint" ]; then
        must_not_match 'the local deployment endpoint appears in tracked content' \
            git grep -Fn -- "$deployment_endpoint"

        if resolved_hosts="$(getent ahostsv4 "$deployment_endpoint")"; then
            resolved_addresses="$(printf '%s\n' "$resolved_hosts" | awk '{ print $1 }' | LC_ALL=C sort -u)"
            [ -n "$resolved_addresses" ] || {
                printf 'endpoint resolution reported success without an address\n' >&2
                exit 1
            }
            for resolved_address in $resolved_addresses; do
                must_not_match 'the endpoint resolved address appears in tracked content' \
                    git grep -Fn -- "$resolved_address"
            done
        else
            resolve_status=$?
            [ "$resolve_status" -eq 2 ] || {
                printf 'endpoint resolution failed with exit status %s\n' "$resolve_status" >&2
                exit 1
            }
            endpoint_address_scan=skipped
            printf 'notice: the endpoint did not resolve, so its addresses were NOT searched for in tracked content; rerun online before publishing\n' >&2
        fi
    fi
fi

must_not_match 'runtime fallback or environment-selected server configuration found' \
    grep -rEn 'WG_CONFIG|\$\{[^}]*:-[^}]*\}' container compose.yaml

for directory in secrets secrets/peers clients revoked; do
    [ "$(stat -c '%a' "$directory")" = 700 ] || {
        printf '%s must be mode 0700\n' "$directory" >&2
        exit 1
    }
done

# Captured in an assignment rather than piped, so a find error stops the test.
loose_private_files="$(find secrets clients revoked -type f ! -name .gitkeep ! -perm 600 -print)"
[ -z "$loose_private_files" ] || {
    printf 'private file(s) not mode 0600:\n%s\n' "$loose_private_files" >&2
    exit 1
}

if [ "$endpoint_address_scan" = complete ]; then
    printf 'Static and publication-safety checks passed.\n'
else
    printf 'Static checks passed, but the publication-safety search for the endpoint'\''s resolved addresses was skipped (see the notice above).\n'
fi
