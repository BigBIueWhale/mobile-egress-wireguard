# Security model

## Public protocol surface

This project owns exactly one non-loopback host socket:
`0.0.0.0:443/udp`. It does not publish TCP, IPv6, HTTP, SSH, DNS, metrics, an
administration interface, or a fallback protocol. The public parser and
cryptographic data plane are the WireGuard implementation in the host's
security-updated Linux kernel. Unknown or unauthenticated packets do not create
an authenticated tunnel or receive a useful application response.

UDP/443 is selected for availability on mobile networks that carry QUIC. The
traffic remains ordinary WireGuard and is not disguised as QUIC or HTTPS. A
network that blocks UDP or WireGuard can block this service; there is no silent
downgrade to a larger or weaker protocol.

## Authentication and mobile recovery

Every device has an independent Curve25519 private key and a distinct 256-bit
pre-shared key. The server grants that peer exactly one tunnel source address.
The pre-shared key adds symmetric-key material without replacing WireGuard's
public-key identity.

`PersistentKeepalive = 25` keeps carrier-NAT mappings usable. WireGuard learns a
peer's new address only from authenticated packets after Wi-Fi/cellular
transitions, public-address changes, tunnels, train dead zones, or sleep/wake.
MTU 1280 trades a little peak efficiency for reliable delivery through nested
or unusually constrained mobile paths.

There is no post-authentication rate limit and no destination blocklist. An
enrolled device receives unrestricted IPv4 forwarding, including home-LAN
destinations the host can route to. That is intentional: a compromised enrolled
device is trusted like a device on the home network. Revoke a lost or
compromised identity immediately.

Clients route both `0.0.0.0/0` and `::/0` into the interface, but this server
does not forward IPv6. IPv6 is unavailable instead of leaking around the
tunnel. DNS uses Quad9's IPv4 resolvers and therefore exits through the same
IPv4 tunnel.

There is exactly one endpoint and no ordered fallback list. It is read from the
ignored, one-line `config/endpoint` file after being supplied through the
mandatory `--endpoint` initialization or endpoint-update argument. There is no
built-in or environment-selected endpoint. Endpoint rendering requires an
IPv4 result and rejects an IPv6-only deployment.

## Container boundary

The service container:

- has a read-only root filesystem plus tiny `noexec`, `nosuid`, `nodev` tmpfs
  mounts;
- has no Docker socket, host network namespace, host PID namespace, device,
  module tree, or general host-filesystem mount;
- mounts only the generated server configuration, read-only;
- starts with `NET_ADMIN`, `DAC_READ_SEARCH`, `SETUID`, and `SETGID`, after
  dropping every other capability; `DAC_READ_SEARCH` reads the mode-0600
  configuration and the set-ID pair is used once to become UID/GID 65534;
- applies a default-deny nftables policy inside its isolated namespace, creates
  `wg0`, reads the one configuration, and drops its identity;
- runs steady-state PID 1 as UID/GID 65534 with zero permitted/effective
  capabilities and `no_new_privs=1`;
- has no userspace process accepting network connections after startup,
  apart from Docker's embedded DNS resolver for the namespace at `127.0.0.11`,
  which a tunnel peer cannot reach; and
- bounds PIDs and rotates Docker logs.

It has exactly one Docker interface, `outer0`, with the fixed address
`172.30.77.2/29` and the only default route. The entrypoint refuses to start if
the namespace contains any other interface. Namespace input is default-drop;
only UDP/443 is accepted on `outer0`.

The startup capabilities are scoped to the container's network namespace. The
kernel WireGuard interface and socket remain there after PID 1 drops every
capability and becomes UID/GID 65534. The host receives ordinary Docker
bridge/NAT state for the declared publication;
the project never edits the host's global nftables policy, routes, sysctls,
Docker daemon configuration, or boot services.

## Process model

There is intentionally no Docker health check: a health command would be a new
root process inheriting the container's startup capability set on every probe.
Startup is fail-loud, PID 1 cannot outlive its network namespace, Docker restarts
it after process failure, and `audit-host.sh` performs the explicit privileged
state check only when an administrator requests it.

The separate tools image contains QR and HTTPS clients. It is not part of the
default Compose profile and publishes no ports. Key creation and QR generation
run it with no network and no capabilities. End-to-end smoke testing gives
`NET_ADMIN` only to a short-lived test namespace.

## Namespace firewall

Input to the service namespace is default-deny. It accepts only:

- UDP/443 on the outer interface;
- essential ICMP error messages for path behavior; and
- ICMP echo to the tunnel gateway from authenticated tunnel source addresses.

No TCP or UDP administration service is reachable in the VPN container through
`wg0`. Forwarding is default-deny except authenticated tunnel IPv4 traffic
toward the outer interface and its established/related replies. The only
address translation is source NAT for `10.77.0.0/24` leaving `outer0`; there is
no destination NAT and no special route.

This is not an Internet/LAN destination policy. Authenticated traffic can still
reach any address Docker and the host route normally, including the home LAN;
no arbitrary IP denylist is hidden in the ruleset.

Docker also keeps its own iptables-nft `ip nat` table in the namespace for the
embedded DNS resolver of user-defined networks. It has base chains only on the
`output` and `postrouting` hooks, and every rule in it matches only traffic to
or from `127.0.0.11`. A peer's packets to `127.0.0.11` are dropped by the
kernel as martians, so peers cannot reach it. `audit-host.sh` compares that
table exactly with a reviewed listing after masking only the resolver's two
random source ports and the packet counters, so any other hook, chain, rule,
or verdict fails the audit. The two project tables must equal the reviewed
`tests/expected-ruleset.txt` exactly.

`tests/expected-ruleset.txt` is `nft list` output in the pinned nftables
version's own format, not a copy of `container/vpn.nft`. Any refresh of the
nftables pin, and any edit to `container/vpn.nft`, must regenerate it and
re-review it line by line. Forgetting fails safely: the boot test prints the
difference and fails, and `deploy.sh` stops there before it replaces the
running container. The listing holds no counters. Adding `counter` statements
would make it change with traffic, so both exact comparisons, in
`tests/boot.sh` and `audit-host.sh`, would first have to mask the counter
values. The reviewed Docker table listing in `audit-host.sh` likewise depends
on the pinned nftables and on the host's Docker and iptables-nft; a change to
any of them fails the audit until the new table is reviewed and the listing
updated.

## Reproducible dependency boundary

The Dockerfile pins:

- the Dockerfile frontend by digest;
- the Alpine multi-architecture image index by digest;
- every APK revision added in the patched base, build, runtime, and tools
  dependency closures; and
- the WireGuard tools source version and SHA-256 digest.

`wireguard-tools v1.0.20260223` is compiled from the vendored upstream release
archive after its digest is checked. The detached upstream signature is
included. It was verified with Jason A. Donenfeld's WKD-published key whose
fingerprint is:

```text
AB99 42E6 D4A4 CFC3 4126 20A7 49FC 7012 A5DE 03AE
```

The build disables `wg-quick`, systemd units, and shell completion and copies
only the stripped `wg` executable into the runtime stage. It does not clone a
repository or execute a network-fetched source tree during the build.

Pinning means the image receives no security fix by itself: refresh the base
digest and every APK revision, then redeploy, when Alpine publishes fixes for
any pinned package. A new nftables revision also means regenerating the
reviewed ruleset listing, as described under the namespace firewall. The
runtime packages parse only local startup input, but they are kept current all
the same.

The data plane deliberately follows the host's in-tree kernel rather than
freezing an out-of-tree module. The operator remains responsible for timely
host kernel security updates. Alpine may eventually retire pinned APK revisions
from its ordinary mirror; indefinite rebuilding then requires an archival
mirror, but no version may be silently substituted.

## Secrets

`secrets/`, `clients/`, and `revoked/` are mode 0700 and ignored by Git. Files
inside are mode 0600. A client `.conf` or QR code contains everything required
to impersonate that identity. Do not put those files in a repository, chat,
email, cloud photo backup, or screenshot.

The running service sees only the server configuration. Client private keys
are never mounted in it. Administrative scripts avoid printing private keys;
`wg show` does not reveal the interface private key.

Deleting a local profile does not delete a copy already imported by a device.
Revocation removes its public identity from the server. The script keeps a
recoverable ignored archive rather than destroying credentials implicitly.

## Host listener accountability

On a DMZ host, the absence of a blanket input firewall is acceptable only when
every non-loopback bind is intentional and owned. The ignored
`config/public-listeners.tsv` is an exact local allowlist. `audit-host.sh` fails
if the host gains or loses any TCP/UDP listener, and separately verifies this
project's container name, image identity, publication, mounts, namespace,
capabilities, PID limit, steady-state UID/GID, and WireGuard port.
It also verifies that the project holds no other container, the exact
interface set, the egress network's address plan, the default route, and that
the namespace firewall forwards and translates nothing beyond the egress path.

Rows labeled `external:<owner>` are assertions that another project owns and
secures that listener. This repository does not probe, modify, restart, or
certify those external services. The model mirrors
[BigBIueWhale/personal_server](https://github.com/BigBIueWhale/personal_server):
make public surface explicit and fail on unexplained drift, while keeping each
service's security proof with its owner.

Docker-group membership is root-equivalent. Only trusted administrators may
operate this project.

## Deliberate limitations

- No censorship-resistance or protocol camouflage is claimed.
- No IPv6 egress is provided.
- No multi-server failover or endpoint fallback exists.
- Availability still depends on the host, router, DNS, public IPv4 address,
  carrier policy, and the mobile OS keeping the tunnel enabled.
- A container is defense in depth, not a boundary against a hostile host kernel
  or root-equivalent Docker operator.
