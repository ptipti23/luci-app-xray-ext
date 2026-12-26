# Xray Extender

A LuCI companion for `luci-app-xray`. Xray Extender adds subscription management, server health monitoring, backup server management, automatic failover, runtime outbound control and configurable BitTorrent routing.

The extension works alongside the original `luci-app-xray` package. It does not replace Xray-core or its configuration interface.

## Features

- **Subscription management** — import and update server subscriptions, track subscription metadata and handle missing or changed servers.
- **Multiple subscription formats** — plain-text URI lists, Base64-encoded URI lists and JSON Xray configurations.
- **Router identity** — include router hardware and software information in subscription requests.
- **Candidate health confirmation** — apply updated server parameters to the running Xray instance and wait for health confirmation before committing persistent configuration.
- **Adaptive subscription retries** — retry ordinary update failures every five minutes during the first hour, then once per hour until recovery.
- **Smart manual refresh** — refresh only failed subscriptions during the initial retry window, then allow a full refresh of all enabled subscriptions.
- **Server health monitoring** — monitor primary and backup servers, with configurable confirmation thresholds to avoid reacting to short-lived state changes.
- **Automatic failover** — dynamically add backup outbounds when a primary group becomes unavailable and remove them when normal operation is restored.
- **Runtime outbound management** — inspect, add and remove Xray outbounds without restarting Xray.
- **Balancer monitoring** — inspect current balancer selections and runtime outbound membership.
- **BitTorrent routing** — choose between `off`, `direct` and `selected` modes, with separate TCP and UDP routing paths.
- **Torrent server selection** — use dedicated TCP/UDP balancers and per-server runtime outbounds for the servers selected for BitTorrent traffic.
- **Torrent monitoring** — view selected servers, Observatory ping/status and cumulative TCP/UDP download and upload counters.
- **Resolver settings** — configure DNS resolution strategies and DNS servers for imported nodes.
- **Direct subscription downloads** — optionally fetch subscription URLs outside Xray transparent proxying.
- **Upstream compatibility patches** — apply guarded, repeatable patches required by the installed `luci-app-xray` version.

## Runtime architecture

The main daemon is written in Lua and runs independently of the LuCI page.

```text
LuCI interface
     |
     | ubus
     v
xray_extd daemon
     |
     +---- Subscription downloader
     |
     +---- Subscription parsers
     |
     +---- Subscription retry manager
     |
     +---- Candidate APPLY / HEALTH / COMMIT
     |
     +---- Server health monitoring
     |
     +---- Failover management
     |
     +---- Runtime outbound management
                 |
                 v
            xray_grpc.so
                 |
                 | gRPC
                 v
             Xray-core
```

The daemon uses the native Lua/C gRPC module for runtime operations. Supported outbound configurations are built directly as protobuf messages. The CLI is retained as a fallback for configurations that the native builder explicitly reports as unsupported.

### Runtime ADO and RMO

- **ADO** — Add Outbound: add an outbound to the running Xray instance.
- **RMO** — Remove Outbound: remove an outbound from the running Xray instance.

Native ADO builders currently cover VLESS, Hysteria 2 and Shadowsocks 2022 configurations. Unsupported settings may use the CLI fallback.

RMO and ADO operations are verified against the actual runtime outbound list. A successful API response alone is not treated as sufficient confirmation.

Successful operations are logged with the tag, protocol, transport, security type, server address and execution method.

## Subscriptions

### Supported input formats

Subscriptions may contain:

- Plain-text protocol URI lists.
- Base64-encoded URI lists.
- JSON arrays containing Xray configuration objects.
- A single JSON Xray configuration object.

Supported subscription protocols include:

- VLESS (`vless://`)
- Hysteria 2 (`hysteria2://`)
- Shadowsocks (`ss://`)

JSON subscriptions support VLESS, Hysteria 2 and Shadowsocks outbound configurations.

Standard protocol settings are stored in the corresponding `luci-app-xray` UCI fields. Additional configuration is retained in `custom_config` where appropriate.

Duplicate server aliases are matched by occurrence index rather than by alias alone. This helps preserve the correct relationship between subscription entries and existing UCI sections.

The URI parser tracks unsupported entries. When a subscription contains protocols or non-comment lines that cannot be safely interpreted, the parser marks the result as unsafe for automatic deletion. This prevents an incomplete parse from being treated as proof that existing servers have disappeared from the subscription.

### Download and update pipeline

Subscription downloads use an asynchronous `uloop.process` pipeline:

1. Up to three downloads can run concurrently.
2. Results are processed sequentially.
3. Each subscription is tracked independently by its subscription ID (`ext_id`).
4. Each successful download and parse produces an update plan.
5. The candidate configuration is staged and applied to the running Xray instance.
6. Applicable runtime server groups are monitored before persistent changes are committed.

The candidate update follows this sequence:

```text
PLAN → APPLY → HEALTH → COMMIT
```

**PLAN** builds the update plan by comparing the received subscription with the existing configuration.

**APPLY** stages the candidate UCI changes and updates the relevant running Xray outbounds through RMO/ADO. The candidate is not yet committed to persistent UCI configuration.

**HEALTH** waits for the relevant selected server groups to confirm stable availability. Torrent outbounds do not participate in this confirmation.

**COMMIT** saves the staged configuration only after the required health checks have succeeded.

If a subscription has no selected active outbounds that require health confirmation, the HEALTH wait is skipped and the update can be committed immediately.

Each download has a 60-second deadline. A timed-out process is terminated, followed by a forced kill if necessary.

The downloader separates response data from HTTP headers and diagnostic output.

### Candidate health confirmation

A successful download and APPLY operation do not automatically mean that the new subscription data is ready to be committed.

The daemon first updates the existing runtime outbounds with the candidate parameters through RMO/ADO. It then waits for the relevant health groups to confirm that the new parameters work.

For a primary subscription, the applicable groups are:

- `tcp_v4`
- `tcp_v6`
- `udp_v4`
- `udp_v6`

Only groups containing selected servers belonging to the subscription are included.

For a backup subscription, health confirmation uses the dedicated `backup_tcp_v4` probe group.

The default live confirmation threshold is nine consecutive `AVAILABLE` checks. A `DEAD` or `UNKNOWN` result resets the consecutive success count for that group. All applicable groups must reach their confirmation threshold before the transaction can be committed.

Torrent TCP and UDP outbounds are updated when selected, but they are not included in subscription HEALTH confirmation. They must not block a subscription commit.

The health confirmation window is limited to five minutes after the required runtime synchronization has completed.

If the candidate does not pass health confirmation within that window:

- The candidate is not committed to persistent UCI configuration.
- The currently applied runtime candidate is not restored to the previous server parameters.
- A new subscription fetch is queued immediately.
- The next candidate is applied and evaluated through the same process.

This avoids repeatedly restoring stale server parameters while a subscription provider is supplying updated connection data.

A subscription with no selected active servers does not need to wait for HEALTH confirmation.

### Automatic retry policy

Ordinary subscription update failures, such as download, parsing or APPLY failures, use an adaptive retry schedule:

- During the first hour after the initial failure, the daemon retries every five minutes.
- After one hour of continuous failures, the retry interval changes to once per hour.
- Hourly retries continue until the subscription is successfully updated.
- A successful update clears the retry history for that subscription.
- Retry state is maintained separately for each subscription, so one subscription recovering does not affect another subscription's retry schedule.

The ordinary retry schedule is separate from the candidate health timeout. When a candidate does not pass the five-minute HEALTH window, the next fetch is queued immediately rather than waiting for the ordinary download-failure interval.

The retry mechanism is independent of the regular subscription update interval. An enabled subscription can continue receiving failure retries even when its normal update interval is set to manual.

Retry state is stored in:

```text
/tmp/xray_ext/subscription_retry_state.json
```

The state survives daemon restarts but is temporary and is lost after a full router reboot.

### Manual refresh behaviour

The manual refresh button adapts its scope to the current retry state:

- If there are no subscriptions awaiting retry, all enabled subscriptions are refreshed.
- During the initial one-hour retry window, manual refresh targets only failed subscriptions.
- Once all recorded failures have entered the hourly cooldown phase, the next manual refresh targets all enabled subscriptions.
- Failed subscriptions that remain unavailable after a full manual refresh start a new one-hour retry window.
- Successfully updated subscriptions have their retry history cleared.

Manual refreshes do not disable the automatic retry mechanism. The daemon continues to maintain retry schedules independently.

This approach avoids repeatedly downloading healthy subscriptions during short recovery periods while still allowing a complete manual refresh after prolonged failures.

### Direct downloads

The **Download subscriptions directly (bypass Xray)** option runs subscription download commands under the dedicated `xrayext` account (UID/GID 666).

This account is excluded from Xray transparent proxying through `xray_core.general.uids_direct`. This allows subscription updates to continue even when the VPN tunnels are unavailable.

The option controls how downloads are executed; changing it does not require an Xray restart.

### Router identity in subscription requests

Subscription requests include router identity information supplied by the `xray_subscription_identity.lua` module.

The module prepares the request User-Agent and the following HTTP headers:

| Header | Information |
|---|---|
| `X-Hwid` | Router hardware identifier |
| `X-Device-Os` | Operating system identifier |
| `X-Ver-Os` | Operating system version |
| `X-Device-Model` | Router device model |

The daemon obtains the identity before starting a subscription download. If the identity module is unavailable or cannot provide the required values, the download is not started with incomplete identity headers.

### Subscription metadata

Subscription metadata is stored in each subscription section of `/etc/config/xray_ext` as a single JSON-valued `subscription_meta` option.

The subscription update timestamp is stored separately in `last_update`.

The legacy file:

```text
/etc/xray_ext/subscription_meta.json
```

is used only as a migration source for older installations. It is not the normal storage location for current subscription metadata.

During migration:

- Existing UCI metadata takes priority and is preserved.
- Missing metadata is restored from the legacy file using the subscription ID (`ext_id`).
- Staged UCI changes are committed before the legacy file is removed.
- If the legacy file cannot be read or decoded, migration is not considered successful.
- If legacy metadata exists but no subscription sections are configured, the file is retained.
- If staging or committing migrated metadata fails, the file is retained.
- If filesystem removal fails, the file remains in place.

The legacy file is removed only after the migration pass has processed the configured subscription sections and all required UCI changes have been committed successfully. Existing UCI metadata is not overwritten by older JSON values.

Metadata may contain the subscription title, web page URL, support URL, announcement text and user information such as upload, download, total traffic and expiration time.

## Health monitoring and failover

The daemon monitors primary and backup server groups independently.

Failover is designed to avoid reacting to a single failed or successful probe. Confirmation thresholds can be configured in `/etc/config/xray_ext`.

Relevant options include:

| Option | Purpose |
|---|---|
| `failover_dead_confirm` | Consecutive dead checks before activating failover |
| `failover_live_confirm` | Consecutive live checks before considering a group recovered |
| `subscription_dead_confirm` | Dead confirmation threshold for primary subscription health |
| `subscription_live_confirm` | Live confirmation threshold for primary subscription health |
| `backup_subscription_dead_confirm` | Dead confirmation threshold for backup subscription health |
| `backup_subscription_live_confirm` | Live confirmation threshold for backup subscription health |

The default confirmation values are three consecutive dead checks and nine consecutive live checks.

The daemon checks WAN link state before performing network-dependent work. WAN availability is based on the link state, not on a general Internet reachability test.

When a primary group is confirmed available again, stale scheduled `group_dead` subscription update requests are cancelled, including when no backup servers were available and failover was never activated.

This prevents unnecessary subscription downloads after a primary group recovers on its own.

**Important:** a server reported as alive by the current health checks is not necessarily capable of delivering usable application throughput. Connection health and real-world service quality are different measurements. Quality-aware failover remains a separate area for future development.

## BitTorrent routing

Xray Extender provides a dedicated routing mode for BitTorrent traffic. TCP and UDP are handled separately so that both transport types can use their own balancer and selected server set.

The `torrent_mode` option supports three modes:

- **`off`** — do not apply the dedicated BitTorrent routing policy.
- **`direct`** — send BitTorrent traffic through the `direct` outbound.
- **`selected`** — send BitTorrent TCP and UDP traffic through their dedicated balancers, using the servers selected in the LuCI interface.

In `selected` mode, each selected Xray server receives separate runtime outbounds for Torrent TCP and Torrent UDP. The daemon reconciles the desired outbounds with the running Xray instance using runtime Add Outbound (ADO) and Remove Outbound (RMO) operations.

The two transport paths remain independent, allowing their selected-server state and traffic counters to be monitored separately.

The Balancers page displays Torrent TCP and Torrent UDP information when `selected` mode is active. It includes the selected server, Observatory delay/status and cumulative traffic counters.

Traffic counters are totals accumulated since the current Xray process started, not instantaneous transfer speeds. The Direct traffic row remains available separately.

Torrent groups are not part of subscription HEALTH confirmation. Their monitoring and traffic routing are separate from the primary and backup server health checks.

### BitTorrent client ports

The LuCI settings helper shows matching port settings for µTorrent and qBittorrent. Use a fixed incoming connection port and configure the client's outgoing port range to match the values displayed by Xray Extender.

The current defaults are:

- Incoming connections: `42000`.
- Outgoing ports: `41000`–`41999`.

In the client, disable random incoming-port selection when using this fixed-port routing setup. Restart the BitTorrent client after changing its port settings.

## Blackhole fallback for balancers

This is an important safety feature in the recommended Xray configuration.

When all members of a balancer are considered unavailable according to Observatory results, Xray can use the balancer's `fallbackTag`.

Without an explicit fallback, a failed balancing path may not provide the fail-closed behavior desired for a VPN-only configuration.

The solution is to direct the four built-in IPv4/IPv6 TCP/UDP balancers to a dedicated Blackhole outbound:

```json
{
  "tag": "blackhole_outbound",
  "protocol": "blackhole",
  "settings": {
    "response": {
      "type": "none"
    }
  }
}
```

Make sure this outbound exists in the final Xray configuration and that its tag is unique.

### Custom Configuration Hook

Place the following code in the `luci-app-xray` **Custom Configuration Hook**:

```javascript
return function(config) {
    const balancers =
        config.routing && config.routing.balancers;

    if (Array.isArray(balancers)) {
        for (const balancer of balancers) {
            if (!balancer || typeof balancer !== "object") {
                continue;
            }

            if (
                balancer.tag === "tcp_outbound_v4" ||
                balancer.tag === "udp_outbound_v4" ||
                balancer.tag === "tcp_outbound_v6" ||
                balancer.tag === "udp_outbound_v6"
            ) {
                balancer.fallbackTag = "blackhole_outbound";
            }
        }
    }

    return config;
};
```

The hook assigns `blackhole_outbound` as the fallback for:

- `tcp_outbound_v4`
- `udp_outbound_v4`
- `tcp_outbound_v6`
- `udp_outbound_v6`

When Observatory reports that all selected members are unavailable, traffic sent through the affected balancer is discarded instead of being passed to an unintended outbound.

**Requirements and limitations:**

- The `blackhole_outbound` tag must exist in the final Xray configuration.
- Observatory or burstObservatory must be configured for health-based fallback selection.
- This is a fail-closed fallback for these balancers, not a global routing rule.
- It does not measure throughput or detect every case of a technically alive but unusably slow server.

References: [Xray Balancer configuration](https://xtls.github.io/ru/config/routing.html) · [Xray Blackhole outbound](https://xtls.github.io/ru/config/outbounds/blackhole.html)

## Native gRPC module

The native module is built from the C sources in `src/` and installed as:

```text
/usr/lib/lua/xray_grpc.so
```

It provides runtime operations used by the daemon, including:

- Listing runtime outbounds.
- Adding outbounds through `HandlerService`.
- Removing outbounds through `HandlerService`.
- Reading balancer information.

The Lua daemon exposes the corresponding control methods through ubus:

```text
xray_extd.status
xray_extd.refresh
xray_extd.outbounds
xray_extd.balancer_info
xray_extd.add_outbound
xray_extd.remove_outbound
```

Example diagnostics:

```sh
ubus -v list xray_extd

ubus call xray_extd status '{}'

ubus call xray_extd outbounds '{}'

ubus call xray_extd balancer_info \
    '{"tag":"tcp_outbound_v4"}'
```

## Upstream compatibility patches

The package includes guarded patches for compatibility with the installed upstream packages.

| Target | Purpose |
|---|---|
| `gen_config.uc` (#520) | Preserve dynamic outbound selection by extending built-in balancer selectors |
| `feature/system.mjs` (#523) | Enable the required RoutingService API |
| `common/tls.mjs` | Maintain TLS configuration compatibility where required |
| `common/stream.mjs` (#525) | Map WebSocket Host to the dedicated `host` property instead of treating it as a generic HTTP header |

The WebSocket compatibility patch moves `ws_host` into the dedicated WebSocket `host` setting. It does not treat the Host value as an ordinary HTTP header.

The patch manager applies these compatibility patches automatically when the Xray Extender daemon service starts.

Each patch checks the expected upstream source layout before applying changes. Existing patches are detected and skipped. Unknown source layouts are left untouched and cause the patch operation to fail rather than blindly modifying upstream files.

Original files are backed up under:

```text
/etc/xray_ext/patch-backups/
```

Useful commands:

```sh
xray-ext-patches check
xray-ext-patches apply
```

The patcher is designed to be safe to run repeatedly.

## Important files and locations

| Path | Purpose |
|---|---|
| `/usr/libexec/xray_extd/xray_extd.lua` | Main Lua daemon |
| `/usr/libexec/xray_extd/xray_subscription_parser.lua` | URI and Base64 subscription parser |
| `/usr/libexec/xray_extd/xray_subscription_json_parser.lua` | JSON subscription parser |
| `/usr/libexec/xray_extd/xray_subscription_identity.lua` | Router identity provider for subscription requests |
| `/usr/lib/lua/xray_grpc.so` | Native gRPC module |
| `/usr/libexec/xray_extd/upstream_patches.sh` | Upstream compatibility patch manager |
| `/www/luci-static/resources/view/xray/xray_ext.js` | LuCI interface |
| `/etc/config/xray_ext` | Persistent Xray Extender configuration |
| `/etc/xray_ext/patch-backups/` | Upstream patch backups |
| `/etc/xray_ext/subscription_meta.json` | Legacy subscription metadata migration source |
| `/tmp/xray_ext/subscription_retry_state.json` | Temporary per-subscription retry state |
| `/tmp/xray_extd_runtime_lists.json` | Temporary runtime outbound snapshot |

The backup server lists in `/etc/config/xray_ext` are part of the failover configuration. Do not remove them when cleaning up or troubleshooting the package.

## Logs and diagnostics

View daemon messages:

```sh
logread -e xray_extd
```

Check Lua syntax after editing the daemon:

```sh
lua -e 'assert(loadfile("/usr/libexec/xray_extd/xray_extd.lua"))' && echo 'Syntax OK'
```

Restart the daemon:

```sh
/etc/init.d/xray_extd restart
```

Inspect runtime outbounds and daemon registration:

```sh
ubus -v list xray_extd
ubus call xray_extd outbounds '{}'
```

Check upstream patch status:

```sh
xray-ext-patches check
```

For ADO/RMO diagnostics, look for messages containing:

```text
ADO OK
ADO FAILED
RMO OK
RMO FAILED
ADO VERIFIED
BACKUP PROBE
FAILOVER
```

For subscription update and retry diagnostics, look for messages containing:

```text
SUBSCRIPTION APPLY STAGED
SUBSCRIPTION HEALTH COMMIT OK
SUBSCRIPTION COMMIT OK
SUBSCRIPTION COMMIT FAILED
SUBSCRIPTION RETRY SCHEDULED
SUBSCRIPTION RETRY RESTORED
SUBSCRIPTION RETRY STATE CLEARED
UPDATE FETCH START FAILED
UPDATE FETCH/PARSE FAILED
UPDATE APPLY FAILED
```

## Build

Place the package source in:

```text
package/luci-app-xray-ext/
```

From the OpenWrt buildroot:

```sh
make package/luci-app-xray-ext/clean
make package/luci-app-xray-ext/compile V=s
```

The resulting package is placed under the target architecture's directory in:

```text
bin/packages/
```

Package version and release number are maintained in the package `Makefile`. The daemon version string is maintained in `xray_extd.lua`.

## Configuration and data preservation

The main configuration is stored in:

```text
/etc/config/xray_ext
```

Subscription metadata and patch backups are stored persistently under:

```text
/etc/xray_ext/
```

Temporary runtime data, including subscription retry state, is stored under:

```text
/tmp/xray_ext/
```

Temporary retry state survives daemon restarts but is lost after a full router reboot.

Back up the persistent configuration and metadata locations before manual cleanup, package removal or major configuration changes.

The package complements `luci-app-xray`; its configuration and runtime operations depend on the Xray-core configuration and API being available.

## License

**WTFPL**