# Mobile egress WireGuard

This project exposes one deliberately fixed VPN mode: standard WireGuard over
`UDP/443` with unrestricted IPv4 egress through the host, which includes the
host's home LAN and the Internet. A phone or computer uses the official
WireGuard client. The service is self-contained: it depends on no other
container and runs as a single container on the host. There is no port
allowlist, web UI, control API, alternate transport, obfuscation layer, or
protocol fallback.

The deployment is location-neutral. Its endpoint, keys, device profiles, QR
codes, and host-specific listener inventory are local ignored files, so the
repository can be published without publishing access credentials or tying the
software to one operator, domain, address, or country.

## Design in one minute

- The host's in-tree Linux WireGuard module handles public packets.
- The only userspace WireGuard component is `wireguard-tools v1.0.20260223`,
  compiled from the authenticated source archive vendored in this repository.
- Docker publishes exactly `0.0.0.0:443/udp`, and the service is the only
  container in its Compose project.
- Each device receives its own Curve25519 key and 256-bit pre-shared key.
- `PersistentKeepalive = 25` and an MTU of 1280 favor recovery across sleep,
  underground sections, train dead zones, and Wi-Fi/cellular address changes.
- An authenticated device gets the host's existing LAN/Internet reachability
  and nothing else: one forwarding path, from `wg0` to the single outer
  interface, with source NAT to the host.
- The container drops to UID/GID 65534 with zero capabilities after creating
  the interface and installing its namespace-local firewall.
- Nothing writes global host sysctls, nftables rules, routes, service units, or
  files under `/etc`. `scripts/teardown.sh` removes the container, its
  namespace-local state, and its egress network.

See [SECURITY.md](SECURITY.md) for exact trust boundaries and limitations.

## Requirements

- A Linux host whose kernel includes WireGuard.
- Docker Engine with the Compose v2 plugin.
- A public IPv4 path to this host. Forward only UDP/443 when using an ordinary
  router. If the host is in a router DMZ, every unrelated non-loopback listener
  must be independently understood and secured.
- An IPv4 DNS name is recommended. This deliberately IPv4-only deployment
  should not publish an AAAA record for that name.

## First deployment

Pass the public DNS name or IPv4 address explicitly during initialization. The
`--endpoint` argument is mandatory: there is no environment-variable, example-
file, or built-in endpoint fallback. It contains no port and no fallback list.

Review the host's complete non-loopback listening surface. The snapshot command
only prints a candidate; it never approves listeners for you:

```sh
./scripts/audit-host.sh --print-candidate
cp config/public-listeners.example.tsv config/public-listeners.tsv
```

Edit `config/public-listeners.tsv` with your preferred editor.

Keep exactly one `this-project` row for `0.0.0.0:443/udp`. Every other row must
be labeled `external:<owning-project-or-service>`. The local inventory is
ignored because it describes a particular machine. This convention follows
the explicit-listener philosophy used by
[BigBIueWhale/personal_server](https://github.com/BigBIueWhale/personal_server):
unknown public listeners are failures; an inventory is attribution, not a
substitute for securing the owning service.

Initialize with the required endpoint argument:

```sh
./scripts/init.sh --endpoint vpn.example.com
```

The command refuses to overwrite existing server keys. It creates private local
artifacts under `secrets/` and `clients/`, validates the assembled server
configuration in a throw-away network namespace, and never prints key material.
It also stores the validated endpoint in the ignored, mode-`0600` local
`config/endpoint` file for later client creation and public smoke tests.
With no client names after the required endpoint, it creates separate `android`
and `ios` identities. Explicit names may instead follow the endpoint argument.

## Connect Android or iOS

Get the official WireGuard application from
<https://www.wireguard.com/install/>.

On Android, choose **+ → Scan from QR code** and scan
`clients/android.png`. On iPhone or iPad, choose **Add a tunnel → Create from QR
code** and scan `clients/ios.png`. The adjacent `.conf` files are equivalent
imports for mobile or desktop clients.

Do not import one profile into multiple devices. WireGuard securely roams a
peer to its most recently authenticated network endpoint, so two devices using
one identity will displace each other. Create a distinct client instead:

```sh
./scripts/add-client.sh laptop
```

Every client `.conf` and QR image contains a private key and pre-shared key.
Treat either file as a complete access credential.

## Operations

```sh
./scripts/status.sh
./scripts/audit-host.sh
./tests/static.sh
./tests/boot.sh

./scripts/smoke-test.sh android internal
./scripts/smoke-test.sh android public

./scripts/add-client.sh laptop
./scripts/render-qr.sh laptop
./scripts/revoke-client.sh lost-phone

./scripts/deploy.sh
./scripts/teardown.sh
```

The internal smoke test creates an ephemeral client network namespace and tests
an authenticated tunnel directly through the Docker bridge. It uses the named
client's real identity, so while it runs the server roams that peer to the test
namespace; the device itself recovers with its next keepalive. The public mode
uses the configured DNS endpoint and additionally tests the router's public
path when NAT loopback is available. A public-mode failure from inside the home
network is inconclusive on routers without NAT loopback; test from cellular as
well.

`boot.sh` starts the runtime image with the service's exact capabilities and
mounts inside a disposable namespace that has no Docker network and a
throw-away key. It requires the loaded firewall to equal the reviewed listing
in `tests/expected-ruleset.txt` exactly, the WireGuard socket to be UDP/443,
and PID 1 to settle as UID/GID 65534 with zero capabilities. It sends no
traffic: forwarding and NAT are proven by the exact ruleset, not exercised.
`audit-host.sh` makes the same exact comparison against the live container,
and also compares Docker's embedded-DNS NAT table in the namespace with a
reviewed listing.

The reviewed listing is `nft list` output in the pinned nftables version's
format. Refreshing the nftables pin or editing `container/vpn.nft` therefore
means regenerating `tests/expected-ruleset.txt` and reviewing the change; until
then the boot test fails and `deploy.sh` stops before replacing the running
container. The listing has no counters: adding `counter` statements would
require masking them in both comparisons first. See
[SECURITY.md](SECURITY.md#namespace-firewall).

`deploy.sh` is the update path for an initialized installation. It builds the
pinned images, runs the boot test, derives the expected WireGuard public key
from the existing ignored `secrets/server.conf`, and recreates this Compose
project together with its egress network. It then proves the configuration
digest and public key are unchanged. Existing clients therefore keep working
with the same server identity.

Deployment replaces the running container, and there is no previous image to
roll back to. Run it from a session that does not depend on the tunnel, then
confirm on a real device: a fresh handshake in `status.sh`, and the device
reaching both the Internet and a LAN host through the tunnel. Long-lived TCP
sessions through the tunnel may need to reconnect.

`teardown.sh` removes the Compose project: the container, its namespace-local
WireGuard interface and firewall, the published socket, and the egress network.

`status.sh` displays handshakes and traffic counters without revealing the
server private key. A recent handshake after a phone enables the tunnel proves
authentication; checking the phone's observed public address confirms routing.

To intentionally change the one endpoint, supply the new value as a required
argument. The command updates the ignored local setting, rewrites the exact
single `Endpoint` line, and regenerates every local QR image:

```sh
./scripts/render-client-endpoints.sh --endpoint new-vpn.example.com
```

Already imported devices keep their old endpoint until the profile is edited
or reimported.

Revocation removes a peer from the active server configuration and recreates
the VPN container. For recoverability, its local credential files move to
`revoked/`; delete that archive separately when recovery is no longer wanted.

## Why UDP WireGuard

WireGuard is connectionless and updates a peer's network address only after an
authenticated packet. It therefore handles ordinary mobile address changes
without rebuilding a TCP session or creating TCP-over-TCP failure modes. A
25-second keepalive maintains typical carrier-NAT state, while MTU 1280 avoids
many nested-path fragmentation failures.

UDP/443 is often carried for QUIC, but this service does not impersonate QUIC
or HTTPS. Networks that block all UDP or identify and block WireGuard will stop
the tunnel. Adding a covert transport or TCP fallback would be a different
security design with more code and parsers; this repository intentionally does
not do that.

## Public-repository hygiene

Git ignores all of the following deployment state:

- `config/endpoint` and `config/public-listeners.tsv`;
- every server key and generated server configuration under `secrets/`;
- every client profile and QR image under `clients/`;
- revoked credentials and temporary audit output.

Before publishing, run `./tests/static.sh` and inspect `git status --ignored`.
The test rejects personal endpoint/location strings, mutable image tags,
privileged or host-network containers, and accidental tracking of local state.
Searching for the endpoint's resolved address needs DNS. When the name does not
resolve, for example offline, the test says that this search was skipped
instead of reporting a full pass; run it again online before publishing.

The project files are dedicated to the public domain under [LICENSE](LICENSE).
The vendored WireGuard source retains its upstream GPL-2.0 license; see
[THIRD_PARTY.md](THIRD_PARTY.md).
