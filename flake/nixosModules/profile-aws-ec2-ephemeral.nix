# nixosModule: profile-aws-ec2-ephemeral
#
# TODO: Move this to a docs generator
#
# Attributes available on nixos module import:
#   config.services.aws.ec2.ephemeral.enableMountOnCreation
#   config.services.aws.ec2.ephemeral.enablePostMountService
#   config.services.aws.ec2.ephemeral.fsOpts
#   config.services.aws.ec2.ephemeral.fsType
#   config.services.aws.ec2.ephemeral.hasEphemeral
#   config.services.aws.ec2.ephemeral.label
#   config.services.aws.ec2.ephemeral.mountPoint
#   config.services.aws.ec2.ephemeral.postMountScript
#   config.services.aws.ec2.ephemeral.postMountServiceName
#   config.services.aws.ec2.ephemeral.raidCfgFile
#   config.services.aws.ec2.ephemeral.raidDevice
#   config.services.aws.ec2.ephemeral.serviceName
#   config.services.aws.ec2.ephemeral.specialEphemeralInstanceTypePrefixes
#   config.services.aws.ec2.ephemeral.symlinkTarget
#   config.services.aws.ec2.ephemeral.zfs.backup.dataset
#   config.services.aws.ec2.ephemeral.zfs.backup.enable
#   config.services.aws.ec2.ephemeral.zfs.backup.keep
#   config.services.aws.ec2.ephemeral.zfs.compression
#   config.services.aws.ec2.ephemeral.zfs.dataset
#   config.services.aws.ec2.ephemeral.zfs.poolName
#   config.services.aws.ec2.ephemeral.zfs.recordSize
#   config.services.aws.ec2.ephemeral.zfs.snapshots.enable
#   config.services.aws.ec2.ephemeral.zfs.snapshots.keep
#   config.services.aws.ec2.ephemeral.zfs.snapshots.onCalendar
#   config.services.aws.ec2.ephemeral.zfs.snapshots.prefix
#   config.services.aws.ec2.ephemeral.zfs.snapshots.serviceName
#   config.services.aws.ec2.ephemeral.zfs.sync
#
# Tips:
#   * This module modifies handles formatting and mounting of single or
#     multiple NVMe ephemeral block devices in aws ec2.
#
#   * With `fsType` of `ext2` or `xfs`, this module creates a RAID0 array if
#     multiple ephemeral block devices are available.
#
#   * With `fsType` of `zfs`, the instance store becomes a zpool instead, so
#     that the state living there can be snapshotted for point-in-time
#     recovery, and replicated to persistent storage so that it survives the
#     stop/start which destroys the instance store. See the zfs notes below.
#
# Notes:
#   A number of approaches for mounting ephemeral aws ec2 instance
#   storage run into complications, such as:
#
#   * The simplest approach would be to use a small nixos `fileSystems`
#   declaration with a kernel discovered device name and auto-format.
#   However, device name assignments are non-deterministic and often change
#   during subsequent reboots causing mount failures.
#
#   * If RAID is not needed, another approach might be to create sorted and
#   predictable symlink names to ephemeral block devices with udev rules and
#   a helper script using a sort index such as serial number. However,
#   predictable ordering becomes problematic as udev rules are called with
#   each block device discovery instead of after settlement.
#
#   * If an approach of fstab entry with systemd service hook is used, ie,
#   via nixos `fileSystems` with appropriate options set where systemd is
#   leveraged to create ordered symlinks for fstab to mount, systemd fails to
#   recognize the symlinked devices and mount them properly.
#
#   Writing a systemd unit to handle all formatting, mounting and
#   unmounting logic for ephemeral devices, including implementing any RAID
#   requirements, could be done but would duplicate nixos `fileSystems` effects
#   and remains less transparent while not in fstab.
#
#   An acceptable compromise appears to be a systemd service that handles
#   ephemeral block device formatting with label assignment and then
#   leverages nixos `fileSystems` to handle discovery (ie: fstab), mounting
#   and unmounting tasks via label attribute.
#
# Notes, zfs:
#   Zfs stripes multiple vdevs itself, so unlike the ext2 and xfs paths there
#   is no mdadm RAID0 handling -- every instance store device is handed to
#   `zpool create` as a top level vdev, and the raid options are unused.
#
#   Rollout is adaptive, because the instance store devices are only re-created
#   (and so only re-formattable) when an instance is stopped and started, not
#   on a deploy or a reboot:
#
#   * Devices blank -> create the pool, and the mount unit mounts the dataset.
#
#   * Devices carrying the ext2 or xfs filesystem a previous `fsType` created
#     -> mount that as before, by `label`, and skip the zfs mount unit via
#     ConditionPathIsMountPoint. The host keeps running on its old filesystem
#     until its next stop/start, at which point it comes up as zfs with no
#     further action. Nothing is ever destroyed.
#
#   * Anything else -> fail the setup unit rather than guess. Consumers are
#     expected to order their state owning services after the post mount unit,
#     so that they do not silently write to the root pool instead.
#
#   The mount is a `systemd.mounts` unit rather than a `fileSystems` entry for
#   two reasons: `fileSystems` cannot carry the unit condition the legacy
#   fallback needs, and a zfs `fileSystems` entry would make nixos generate its
#   own zfs-import unit for a pool that legitimately does not exist yet.
#
#   Snapshot recovery, same as `profile-zfs-snapshots`:
#     zfs list -t snapshot -o name,creation -s creation | grep "<dataset>@<prefix>"
#     # ...or browse in place under <mountPoint>/.zfs/snapshot/<name>/
#
#   Seeding
#
#   ZFS replication cannot capture data held on an existing ext2 or XFS
#   filesystem. Before the first EC2 stop/start, quiesce any services writing
#   to the ephemeral volume, copy its contents to `zfs.backup.dataset` and
#   take a ZFS snapshot of that dataset.
#
#   The stop/start destroys the existing instance store. On the next boot,
#   this module creates a fresh ZFS pool and restores the newest backup
#   snapshot. A new host can start empty if the backup dataset is absent
#   and its parent is accessible. An existing backup must have a snapshot.
#
#   Seeding is a one-time migration step outside this module's normal boot
#   and deployment lifecycle.
#
#   After seeding, reserve `zfs.backup.dataset` for this host's replication.
#   Exclude it from other snapshot jobs. Incremental receives can discard
#   writes and snapshots made on the backup since the last shared snapshot.
{
  flake.nixosModules.profile-aws-ec2-ephemeral = {
    config,
    lib,
    pkgs,
    utils,
    ...
  }: let
    inherit (builtins) head;
    inherit (lib) any concatStringsSep escapeShellArg getExe hasInfix hasPrefix mkForce mkIf mkMerge mkOption optionalAttrs optionalString removePrefix splitString;
    inherit (lib.types) bool enum ints listOf str;
    inherit (config.aws.instance) instance_type;

    isDiskBackedStorageType = t: hasInfix "d" (head (splitString "." t));
    isSpecialType = t: any (_: _) (map (e: hasPrefix e t) cfg.specialEphemeralInstanceTypePrefixes);

    # NVMe containing ephemeral instance types generally need to have a "d" in
    # the instance type, or belong to a special class.
    hasEphemeral = isDiskBackedStorageType instance_type || isSpecialType instance_type;

    hasNode = config.services ? cardano-node && config.services.cardano-node.enable;

    cfg = config.services.aws.ec2.ephemeral;
    zfsCfg = cfg.zfs;
    snapCfg = zfsCfg.snapshots;

    legacyFsOpts = {
      ext2 = ["noacl" "noatime" "nodiratime"];
      xfs = ["logbsize=256k"];
    };

    # The unit name systemd derives from the mount point, for the zfs path
    # where the mount is a unit of ours rather than a `fileSystems` entry.
    mountUnit = "${utils.escapeSystemdPath cfg.mountPoint}.mount";

    backupGuidProperty = "org.cardano:ephemeral-backup-guid";

    # Only a successful parent listing distinguishes a missing dataset
    # (status 1) from a failed lookup (status 2).
    datasetLookup = ''
      dataset_exists() {
        local children
        children=$(zfs list -H -o name -d 1 "''${1%/*}") || return 2
        grep -Fxq -- "$1" <<<"$children"
      }
    '';

    zfsSetupScript = pkgs.writeShellApplication {
      name = cfg.serviceName;
      runtimeInputs = with pkgs; [config.boot.zfs.package coreutils fd gnugrep jq util-linux];
      text = ''
        set -euo pipefail

        POOL=${escapeShellArg zfsCfg.poolName}
        DATASET=${escapeShellArg zfsCfg.dataset}
        MNT=${escapeShellArg cfg.mountPoint}
        LABEL=${escapeShellArg cfg.label}
        BACKUP=${escapeShellArg (optionalString zfsCfg.backup.enable zfsCfg.backup.dataset)}

        mapfile -t DEVS < <(fd 'nvme-Amazon_EC2_NVMe_Instance_Storage_AWS[0-9A-F]{17}$' /dev/disk/by-id/ | sort)
        echo "ephemeral devices detected: ''${#DEVS[@]}"
        printf "%s\n" "''${DEVS[@]}"

        if [ "''${#DEVS[@]}" -eq 0 ]; then
          echo "No ephemeral block devices found, nothing to set up."
          exit 0
        fi

        ${datasetLookup}

        # Pool creation can survive a failed receive. Retry the missing
        # dataset on the next start without overwriting an existing one.
        ensure_dataset() {
          local latest="" mountpoint guid=none
          if dataset_exists "$DATASET"; then
            echo "Keeping existing dataset $DATASET."
          elif [ "$?" -eq 1 ]; then
            if [ -n "$BACKUP" ]; then
              if dataset_exists "$BACKUP"; then
                latest=$(zfs list -H -t snapshot -o name -s createtxg -d 1 "$BACKUP" | tail -1)
                if [ -z "$latest" ]; then
                  echo "No snapshot in $BACKUP, refusing to start empty." >&2
                  exit 1
                fi
              elif [ "$?" -ne 1 ]; then
                echo "Cannot verify $BACKUP, refusing to start empty." >&2
                exit 1
              fi
            fi

            if [ -n "$latest" ]; then
              echo "Restoring $DATASET from $latest..."
              guid=$(zfs get -H -o value guid "$latest")
              zfs send "$latest" | zfs recv -u "$DATASET"
            else
              echo "Creating an empty $DATASET."
              zfs create -u "$DATASET"
            fi
            # The backup could go offline before the first timer run.
            # "none" means a verified first boot with no common base yet.
            if [ -n "$BACKUP" ]; then
              zfs set "${backupGuidProperty}=$guid" "$DATASET"
            fi
          else
            echo "Cannot verify $DATASET, refusing to initialize it." >&2
            exit 1
          fi

          # Repair an interrupted setup too. Avoid resetting the mountpoint
          # on a running host, since systemd owns the mount.
          mountpoint=$(zfs get -H -o value mountpoint "$DATASET")
          if [ "$mountpoint" != legacy ]; then
            zfs set mountpoint=legacy "$DATASET"
          fi
          zfs set recordsize=${escapeShellArg zfsCfg.recordSize} sync=${escapeShellArg zfsCfg.sync} "$DATASET"
        }

        if zpool list -H -o name 2>/dev/null | grep -qxF "$POOL"; then
          echo "Pool $POOL is already imported."
          ensure_dataset
          exit 0
        fi

        # Present on the devices but not imported, e.g. after a reboot. The pool
        # is created with cachefile=none, so nothing imports it but this unit.
        if zpool import -d /dev/disk/by-id 2>/dev/null | grep -qE "^[[:space:]]*pool: $POOL$"; then
          # -N so the mount unit owns mounting, and -f because the pool is never
          # exported on shutdown and these devices are host local, so a "in use
          # from another system" complaint can only ever be this host's own
          # unclean export.
          echo "Importing existing pool $POOL."
          zpool import -f -N -d /dev/disk/by-id -o cachefile=none "$POOL"
          ensure_dataset
          exit 0
        fi

        # Neither: classify what is on the devices before touching anything.
        # A device holding partitions reports no fstype of its own, so treat
        # children as occupied rather than letting it look blank and be forced
        # into a pool.
        FSTYPES=$(lsblk --fs --json "''${DEVS[@]}" \
          | jq -r '[.blockdevices[]
                    | if has("children") then "partitioned" else (.fstype // "empty") end]
                   | unique | sort | join(",")')
        echo "Device filesystem types: $FSTYPES"

        if [ "$FSTYPES" = "empty" ]; then
          echo "Devices are blank, creating pool $POOL across ''${#DEVS[@]} vdev(s)..."
          set -x
          zpool create -f \
            -o ashift=12 \
            -o cachefile=none \
            -O atime=off \
            -O xattr=sa \
            -O compression=${zfsCfg.compression} \
            -O mountpoint=none \
            "$POOL" "''${DEVS[@]}"
          set +x

          ensure_dataset
          exit 0
        fi

        # A pre-zfs volume from an earlier fsType. Its filesystem carries $LABEL
        # whether it sits on a single device or on an mdadm RAID0 of several, so
        # mount it by label and leave the devices untouched. The zfs mount unit
        # sees $MNT already mounted and skips itself.
        if ! grep -qE '(^|,)zfs_member(,|$)' <<<"$FSTYPES"; then
          echo "Devices hold a non-zfs filesystem ($FSTYPES); keeping the legacy mount."
          legacyDevice="/dev/disk/by-label/$LABEL"
          if [ ! -e "$legacyDevice" ]; then
            echo "No $legacyDevice to mount, refusing to guess." >&2
            exit 1
          fi
          mkdir -p "$MNT"
          if ! mountpoint -q "$MNT"; then
            # Probe the labelled filesystem, since RAID members only identify
            # the array and cfg.fsOpts now describes the future ZFS mount.
            legacyType=$(blkid -p -s TYPE -o value "$legacyDevice")
            case "$legacyType" in
              ext2) opts=${escapeShellArg (concatStringsSep "," legacyFsOpts.ext2)} ;;
              xfs) opts=${escapeShellArg (concatStringsSep "," legacyFsOpts.xfs)} ;;
              *) echo "Unsupported legacy filesystem $legacyType on $legacyDevice." >&2; exit 1 ;;
            esac
            mount -t "$legacyType" -o "$opts" "$legacyDevice" "$MNT"
          fi

          if [ -n "$BACKUP" ] && ! zfs list -H -t snapshot -o name -d 1 "$BACKUP" | grep . >/dev/null; then
            echo "WARNING: no readable backup snapshot at $BACKUP." >&2
            echo "WARNING: a stop/start will wipe this volume and any state on it" >&2
            echo "WARNING: will be lost. Seed $BACKUP from $MNT and snapshot it first." >&2
          fi
          exit 0
        fi

        echo "Devices claim to be zfs members but no $POOL pool was importable." >&2
        exit 1
      '';
    };

    zfsPostMountScript = pkgs.writeShellApplication {
      name = cfg.postMountServiceName;
      runtimeInputs = with pkgs; [coreutils util-linux];
      text = ''
        set -euo pipefail

        if ! mountpoint -q ${escapeShellArg cfg.mountPoint}; then
          echo "${cfg.mountPoint} is not mounted, refusing to populate it." >&2
          exit 1
        fi

        ${cfg.postMountScript}
      '';
    };

    zfsSnapshotScript = pkgs.writeShellApplication {
      name = snapCfg.serviceName;
      runtimeInputs = with pkgs; [config.boot.zfs.package coreutils gnugrep gnused util-linux];
      text = ''
        dataset=${escapeShellArg zfsCfg.dataset}
        backup=${escapeShellArg (optionalString zfsCfg.backup.enable zfsCfg.backup.dataset)}
        prefix=${escapeShellArg snapCfg.prefix}
        keep=${toString snapCfg.keep}
        backupKeep=${toString zfsCfg.backup.keep}

        # Only a confirmed legacy mount makes a missing dataset expected.
        # Otherwise let ZFS report the lookup failure to systemd.
        if findmnt --mountpoint ${escapeShellArg cfg.mountPoint} \
          --source ${escapeShellArg "/dev/disk/by-label/${cfg.label}"} --types ext2,xfs >/dev/null; then
          echo "${snapCfg.serviceName}: legacy volume still mounted, skipping"
          exit 0
        fi
        zfs list -H -o name "$dataset" >/dev/null

        ${datasetLookup}

        # Match by GUID even if an operator renamed a snapshot. A full send
        # is safe only for a destination we know does not exist.
        replication_base() {
          local dstguids source name guid
          if dataset_exists "$backup"; then
            dstguids=$(zfs list -H -t snapshot -o guid -d 1 "$backup") || return 1
          elif [ "$?" -eq 1 ]; then
            return 0
          else
            return 1
          fi
          source=$(zfs list -H -t snapshot -o name,guid -S createtxg -d 1 "$dataset") || return 1
          while IFS=$'\t' read -r name guid; do
            if [ -n "$guid" ] && grep -Fxq -- "$guid" <<<"$dstguids"; then
              printf '%s\t%s\n' "$name" "$guid"
              return 0
            fi
          done <<<"$source"
          echo "No common snapshot with existing $backup, refusing to overwrite it." >&2
          return 1
        }

        # Prune $1 to the newest $2, skipping held snapshots -- an operator's
        # explicit "keep this one" marker, which `zfs destroy` refuses anyway,
        # so without the skip a single hold fails every run from then on.
        prune_to() {
          local ds="$1" n="$2" baseGuid="''${3:-}" baseName=""
          local name guid userrefs stamp prune snapshots
          local toPrune=()
          snapshots=$(zfs list -H -t snapshot -o name,guid,userrefs -s createtxg -d 1 "$ds")
          while IFS=$'\t' read -r name guid userrefs; do
            stamp=''${name#"$ds@$prefix-"}
            [ "$stamp" = "$name" ] && continue
            [[ $stamp =~ ^[0-9]{8}T[0-9]{6}Z$ ]] || continue
            [ "$userrefs" = 0 ] && toPrune+=("$name")
            if [ "$guid" = "$baseGuid" ]; then
              baseName="$name"
            fi
          done <<<"$snapshots"

          prune=$(( ''${#toPrune[@]} - n ))
          for ((i = 0; i < prune; i++)); do
            # An old replication base may cost one extra snapshot.
            [ "''${toPrune[i]}" != "$baseName" ] || continue
            echo "${snapCfg.serviceName}: pruning ''${toPrune[i]}"
            zfs destroy "''${toPrune[i]}"
          done
        }

        # Remember the last confirmed common GUID locally so an offline
        # backup cannot make pruning discard the next incremental base.
        property=${backupGuidProperty}
        base=""
        protected=""
        offline=false
        if [ -n "$backup" ]; then
          if common=$(replication_base); then
            IFS=$'\t' read -r base protected <<<"$common"
          else
            offline=true
            protected=$(zfs get -H -o value -s local "$property" "$dataset")
            if [ -z "$protected" ] || [ "$protected" = "-" ]; then
              echo "Cannot verify $backup and no local base is recorded, pausing snapshots." >&2
              exit 1
            fi
          fi
        fi

        stamp=$(date -u +%Y%m%dT%H%M%SZ)
        snapshot="$dataset@$prefix-$stamp"
        zfs snapshot "$snapshot"
        echo "${snapCfg.serviceName}: created $snapshot"

        # Also prune on a failed send, receive or backup prune. The EXIT
        # trap preserves the failure status for systemd.
        trap 'prune_to "$dataset" "$keep" "$protected"' EXIT
        if [ "$offline" = true ]; then
          echo "Cannot verify $backup, keeping a local snapshot only." >&2
          exit 1
        fi

        if [ -n "$backup" ]; then
          if [ -n "$base" ]; then
            echo "${snapCfg.serviceName}: replicating $base..$snapshot to $backup"
            zfs send -i "$base" "$snapshot" | zfs recv -u -F "$backup"
          else
            echo "${snapCfg.serviceName}: first full send to $backup"
            zfs send "$snapshot" | zfs recv -u "$backup"
          fi

          protected=$(zfs get -H -o value guid "$snapshot")
          zfs set "$property=$protected" "$dataset"
          prune_to "$backup" "$backupKeep"
        fi
      '';
    };
  in {
    key = ./profile-aws-ec2-ephemeral.nix;

    options.services.aws.ec2.ephemeral = {
      enableMountOnCreation = mkOption {
        type = bool;
        default = true;
        description = ''
          Whether to ensure the ephemeral volume is mounted automatically after
          it becomes available.

          Unused when `fsType` is `zfs`, where the mount is a systemd unit
          wanted by `multi-user.target` rather than an automount.
        '';
      };

      enablePostMountService = mkOption {
        type = bool;
        default = true;
        description = ''
          Whether to enable post mounting service handling.
        '';
      };

      fsOpts = mkOption {
        type = listOf str;
        default = legacyFsOpts.${cfg.fsType} or [];
        description = ''
          File system tuning options used during mounting.

          When `fsType` is `zfs` these are the mount unit's options, and an
          empty list means `defaults`; the tuning that would otherwise live
          here is set as dataset properties instead, via the `zfs` options.
        '';
      };

      fsType = mkOption {
        type = enum ["ext2" "xfs" "zfs"];
        default = "ext2";
        description = ''
          The file system to use for ephemeral storage.

          The block devices will be formatted with this file system. If the
          file system is to be changed, the instance will need to be
          re-deployed and then stopped and restarted to re-instantiate the
          ephemeral block device(s) at which point auto-format and relabelling
          will occur.

          `zfs` creates a pool across the instance store devices rather than a
          filesystem on one device or an mdadm RAID0 of several, and brings
          snapshots and replication with it; see the `zfs` options and the zfs
          notes at the top of this module.

          NOTE: Changing to a file system other than ext2, xfs or zfs will
          require extending the nixos module code to support the new
          filesystem(s).
        '';
      };

      hasEphemeral = mkOption {
        type = bool;
        readOnly = true;
        default = hasEphemeral;
        description = ''
          Whether this profile expects NVMe instance storage for the configured
          EC2 instance type. Use this in assertions for workloads that require
          instance storage. Device discovery runs separately at boot.
        '';
      };

      label = mkOption {
        type = str;
        default = "ephemeral";
        description = ''
          The block device label to be applied to the ephemeral storage file
          system.

          Mounting by label allows the underlying device to be either a
          direct NVMe block device or a RAID array.

          When `fsType` is `zfs` nothing is labelled, but this is still the
          label looked for when falling back to a volume an earlier `fsType`
          left behind.
        '';
      };

      mountPoint = mkOption {
        type = str;
        default = "/ephemeral";
        description = ''
          The location to mount ephemeral storage.
        '';
      };

      postMountScript = mkOption {
        type = str;
        default =
          if hasNode
          then ''
            mkdir -p ${cfg.mountPoint}/cardano-node
            chown -R cardano-node:cardano-node ${cfg.mountPoint}/cardano-node || true
          ''
          else ''
            echo "Cardano node module not detected, exiting."
          '';
        description = ''
          Default post ephemeral block device mount script code, to be embedded
          inside a bash writeShellApplication wrapper.
        '';
      };

      postMountServiceName = mkOption {
        type = str;
        default = "ephemeral-post-mount";
        description = ''
          The systemd service name for post mount set up, excluding the
          `.service` suffix.
        '';
      };

      raidCfgFile = mkOption {
        type = str;
        default = "/etc/mdadm/mdadm.conf";
        description = ''
          The dynamically created and mutable raid configuration file for
          ephemeral storage.

          Unused when `fsType` is `zfs`, which stripes its own vdevs.
        '';
      };

      raidDevice = mkOption {
        type = str;
        default = "/dev/md127";
        description = ''
          RAID often reverts to /dev/md127 due to auto scan and assemble
          despite proper use of /etc/mdadm.conf, so to avoid device index
          switching, default to use of the autoscan index from the time of
          RAID array creation.

          Unused when `fsType` is `zfs`, which stripes its own vdevs.
        '';
      };

      serviceName = mkOption {
        type = str;
        default = "ephemeral-setup";
        description = ''
          The systemd service name for formatting ephemeral block devices,
          excluding the `.service` suffix.
        '';
      };

      specialEphemeralInstanceTypePrefixes = mkOption {
        type = listOf str;
        default = ["i3" "i7" "trn1"];
        description = ''
          Aws ec2 instance type prefixes which contain ephemeral NVMe block
          devices without also containing the standard `d` identifier in the
          instance type for disk backed storage.
        '';
      };

      symlinkTarget = mkOption {
        type = str;
        default = "/dev/ephemeral";
        description = ''
          The symlink target linking to the ephemeral block storage file system.

          Unused when `fsType` is `zfs`, where the pool is imported by device
          id rather than mounted through a stable symlink.
        '';
      };

      zfs = {
        backup = {
          enable = mkOption {
            type = bool;
            default = true;
            description = ''
              Whether to replicate `zfs.dataset` snapshots to
              `zfs.backup.dataset` with `zfs send`/`zfs recv`, and to restore
              from there if the local dataset is missing. Without it
              the snapshots only ever live on the instance store, which any
              stop/start destroys.
            '';
          };

          dataset = mkOption {
            type = str;
            default = "tank/ephemeral-backup";
            description = ''
              Dedicated replication destination on persistent storage. Its
              parent must already exist. The default is on the root pool, which
              survives an EC2 stop/start. Changing `zfs.poolName` leaves the
              default unchanged. Off-host replication requires a separate
              transport.

              After any initial seeding, let only this host's replication
              service write to or snapshot this dataset. Incremental receives
              use `zfs recv -F`, which can discard destination writes and
              destroy snapshots newer than the last shared snapshot, even
              if their names fall outside the configured snapshot prefix.
            '';
          };

          keep = mkOption {
            type = ints.positive;
            default = 12;
            description = ''
              Snapshots retained on the backup side, bounded separately from
              the source because these are the ones occupying persistent space
              that the root pool's other consumers also need.
            '';
          };
        };

        compression = mkOption {
          type = str;
          default = "off";
          description = ''
            Pool wide `compression` property. Left off by default so that hosts
            used for storage performance comparisons are not confounded by it;
            `lz4` is a reasonable choice otherwise.
          '';
        };

        dataset = mkOption {
          type = str;
          default = "${zfsCfg.poolName}/state";
          description = ''
            The dataset mounted at `mountPoint`, and the one snapshotted.
            Created with `mountpoint=legacy` so that the mount is a systemd
            unit other units can order against, rather than zfs mounting it
            behind our back.
          '';
        };

        poolName = mkOption {
          type = str;
          default = "instance-store";
          description = ''
            Zpool name. Must not collide with the root pool, usually `tank`,
            nor with `label`: a pool member partition carries the pool name as
            its own filesystem label, so sharing the two makes
            `/dev/disk/by-label/<label>` resolve to the pool rather than to a
            filesystem.
          '';
        };

        recordSize = mkOption {
          type = str;
          default = "16K";
          description = ''
            Dataset `recordsize`. A directory holding both a large sqlite
            database with a write ahead log and an LSM tree has no single right
            answer: the database reads randomly in small pages and amplifies
            against large records, while the LSM writes long sequential runs
            and would prefer them. The default favours the database, whose
            random reads sit on the serving path.

            The setup service applies this on each start. Only newly written
            blocks use the current value. Changing it does not rewrite an
            existing dataset.
          '';
        };

        snapshots = {
          enable = mkOption {
            type = bool;
            default = true;
            description = "Whether to take rolling snapshots of `zfs.dataset`.";
          };

          keep = mkOption {
            type = ints.positive;
            default = 36;
            description = ''
              Number of recent prefixed snapshots to retain. With the default
              cadence, 36 is a 12 hour recovery window. Held snapshots and
              the last common snapshot needed for incremental replication
              may be retained beyond this window.
            '';
          };

          onCalendar = mkOption {
            type = str;
            default = "*:0/20";
            description = "systemd `OnCalendar` cadence. Default: every 20 minutes.";
          };

          prefix = mkOption {
            type = str;
            default = "autosnap";
            description = ''
              Snapshot name prefix. Only snapshots with this prefix are pruned.
            '';
          };

          serviceName = mkOption {
            type = str;
            default = "ephemeral-zfs-snapshots";
            description = ''
              The systemd service and timer name for rolling snapshots and
              replication, excluding the `.service` and `.timer` suffixes.
            '';
          };
        };

        sync = mkOption {
          type = enum ["standard" "always" "disabled"];
          default = "standard";
          description = ''
            Dataset `sync` property. `disabled` recovers most of the write cost
            of zfs over ext2 and is defensible here, since the volume is
            destroyed by any stop/start anyway -- but it does mean a host crash
            can lose acknowledged writes, so it is not the default.
          '';
        };
      };
    };

    config = mkIf hasEphemeral (mkMerge [
      # The ext2 and xfs path, where a systemd service formats and labels the
      # devices and nixos `fileSystems` handles discovery, mounting and
      # unmounting by label.
      (mkIf (cfg.fsType != "zfs") {
        fileSystems = {
          "${cfg.label}" = {
            inherit (cfg) fsType label mountPoint;

            # The systemd service will handle the formatting logic.
            autoFormat = false;

            options =
              [
                # Wait until systemd ephemeral setup is complete so the file system will exist.
                "x-systemd.requires=${cfg.serviceName}.service"
                "x-systemd.after=${cfg.serviceName}.service"

                # Required to avoid systemd order cycling problems that otherwise occur.
                # The ephemeral file system will be auto-mounted on the first access attempt.
                "x-systemd.automount"
              ]
              ++ cfg.fsOpts;
          };
        };

        # Make /etc/mdadm.conf reflect the dynamically created mutable raid
        # config file.
        environment.etc."mdadm.conf".source = mkForce cfg.raidCfgFile;

        systemd.services = {
          ${cfg.serviceName} = {
            serviceConfig = {
              Type = "oneshot";
              ExecStart = getExe (pkgs.writeShellApplication {
                name = cfg.serviceName;

                runtimeInputs = with pkgs; [e2fsprogs fd jq kmod mdadm util-linux xfsprogs];
                text = ''
                  set -euo pipefail

                  LABEL="${cfg.label}"
                  RAID_CFG="${cfg.raidCfgFile}"
                  RAID_DEV="${cfg.raidDevice}"
                  SYM_TGT="${cfg.symlinkTarget}"

                  IS_EMPTY() {
                    DEV="$1"
                    RESULT=$(lsblk --fs --json "$DEV" \
                      | jq -r 'any(.blockdevices[]; (has("children") | not) and (.fstype == null))')

                    if [ "$RESULT" = "true" ]; then
                      return 0
                    else
                      return 1
                    fi
                  }

                  mapfile -t INSTANCE_BD < <(fd 'nvme-Amazon_EC2_NVMe_Instance_Storage_AWS[0-9A-F]{17}$' /dev/disk/by-id/ | sort)
                  NUM_BD="''${#INSTANCE_BD[@]}"

                  echo "Number of ephemeral block devices detected are: $NUM_BD, comprised of:"
                  printf "%s\n" "''${INSTANCE_BD[@]}"

                  # Check ephemeral storage is available
                  if [ "$NUM_BD" -eq "0" ]; then
                    echo "No ephemeral block devices found, aborting."
                    exit 0
                  fi

                  # Check if all ephemeral storage is empty
                  EMPTY="true"
                  for DEV in "''${INSTANCE_BD[@]}"; do
                    if ! IS_EMPTY "$DEV"; then
                      echo "Device $DEV has a file system or holds partitions."
                      EMPTY="false"
                    fi
                  done

                  if [ "$EMPTY" = "false" ]; then
                    echo "One or more ephemeral block devices are not empty; symlinking only..."
                  else
                    echo "Ephemeral block device(s) appear to be empty, formatting and symlinking..."
                  fi

                  # Create the filesystem and symlink as applicable
                  if [ "$NUM_BD" -eq "1" ]; then
                    if [ "$EMPTY" = "true" ]; then
                      set -x
                      mkfs -t ${cfg.fsType} -L "$LABEL" "''${INSTANCE_BD[@]}"
                    fi
                    ln -svf "''${INSTANCE_BD[@]}" "$SYM_TGT"
                    set +x
                  elif [ "$NUM_BD" -gt "1" ]; then
                    echo "Multiple ephemeral block devices are available..."
                    if [ "$EMPTY" = "true" ]; then
                      set -x
                      mdadm --create "$RAID_DEV" --raid-devices="$NUM_BD" --level=0 "''${INSTANCE_BD[@]}"
                      mdadm --detail --scan | tee "$RAID_CFG"
                      mkfs -t ${cfg.fsType} -L "$LABEL" "$RAID_DEV"
                      ln -svf "$RAID_DEV" "$SYM_TGT"
                      set +x
                    else
                      if [ -b "$RAID_DEV" ]; then
                        ln -svf "$RAID_DEV" "$SYM_TGT"
                      fi
                    fi
                    exit 0
                  else
                    echo "The number of ephemeral block devices was not properly recognized: $NUM_BD"
                    exit 1
                  fi
                '';
              });
            };
          };

          ${cfg.postMountServiceName} = {
            after = ["${cfg.label}.mount"];
            requires = ["${cfg.label}.mount"];
            wantedBy = ["${cfg.label}.mount"];
            serviceConfig = {
              Type = "oneshot";
              ExecStart = getExe (pkgs.writeShellApplication {
                name = cfg.serviceName;
                text = ''
                  set -euo pipefail

                  ${cfg.postMountScript}
                '';
              });
            };
          };

          "${cfg.serviceName}-mount-on-creation" = mkIf cfg.enableMountOnCreation {
            wantedBy = ["multi-user.target"];
            serviceConfig = {
              Type = "oneshot";
              ExecStart = getExe (pkgs.writeShellApplication {
                name = "${cfg.serviceName}-mount-on-creation";
                text = ''
                  set -euo pipefail

                  while true; do
                    echo "Sleeping 10 seconds until mount on created attempt..."
                    sleep 10
                    # shellcheck disable=SC2010
                    if ls -1 / | grep -q ${removePrefix "/" cfg.mountPoint}; then
                      echo "Found: ${cfg.mountPoint}"

                      # Trigger the systemd auto-mount service
                      ls ${cfg.mountPoint}

                      touch ${cfg.mountPoint}/.mounted

                      break
                    fi
                  done
                '';
              });
            };
          };
        };
      })

      # The zfs path, where the instance store becomes a pool, the mount is a
      # unit of ours, and the dataset is snapshotted and replicated.
      (mkIf (cfg.fsType == "zfs") {
        assertions = [
          {
            assertion = hasPrefix "${zfsCfg.poolName}/" zfsCfg.dataset;
            message = ''
              services.aws.ec2.ephemeral.zfs.dataset ("${zfsCfg.dataset}") must
              be a dataset of zfs.poolName ("${zfsCfg.poolName}").
            '';
          }
          {
            assertion =
              !zfsCfg.backup.enable
              || head (splitString "/" zfsCfg.backup.dataset) != zfsCfg.poolName;
            message = ''
              services.aws.ec2.ephemeral.zfs.backup.dataset
              ("${zfsCfg.backup.dataset}") is on the ephemeral pool
              ("${zfsCfg.poolName}"), which a stop/start destroys along with
              the snapshots it is meant to preserve. Point it at persistent
              storage, usually the root pool.
            '';
          }
          {
            assertion = zfsCfg.poolName != cfg.label;
            message = ''
              services.aws.ec2.ephemeral.zfs.poolName and
              services.aws.ec2.ephemeral.label are both "${cfg.label}". A pool
              member partition carries the pool name as its filesystem label,
              so /dev/disk/by-label/${cfg.label} resolves to the pool rather
              than to a filesystem, and a later deploy of a non-zfs fsType
              mounts that partition instead of reporting a missing device.
              Give the pool a name the label path never looks for.
            '';
          }
        ];

        boot.supportedFilesystems = ["zfs"];

        systemd = {
          services =
            {
              ${cfg.serviceName} = {
                description = "Create, import or fall back for aws ec2 instance store";
                wantedBy = ["multi-user.target"];
                serviceConfig = {
                  Type = "oneshot";
                  RemainAfterExit = true;
                  ExecStart = getExe zfsSetupScript;
                };
              };

              ${cfg.postMountServiceName} = {
                description = "Populate ephemeral storage once mounted";
                after = ["${cfg.serviceName}.service" mountUnit];
                wants = [mountUnit];
                requires = ["${cfg.serviceName}.service"];
                wantedBy = ["multi-user.target"];
                serviceConfig = {
                  Type = "oneshot";
                  RemainAfterExit = true;
                  ExecStart = getExe zfsPostMountScript;
                };
              };

              ${snapCfg.serviceName} = mkIf snapCfg.enable {
                description = "Rolling zfs snapshot of ${zfsCfg.dataset} for point-in-time recovery";
                after = ["${cfg.serviceName}.service"];
                serviceConfig = {
                  Type = "oneshot";
                  ExecStart = getExe zfsSnapshotScript;
                };
              };
            }
            # Without the mount, cardano-node would write its chain database to
            # the root pool. Ordering it after post mount also guarantees its
            # directory exists and is owned before it starts.
            // optionalAttrs hasNode {
              cardano-node = {
                after = ["${cfg.postMountServiceName}.service"];
                requires = ["${cfg.postMountServiceName}.service"];
              };
            };

          timers.${snapCfg.serviceName} = mkIf snapCfg.enable {
            description = "Schedule rolling zfs snapshots of ephemeral storage";
            wantedBy = ["timers.target"];
            timerConfig = {
              OnCalendar = snapCfg.onCalendar;
              Persistent = true;
            };
          };

          mounts = [
            {
              description = "Ephemeral zfs dataset";
              what = zfsCfg.dataset;
              where = cfg.mountPoint;
              type = "zfs";
              options =
                if cfg.fsOpts == []
                then "defaults"
                else concatStringsSep "," cfg.fsOpts;
              requires = ["${cfg.serviceName}.service"];
              after = ["${cfg.serviceName}.service"];
              wantedBy = ["multi-user.target"];

              # A mount unit's default dependencies include Before=local-fs.target,
              # and local-fs.target is ordered before sysinit.target, which every
              # ordinary service -- including our setup unit -- is ordered after.
              # Depending on the setup unit therefore closes an ordering cycle
              # (mount -> setup -> sysinit.target -> local-fs.target -> mount) which
              # systemd resolves by deleting jobs, local-fs.target's among them.
              # Opting out of default dependencies drops the local-fs.target edge;
              # the umount ones below are the part worth keeping by hand.
              #
              # This is the same trap the ext2 path sidesteps with
              # x-systemd.automount.
              conflicts = ["umount.target"];
              before = ["umount.target"];

              unitConfig = {
                DefaultDependencies = false;

                # Skipped when the setup unit mounted a legacy volume here
                # first. Note systemd adopts an already mounted path into this
                # unit regardless, so the condition only gates mount attempts.
                ConditionPathIsMountPoint = "!${cfg.mountPoint}";
              };
            }
          ];
        };
      })
    ]);
  };
}
