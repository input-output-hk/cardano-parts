# nixosModule: profile-cardano-node-lsm-reconcile
#
# Attributes available on nixos module import:
#   config.services.cardano-node-lsm-reconcile.enable
#   config.services.cardano-node-lsm-reconcile.ledgerDir
#   config.services.cardano-node-lsm-reconcile.sessionDir
#
# Tips:
#   * Only meaningful with `services.cardano-node.withUtxoHdLsmt`, and only
#     matters where the lsm session and the chain db sit on different volumes --
#     an instance store session with the chain db on persistent storage, say.
#   * The shipped script takes the two directories as optional arguments,
#     defaulting to the configured ones, so it can be pointed at a fixture pair
#     or run by hand: `cardano-node-lsm-reconcile <ledger-dir> <session-dir>`.
#
# Notes:
#   A UTxO-HD LSM ledger snapshot is split across two locations. Its `state`,
#   `meta` and `utxoSize` live with the chain db under `<db>/ledger/<slot>/`,
#   while the UTxO tables for that slot live inside the lsm session, under
#   `<session>/snapshots/<slot>/`. Where those are different volumes, anything
#   that restores the session to an earlier point -- a zfs receive after the
#   instance store is wiped, a manual reseed -- leaves the chain db holding
#   snapshots whose tables no longer exist.
#
#   cardano-node has a general fallback for this, and the table open is the one
#   path that misses it. `tryNewestFirst` ends with a catch-all -- "if we fail
#   to use this snapshot for any other reason, delete it and try an older one"
#   -- which every failure `loadSnapshot` raises reaches, each being a `throwE`
#   or `withExceptT` that `initFromSnapshot`'s `runExceptT` turns into a
#   `Left`. The table open is `lift`ed with no error mapping, so absent tables
#   surface as lsm-tree's `ErrSnapshotDoesNotExist`, which passes through
#   `runExceptT` and never becomes that `Left`. Checked against
#   ouroboros-consensus 5.4.0.1, and confirmed on a host: with the newest
#   snapshot's tables moved aside the node died two seconds into the ledger db
#   open, and with this unit ahead of it it dropped that snapshot and replayed
#   from the previous one.
#
#   So drop the ledger snapshots the session cannot serve, before the node
#   starts, and let it load the newest one it can. The names correspond exactly
#   -- `ledger/122705271` pairs with `snapshots/122705271` -- which is what makes
#   the comparison possible.
#
#   This is deliberately separate from whichever module provides the volume: it
#   is ordered by `RequiresMountsFor` on the session directory, so it works the
#   same whether that path is backed by zfs, by ext2, or by nothing at all.
#
#   It drops `<slot>` and `<slot>_<suffix>` alike, which is wider than the
#   node's own catch-all: that calls `deleteSnapshotIfTemporary`, and
#   `diskSnapshotIsPermanent` is `isJust . dsSuffix`, so a node reaching it
#   would delete an unservable `128459511` but keep and skip an unservable
#   `128459511_mine`. Being wider is necessary while the gap is open -- a
#   suffixed snapshot left in place as the newest is one the node dies on --
#   but it means this will remove a snapshot an operator kept on purpose,
#   where the node would not. Worth knowing on a host holding manual
#   snapshots.
#
#   That gap is the only reason this module exists. Should the table open ever
#   be mapped into a `SnapshotFailure` like everything else in `loadSnapshot`,
#   the node will step past an unservable snapshot by itself and this can be
#   deleted outright -- and should be, rather than kept as belt and braces,
#   since from then on its treatment of suffixed snapshots is the more
#   destructive of the two. Check it against the node in use before assuming
#   it is still earning its place.
{
  flake.nixosModules.profile-cardano-node-lsm-reconcile = {
    config,
    lib,
    pkgs,
    ...
  }: let
    inherit (builtins) isAttrs;
    inherit (lib) escapeShellArg getExe isFunction mkIf mkOption optionalString removeSuffix;
    inherit (lib.types) bool str;

    cfg = config.services.cardano-node-lsm-reconcile;

    hasNode = config.services ? cardano-node && config.services.cardano-node.enable;
    nodeCfg = config.services.cardano-node;

    # cardano-node's per instance options are `funcToOr` typed, so a value
    # arrives as a lambda, as a functor attrset, or bare, depending on how it
    # was set. The first two are callable, the last is not.
    callOpt = x:
      if isFunction x || (isAttrs x && x ? __functor)
      then x 0
      else x;

    session = optionalString hasNode (callOpt nodeCfg.lsmDatabasePath);
    lsmEnabled = hasNode && callOpt nodeCfg.withUtxoHdLsmt && session != "";

    reconcileScript = pkgs.writeShellApplication {
      name = "cardano-node-lsm-reconcile";
      runtimeInputs = with pkgs; [coreutils];
      text = ''
        set -euo pipefail

        if [ "$#" -gt 2 ]; then
          echo "usage: cardano-node-lsm-reconcile [ledger-dir [session-dir]]" >&2
          exit 2
        fi

        # The configured paths are only the defaults. Taking them as arguments
        # is what lets the selftest run this script rather than a copy of its
        # body, and lets an operator reconcile a pair of directories by hand
        # after a manual reseed.
        defaultLedgerDir=${escapeShellArg cfg.ledgerDir}
        defaultSessionDir=${escapeShellArg cfg.sessionDir}

        ledgerDir="''${1:-$defaultLedgerDir}"
        sessionSnaps="''${2:-$defaultSessionDir}/snapshots"

        if [ ! -d "$ledgerDir" ]; then
          echo "no ledger directory at $ledgerDir, nothing to reconcile"
          exit 0
        fi

        for d in "$ledgerDir"/*; do
          [ -d "$d" ] || continue
          name=$(basename "$d")
          # <slotno>[_<suffix>], the on-disk ledger snapshot naming. Anything
          # else is not ours to remove.
          [[ $name =~ ^[0-9]+(_.*)?$ ]] || continue
          if [ ! -e "$sessionSnaps/$name" ]; then
            echo "dropping ledger snapshot $name, the lsm session holds no tables for it"
            rm -rf "$d"
          fi
        done
      '';
    };
  in {
    key = ./profile-cardano-node-lsm-reconcile.nix;

    options.services.cardano-node-lsm-reconcile = {
      enable = mkOption {
        type = bool;
        default = lsmEnabled;
        description = ''
          Whether to drop ledger snapshots whose UTxO tables are missing from
          the lsm session before cardano-node starts. Defaults on wherever
          `withUtxoHdLsmt` is set, since without it the node throws on a session
          that lags the chain db rather than falling back.
        '';
      };

      ledgerDir = mkOption {
        type = str;
        default = optionalString hasNode "${callOpt nodeCfg.databasePath}/ledger";
        description = "Ledger snapshot directory, alongside the chain db.";
      };

      sessionDir = mkOption {
        type = str;
        default = removeSuffix "/" session;
        description = "The lsm session directory, whose `snapshots/` names the tables it can serve.";
      };
    };

    config = mkIf cfg.enable {
      systemd.services.cardano-node-lsm-reconcile = {
        description = "Drop ledger snapshots the lsm session cannot serve";

        # Ordered by the session's mount rather than by the unit that provides
        # it, so this module stays independent of how that volume is set up.
        unitConfig.RequiresMountsFor = cfg.sessionDir;

        # The reverse edge keeps the dependency here rather than in whichever
        # module defines cardano-node.
        before = ["cardano-node.service"];
        requiredBy = ["cardano-node.service"];

        # That `Requires=` also carries a stop through to the node, so letting
        # switch-to-configuration restart this unit costs a node restart and a
        # replay on every host carrying it whenever the script changes. There
        # is nothing to gain from re-running it under a node that is already
        # up: it only ever has work to do at boot, ahead of the node. A failure
        # there still blocks the node, which is the part worth keeping.
        restartIfChanged = false;

        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          ExecStart = getExe reconcileScript;
        };
      };
    };
  };
}
