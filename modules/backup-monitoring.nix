# Backup monitoring: failure alerts via Pushover + an Uptime Kuma dead man's switch.

{ config, pkgs, lib, ... }:

let
  pool = "backup9000";
  maxSuccessAgeHours = 36;
  maxCapacityPercent = 85;
  syncoidRuntimeMaxSec = 12 * 60 * 60;
  markerDir = "/var/lib/backup-health";

  monitoredUnits = [
    "syncoid-tank9000"
    "sanoid"
    "zfs-prune-snapshots"
    "nextcloud-backup"
    "vaultwarden-backup"
  ];

  markedUnits = [ "syncoid-tank9000" ];

  # Immich's built-in nightly pg_dump (Admin > Settings > Backup). It lands
  # inside mediaLocation, so ZFS snapshots, syncoid and the B2 sync all carry
  # it — but nothing alerts if it stops, or if it's disabled in the UI.
  immichBackupDir = "/tank9000/ds1/immich/backups";
  immichBackupMinBytes = 1024 * 1024;

  notifyOnFailure = { onFailure = [ "pushover-notify@%n.service" ]; };

  # "+" runs outside the sandbox; syncoid's ProtectSystem=strict makes /var/lib
  # read-only, so without it the touch fails with EROFS.
  mkMarker = unit: {
    serviceConfig.ExecStartPost = "+${pkgs.coreutils}/bin/touch ${markerDir}/${unit}.success";
  };
in
{
  # Needs PUSHOVER_TOKEN, PUSHOVER_USER, KUMA_PUSH_TOKEN.
  age.secrets."pushover-env" = { file = ../secrets/pushover-env.age; };

  systemd.tmpfiles.rules = [ "d ${markerDir} 0755 root root -" ];

  systemd.services = lib.mkMerge [
    (lib.genAttrs monitoredUnits (_: notifyOnFailure))
    (lib.genAttrs markedUnits mkMarker)

    {
      # Turns a silent wedge into a failure. Safe: syncoid sends are resumable.
      "syncoid-tank9000".serviceConfig.RuntimeMaxSec = syncoidRuntimeMaxSec;

      "pushover-notify@" = {
        description = "Pushover notification for %i";
        serviceConfig = {
          Type = "oneshot";
          User = "root";
          Group = "root";
          EnvironmentFile = config.age.secrets."pushover-env".path;
          # %i is expanded in Environment=, but not inside the script file.
          Environment = [ "FAILED_UNIT=%i" ];
        };
        path = with pkgs; [ curl systemd coreutils ];
        script = ''
          set -uo pipefail

          # "|| true" is load-bearing: NixOS prepends "set -e", and systemctl
          # status exits non-zero for failed (3) and missing (4) units, which is
          # every unit we get called for.
          detail=$(systemctl status --full --lines=20 --no-pager "$FAILED_UNIT" 2>&1 | tail -c 700 || true)

          # --form-string, not -F: a leading @ would be read as a filename.
          curl -sS --max-time 20 \
            --form-string "token=$PUSHOVER_TOKEN" \
            --form-string "user=$PUSHOVER_USER" \
            --form-string "title=hal9000: $FAILED_UNIT failed" \
            --form-string "message=$detail" \
            --form-string "priority=1" \
            https://api.pushover.net/1/messages.json >/dev/null
        '';
      };

      "backup-health-check" = {
        description = "Verify backup freshness and pool capacity, ping Uptime Kuma";
        serviceConfig = {
          Type = "oneshot";
          User = "root";
          Group = "root";
          EnvironmentFile = config.age.secrets."pushover-env".path;
        };
        path = with pkgs; [ zfs curl coreutils findutils ];
        script = ''
          set -uo pipefail

          problems=""
          now=$(date +%s)

          for unit in ${lib.concatStringsSep " " markedUnits}; do
            marker="${markerDir}/$unit.success"
            if [ ! -e "$marker" ]; then
              problems="$problems; $unit has never recorded a success"
              continue
            fi
            age_h=$(( ( now - $(stat -c %Y "$marker") ) / 3600 ))
            if [ "$age_h" -gt ${toString maxSuccessAgeHours} ]; then
              problems="$problems; $unit last succeeded ''${age_h}h ago (limit ${toString maxSuccessAgeHours}h)"
            fi
          done

          # Newest Immich DB dump: must exist, be fresh, and not be a stub.
          newest=$(find ${immichBackupDir} -maxdepth 1 -type f -name '*.sql.gz' \
                     -printf '%T@ %s %p\n' 2>/dev/null | sort -n | tail -1 || true)
          if [ -z "$newest" ]; then
            problems="$problems; no Immich DB dumps in ${immichBackupDir}"
          else
            read -r mtime size _ <<< "$newest"
            age_h=$(( ( now - ''${mtime%.*} ) / 3600 ))
            if [ "$age_h" -gt ${toString maxSuccessAgeHours} ]; then
              problems="$problems; newest Immich DB dump is ''${age_h}h old (limit ${toString maxSuccessAgeHours}h)"
            elif [ "$size" -lt ${toString immichBackupMinBytes} ]; then
              problems="$problems; newest Immich DB dump is only ''${size} bytes"
            fi
          fi

          # Snapshot listing can block for minutes under load; zpool get stays
          # fast. Treat a timeout as unknown rather than failing.
          cap=$(timeout 30 zpool get -Hp -o value capacity ${pool} 2>/dev/null || true)
          if [ -z "$cap" ]; then
            echo "warning: could not read ${pool} capacity within 30s"
          elif [ "$cap" -gt ${toString maxCapacityPercent} ]; then
            problems="$problems; ${pool} is ''${cap}% full (limit ${toString maxCapacityPercent}%)"
          fi

          summary="''${cap:-?}% used"

          if [ -n "$problems" ]; then
            problems="''${problems#; }"
            echo "UNHEALTHY: $problems" >&2

            curl -sS --max-time 20 \
              --form-string "token=$PUSHOVER_TOKEN" \
              --form-string "user=$PUSHOVER_USER" \
              --form-string "title=hal9000: backup check failed" \
              --form-string "message=$problems" \
              --form-string "priority=1" \
              https://api.pushover.net/1/messages.json >/dev/null || true

            curl -sS -G --max-time 20 \
              --data-urlencode "status=down" \
              --data-urlencode "msg=$problems" \
              "http://127.0.0.1:3001/api/push/$KUMA_PUSH_TOKEN" >/dev/null || true

            exit 1
          fi

          echo "healthy: $summary"

          # Don't fail the unit if only the heartbeat is undeliverable, but say
          # so: Kuma can't alert on pings it never receives.
          if ! curl -sS -G --max-time 20 \
                 --data-urlencode "status=up" \
                 --data-urlencode "msg=$summary" \
                 "http://127.0.0.1:3001/api/push/$KUMA_PUSH_TOKEN" >/dev/null; then
            echo "warning: Kuma push failed; dead-man's-switch is blind" >&2
            curl -sS --max-time 20 \
              --form-string "token=$PUSHOVER_TOKEN" \
              --form-string "user=$PUSHOVER_USER" \
              --form-string "title=hal9000: Kuma heartbeat failed" \
              --form-string "message=Backups healthy ($summary) but the Kuma push failed, so heartbeat monitoring is not working." \
              --form-string "priority=0" \
              https://api.pushover.net/1/messages.json >/dev/null || true
          fi
        '';
      };
    }
  ];

  systemd.timers."backup-health-check" = {
    wantedBy = [ "timers.target" ];
    partOf = [ "backup-health-check.service" ];
    timerConfig = {
      OnCalendar = "hourly";
      RandomizedDelaySec = "5m";
      Persistent = true;
      Unit = "backup-health-check.service";
    };
  };
}
