#!/usr/bin/env bash
# =============================================================================
#  install-rmm77.sh - Automated install of RackWare RMM 7.7 on EL8 Linux
#
#  Supported OS : Rocky Linux / Oracle Linux / RHEL 8.x (8.10 recommended), x86_64
#  Run as       : root (or: sudo bash install-rmm77.sh ...)
#
#  What it does (each stage is safe to re-run):
#    1. preflight  - OS, CPU/RAM, disk, Secure Boot, Internet and DNS checks
#    2. prep       - installs base tools, runs "dnf update", sets SELinux to
#                    permissive, reboots if a new kernel was installed (re-run
#                    the script after the reboot), installs kernel-devel that
#                    matches the running kernel
#    3. download   - downloads the RackWare installer (or uses a local copy); it
#                    starts in the background during step 2. Its built-in MD5
#                    checksum is verified by the installer itself in step 5
#    4. iso        - optionally pre-stages the SystemRescue 7.01 ISO in /opt/iso
#                    (the installer's own SourceForge download can take hours)
#    5. install    - runs the official RackWare installer and answers every
#                    prompt from the options below (driven by "expect")
#    6. post       - shows service status and the license pre-install file
#
#  Typical use:
#     sudo bash install-rmm77.sh --installer-url 'ftp://USER:PASS@ftp.rackwareinc.com/my_releases/rackware-v7.7.6.5-x86_64.sh' --accept-eula
#
#  Run "bash install-rmm77.sh --help" for every option.
#
#  Exit codes: 0 = installed, 1 = error, 3 = rebooting after an OS update
#  (run the same command again after the reboot).
# =============================================================================
set -o pipefail

SCRIPT_VERSION="1.0 (validated with RMM v7.7.6.5 on Rocky Linux 8.10, Nov 2026)"

# ----------------------------- defaults --------------------------------------
INSTALLER_URL="${RW_INSTALLER_URL:-}"
INSTALLER_FILE=""
WORKDIR="/root/rackware-install"
ACCEPT_EULA="no"
ADMIN_PW_FILE=""
LOG_DAYS=30
NTP_SERVER="pool.ntp.org"
CLOUD_ISO="Y"          # ISO for Linux cloud images / OLVM / OpenShift / KVM templateless provisioning
VCENTER_ISO="N"        # ISO for vCenter autoprovision (installer only prints a manual-download hint)
ZFS="N"                # Y = configure ZFS storage pool (DR / store-and-forward); needs an empty raw disk
ZFS_DISK=""            # with --zfs-disk: the empty disk the script adds to the pool at the installer prompt
GUI_TYPE="R"           # R = RackWare Management Module
REBOOT_AT_END="no"
ASSUME_YES="no"
SKIP_UPDATE="no"
USE_TMUX="auto"
CHECK_ONLY="no"
MIN_FREE_GB=40         # installer 11.3 GB + extraction 12 GB + /opt/rackware 14 GB + ISO 0.7 GB
DNF_FAST="--setopt=max_parallel_downloads=10"   # dnf default is 3 packages at a time

SR_ISO_NAME="systemrescue-7.01-amd64.iso"
SR_ISO_SHA256="767c27d42e949bbb34c8a999b35e7665450be476af556e6ad6988a11b9ad4e68"
SR_ISO_URL="https://downloads.sourceforge.net/project/systemrescuecd/sysresccd-x86/7.01/systemrescue-7.01-amd64.iso"

ORIG_ARGS=("$@")

# ----------------------------- helpers ---------------------------------------
if [ -t 1 ]; then C_G=$'\e[32m'; C_Y=$'\e[33m'; C_R=$'\e[31m'; C_B=$'\e[1m'; C_0=$'\e[0m'; else C_G=; C_Y=; C_R=; C_B=; C_0=; fi
LOG=""
log()   { local m="[$(date '+%F %T')] $*"; echo "${C_B}${m}${C_0}"; [ -n "$LOG" ] && echo "$m" >>"$LOG"; }
ok()    { echo "  ${C_G}[ OK ]${C_0} $*";   [ -n "$LOG" ] && echo "  [ OK ] $*" >>"$LOG"; }
warn()  { echo "  ${C_Y}[WARN]${C_0} $*";   [ -n "$LOG" ] && echo "  [WARN] $*" >>"$LOG"; }
fail()  { echo "  ${C_R}[FAIL]${C_0} $*";   [ -n "$LOG" ] && echo "  [FAIL] $*" >>"$LOG"; }
die()   { echo "${C_R}ERROR:${C_0} $*" >&2; [ -n "$LOG" ] && echo "ERROR: $*" >>"$LOG"; exit 1; }
yn()    { case "${1^^}" in Y|YES) echo Y;; N|NO) echo N;; *) die "expected Y or N, got '$1'";; esac; }

usage() {
cat <<EOF
install-rmm77.sh ${SCRIPT_VERSION}

Usage: sudo bash install-rmm77.sh [options]

Installer source (one of them is required unless the installer is already in --workdir):
  --installer-url URL     ftp/https URL of rackware-v7.7.x-x86_64.sh (from RackWare)
                          (or set environment variable RW_INSTALLER_URL)
  --installer FILE        path to an installer you already copied to this server

Installer answers:
  --accept-eula           accept the RackWare EULA and the Microsoft ADK license
                          automatically. Without it the script stops at each license
                          so you can read it and type 'yes' yourself.
  --admin-password-file F file whose first line is the password for the RMM GUI user
                          'admin' (or set RMM_ADMIN_PASSWORD). Otherwise you are asked.
  --log-days N            days the RMM keeps job logs (default ${LOG_DAYS})
  --ntp SERVER            NTP server for the RMM time sync (default ${NTP_SERVER}).
                          A custom server is configured in chrony (the installer's own
                          NTP check does not work on EL8). Cloud examples:
                          GCP metadata.google.internal, OCI 169.254.169.254,
                          AWS 169.254.169.123, Azure time.windows.com
  --no-cloud-iso          do not install the SystemRescue ISO (only needed for Linux
                          cloud-image, OLVM, OpenShift and KVM templateless targets)
  --vcenter-iso           answer Y to "Download ISO for vCenter autoprovision"
  --zfs                   configure a ZFS storage pool (DR / store-and-forward).
                          Attach an EMPTY raw disk first; you pick the disk(s) at the prompt.
  --zfs-disk DEVICE       same as --zfs, and the script adds DEVICE (an EMPTY raw disk, e.g.
                          /dev/sdb or /dev/disk/by-id/...) to the ZFS pool by itself.
                          Size it at the total used space of the source servers (DR).

Behaviour:
  --workdir DIR           where the installer is stored (default ${WORKDIR})
  --skip-update           do not run "dnf update"
  --yes                   reboot automatically when the OS update needs it
  --reboot                reboot at the end of the install (default: no)
  --no-tmux               do not re-launch inside tmux when run over SSH
  --check                 run the preflight checks only
  -h, --help              this help
EOF
}

# ----------------------------- arguments -------------------------------------
while [ $# -gt 0 ]; do
  case "$1" in
    --installer-url)       INSTALLER_URL="$2"; shift 2;;
    --installer)           INSTALLER_FILE="$2"; shift 2;;
    --workdir)             WORKDIR="$2"; shift 2;;
    --accept-eula)         ACCEPT_EULA="yes"; shift;;
    --admin-password-file) ADMIN_PW_FILE="$2"; shift 2;;
    --log-days)            LOG_DAYS="$2"; shift 2;;
    --ntp)                 NTP_SERVER="$2"; shift 2;;
    --no-cloud-iso)        CLOUD_ISO="N"; shift;;
    --cloud-iso)           CLOUD_ISO="Y"; shift;;
    --vcenter-iso)         VCENTER_ISO="Y"; shift;;
    --zfs)                 ZFS="Y"; shift;;
    --zfs-disk)            ZFS="Y"; ZFS_DISK="$2"; shift 2;;
    --skip-update)         SKIP_UPDATE="yes"; shift;;
    --yes|-y)              ASSUME_YES="yes"; shift;;
    --reboot)              REBOOT_AT_END="yes"; shift;;
    --no-tmux)             USE_TMUX="no"; shift;;
    --check)               CHECK_ONLY="yes"; shift;;
    -h|--help)             usage; exit 0;;
    *) usage; die "unknown option: $1";;
  esac
done

[ "$(id -u)" -eq 0 ] || die "run as root:  sudo bash $0 ${ORIG_ARGS[*]}"
[[ "$LOG_DAYS" =~ ^[0-9]+$ ]] || die "--log-days must be a number"

# ----------------------------- tmux wrapper ----------------------------------
# On some clouds (GCP, for example) "dnf update" restarts the guest agent and the
# SSH session drops. Running inside tmux keeps the install alive; reconnect with
#   sudo tmux attach -t rwinstall
if [ "$USE_TMUX" = "auto" ] && [ "$CHECK_ONLY" = "no" ] && [ -n "${SSH_CONNECTION:-}" ] && [ -t 0 ] && [ -t 1 ] \
   && [ -z "${TMUX:-}" ] && [ -z "${STY:-}" ] && [ -z "${RW_IN_TMUX:-}" ]; then
  command -v tmux >/dev/null 2>&1 || dnf -y -q install tmux >/dev/null 2>&1 || true
  if command -v tmux >/dev/null 2>&1; then
    self="$(readlink -f "$0")"
    echo "Re-launching inside tmux session 'rwinstall' (reconnect with: sudo tmux attach -t rwinstall)"
    sleep 2
    # Environment variables (RW_INSTALLER_URL, RMM_ADMIN_PASSWORD) reach the tmux
    # session through the inherited environment, not the command line.
    export RW_INSTALLER_URL="$INSTALLER_URL" RW_IN_TMUX=1
    tmux kill-session -t rwinstall 2>/dev/null
    exec tmux new-session -s rwinstall \
         "bash '$self' $(printf '%q ' "${ORIG_ARGS[@]}"); echo; echo 'Press Enter to close this tmux window.'; read -r _"
  fi
fi

mkdir -p "$WORKDIR" && chmod 700 "$WORKDIR"
LOG="$WORKDIR/install-rmm77-$(date +%Y%m%d-%H%M%S).log"
touch "$LOG"; chmod 600 "$LOG"
log "install-rmm77.sh ${SCRIPT_VERSION}"
log "Log file: $LOG"

# ----------------------------- 1. preflight ----------------------------------
# --zfs-disk: the disk must be an empty whole disk (no partitions, no file system, not
# mounted). A cloud by-id link can appear a few seconds after boot, so wait up to a minute.
ZFS_DEV=""; ZFS_IN_POOL="no"
check_zfs_disk() {
  local dev type gb
  for _ in $(seq 1 12); do [ -b "$ZFS_DISK" ] && break; sleep 5; done
  [ -b "$ZFS_DISK" ] || { fail "ZFS disk $ZFS_DISK not found - attach the empty DR disk to this VM"; return 1; }
  dev="$(readlink -f "$ZFS_DISK")"
  gb=$(( $(blockdev --getsize64 "$dev") / 1024 / 1024 / 1024 ))
  type="$(blkid -p -o value -s TYPE "$dev" 2>/dev/null)"
  if [ "$type" = "zfs_member" ]; then
    ok "ZFS disk $dev (${gb} GB) is already in a ZFS pool - kept as it is"
    ZFS_DEV="$dev"; ZFS_IN_POOL="yes"; return 0
  fi
  if [ "$(lsblk -no NAME "$dev" | wc -l)" -gt 1 ] || [ -n "$type" ] \
     || [ -n "$(lsblk -no MOUNTPOINT "$dev" | tr -d '[:space:]')" ]; then
    fail "ZFS disk $dev is not empty (partitions, a file system or mounted) - the installer needs an empty raw disk"
    return 1
  fi
  ok "ZFS disk for the DR images: $dev (${gb} GB, empty)"
  ZFS_DEV="$dev"
}

preflight() {
  log "STEP 1/6 - Preflight checks"
  local errors=0
  . /etc/os-release 2>/dev/null
  local major="${VERSION_ID%%.*}"
  case "$ID" in
    rocky|ol|rhel|almalinux|centos)
      if [ "$major" = "8" ]; then ok "OS: $PRETTY_NAME"; else fail "OS: $PRETTY_NAME - RMM 7.7 needs an EL 8.x release"; errors=$((errors+1)); fi;;
    *) fail "OS: ${PRETTY_NAME:-unknown} - use Rocky Linux, Oracle Linux or RHEL 8.x"; errors=$((errors+1));;
  esac
  [ "$(uname -m)" = "x86_64" ] && ok "Architecture x86_64" || { fail "Architecture $(uname -m) - x86_64 required"; errors=$((errors+1)); }

  local cpu mem_gb
  cpu=$(nproc); mem_gb=$(awk '/MemTotal/{printf "%d", ($2/1024/1024)+0.5}' /proc/meminfo)
  [ "$cpu" -ge 4 ] && ok "vCPU: $cpu" || warn "vCPU: $cpu (RackWare recommends 4; fine for a lab)"
  if   [ "$mem_gb" -ge 30 ]; then ok "Memory: ${mem_gb} GB"
  elif [ "$mem_gb" -ge 15 ]; then ok "Memory: ${mem_gb} GB (POC sizing; RackWare recommends 32 GB for production)"
  else warn "Memory: ${mem_gb} GB (use 16 GB for a POC, 32 GB for production)"; fi

  local free_gb
  free_gb=$(df -BG --output=avail "$WORKDIR" | tail -1 | tr -dc '0-9')
  # an installer that is already on disk does not need space again
  if [ -n "$INSTALLER_FILE" ] || ls "$WORKDIR"/rackware-v7*.sh >/dev/null 2>&1; then MIN_FREE_GB=$((MIN_FREE_GB-12)); fi
  if [ "$free_gb" -ge "$MIN_FREE_GB" ]; then ok "Free space for $WORKDIR: ${free_gb} GB"
  else fail "Free space for $WORKDIR: ${free_gb} GB - need at least ${MIN_FREE_GB} GB (put all disk space in /)"; errors=$((errors+1)); fi
  for d in /opt /tmp; do
    local f; f=$(df -BG --output=avail "$d" | tail -1 | tr -dc '0-9')
    [ "$f" -ge 15 ] && ok "Free space in $d: ${f} GB" || { fail "Free space in $d: ${f} GB - need 15+ GB"; errors=$((errors+1)); }
  done

  if [ -d /sys/firmware/efi ]; then
    if command -v mokutil >/dev/null 2>&1 && mokutil --sb-state 2>/dev/null | grep -qi 'enabled'; then
      fail "Secure Boot is ENABLED - disable it in the VM/cloud settings, then re-run"; errors=$((errors+1))
    else ok "UEFI firmware, Secure Boot disabled"; fi
  else ok "BIOS firmware (Secure Boot not applicable)"; fi

  if curl -sS -m 15 -o /dev/null https://dl.fedoraproject.org/ 2>/dev/null; then ok "Internet (HTTPS) reachable"
  else fail "No HTTPS access to the Internet - the installer needs outbound 80/443 (dnf, EPEL)"; errors=$((errors+1)); fi
  getent hosts "$(hostname)" >/dev/null && ok "Hostname $(hostname) resolves" || warn "Hostname $(hostname) does not resolve - add it to /etc/hosts"
  if command -v chronyd >/dev/null 2>&1 && [ "$NTP_SERVER" != "" ]; then
    if timeout 20 chronyd -Q -t 10 "server $NTP_SERVER iburst" >/dev/null 2>&1; then ok "NTP server $NTP_SERVER answers"
    else warn "NTP server $NTP_SERVER did not answer (UDP 123). The RMM license needs a reachable NTP server - see --ntp"; fi
  fi
  if dnf -q repolist 2>/dev/null | grep -q .; then ok "dnf repositories configured"
  else fail "No dnf repositories - RHEL must be registered (subscription-manager) or have a local repo"; errors=$((errors+1)); fi
  local lang="${LANG:-}"; [[ "$lang" =~ ^(en_|C\.|C$|POSIX) || -z "$lang" ]] && ok "Locale: ${lang:-default}" || warn "Locale $lang - RackWare supports English locale on the RMM"

  if [ -n "$ZFS_DISK" ]; then check_zfs_disk || errors=$((errors+1)); fi
  if [ -d /opt/rackware ] && [ -x /opt/rackware/bin/rwadm ]; then warn "RackWare is already installed - the installer will run as a re-install/upgrade (data is kept)"; fi
  [ "$errors" -eq 0 ] || die "$errors preflight check(s) failed - fix them and re-run"
}

# ----------------------------- 2. prep ---------------------------------------
# The RMM license needs working time sync. In v7.7.6.5 the installer's own NTP check
# runs "ntpdate", which EL8 does not ship, so a custom server typed at the installer
# prompt is rejected and it falls back to pool.ntp.org. The installer itself says an
# NTP daemon may be configured instead - so a custom --ntp server goes into chrony.
configure_time() {
  systemctl enable --now chronyd >>"$LOG" 2>&1 || true
  if [ "$NTP_SERVER" != "pool.ntp.org" ]; then
    if ! awk -v s="$NTP_SERVER" '($1=="server"||$1=="pool") && $2==s {f=1} END{exit !f}' /etc/chrony.conf; then
      cp -n /etc/chrony.conf /etc/chrony.conf.pre-rmm
      echo "server $NTP_SERVER iburst" >> /etc/chrony.conf
      systemctl restart chronyd
      ok "Added 'server $NTP_SERVER iburst' to /etc/chrony.conf (backup: chrony.conf.pre-rmm)"
    else
      ok "chrony already uses $NTP_SERVER"
    fi
  fi
  chronyc waitsync 6 0 0 5 >/dev/null 2>&1
  if chronyc tracking 2>/dev/null | grep -q 'Leap status *: Normal'; then
    ok "Time is synchronized ($(chronyc tracking | awk -F': ' '/Reference ID/{print $2}'))"
  else
    warn "chrony is not synchronized yet - check 'chronyc sources' before licensing the RMM"
  fi
}

running_kernel_is_latest() {
  local def; def=$(grubby --default-kernel 2>/dev/null | sed 's#.*/vmlinuz-##')
  [ -z "$def" ] || [ "$def" = "$(uname -r)" ]
}

# The 11 GB installer download does not need the updated OS: start it in the background
# so it runs during "dnf update" (and continues with -c after the reboot, if one is needed).
# download() waits for it and resumes or retries in the foreground if it did not finish.
BG_PID=""
start_background_download() {
  [ -n "$INSTALLER_URL" ] && [ -z "$INSTALLER_FILE" ] || return 0
  local name; name="$(basename "${INSTALLER_URL%%\?*}")"
  # the full size, so the progress display can show "x of y GB" (works for ftp and https)
  curl -sIL --max-time 20 "$INSTALLER_URL" 2>/dev/null | tr -d '\r' \
    | sed -n 's/^[Cc]ontent-[Ll]ength: *\([0-9][0-9]*\)$/\1/p' | tail -1 > "$WORKDIR/.installer-size"
  wget -q -c -O "$WORKDIR/$name" "$INSTALLER_URL" </dev/null >/dev/null 2>&1 &
  BG_PID=$!
  # never leave it running when this script ends early (error, reboot): a re-run resumes it
  trap '[ -n "$BG_PID" ] && kill "$BG_PID" 2>/dev/null' EXIT
  log "Downloading the RackWare installer $name in the background, during the OS preparation"
}

prep() {
  log "STEP 2/6 - Prepare the operating system"
  dnf -y -q $DNF_FAST install wget tar ftp curl tmux expect chrony >>"$LOG" 2>&1 || die "dnf install of base tools failed (see $LOG)"
  ok "Base tools installed (wget tar ftp curl tmux expect chrony)"
  start_background_download
  configure_time

  if [ "$SKIP_UPDATE" = "no" ]; then
    log "Running 'dnf -y update' (can take several minutes)"
    dnf -y $DNF_FAST update >>"$LOG" 2>&1 || die "dnf update failed (see $LOG)"
    ok "Operating system updated"
  else warn "Skipping dnf update (--skip-update)"; fi

  # SELinux must be Disabled or Permissive for RMM 7.7 (the installer later disables it at boot).
  if [ -f /etc/selinux/config ]; then
    sed -i 's/^SELINUX=enforcing/SELINUX=permissive/' /etc/selinux/config
    [ "$(getenforce 2>/dev/null)" = "Enforcing" ] && setenforce 0
    ok "SELinux: $(getenforce 2>/dev/null) (config: $(awk -F= '/^SELINUX=/{print $2}' /etc/selinux/config))"
  fi

  if ! running_kernel_is_latest; then
    warn "A newer kernel was installed ($(grubby --default-kernel | sed 's#.*/vmlinuz-##')); running $(uname -r)."
    echo
    echo "  The server must reboot so kernel-devel matches the running kernel."
    echo "  After the reboot, run the SAME command again - finished steps are skipped."
    echo
    if [ "$ASSUME_YES" = "yes" ]; then log "Rebooting in 10 seconds (--yes)"; sleep 10; systemctl reboot; exit 3
    else read -r -p "  Reboot now? [Y/n] " a; [[ "${a:-Y}" =~ ^[Yy] ]] && { systemctl reboot; exit 3; }; die "Reboot, then re-run the script"; fi
  fi
  ok "Running the newest kernel: $(uname -r)"

  local kdev="kernel-devel-$(uname -r)"
  [[ "$(uname -r)" == *uek* ]] && kdev="kernel-uek-devel-$(uname -r)"
  if rpm -q "$kdev" >/dev/null 2>&1; then ok "$kdev already installed"
  else
    dnf makecache -q >>"$LOG" 2>&1
    dnf -y $DNF_FAST install "$kdev" >>"$LOG" 2>&1 || die "Could not install $kdev (see $LOG)"
    ok "$kdev installed"
  fi
}

# ----------------------------- 3. download -----------------------------------
INSTALLER=""
download() {
  log "STEP 3/6 - Get the RackWare installer"
  if [ -n "$INSTALLER_FILE" ]; then
    [ -f "$INSTALLER_FILE" ] || die "installer not found: $INSTALLER_FILE"
    INSTALLER="$(readlink -f "$INSTALLER_FILE")"
  elif [ -n "$INSTALLER_URL" ]; then
    local name; name="$(basename "${INSTALLER_URL%%\?*}")"
    INSTALLER="$WORKDIR/$name"
    local fetched=no
    if [ -n "$BG_PID" ]; then
      if kill -0 "$BG_PID" 2>/dev/null; then
        log "Waiting for the installer download started during the OS preparation ($(du -h "$INSTALLER" 2>/dev/null | cut -f1) so far)"
      fi
      if wait "$BG_PID"; then ok "Background download finished"; fetched=yes
      else warn "Background download did not finish - resuming it now"; fi
      BG_PID=""
    fi
    if [ "$fetched" = no ]; then
      # -c resumes a partial file and returns at once when the file is already complete
      log "Downloading $name (about 11 GB) - the URL is not written to the log"
      local prog=(); [ -t 1 ] && prog=(--show-progress)
      wget -q "${prog[@]}" -c -O "$INSTALLER" "$INSTALLER_URL" \
        || die "Download failed. Check the URL/credentials RackWare gave you."
    fi
    local want; want="$(cat "$WORKDIR/.installer-size" 2>/dev/null)"
    if [[ "$want" =~ ^[0-9]+$ ]] && [ "$(stat -c %s "$INSTALLER")" -ne "$want" ]; then
      die "The installer is $(stat -c %s "$INSTALLER") bytes, the server says $want - delete $INSTALLER and run again"
    fi
  else
    INSTALLER="$(ls -1t "$WORKDIR"/rackware-v7*.sh 2>/dev/null | head -1)"
    [ -n "$INSTALLER" ] || die "no installer: use --installer-url URL or --installer FILE"
  fi
  chmod 755 "$INSTALLER"
  # No separate checksum run here: the RackWare installer verifies the whole file itself
  # before it unpacks anything (about 1 minute for 11 GB), so a check here only doubled
  # that time. A damaged file stops the installer before any change; install_rmm says so.
  ok "Installer ready: $INSTALLER ($(du -h "$INSTALLER" | cut -f1)) - its checksum is verified when it starts"
}

# ----------------------------- 4. iso ----------------------------------------
stage_iso() {
  [ "$CLOUD_ISO" = "Y" ] || { log "STEP 4/6 - SystemRescue ISO not requested (--no-cloud-iso)"; return; }
  log "STEP 4/6 - Pre-stage SystemRescue ISO in /opt/iso"
  mkdir -p /opt/iso && chmod 700 /opt/iso
  local iso="/opt/iso/$SR_ISO_NAME"
  if [ -f "$iso" ] && echo "$SR_ISO_SHA256  $iso" | sha256sum -c --quiet >/dev/null 2>&1; then ok "ISO already present and verified"; return; fi
  # SourceForge often serves this file at ~100-200 KB/s per connection; aria2 (EPEL) splits it into 16.
  if ! command -v aria2c >/dev/null 2>&1; then
    rpm -q epel-release >/dev/null 2>&1 || dnf -y -q install epel-release >>"$LOG" 2>&1 \
      || dnf -y -q install "https://dl.fedoraproject.org/pub/epel/epel-release-latest-8.noarch.rpm" >>"$LOG" 2>&1
    dnf -y -q install aria2 >>"$LOG" 2>&1 || true
  fi
  rm -f "$iso" "$iso.aria2"
  if command -v aria2c >/dev/null 2>&1; then
    log "Downloading $SR_ISO_NAME (700 MB) with 16 parallel connections"
    aria2c -q -x16 -s16 -k1M --file-allocation=none --max-tries=10 --retry-wait=5 -d /opt/iso -o "$SR_ISO_NAME" "$SR_ISO_URL" >>"$LOG" 2>&1
  else
    log "Downloading $SR_ISO_NAME (700 MB) with curl - this can be slow"
    curl -fL --retry 5 -o "$iso" "$SR_ISO_URL" >>"$LOG" 2>&1
  fi
  if echo "$SR_ISO_SHA256  $iso" | sha256sum -c --quiet >/dev/null 2>&1; then chmod 600 "$iso"; ok "ISO downloaded and SHA-256 verified"
  else rm -f "$iso"; warn "ISO download failed - the installer will try again itself (slow). You can copy it to $iso later."; fi
}

# ----------------------------- 5. install ------------------------------------
get_admin_password() {
  if [ -n "${RMM_ADMIN_PASSWORD:-}" ]; then return; fi
  if [ -n "$ADMIN_PW_FILE" ]; then
    [ -r "$ADMIN_PW_FILE" ] || die "cannot read $ADMIN_PW_FILE"
    RMM_ADMIN_PASSWORD="$(head -n1 "$ADMIN_PW_FILE" | tr -d '\r\n')"; export RMM_ADMIN_PASSWORD; return
  fi
  echo
  echo "Choose the password for the RMM GUI user 'admin' (Linux password policy applies:"
  echo "at least 8 characters, not based on a dictionary word)."
  local p1 p2
  while :; do
    read -r -s -p "  admin password: " p1; echo
    read -r -s -p "  repeat password: " p2; echo
    [ -n "$p1" ] && [ "$p1" = "$p2" ] && break
    echo "  Passwords are empty or do not match - try again."
  done
  RMM_ADMIN_PASSWORD="$p1"; export RMM_ADMIN_PASSWORD
}

install_rmm() {
  log "STEP 5/6 - Run the RackWare installer (about 10 minutes)"
  get_admin_password
  local exp="$WORKDIR/.rw-answers.exp"
  cat >"$exp" <<'EXPECT_EOF'
# Answers the RackWare 7.7 installer prompts. Values come from environment variables.
log_user 1
log_file -a $env(RW_LOG)
set ifstate 0
# ZFS disk (--zfs-disk): disk_sent = device typed in this round; disk_form 0 = /dev/sdX, 1 = sdX
set zdisk $env(RW_ZFS_DISK)
set disk_sent 0
set disk_form 0
set zfs_fail 0
proc handoff {why} {
  if {$::env(RW_UNATTENDED) eq "1"} {
    # Nobody can type an answer (startup script, no terminal): stop instead of waiting forever.
    send_user "\n\n>>> install-rmm77: $why - unattended run, nobody can answer; stopping the installer\n"
    exit 4
  }
  send_user "\n\n>>> install-rmm77: $why\n>>> Answer this prompt yourself and press Enter - automation then continues.\n"
  interact "\r" {send "\r"; return}
}
# Unattended: no installer phase runs 30 minutes without a prompt, so a longer silence means an
# unknown question is waiting. With a person at the terminal, wait as long as needed.
if {$env(RW_UNATTENDED) eq "1"} { set timeout 1800 } else { set timeout -1 }
spawn -noecho bash $env(RW_INSTALLER)
expect {
  timeout                                                   { handoff "no known prompt for 30 minutes (last output above)" }
  -re {--More--}                                            { send " "; exp_continue }
  -re {Enter your acceptance: ?$} {
      if {$env(RW_ACCEPT) eq "yes"} { send "yes\r" } else { handoff "read the license above; type yes to accept" }
      exp_continue }
  -re {Install [^\n]*\(Y/N\)[^\n]*: ?$}                     { send "Y\r"; exp_continue }
  -re {Disable SELinux[^\n]*: ?$}                           { send "Y\r"; exp_continue }
  -re {Modify iptables[^\n]*: ?$}                           { send "Y\r"; exp_continue }
  -re {ISO for vCenter[^\n]*: ?$}                           { send "$env(RW_VCENTER_ISO)\r"; exp_continue }
  -re {ISO for (linux|Linux) [Cc]loud[^\n]*: ?$}            { send "$env(RW_CLOUD_ISO)\r"; exp_continue }
  -re {ISO for linux vcenter[^\n]*: ?$}                     { send "$env(RW_VCENTER_ISO)\r"; exp_continue }
  -re {log files are retained[^\n]*: ?$}                    { send "$env(RW_LOG_DAYS)\r"; exp_continue }
  -re {Self Service Portal \(Azure\)[^\n]*\]: ?$}           { send "$env(RW_GUI)\r"; exp_continue }
  -re {(New|Retype new) password: ?$} {
      if {$env(RMM_ADMIN_PASSWORD) eq ""} { handoff "type the admin password" } else { send -- "$env(RMM_ADMIN_PASSWORD)\r" }
      exp_continue }
  -re {BAD PASSWORD[^\n]*\n}                                { send_user "\n>>> The admin password was rejected by the password policy.\n"; exp_continue }
  -re {secret passphrase[^\n]*}                             { handoff "enter the CMDB secret passphrase (keep it safe - it encrypts the RMM database)"; exp_continue }
  -re {install and configure ZFS[^\n]*: ?$}                 { send "$env(RW_ZFS)\r"; exp_continue }
  -re {[Cc]onfirm adding[^\n]*\([YyNn]/[YyNn]\)[^\n]*: ?$} {
      # v7.7.6.5 after F: "Do you confirm adding these devices to RMM Storage Pool, the data in the
      # selected devices will be deleted now? (Y/N) [Y]:" - must come before the "add" rule below
      if {$zdisk ne ""} { send "Y\r"
      } elseif {$env(RW_ZFS) eq "Y"} { handoff "confirm the disk(s) for the ZFS pool (their data is deleted)"
      } else { send "N\r" }
      exp_continue }
  -re {[Aa]dd[^\n]*([Dd]isk|[Dd]evice)[^\n]*\([YyNn]/[YyNn]\)[^\n]*: ?$} {
      # v7.7.6.5: "Add disk to RMM Storage Pool ? ( Note:Selecting 'No' will not lose your existing
      # RMM data ) (Y/N) [Y]:" - and an "add another?" once ours is in
      if {$zdisk ne ""} { if {$disk_sent == 0} { send "Y\r" } else { send "N\r" }
      } elseif {$env(RW_ZFS) eq "Y"} { handoff "add the empty disk for the ZFS pool"
      } else { send "N\r" }
      exp_continue }
  -re {\[A\]dd disks[^\n]*: ?$} {
      if {$zdisk ne ""} { if {$disk_sent == 0} { send "A\r" } else { send "F\r" }
      } elseif {$env(RW_ZFS) eq "Y"} { handoff "add the empty disk(s) for the ZFS pool (A), then F"
      } else { send "F\r" }
      exp_continue }
  -re {(?:[Ee]nter|[Ss]elect|[Tt]ype|[Ss]pecify|[Pp]rovide)\M[^\n]*(?:[Dd]isk|[Dd]evice)[^\n]*: ?$} {
      # e.g. "Enter disk device to add (e.g. /dev/sdd):" - a yes/no question is not a device prompt
      if {[regexp {\([YyNn]/[YyNn]\)} $expect_out(0,string)]} { handoff "disk question not known to this script"
      } elseif {$zdisk ne "" && $disk_sent == 0} {
        if {$disk_form == 0} { send "$zdisk\r" } else { send "[file tail $zdisk]\r" }
        set disk_sent 1
      } else { handoff "disk prompt not known to this script" }
      exp_continue }
  -re {\[A\]bort RMM installation[^\n]*: ?$} {
      # Shown when the pool got no disk. Without --zfs-disk that is a migration: resume.
      if {$zdisk eq ""} { send "R\r"
      } elseif {$disk_form == 0} {
        send_user "\n>>> install-rmm77: $zdisk was not accepted - trying [file tail $zdisk]\n"
        set disk_form 1; set disk_sent 0; send "T\r"
      } else {
        send_user "\n>>> install-rmm77: the installer did not accept $zdisk for the ZFS pool - aborting\n"
        set zfs_fail 1; send "A\r"
      }
      exp_continue }
  -re {\[R\]esume RMM installation[^\n]*: ?$}               { send "R\r"; exp_continue }
  -re {Do you want to continue \(Y/N\)[^\n]*: ?$}           { send "Y\r"; exp_continue }
  -re {interfaces for rmm to listen on[^\n]*: ?$} {
      if {$ifstate == 0} { send "A\r"; set ifstate 1 } else { send "F\r" }
      exp_continue }
  -re {Enter interface name[^\n]*: ?$}                      { send "all\r"; exp_continue }
  -re {configure NTP SERVER[^\n]*: ?$}                      { send "Y\r"; exp_continue }
  -re {setup custom NTP Server[^\n]*: ?$}                   { send "N\r"; exp_continue }
  -re {Enter NTP Server[^\n]*: ?$}                          { send "$env(RW_NTP)\r"; exp_continue }
  -re {Would you like to try again\?[^\n]*: ?$} {
      # Known v7.7.6.5 issue on EL8: the check runs "ntpdate", which EL8 does not have,
      # so it fails for every server. Reachability was already tested in preflight.
      send_user "\n>>> install-rmm77: ignoring the installer NTP check (it needs ntpdate, absent on EL8)\n"
      send "N\r"; exp_continue }
  -re {NAT IP[^\n]*: ?$}                                    { send "F\r"; exp_continue }
  -re {reboot now[^\n]*: ?$}                                { send "N\r"; exp_continue }
  -re {(\(Y/N\)|\(y/n\)|\[[A-Za-z0-9]+\])[^\n]*: ?$}         { handoff "prompt not known to this script"; exp_continue }
  eof
}
catch wait result
if {$zfs_fail} { exit 5 }
exit [lindex $result 3]
EXPECT_EOF
  chmod 600 "$exp"
  local inst_dir; inst_dir="$(dirname "$INSTALLER")"
  local from; from=$(( $(wc -l < "$LOG") + 1 ))   # installer output starts after this line
  local zfs="$ZFS" zdev="$ZFS_DEV" unattended=0
  [ -t 0 ] || unattended=1
  if [ "$ZFS_IN_POOL" = "yes" ]; then zfs="N"; zdev=""; fi   # re-run: keep the existing pool as it is
  [ -n "$zdev" ] && log "ZFS: the installer's storage-pool prompts are answered with $zdev"
  ( cd "$inst_dir" && \
    RW_LOG="$LOG" RW_INSTALLER="$INSTALLER" RW_ACCEPT="$ACCEPT_EULA" RW_VCENTER_ISO="$VCENTER_ISO" \
    RW_CLOUD_ISO="$CLOUD_ISO" RW_LOG_DAYS="$LOG_DAYS" RW_GUI="$GUI_TYPE" RW_ZFS="$zfs" RW_ZFS_DISK="$zdev" \
    RW_NTP="$NTP_SERVER" RW_UNATTENDED="$unattended" \
    RMM_ADMIN_PASSWORD="$RMM_ADMIN_PASSWORD" expect -f "$exp" )
  local rc=$?
  rm -f "$exp"
  [ $rc -eq 4 ] && die "The installer asked something this script cannot answer unattended - see the end of $LOG"
  [ $rc -eq 5 ] && die "The installer did not accept $zdev for the ZFS pool (installation aborted) - see $LOG"
  if [ $rc -ne 0 ] && tail -n +"$from" "$LOG" \
       | grep -E 'Error in (MD5 )?checksums|Error in CRC|is different from|Unable to decompress' >/dev/null; then   # no -q: pipefail
    die "The installer file is damaged (its checksum does not match; nothing was installed) - delete $INSTALLER and run again"
  fi
  [ $rc -eq 0 ] || die "The RackWare installer exited with code $rc - see $LOG and /var/log/rackware/rwadm.log"
  ok "RackWare installer finished"
  fix_permissions
  if [ -n "$ZFS_DEV" ]; then check_zfs_pool; fi
}

# Permissions the RMM needs after the installer (RackWare field fix for v7.7). /dev/null gets
# its default 0666 back at every boot; the other paths keep these modes.
fix_permissions() {
  local cmd failed=0
  for cmd in "chmod -R 777 /opt/rackware/data/" "chmod o+w /dev/null" \
             "chmod -R 0775 /var/log/rackware/" "chmod -R 0775 /opt/rackware/vendor/python"; do
    if ${cmd} 2>>"$LOG"; then echo "    $cmd" >>"$LOG"; else warn "Failed: $cmd"; failed=1; fi
  done
  [ $failed -eq 0 ] && ok "RMM permissions set (/opt/rackware/data, /dev/null, /var/log/rackware, vendor/python)"
  return 0
}

# --zfs-disk: the installer must have built the pool on that disk (pool rwzpool at /srv/images).
check_zfs_pool() {
  local pools; pools="$(zpool list -H -o name,size 2>/dev/null)"
  [ -n "$pools" ] || die "No ZFS pool after the install - $ZFS_DEV was not added (see $LOG)"
  if [ "$(blkid -p -o value -s TYPE "$ZFS_DEV" 2>/dev/null)" != "zfs_member" ] \
     && ! zpool status 2>/dev/null | grep -qw "$(basename "$ZFS_DEV")"; then
    die "ZFS pool $(echo "$pools" | awk '{print $1}' | paste -sd,) exists but $ZFS_DEV is not in it (see $LOG)"
  fi
  ok "ZFS pool for the DR images: $(echo "$pools" | awk '{print $1" "$2}' | paste -sd,) on $ZFS_DEV"
}

# ----------------------------- 6. post ---------------------------------------
post() {
  log "STEP 6/6 - Result"
  local pre; pre="$(ls -1t /etc/rackware/rwlicense_preinstall* 2>/dev/null | head -1)"
  bash -lc 'rwadm status all' 2>&1 | sed 's/\x1b\[[0-9;]*m//g' | grep -E 'running|stopped' | sed 's/^/    /'
  local ip; ip="$(curl -s -m 3 -H 'Metadata-Flavor: Google' http://169.254.169.254/computeMetadata/v1/instance/network-interfaces/0/access-configs/0/external-ip 2>/dev/null)"
  [[ "$ip" =~ ^[0-9.]+$ ]] || ip="$(hostname -I | awk '{print $1}')"
  echo
  echo "${C_G}${C_B}RackWare RMM is installed.${C_0}  (\"rmm: stopped\" is normal until the license is applied)"
  echo
  echo "  NEXT STEPS"
  if [ -n "$pre" ]; then
    # Every installer run writes a NEW request file; always send the newest one.
    local u="${SUDO_USER:-}" h=""
    [ -n "$u" ] && [ "$u" != "root" ] && h="$(getent passwd "$u" | cut -d: -f6)"
    echo "  1. Send the license request file to licensing@rackwareinc.com"
    echo "       $pre"
    if [ -n "$h" ] && [ -d "$h" ]; then
      cp -f "$pre" "$h/" && chown "$u": "$h/$(basename "$pre")" && chmod 600 "$h/$(basename "$pre")"
      echo "     A copy is in $h - from your PC:  scp $u@$ip:$(basename "$pre") ."
    else
      cp -f "$pre" "$WORKDIR/" && chmod 600 "$WORKDIR/$(basename "$pre")"
      echo "     A copy is in $WORKDIR (root only)."
    fi
    echo "     Say which license you need (Assessment, Migration or DR) and how many servers."
    echo "     If you run the installer again, a new request file is created - send the newest one."
  fi
  echo "  2. When the license file arrives, copy it into /etc/rackware/ and run:"
  echo "       sudo -i rwadm restart all ; sudo -i rwadm status all ; sudo -i rw rmm show"
  echo "  3. Open https://$ip/  and log in as 'admin' (allow TCP 443 in the cloud firewall)."
  echo
  echo "  Full log: $LOG"
  if [ "$REBOOT_AT_END" = "yes" ]; then log "Rebooting in 10 seconds (--reboot)"; sleep 10; systemctl reboot
  else echo "  A reboot is required to finish (SELinux is disabled at boot): sudo systemctl reboot"; fi
}

# ----------------------------- main ------------------------------------------
preflight
[ "$CHECK_ONLY" = "yes" ] && { log "Preflight only (--check) - done."; exit 0; }
prep
download
stage_iso
install_rmm
post
