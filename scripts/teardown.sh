#!/bin/sh
set -eu

script_dir="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
. "$script_dir/common.sh"

# Stopping the container removes wg0, its namespace-local firewall, and the
# published UDP/443 socket together. Removing the project also removes its
# egress network. Nothing outside this Compose project is touched.
compose down --remove-orphans

printf 'VPN removed.\n'
