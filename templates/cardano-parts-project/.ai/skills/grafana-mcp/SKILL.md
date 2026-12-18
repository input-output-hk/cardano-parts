---
name: grafana-mcp
description: Queries this cluster's Grafana Loki logs, Mimir metrics, dashboards and any db-sync Postgres datasources read-only through the grafana MCP server. Use when investigating node behavior, cardano network forks, block production, log events, metrics or on-chain data instead of asking the user for manual Grafana exports. Requires the user's own Grafana token.
---

# Cluster Grafana: Loki, Mimir, db-sync

The `grafana` MCP server is read-only by design: missing write, alerting or annotation
tools are intended, so report the limitation rather than asking for wider scope.

Loki queries spanning over 7 days, counting a `[range]` inside the query, or with a
catch-all selector such as `{environment=~".+"}` are rejected with rewrite guidance; narrow
the query rather than asking to lift the limit. The check only looks at matcher shape, so
`{job="systemd-journal"}` passes while scanning every host: always include `environment`
and preferably `instance`.

If the `grafana` tools are missing or fail to authenticate:

1. Each user needs their own Viewer service account token from this cluster's Grafana,
   `GRAFANA_URL` in `.mcp.json` (Administration → Users and access → Service accounts; a
   Grafana admin creates one if they can't). Ask the user to save it with `just ai-grafana-mcp-token`.
2. Ask the user to run `/mcp` and choose **Reconnect** for `grafana`; MCP does not retry on
   its own. A sandboxed session needs `nix` and the Nix daemon, and the first start after a
   version bump builds the server.

## Labels

Discover current values with `mcp__grafana__list_loki_label_values` rather than assuming
them; environments come and go.

- `environment` — network, e.g. `leios`, `preprod`, `mainnet`.
- `instance` — host, `<env><group>-<role>-<az>-<n>`, where role is e.g. `bp` or `rel`.
- `group` — e.g. `leios1`, `preprod2`.
- `systemd_unit`, `syslog_identifier` — e.g. `cardano-node.service`, `cardano-node-start`.

Node logs: `{environment="<env>", systemd_unit="cardano-node.service", instance=~"<env>.-(bp|rel).*"}`

Leios node logs are ingested twice on purpose, so unpinned counts double:
`service_name="systemd-journal"` is the raw line, kept because parsing loses fields
(`at`, `host`, `thread`), and `service_name=~"cardano-node.*"` is the parsed copy, with
`ns`, `kind` and `sev` as labels and only `data` as the line. Pin one `service_name`.

## Logs

`mcp__grafana__query_loki_logs` returns at most 100 lines per call, and that many JSON lines
can overflow one tool result. Count first with `count_over_time` (`queryType: instant`),
then fetch narrow time windows with a small `limit`.

Never put `.*` directly before a `(a|b)` group in a line filter: Loki silently drops the `.*`,
so `|~ "foo.*(bar|baz)"` only matches `foobar` or `foobaz`. Use `|~ "foo[^ ]*(bar|baz)"` (no
spaces in between) or separate `|=` queries.

cardano-node line filters (new tracing system):

- Chain selection: `|~ "AddedToCurrentChain|SwitchedToAFork|TrySwitchToAFork|IgnoreBlock"`
- Forging: `|~ "TraceNodeIsLeader|TraceForgedBlock|TraceAdoptedBlock"`
- Leios networks: trace names change between node versions, and hosts can run different versions, so list
  the current ones first (JSON logs, instant query), then filter on those with `|=`:
  `sum by (trace) (count_over_time({environment="<env>", systemd_unit="cardano-node.service", instance="<host>"} |= "Leios" | regexp "\"ns\":\"(?P<trace>[^\"]+)\"" [1h]))`.
  Per-vote traces are very high volume.
- One block: `|= "<hash-prefix>"` over `{environment="<env>"}` with no instance filter, since
  dbsync, centrifuge and faucet hosts also run nodes.
- Noise: `!= "StateQueryServer" != "RequestNext" != "StartLeadershipCheck"`

There are no `ChainSync.*` / `BlockFetch.*` traces at the configured severities. Block
transfer only shows as `ChainDB.AddBlockEvent.*` on the receiver and `Forge.*` on the
producer, so a hash missing from logs does not mean it was never sent.

Log format is per host and can change at any redeploy: a line starting with `{` is JSON
(`at`, `host`, `ns`, `data.kind`, `data.newtip`/`data.block`); otherwise it is
`[timestamp][host:Namespace.Path](Severity,thread) message` with leading ANSI color codes.
Line filters work the same on both.

## Metrics (`cardano_node_metrics_` prefix)

- `blockNum_int`, `slotNum_int`, `density_real` — tip per instance; compare across hosts
  over time to map forks, stalls and islands.
- `blockfetchclient_blockdelay_real` — delay of the last completed fetch. Frozen while
  other hosts' values move means that node's BlockFetch client is wedged.
- `ChainSync_HeadersServed_counter`, `served_header_counter`, `served_block_counter` —
  the serving side of a connection is alive.
- `peerSelection_Hot_int` / `_Warm_int` / `_Cold_int` — peer state machine.
- `Forge_endorser_block_*` (Leios), `connectionManager_*`, `Mempool_*`, `blockperf_*`.

Scrape interval is 60s: use a 60s step, and treat ±1 sample across hosts as jitter. Mimir
holds no HELP/TYPE metadata; to see what a host emits, list `__name__` values with
`mcp__grafana__list_prometheus_label_values` and an `instance` matcher.

## Dashboards

Dashboards hold tested PromQL, LogQL and SQL. Read them with
`mcp__grafana__get_dashboard_panel_queries`, passing `variables` (concrete values for
interval variables such as `$rate_interval_mimic`, e.g. `"4m"`), then run the
`processedQuery` with the matching query tool.

## db-sync

Find db-sync Postgres datasources and their uids with `mcp__grafana__list_datasources`;
there may be none. Each is a db-sync `cexplorer` database queried by Grafana as a
`pg_read_all_data` role. Use `mcp__grafana__query_sql`; it appends `LIMIT 100` when a query
has none (max 1000) and supports `$__timeFilter(col)`.

- Leios db-sync adds `leios_committee` and `leios_cert_signer` to the standard schema; the
  `cardano-leios-iog-stake` dashboard holds working queries over them.
- Dashboard panels that use a `$dbsync` datasource variable need it passed as the uid,
  e.g. `dbsync: <uid>`.
- `tx`, `tx_out`, `tx_in`, `ma_tx_out` are large: filter on indexed columns
  (`block_id`, `tx_id`, `block.time`, `block.epoch_no`) and avoid unbounded joins or
  `count(*)` over them. There is no statement timeout on this role.

## Gotchas

- An empty result does not mean a metric or trace does not exist: many are emitted only
  while their condition holds or at severities not logged. Widen the range and check what
  the hosts emit before concluding something is missing or broken. If a `|~` filter is empty
  or surprising, recheck with an exact `|=` string.
- Slot to wall clock: take the offset and slot length from a log line with both, e.g.
  `Forge.Loop.StartLeadershipCheck`. Don't assume 1 slot = 1 s.
- If a log line appears to contain a real secret, do not quote it — warn the user
  immediately with the host, unit and timestamp so they can rotate it. Treat it as an
  incident.
