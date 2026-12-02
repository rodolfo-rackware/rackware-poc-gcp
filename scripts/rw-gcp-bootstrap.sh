#!/bin/bash
# =============================================================================
#  rw-gcp-bootstrap.sh - GCE startup script for the RackWare RMM POC VM
#
#  Runs at EVERY boot. It starts the "rackware-install" systemd unit, which:
#    - runs install-rmm77.sh unattended (values come from instance metadata);
#      when the OS update needs a reboot, the VM reboots and this continues
#    - reports progress as guest attributes rackware/status (read by deploy.sh)
#    - when done: publishes the license request file, reboots once, then places
#      the auto-provisioning service-account key on the RMM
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
  status "ready"
  fetch_autoprovision_key
  exit 0
fi

if [ "$(md rw-accept-eula)" != "yes" ]; then
  status "error: the RackWare EULA was not accepted (accept_eula = true)"; exit 1
fi

md rw-install-script > "$DIR/install-rmm77.sh" || { status "error: cannot read the install script from metadata"; exit 1; }
chmod 700 "$DIR/install-rmm77.sh"

status "waiting for the admin password secret"
for _ in $(seq 1 60); do
  secret "$(md rw-admin-secret)" > "$DIR/.adminpw" && [ -s "$DIR/.adminpw" ] && break
  sleep 10
done
[ -s "$DIR/.adminpw" ] || { status "error: cannot read the admin password from Secret Manager"; exit 1; }

RW_INSTALLER_URL="$(md rw-installer-url)"; export RW_INSTALLER_URL
NTP="$(md rw-ntp)"; NTP="${NTP:-pool.ntp.org}"

status "STEP 1/6 - starting"
bash "$DIR/install-rmm77.sh" --workdir "$DIR" --accept-eula --admin-password-file "$DIR/.adminpw" \
     --no-cloud-iso --ntp "$NTP" --yes --no-tmux &
pid=$!
last=""
while kill -0 "$pid" 2>/dev/null; do
  log="$(ls -1t "$DIR"/install-rmm77-*.log 2>/dev/null | head -1)"
  if [ -n "$log" ]; then
    if grep -q 'Rebooting in 10 seconds' "$log" 2>/dev/null && [ "$(grep -c 'STEP 3/6' "$log")" -eq 0 ]; then
      cur="rebooting after the OS update - the install continues automatically"
    else
      cur="$(grep -o 'STEP [0-9]/6 - .*' "$log" | tail -1)"
    fi
    [ -n "$cur" ] && [ "$cur" != "$last" ] && { status "$cur"; last="$cur"; }
  fi
  sleep 10
done
wait "$pid"; rc=$?

case $rc in
  0)
    rm -f "$DIR/.adminpw"
    touch "$DONE"
    publish_license_request
    status "installed - final reboot"
    sleep 5; systemctl reboot ;;
  3)
    status "rebooting after the OS update - the install continues automatically" ;;
  *)
    status "error: install failed (exit $rc) - see /root/rackware-install/*.log on the VM" ;;
esac
exit 0
