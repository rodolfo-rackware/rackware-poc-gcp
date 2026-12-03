#!/bin/bash
# =============================================================================
#  rw-gcp-bootstrap.sh - GCE startup script for the RackWare RMM POC VM
#
#  Runs at EVERY boot. It starts the "rackware-install" systemd unit, which:
#    - runs install-rmm77.sh unattended (values come from instance metadata);
#      when the OS update needs a reboot, the VM reboots and this continues
#    - reports progress as guest attributes rackware/status (read by deploy.sh)
#    - when done: publishes the license request file, reboots once, then places
#      the auto-provisioning service-account key on the RMM and adds the RackWare
#      cloud user(s) for it as soon as the RMM runs (after the license)
#  The work runs in its own systemd unit because "dnf update" upgrades the
#  Google guest agent, which would otherwise kill a long-running startup script.
#
#  Logs: /var/log/rackware-gcp-bootstrap.log and /root/rackware-install/*.log
# =============================================================================
set -u
MD=http://metadata.google.internal/computeMetadata/v1
DIR=/root/rackware-install
DONE=$DIR/.installed
SELF=/usr/local/sbin/rw-gcp-bootstrap.sh
KEYFILE=/root/rackware-gcp-autoprovision.json
UNIT=rackware-install

md()  { curl -sf -H 'Metadata-Flavor: Google' "$MD/instance/attributes/$1"; }
ga()  { curl -sf -X PUT -H 'Metadata-Flavor: Google' --data "$2" "$MD/instance/guest-attributes/rackware/$1" >/dev/null 2>&1; }
say() { echo "[$(date '+%F %T')] $*"; }
status() { ga status "$1"; say "STATUS: $1"; }

# ---- RackWare cloud users for auto-provisioning (one per target project), added with
#   rw clouduser add <name> -p gcp --gcp-service-file <key.json> --projectid <project>
# (RMM Product Operations (CLI) Guide, 8.1.1.6). The rmm service only runs once the
# license is applied, so a systemd timer retries every 2 minutes and switches itself off
# when every cloud user exists. Result: guest attribute rackware/clouduser.
CU_UNIT=rackware-clouduser
CU_DONE=$DIR/.cloudusers-added
rwcmd() { timeout 120 bash -lc "$1" 2>&1 | sed 's/\x1b\[[0-9;]*m//g'; }   # rw needs root's login env
clouduser_name() { if [ "$2" -eq 1 ]; then echo GCP; else echo "GCP-$1"; fi; }   # $1 project, $2 how many
add_cloudusers() {
  local projects p name n added=() missing=() msgs=""
  projects="$(md rw-clouduser-projects | tr ',' ' ')"
  if [ -z "$projects" ] || [ ! -s "$KEYFILE" ]; then
    say "clouduser: nothing to do (no target projects or no key)"; systemctl disable --now "$CU_UNIT.timer" >/dev/null 2>&1; return 0
  fi
  n=$(echo $projects | wc -w)
  for p in $projects; do
    name="$(clouduser_name "$p" "$n")"
    if ! rwcmd "rw clouduser show" | grep -qw -- "$name"; then
      rwcmd "rw clouduser add '$name' -p gcp --gcp-service-file '$KEYFILE' --projectid '$p'" > "$DIR/.clouduser-$name.out"
    fi
    # success = the RMM lists it (rw exit codes are not documented)
    if rwcmd "rw clouduser show" | grep -qw -- "$name"; then added+=("$name ($p)")
    else missing+=("$name"); msgs+="clouduser $name for $p not added yet: $(tail -2 "$DIR/.clouduser-$name.out" 2>/dev/null | tr '\n' ' ' | cut -c1-200)"$'\n'; fi
  done
  # the timer runs every 2 minutes: log a reason only when it changes
  if [ -n "$msgs" ] && [ "$msgs" != "$(cat "$DIR/.clouduser-last" 2>/dev/null)"$'\n' ]; then
    printf '%s' "$msgs" | while IFS= read -r m; do say "$m"; done
    printf '%s' "$msgs" > "$DIR/.clouduser-last"
  fi
  if [ ${#missing[@]} -eq 0 ]; then
    ga clouduser "added: ${added[*]}"; say "clouduser: added ${added[*]}"
    touch "$CU_DONE"; rm -f "$DIR"/.clouduser-*.out "$DIR/.clouduser-last"
    systemctl disable --now "$CU_UNIT.timer" >/dev/null 2>&1
  else
    ga clouduser "pending: ${missing[*]} - added automatically within 2 minutes after the license is applied"
  fi
}
setup_clouduser_timer() {
  [ -f "$CU_DONE" ] && return 0
  [ -n "$(md rw-clouduser-projects)" ] && [ -s "$KEYFILE" ] || return 0
  cat > "/etc/systemd/system/$CU_UNIT.service" <<EOF
[Unit]
Description=Add the RackWare GCP cloud user(s) once the RMM runs
[Service]
Type=oneshot
ExecStart=$SELF clouduser
EOF
  cat > "/etc/systemd/system/$CU_UNIT.timer" <<EOF
[Unit]
Description=Retry adding the RackWare GCP cloud user(s) every 2 minutes until done
[Timer]
OnActiveSec=30s
OnBootSec=2min
OnUnitActiveSec=2min
[Install]
WantedBy=timers.target
EOF
  systemctl daemon-reload
  systemctl enable --now "$CU_UNIT.timer" >/dev/null 2>&1
  ga clouduser "pending: added automatically within 2 minutes after the license is applied"
  say "clouduser timer started"
}

# ------------------------------------------------------------- clouduser mode
if [ "${1:-}" = "clouduser" ]; then
  exec >>/var/log/rackware-gcp-bootstrap.log 2>&1
  umask 077
  add_cloudusers
  exit 0
fi

# ------------------------------------------------------------------ boot mode
if [ "${1:-boot}" = "boot" ]; then
  mkdir -p "$DIR" && chmod 700 "$DIR"
  md startup-script > "$SELF" && chmod 700 "$SELF"
  if systemctl is-active --quiet "$UNIT"; then exit 0; fi
  systemctl reset-failed "$UNIT" >/dev/null 2>&1
  systemd-run --unit="$UNIT" --description="RackWare RMM unattended install" --collect "$SELF" run
  exit 0
fi

# ------------------------------------------------------------------ run mode
exec >>/var/log/rackware-gcp-bootstrap.log 2>&1
umask 077
PROJECT="$(curl -sf -H 'Metadata-Flavor: Google' "$MD/project/project-id")"
say "=== bootstrap run (project $PROJECT)"

secret() { gcloud secrets versions access latest --secret="$1" --project="$PROJECT" 2>/dev/null; }

# ---- progress: guest attribute rackware/progress = "<percent>|<what is happening now>".
# The percent is an estimate from the step and the time spent in it (weights from a measured
# ~16 minute run), the installer download from its bytes. It never goes backwards, also
# across the OS-update reboot. deploy.sh shows it next to the step, so the install never
# looks stuck.
PCTF=$DIR/.progress-max
publish_progress() {   # $1 percent, $2 detail
  local p="$1" m; m="$(cat "$PCTF" 2>/dev/null)"; [[ "$m" =~ ^[0-9]+$ ]] || m=0
  [ "$p" -lt "$m" ] && p=$m
  echo "$p" > "$PCTF"
  ga progress "$p|$2"
}
gb() { awk -v b="$1" 'BEGIN{printf "%.1f", b/1e9}'; }
DL_TXT=""; DL_PCT=""
download_info() {      # sets DL_TXT (text) and DL_PCT (0-100, empty when the size is unknown)
  local f size bytes; DL_TXT=""; DL_PCT=""
  f="$(ls -1 "$DIR"/rackware-v7*.sh 2>/dev/null | head -1)"; [ -n "$f" ] || return 0
  bytes=$(stat -c %s "$f" 2>/dev/null || echo 0); size="$(cat "$DIR/.installer-size" 2>/dev/null)"
  if [[ "$size" =~ ^[0-9]+$ ]] && [ "$size" -gt 0 ]; then
    DL_PCT=$(( bytes >= size ? 100 : bytes * 100 / size ))
    if [ "$DL_PCT" -ge 100 ]; then DL_TXT="installer downloaded ($(gb "$size") GB)"
    else DL_TXT="installer download $(gb "$bytes")/$(gb "$size") GB"; fi
  else DL_TXT="installer download $(gb "$bytes") GB"; fi
}
last_action() {        # newest message of install-rmm77.sh itself (not dnf or installer output)
  grep -E '^\[[0-9]{4}-[0-9-]+ [0-9:]+\] |^  \[( OK |WARN)\] ' "$1" 2>/dev/null | grep -v 'STEP [0-9]/6' \
    | tail -1 | sed -E 's/^\[[^]]*\] //; s/^  \[( OK |WARN)\] //; s/ \([^)]*\)$//' | cut -c1-60
}
progress_for() {       # $1 status text, $2 seconds in it, $3 install log -> publishes the progress
  local lo hi dur t="$2" p detail
  case "$1" in
    "STEP 1/6"*) lo=2;  hi=5;  dur=60 ;;
    "STEP 2/6"*) lo=5;  hi=35; dur=330 ;;
    rebooting*)  lo=35; hi=38; dur=90 ;;
    "STEP 3/6"*) lo=40; hi=50; dur=120 ;;
    "STEP 4/6"*) lo=50; hi=51; dur=30 ;;
    "STEP 5/6"*) lo=51; hi=95; dur=480 ;;
    "STEP 6/6"*) lo=95; hi=96; dur=30 ;;
    *)           lo=1;  hi=2;  dur=60 ;;
  esac
  if [ -f "$DIR/.rebooted" ]; then   # second pass after the reboot: steps 1-2 are quick
    case "$1" in "STEP 1/6"*) lo=38; hi=39; dur=30 ;; "STEP 2/6"*) lo=39; hi=40; dur=120 ;; esac
  fi
  [ "$t" -gt "$dur" ] && t=$dur
  p=$(( lo + (hi - lo) * t / dur )); [ "$p" -ge "$hi" ] && [ "$hi" -gt "$lo" ] && p=$(( hi - 1 ))
  download_info
  detail="$(last_action "$3")"
  case "$1" in
    "STEP 2/6"*) [ -n "$DL_TXT" ] && detail="${detail:+$detail; }$DL_TXT" ;;
    rebooting*)  detail="about 2 minutes" ;;
    "STEP 3/6"*) if [ -n "$DL_PCT" ]; then p=$(( 40 + DL_PCT * 9 / 100 )); fi
                 [ "${DL_PCT:-0}" -lt 100 ] && [ -n "$DL_TXT" ] && detail="$DL_TXT" ;;
    "STEP 5/6"*) detail="$(( $2 / 60 )) of about 8 min" ;;
  esac
  publish_progress "$p" "$detail"
}

publish_license_request() {
  local f; f="$(ls -1t /etc/rackware/rwlicense_preinstall_* 2>/dev/null | head -1)"
  [ -n "$f" ] || return
  ga preinstall-name "$(basename "$f")"
  ga preinstall-file "$(base64 -w0 "$f")"
}

fetch_autoprovision_key() {
  local s; s="$(md rw-sakey-secret)"
  [ -n "$s" ] || return 0
  [ -s "$KEYFILE" ] && { ga sakey "$KEYFILE"; return 0; }
  # deploy.sh adds the key right after "terraform apply"; wait up to 2 hours for it.
  for _ in $(seq 1 120); do
    if secret "$s" > "$KEYFILE.tmp" && grep -q '"private_key"' "$KEYFILE.tmp"; then
      mv -f "$KEYFILE.tmp" "$KEYFILE"; chmod 600 "$KEYFILE"
      ga sakey "$KEYFILE"; say "auto-provisioning key saved to $KEYFILE"; return 0
    fi
    rm -f "$KEYFILE.tmp"; sleep 60
  done
  ga sakey "missing"; say "no auto-provisioning key found in secret $s"
}

# Installed already: report, finish the key, exit.
if [ -f "$DONE" ]; then
  publish_license_request
  publish_progress 100 ""
  status "ready"
  fetch_autoprovision_key
  setup_clouduser_timer
  exit 0
fi

if [ "$(md rw-accept-eula)" != "yes" ]; then
  status "error: the RackWare EULA was not accepted (accept_eula = true)"; exit 1
fi

md rw-install-script > "$DIR/install-rmm77.sh" || { status "error: cannot read the install script from metadata"; exit 1; }
chmod 700 "$DIR/install-rmm77.sh"

publish_progress 1 ""
status "waiting for the admin password secret"
for _ in $(seq 1 60); do
  secret "$(md rw-admin-secret)" > "$DIR/.adminpw" && [ -s "$DIR/.adminpw" ] && break
  sleep 10
done
[ -s "$DIR/.adminpw" ] || { status "error: cannot read the admin password from Secret Manager"; exit 1; }

RW_INSTALLER_URL="$(md rw-installer-url)"; export RW_INSTALLER_URL
NTP="$(md rw-ntp)"; NTP="${NTP:-pool.ntp.org}"
ZFS_ARGS=()
ZFS_DISK="$(md rw-zfs-disk)"          # Disaster Recovery: empty disk for the RackWare ZFS image pool
[ -n "$ZFS_DISK" ] && ZFS_ARGS=(--zfs-disk "$ZFS_DISK")

status "STEP 1/6 - starting"
bash "$DIR/install-rmm77.sh" --workdir "$DIR" --accept-eula --admin-password-file "$DIR/.adminpw" \
     --no-cloud-iso --ntp "$NTP" "${ZFS_ARGS[@]}" --yes --no-tmux </dev/null &
pid=$!
last=""; since=$(date +%s)
while kill -0 "$pid" 2>/dev/null; do
  log="$(ls -1t "$DIR"/install-rmm77-*.log 2>/dev/null | head -1)"
  if [ -n "$log" ]; then
    if grep -q 'Rebooting in 10 seconds' "$log" 2>/dev/null && [ "$(grep -c 'STEP 3/6' "$log")" -eq 0 ]; then
      cur="rebooting after the OS update - the install continues automatically"; touch "$DIR/.rebooted"
    else
      cur="$(grep -o 'STEP [0-9]/6 - .*' "$log" | tail -1)"
    fi
    [ -n "$cur" ] && [ "$cur" != "$last" ] && { status "$cur"; last="$cur"; since=$(date +%s); }
    [ -n "$last" ] && progress_for "$last" $(( $(date +%s) - since )) "$log"
  fi
  sleep 10
done
wait "$pid"; rc=$?

case $rc in
  0)
    rm -f "$DIR/.adminpw"
    if [ -n "$ZFS_DISK" ]; then
      ga zfs "ok: $(zpool list -H -o name,size 2>/dev/null | awk '{print $1" "$2}' | paste -sd, -) on $(readlink -f "$ZFS_DISK")"
    fi
    touch "$DONE"
    publish_license_request
    publish_progress 97 "final reboot, about 1 minute"
    status "installed - final reboot"
    sleep 5; systemctl reboot ;;
  3)
    touch "$DIR/.rebooted"
    publish_progress 35 "about 2 minutes"
    status "rebooting after the OS update - the install continues automatically" ;;
  *)
    why="$(grep -h '^ERROR:' "$log" 2>/dev/null | tail -1 | sed 's/^ERROR: *//' | cut -c1-200)"
    case "$why" in *ZFS*|*zfs*) ga zfs "error: $why" ;; esac
    status "error: install failed (exit $rc)${why:+: $why} - see /root/rackware-install/*.log on the VM" ;;
esac
exit 0
