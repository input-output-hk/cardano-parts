# nixosModule: profile-cardano-smash
#
# TODO: Move this to a docs generator
#
# Attributes available on nixos module import:
#   config.services.cardano-smash.acmeEmail
#   config.services.cardano-smash.acmeProd
#   config.services.cardano-smash.enableAcme
#   config.services.cardano-smash.openFirewallNginx
#   config.services.cardano-smash.registeredRelaysExporterPort
#   config.services.cardano-smash.serverAliases
#   config.services.cardano-smash.serverName
#   config.services.cardano-smash.varnishExporterPort
#   config.services.cardano-smash.varnishRamAvailableMiB
#   config.services.cardano-smash.varnishTtlDays
#   config.services.nginx-vhost-exporter.address
#   config.services.nginx-vhost-exporter.enable
#   config.services.nginx-vhost-exporter.port
#
# Tips:
#   * This is a cardano-smash add-on to the cardano-parts profile-cardano-db-sync nixos service module
#   * This module provides cardano-smash through nginx and varnish services as well as a registered relays exporter
#   * The cardano-parts profile-cardano-db-sync nixos service module should still be imported separately
flake: {
  flake.nixosModules.profile-cardano-smash = {
    config,
    pkgs,
    lib,
    name,
    nodeResources,
    ...
  }:
    with builtins;
    with lib; let
      inherit (types) bool float ints listOf oneOf port str;
      inherit (groupCfg.meta) domain environmentName;
      inherit (nodeResources) memMiB;

      inherit (perNodeCfg.meta) cardanoSmashDelistedPools;
      inherit (perNodeCfg.pkgs) cardano-cli cardano-smash cardano-db-sync-pkgs;

      groupCfg = config.cardano-parts.cluster.group;
      perNodeCfg = config.cardano-parts.perNode;

      roundFloat = f:
        if f >= (floor f + 0.5)
        then ceil f
        else floor f;

      cfg = config.services.cardano-smash;
      cfgDbsync = config.services.cardano-db-sync;
      cfgNode = config.services.cardano-node;
      cfgSmash = config.services.smash;
    in {
      imports = [
        flake.config.flake.nixosModules.module-nginx-vhost-exporter
        flake.config.flake.nixosModules.module-varnish
      ];

      key = ./profile-cardano-smash.nix;

      options = {
        services.cardano-smash = {
          acmeEmail = mkOption {
            type = str;
            default = null;
            description = "The default contact email to be used for ACME certificate aquisition.";
          };

          acmeProd = mkOption {
            type = bool;
            default = true;
            description = "Whether to use the ACME TLS production server for certificate requests.";
          };

          enableAcme = mkOption {
            type = bool;
            default = true;
            description = "Whether to obtain an ACME TLS cert for serving smash server via nginx.";
          };

          openFirewallNginx = mkOption {
            type = bool;
            default = true;
            description = "Whether to open the firewall TCP ports used by nginx: 80, 443";
          };

          registeredRelaysExporterPort = mkOption {
            type = port;
            default = 8888;
            description = "The port for the registered relays metrics exporter to listen on.";
          };

          serverAliases = mkOption {
            type = listOf str;
            default = [];
            description = "Extra FQDN aliases to be added to the ACME TLS cert for serving smash server via nginx.";
          };

          serverName = mkOption {
            type = str;
            default = "${name}.${domain}";
            description = "The default server name for serving smash server via nginx.";
          };

          varnishExporterPort = mkOption {
            type = port;
            default = 9131;
            description = "The port for the varnish metrics exporter to listen on.";
          };

          varnishRamAvailableMiB = mkOption {
            type = oneOf [ints.positive float];
            default = memMiB * 0.10;
            description = "The max amount of RAM to allocate to for smash server varnish object memory backend store.";
          };

          varnishTtlDays = mkOption {
            type = ints.positive;
            default = 30;
            description = "The number of days for smash server cache object TTL.";
          };
        };
      };

      config = {
        services = {
          cardano-db-sync.additionalDbUsers = [
            "smash"
            "registered-relays-dump"
          ];

          varnish = {
            enable = true;
            extraCommandLine = "-t ${toString (cfg.varnishTtlDays * 24 * 3600)} -s malloc,${toString (roundFloat cfg.varnishRamAvailableMiB)}M";
            config = ''
              vcl 4.1;

              import std;

              backend default {
                .host = "127.0.0.1";
                .port = "${toString config.services.smash.port}";
              }

              acl purge {
                "localhost";
                "127.0.0.1";
              }

              sub vcl_recv {
                unset req.http.x-cache;

                # Allow PURGE from localhost
                if (req.method == "PURGE") {
                  if (!std.ip(req.http.X-Real-Ip, "0.0.0.0") ~ purge) {
                    return(synth(405,"Not Allowed"));
                  }

                  # If needed, host can be passed in the curl purge request with -H "Host: $HOST"
                  # along with an allow listed X-Real-Ip header.
                  return(purge);
                }
              }

              sub vcl_hit {
                set req.http.x-cache = "hit";
              }

              sub vcl_miss {
                set req.http.x-cache = "miss";
              }

              sub vcl_pass {
                set req.http.x-cache = "pass";
              }

              sub vcl_pipe {
                set req.http.x-cache = "pipe";
              }

              sub vcl_synth {
                set req.http.x-cache = "synth synth";
                set resp.http.x-cache = req.http.x-cache;
              }

              sub vcl_deliver {
                if (obj.uncacheable) {
                  set req.http.x-cache = req.http.x-cache + " uncacheable";
                }
                else {
                  set req.http.x-cache = req.http.x-cache + " cached";
                }
                set resp.http.x-cache = req.http.x-cache;
              }

              sub vcl_backend_response {
                if (bereq.uncacheable) {
                  return (deliver);
                }
                if (beresp.status == 404) {
                  set beresp.ttl = 1h;
                }
                call vcl_beresp_stale;
                call vcl_beresp_cookie;
                call vcl_beresp_control;
                call vcl_beresp_vary;
                return (deliver);
              }
            '';
          };

          smash = {
            inherit environmentName;

            enable = true;
            package = cardano-smash;
            dbSyncPkgs = cardano-db-sync-pkgs;
            postgres = {inherit (cfgDbsync.postgres) database port user socketdir;};
            delistedPools = cardanoSmashDelistedPools;
          };
        };

        systemd.services = {
          registered-relays-dump = let
            # Deprecated exclusions
            excludedPools = [];
            relays_exclude_file = toFile "relays-exclude.txt" (concatStringsSep "\n" []);

            extract_relays_sql = toFile "extract_relays.sql" ''
              SELECT array_to_json(array_agg(row_to_json(t))) FROM (
                SELECT COALESCE(ipv4, dns_name) AS addr, port FROM (
                  SELECT min(update_id) AS update_id, ipv4, dns_name, port
                    FROM pool_relay
                    INNER JOIN pool_update ON pool_update.id = pool_relay.update_id
                    INNER JOIN pool_hash ON pool_update.hash_id = pool_hash.id
                    WHERE ${optionalString (excludedPools != []) "pool_hash.view NOT IN (${excludedPools}) AND "}
                    (
                      (ipv4 IS NULL AND dns_name NOT LIKE '% %')
                        OR
                      ipv4 !~ '(^0\.)|(^10\.)|(^100\.6[4-9]\.)|(^100\.[7-9]\d\.)|(^100\.1[0-1]\d\.)|(^100\.12[0-7]\.)|(^127\.)|(^169\.254\.)|(^172\.1[6-9]\.)|(^172\.2[0-9]\.)|(^172\.3[0-1]\.)|(^192\.0\.0\.)|(^192\.0\.2\.)|(^192\.88\.99\.)|(^192\.168\.)|(^198\.1[8-9]\.)|(^198\.51\.100\.)|(^203.0\.113\.)|(^22[4-9]\.)|(^23[0-9]\.)|(^24[0-9]\.)|(^25[0-5]\.)'
                    )
                    GROUP BY ipv4, dns_name, port ORDER BY update_id
                ) t
              ) t;
            '';
          in {
            wantedBy = ["multi-user.target"];

            # Ordering only. Deliberately not bindsTo or partOf: a unit stopped
            # by a dependency is not brought back by Restart=, so propagating
            # the node's stop would leave smash down after a node restart.
            after = ["cardano-node.service"];
            wants = ["cardano-node.service"];

            path = with pkgs; [
              config.services.postgresql.package
              cardano-cli
              coreutils
              curl
              dnsutils
              findutils
              jq
              netcat
            ];

            environment = config.environment.variables;

            preStart = ''
              set -uo pipefail
              SOCKET="${cfgNode.socketPath 0}"

              # Wait for postgres
              while true; do
                nc -z localhost 5432 && sleep 10 && break
                echo "Waiting for postgresql service availability for 10 seconds..."
                sleep 10
              done

              # Wait for the node socket
              while true; do
                [ -S "$SOCKET" ] && sleep 10 && break
                echo "Waiting for cardano node socket at $SOCKET for 10 seconds..."
                sleep 10
              done

              # Wait for the node socket to become group writeable
              while true; do
                [ "$(find "$SOCKET" -type s -perm -g+w)" = "$SOCKET" ] && sleep 10 && break
                echo "Waiting for cardano node socket group write permission at $SOCKET for 10 seconds..."
                sleep 10
              done

              # The socket is listening well before the ledger has replayed, so
              # a query here returns whatever era replay has reached rather than
              # the chain tip era. Wait for the node to actually be at tip.
              while true; do
                SYNC=$(cardano-cli latest query tip 2> /dev/null | jq -r '.syncProgress // empty' 2> /dev/null) || SYNC=""

                if [ "$SYNC" = "100.00" ]; then
                  echo "Node is synced, starting cardano-smash"
                  break
                fi

                echo "Waiting for cardano node sync for 10 seconds, currently at ''${SYNC:-unknown}%"
                sleep 10
              done
            '';

            script = ''
              set -uo pipefail

              # Cardano-cli 11.1 replaced -h and -p with a positional host:port
              # and renamed -m to --network-magic.  Probe once so both release
              # and pre-release cli are supported.
              PING_HELP=$(cardano-cli ping --help 2>&1 || true)
              if grep -q -- --host <<< "$PING_HELP"; then
                PING_LEGACY_ARGS=true
              else
                PING_LEGACY_ARGS=false
              fi

              pingAddr() {
                index=$1
                addr=$2
                port=$3
                allAddresses=$(dig +nocookie +short -q "$addr" A || :)
                if [ -z "$allAddresses" ]; then
                  allAddresses=$addr
                elif [ "$allAddresses" = ";; connection timed out; no servers could be reached" ]; then
                  allAddresses=$addr
                fi

                while IFS= read -r ip; do
                  set +e
                  if $PING_LEGACY_ARGS; then
                    PING="$(timeout 7s cardano-cli ping -h "$ip" -p "$port" -m $TESTNET_MAGIC -c 1 -q --json)"
                  else
                    PING="$(timeout 7s cardano-cli ping --network-magic $TESTNET_MAGIC -c 1 -q --json "$ip:$port")"
                  fi
                  res=$?
                  if [ $res -eq 0 ]; then
                    echo $PING | jq -c > /dev/null 2>&1
                    res=$?
                  fi
                  set -e
                  if [ $res -eq 0 ]; then
                    >&2 echo "Successfully pinged $addr:$port (on ip: $ip)"
                    set +e
                    geoinfo=$(curl -s --retry 3 http://ip-api.com/json/$ip?fields=1105930)
                    res=$?
                    set -e
                    if [ $res -eq 0 ]; then
                      status=$(echo "$geoinfo" | jq -r '.status')
                      if [ "$status" == "fail" ]; then
                        message=$(echo "$geoinfo" | jq -r '.message')
                        >&2 echo "Failed to retrieved goip info for $ip: $message"
                        exit 1
                      fi
                      continent=$(echo "$geoinfo" | jq -r '.continent')
                      country_code=$(echo "$geoinfo" | jq -r '.countryCode')
                      if [ "$country_code" == "US" ]; then
                        state=$(echo $geoinfo | jq -r '.regionName')
                        if [ "$state" == "Washington, D.C." ]; then
                          state="District of Columbia"
                        fi
                      else
                        state=$country_code
                      fi
                      jq -c --arg addr "$addr" --arg port "$port" \
                        --arg continent "$continent" --arg state "$state" \
                        '{addr: $addr, port: $port|tonumber, continent: $continent, state: $state}' \
                        <<< '{}' \
                        > $index-relay.json
                      break
                    else
                      >&2 echo "Failed to retrieved goip info for $ip"
                      exit $res
                    fi
                  else
                    >&2 echo "failed to cardano-cli ping $addr:$port (on ip: $ip)"
                  fi
                done <<< "$allAddresses"
              }

              run() {
                epoch=$(cardano-cli latest query tip | jq .epoch)
                db_sync_epoch=$(psql -X -U ${cfgSmash.postgres.user} -t --command="select no from epoch_sync_time order by id desc limit 1;")

                if [ $(( $epoch - $db_sync_epoch )) -gt 1 ]; then
                  >&2 echo "cardano-db-sync has not caught up with current epoch yet. Skipping."
                  exit 0
                fi

                excludeList="$(sort ${relays_exclude_file})"
                cd $STATE_DIRECTORY
                rm -f *-relay.json

                i=0
                for r in $(psql -X -U ${cfgSmash.postgres.user} -t < ${extract_relays_sql} | jq -c '.[]'); do
                  addr=$(echo "$r" | jq -r '.addr')
                  port=$(echo "$r" | jq -r '.port')
                  resolved=$(dig +nocookie +short -q "$addr" A || :)

                  if [ "$resolved" = ";; connection timed out; no servers could be reached" ]; then
                    sanitizedResolved=""
                  else
                    sanitizedResolved="$resolved"
                  fi

                  allAddresses=$addr$'\n'$sanitizedResolved
                  excludedAddresses=$(comm -12 <(echo -e "$allAddresses" | sort) <(echo "$excludeList"))
                  nbExcludedAddresses=$(echo $excludedAddresses | wc -w)

                  if [[ $nbExcludedAddresses == 0 ]]; then
                    ((i+=1))
                    pingAddr $i "$addr" "$port" &
                    sleep 1.5 # Due to rate limiting on ip-api.com
                  else
                    >&2 echo "$addr excluded due to dns name or IPs being in exclude list:\n$excludedAddresses"
                  fi
                done

                wait

                if test -n "$(find . -maxdepth 1 -name '*-relay.json' -print -quit)"; then
                  echo "Found a total of $(find . -name '*-relay.json' -printf '.' | wc -m) relays to include in topology.json"
                  find . -name '*-relay.json' -printf '%f\t%p\n' | sort -k1 -n | cut -d$'\t' -f2 | tr '\n' '\0' | xargs -r0 cat \
                    | jq -n '. + [inputs]' | jq '{ Producers : . }' > topology.json
                  mkdir -p relays
                  mv topology.json relays/topology.json
                  rm *-relay.json
                else
                  echo "No relays found!"
                fi
              }

              while true
              do
                run
                sleep 3600
              done
            '';

            # If the service gets caught in a runtime looping error,
            # where it either never successfully starts but keeps trying,
            # or starts successfully but never finishes,
            # the alerts for registered-relays-exporter will catch it.
            startLimitIntervalSec = 0;
            serviceConfig = {
              User = "registered-relays-dump";
              SupplementaryGroups = ["cardano-node"];
              StateDirectory = "registered-relays-dump";
              Restart = "always";
              RestartSec = "30s";

              # Allow a bit more time for delayed node start up.
              # Extended node outages, such as full ledger replay, will likely
              # still cause startup to fail.
              TimeoutStartSec = "300s";
            };
          };

          registered-relays-exporter = {
            wantedBy = ["multi-user.target"];
            path = with pkgs; [coreutils netcat];
            script = ''
              IP="127.0.0.1"
              PORT="${toString cfg.registeredRelaysExporterPort}"
              FILE="/var/lib/registered-relays-dump/relays/topology.json"

              echo "Serving registered relays dump metrics for file $FILE at $IP:$PORT..."

              while true; do
                MTIME=$(date -r "$FILE" +%s || echo -n "0")
                BYTES=$(stat -c %s "$FILE" || echo -n "0")
                MTIME_DESC="# TYPE registered_relays_dump_mtime gauge"
                MTIME_SERIES="registered_relays_dump_mtime $MTIME"
                SIZE_DESC="# TYPE registered_relays_dump_bytes gauge"
                SIZE_SERIES="registered_relays_dump_bytes $BYTES"
                echo -e "HTTP/1.1 200 OK\r\nContent-Type: text/plain; version=0.0.4\r\n\r\n$MTIME_DESC\n$MTIME_SERIES\n$SIZE_DESC\n$SIZE_SERIES" | nc -W 1 -l "$IP" "$PORT"
                echo "$MTIME_SERIES"
                echo "$SIZE_SERIES"
              done
            '';

            serviceConfig = {
              Restart = "always";
              RestartSec = "30s";
            };
          };
        };

        users.users.registered-relays-dump = {
          isSystemUser = true;
          group = "registered-relays-dump";
        };

        users.groups.registered-relays-dump = {};

        networking.firewall.allowedTCPPorts = mkIf cfg.openFirewallNginx [80 443];

        security.acme = mkIf cfg.enableAcme {
          acceptTerms = true;
          defaults = {
            email = cfg.acmeEmail;
            server =
              if cfg.acmeProd
              then "https://acme-v02.api.letsencrypt.org/directory"
              else "https://acme-staging-v02.api.letsencrypt.org/directory";
          };
        };

        services.nginx-vhost-exporter.enable = true;

        services.nginx = {
          enable = true;
          eventsConfig = "worker_connections 4096;";
          appendConfig = "worker_rlimit_nofile 16384;";
          recommendedGzipSettings = true;
          recommendedOptimisation = true;
          recommendedProxySettings = true;

          commonHttpConfig = ''
            log_format x-fwd '$remote_addr - $remote_user [$time_local] '
                             '"$scheme://$host" "$request" "$http_accept_language" $status $body_bytes_sent '
                             '"$http_referer" "$http_user_agent" "$http_x_forwarded_for"';

            # To see all logs, including those already cached by varnish,
            # remove `if=$loggable_varnish` from the following line:
            access_log syslog:server=unix:/dev/log x-fwd if=$loggable_varnish;

            # Allow 1 topology request per 10 seconds.  Logs show clients
            # typically are not requesting this endpoint more than once every
            # 30 seconds and this endpoint resource also typically stays the
            # same for several hours at a time between backend updates.
            limit_req_zone $binary_remote_addr zone=topoRateLimitPerIp:100m rate=6r/m;
            limit_req_status 429;

            map $http_accept_language $lang {
                    default en;
                    ~de de;
                    ~ja ja;
            }

            # Deprecated
            map $arg_apiKey $api_client_name {
              default "";
            }

            # Deprecated
            map $http_origin $origin_allowed {
              default 0;
            }

            map $sent_http_x_cache $loggable_varnish {
              "hit cached" 0;
              default 1;
            }

            map $origin_allowed $origin {
              default "";
              1 $http_origin;
            }
          '';

          virtualHosts = {
            smash = {
              inherit (cfg) serverAliases serverName;

              default = true;
              enableACME = cfg.enableAcme;
              forceSSL = cfg.enableAcme;

              locations = let
                apiKeyConfig = ''
                  if ($arg_apiKey = "") {
                      return 401; # Unauthorized (please authenticate)
                  }
                  if ($api_client_name = "") {
                      return 403; # Forbidden (invalid API key)
                  }
                '';
                corsConfig = ''
                  add_header 'Vary' 'Origin' always;
                  add_header 'Access-Control-Allow-Origin' $origin always;
                  add_header 'Access-Control-Allow-Methods' 'GET, PATCH, OPTIONS' always;
                  add_header 'Access-Control-Allow-Headers' 'User-Agent,X-Requested-With,Content-Type' always;

                  if ($request_method = OPTIONS) {
                    add_header 'Access-Control-Max-Age' 86400;
                    add_header 'Content-Type' 'text/plain; charset=utf-8';
                    add_header 'Content-Length' 0;
                    return 204;
                  }
                '';
                endpoints = [
                  "/api/v1/delist"
                  "/api/v1/delisted"
                  "/api/v1/enlist"
                  "/api/v1/errors"
                  "/api/v1/exists"
                  "/api/v1/metadata"
                  "/api/v1/retired"
                  "/api/v1/status"
                  "/api/v1/tickers"
                  "/swagger.json"
                ];
              in
                {
                  "/".root = pkgs.runCommand "nginx-root-dir" {} ''mkdir $out; echo -n "Ready" > $out/index.html'';
                  "/relays" = {
                    root = "/var/lib/registered-relays-dump";
                    extraConfig = ''
                      limit_req zone=topoRateLimitPerIp;
                    '';
                  };
                }
                // recursiveUpdate (genAttrs endpoints (p: {
                  proxyPass = "http://127.0.0.1:6081${p}";
                  extraConfig = corsConfig;
                })) {
                  "/api/v1/delist".extraConfig = ''
                    ${corsConfig}
                    ${apiKeyConfig}
                  '';
                  "/api/v1/enlist".extraConfig = ''
                    ${corsConfig}
                    ${apiKeyConfig}
                  '';
                  "/api/v1/metadata".extraConfig = ''
                    ${corsConfig}
                  '';
                  "/api/v1/tickers".extraConfig = ''
                    ${corsConfig}
                    if ($request_method = GET) {
                      set $arg_apiKey "bypass";
                      set $api_client_name "bypass";
                    }
                    ${apiKeyConfig}
                  '';
                };
            };
          };
        };

        systemd.services.nginx.serviceConfig = {
          LimitNOFILE = 65535;
          LogNamespace = "nginx";
          SupplementaryGroups = ["registered-relays-dump"];
        };

        services.prometheus.exporters = {
          varnish = {
            enable = true;
            listenAddress = "127.0.0.1";
            port = cfg.varnishExporterPort;
            group = "varnish";

            # Required until https://github.com/nixos/nixpkgs/issues/400003 is fixed.
            instance =
              if versionOlder config.services.varnish.package.version "7"
              then "/var/run/varnish/${config.networking.hostName}"
              else "/var/run/varnishd";
          };
        };
      };
    };
}
