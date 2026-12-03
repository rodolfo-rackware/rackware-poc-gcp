#!/usr/bin/env bash
# =============================================================================
#  deploy.sh - Deploy a RackWare RMM 7.7 POC server in Google Cloud
#
#  Run it in Google Cloud Shell (gcloud and Python are there; Terraform is installed
#  into ./.tools on the first run, because Cloud Shell no longer includes it):
#     bash deploy.sh            setup wizard, then create the RMM and wait until it is ready (~20 min)
#     bash deploy.sh plan       setup wizard, then show what would be created (creates nothing)
#     bash deploy.sh apply      create/update the RMM from terraform.tfvars, without the wizard
#     bash deploy.sh status     show install progress (safe to run any time)
#     bash deploy.sh info       GUI address, admin password, license request file
#     bash deploy.sh ssh        open an SSH session on the RMM
#     bash deploy.sh destroy    delete everything this script created
#
#  The wizard lets you pick the project, the subnet (your own or a Shared VPC),
#  VM size/zone, public or private access, and the auto-provisioning projects.
#  Text menus instead of dialog boxes: RW_PLAIN=1 bash deploy.sh
# =============================================================================
set -euo pipefail
cd "$(dirname "$(readlink -f "$0")")"

if [ -t 1 ]; then B=$'\e[1m'; G=$'\e[32m'; Y=$'\e[33m'; R=$'\e[31m'; N=$'\e[0m'; else B=; G=; Y=; R=; N=; fi
say()  { echo "${B}$*${N}"; }
ok()   { echo "  ${G}✔${N} $*"; }
warn() { echo "  ${Y}!${N} $*"; }
die()  { echo "${R}ERROR:${N} $*" >&2; exit 1; }
ask()  { local a; read -r -p "$1" a; echo "$a"; }

for t in gcloud python3 base64 curl sha256sum; do command -v "$t" >/dev/null || die "'$t' not found. Run this script in Google Cloud Shell."; done

# ----------------------------------------------------------------- tools
# Cloud Shell no longer ships Terraform: its 'terraform' is a placeholder that prints install
# instructions and exits 0. Use a real Terraform, installed into ./.tools (kept in the Cloud Shell
# home folder) from releases.hashicorp.com and checked against HashiCorp's SHA256SUMS.
TF_VERSION="1.17.2"          # version this package was tested with
TOOLS="$PWD/.tools"
export PATH="$TOOLS:$PATH"
real_terraform() { local v; v="$(terraform version 2>/dev/null || true)"; [[ "$v" == "Terraform v"* ]]; }
ensure_terraform() {
  hash -r
  real_terraform && return 0
  local arch zip url tmp
  case "$(uname -m)" in x86_64) arch=amd64 ;; aarch64|arm64) arch=arm64 ;; *) die "Unsupported CPU type $(uname -m)." ;; esac
  zip="terraform_${TF_VERSION}_linux_${arch}.zip"; url="https://releases.hashicorp.com/terraform/$TF_VERSION"
  say "Installing Terraform $TF_VERSION into $TOOLS (one time, about 10 seconds)"
  tmp="$(mktemp -d)"
  if ! curl -fsSL -o "$tmp/$zip" "$url/$zip" || ! curl -fsSL -o "$tmp/SUMS" "$url/terraform_${TF_VERSION}_SHA256SUMS"; then
    rm -rf "$tmp"; die "Could not download Terraform from releases.hashicorp.com. Check the Internet access of this shell, or install Terraform yourself (https://developer.hashicorp.com/terraform/install)."
  fi
  if ! (cd "$tmp" && grep " $zip\$" SUMS | sha256sum -c --status); then
    rm -rf "$tmp"; die "The Terraform download did not match HashiCorp's checksum. Run the script again."
  fi
  mkdir -p "$TOOLS"
  python3 -I -c 'import sys, zipfile; zipfile.ZipFile(sys.argv[1]).extract("terraform", sys.argv[2])' "$tmp/$zip" "$TOOLS"
  chmod 755 "$TOOLS/terraform"; rm -rf "$tmp"; hash -r
  real_terraform || die "Terraform could not be installed in $TOOLS."
  ok "Terraform $TF_VERSION installed"
}

# Dialog boxes for the wizard. Cloud Shell has no whiptail but gives passwordless sudo; the
# package is installed for this Cloud Shell session only. Without it the wizard uses numbered menus.
ensure_whiptail() {
  command -v whiptail >/dev/null && return 0
  [ "${RW_PLAIN:-}" = "1" ] && return 0
  [ -t 0 ] && [ -t 1 ] || return 0
  command -v apt-get >/dev/null && sudo -n true 2>/dev/null || return 0
  say "Installing the wizard's dialog boxes (whiptail, at most 1 minute; Ctrl-C skips it)"
  # Cloud Shell's /usr/local/bin/apt-get is a wrapper that waits for an answer on the terminal:
  # call the real apt-get, never give it the terminal (stdin /dev/null), and cap each step.
  local rc=0 aptget=apt-get apt
  [ -x /usr/bin/apt-get ] && aptget=/usr/bin/apt-get
  apt="DEBIAN_FRONTEND=noninteractive $aptget -o DPkg::Lock::Timeout=10 -y -qq"
  trap 'echo' INT                       # Ctrl-C ends only the install below, not this script
  ( trap 'exit 130' INT
    timeout --foreground -k 5 20 sudo -n $apt install whiptail </dev/null >/dev/null 2>&1 && exit 0
    echo "  ... refreshing the package lists"
    timeout --foreground -k 5 30 sudo -n $apt update </dev/null >/dev/null 2>&1 || exit 1
    timeout --foreground -k 5 20 sudo -n $apt install whiptail </dev/null >/dev/null 2>&1 ) || rc=$?
  trap - INT
  if [ "$rc" -eq 0 ] && command -v whiptail >/dev/null; then
    ok "whiptail installed"
  else
    warn "No dialog boxes in this shell; the wizard uses numbered menus (type the number, then Enter)."
  fi
}

# gcloud (wizard, keys) and Terraform (Application Default Credentials) both need a valid sign-in.
# Organizations with a session-length policy expire it after some hours.
check_auth() {
  local acct
  acct="$(gcloud config get-value account 2>/dev/null)"
  if [ -z "$acct" ]; then
    die "You are not signed in to Google Cloud.
  Run:  gcloud auth login --update-adc
  then run this script again."
  fi
  # Cloud Shell provides Terraform's credentials itself (and may first ask to "Authorize Cloud Shell").
  if ! gcloud auth print-access-token >/dev/null 2>&1 || { [ "${CLOUD_SHELL:-}" != "true" ] &&
       ! gcloud auth application-default print-access-token >/dev/null 2>&1; }; then
    die "Your Google Cloud sign-in for $acct has expired (your organization limits session length).
  Run:  gcloud auth login --update-adc
  (in Cloud Shell you can also close and reopen Cloud Shell), then run this script again."
  fi
}
case "${1:-deploy}" in deploy|plan|apply|status|info|ssh|destroy) check_auth; ensure_terraform ;; esac

tfo() { terraform output -raw "$1" 2>/dev/null || true; }
have_state() { [ -f terraform.tfstate ] && [ -n "$(tfo instance_name)" ]; }
tfvar() { sed -n "s/^$1 *= *\"\(.*\)\"/\1/p;T;q" terraform.tfvars 2>/dev/null || true; }

guest_attr() {
  gcloud compute instances get-guest-attributes "$(tfo instance_name)" --zone="$(tfo zone)" \
    --project="$(tfo project_id)" --query-path="rackware/$1" --format='value(value)' 2>/dev/null || true
}

# ----------------------------------------------------------------- status / info
show_status() {
  have_state || die "No deployment found in this folder. Run: bash deploy.sh"
  local s p pct detail line last="" t0 elapsed tty=0 cols=100
  t0=$(date +%s)
  if [ -t 1 ]; then
    tty=1; cols=$(tput cols 2>/dev/null || echo 100); [ "$cols" -ge 40 ] || cols=100
    trap 'echo; exit 130' INT        # Ctrl-C: end the live line before the prompt
  fi
  say "Waiting for the RackWare install on $(tfo instance_name). It takes about 20 minutes."
  echo "  (You can close Cloud Shell; the install continues. Check again with: bash deploy.sh status)"
  while :; do
    s="$(guest_attr status)"
    p="$(guest_attr progress)"     # "<percent>|<what is happening now>", see rw-gcp-bootstrap.sh
    pct="${p%%|*}"; detail="${p#*|}"
    [[ "$pct" =~ ^[0-9]+$ ]] || { pct=""; detail=""; }
    [ "$s" = ready ] && { pct=100; detail=""; }
    elapsed=$(( ($(date +%s) - t0) / 60 ))
    if [ -n "$s" ]; then
      line="[$(date +%H:%M)] ${pct:+$(printf '%3d%%' "$pct")  }${s% (about*}${detail:+ | $detail}"
      if [ "$tty" = 1 ]; then
        # one live line per step: refreshed in place, a new line when the step changes
        [ -n "$last" ] && [ "$s" != "$last" ] && echo
        printf '\r\033[K  %s' "${line:0:$((cols - 3))}"
      elif [ "$s" != "$last" ]; then
        echo "  $line"
      fi
      last="$s"
    fi
    case "$s" in
      ready) [ "$tty" = 1 ] && echo; echo; show_info; return 0 ;;
      error*) [ "$tty" = 1 ] && echo; echo; die "The install reported an error. Look at the logs with: bash deploy.sh ssh  then  sudo tail -50 /var/log/rackware-gcp-bootstrap.log" ;;
    esac
    if [ "$elapsed" -ge 15 ] && [ -z "$s" ]; then
      die "The VM reports no progress after 15 minutes. It may have no Internet access (Cloud NAT/proxy) or the guest agent is blocked. Check: bash deploy.sh ssh  then  sudo tail -50 /var/log/rackware-gcp-bootstrap.log"
    fi
    if [ "$elapsed" -ge 90 ]; then
      [ "$tty" = 1 ] && echo
      die "Still not ready after 90 minutes. Check: bash deploy.sh ssh  then  sudo tail -50 /var/log/rackware-gcp-bootstrap.log"
    fi
    sleep 15
  done
}

save_license_request() {
  local name data
  name="$(guest_attr preinstall-name)"; data="$(guest_attr preinstall-file)"
  [ -n "$name" ] && [ -n "$data" ] || return 1
  echo "$data" | base64 -d > "$name"
  echo "$name"
}

show_info() {
  have_state || die "No deployment found in this folder. Run: bash deploy.sh"
  local lic key cu zfs
  say "RackWare RMM - $(tfo instance_name)  (project $(tfo project_id), zone $(tfo zone))"
  if [ -n "$(tfo public_ip)" ]; then
    echo "  Web console : $(tfo gui_url)   (user: admin; accept the self-signed certificate)"
    if [ "$(tfo web_console_open)" = "true" ]; then
      echo "                open to the whole Internet (port 443) - remove the POC with 'bash deploy.sh destroy' when it ends"
    fi
  else
    echo "  Web console : https://$(tfo internal_ip)/  from your VPN/Interconnect (no public IP; user: admin)"
  fi
  echo "  Password    : $(gcloud secrets versions access latest --secret="$(tfo admin_password_secret)" --project="$(tfo project_id)" 2>/dev/null || echo '(not readable - check your Secret Manager access)')"
  echo "  SSH         : bash deploy.sh ssh"
  local poc="GCP migration POC"
  if [ "$(tfo use_case)" = "dr" ]; then
    poc="GCP Disaster Recovery POC"
    zfs="$(guest_attr zfs)"
    case "$zfs" in
      ok:*) echo "  DR storage  : ZFS pool ${zfs#ok: }  (source server images; check: sudo -i rw pool show)" ;;
      "")   echo "  DR storage  : $(tfo dr_disk_gb) GB disk $(tfo instance_name)-zfs, added to the ZFS pool during the install" ;;
      *)    warn "DR storage: ${zfs#error: }" ;;
    esac
  fi
  if lic="$(save_license_request)"; then
    echo
    say "License request file: $PWD/$lic"
    echo "  1. Download it:  cloudshell download $lic   (or use the Cloud Shell menu: Download)"
    echo "  2. Email it to licensing@rackwareinc.com with your company, contact and '$poc'."
    echo "  3. When the license arrives:  bash deploy.sh ssh, copy it to /etc/rackware/, then:"
    echo "        sudo -i rwadm restart all ; sudo -i rw rmm show"
  fi
  if [ -n "$(tfo autoprovision_sa_email)" ]; then
    key="$(guest_attr sakey)"
    echo
    say "Auto-provisioning (RMM creates the target VMs)"
    echo "  Service account : $(tfo autoprovision_sa_email)"
    echo "  Target projects : $(terraform output -json autoprovision_projects 2>/dev/null | tr -d '[]"' | sed 's/,/, /g')"
    if [ "$key" = "$(tfo autoprovision_key_path_on_rmm)" ]; then
      echo "  Key on the RMM  : $key"
      cu="$(guest_attr clouduser)"
      case "$cu" in
        added:*) echo "  Cloud user(s)   : ${cu#added: }  - added automatically; use this name in RackWare" ;;
        *) echo "  Cloud user(s)   : added automatically within 2 minutes after the license is applied"
           echo "                    (check with: bash deploy.sh info). If missing 5 minutes after licensing, add it in the"
           echo "                    web console: Configuration > Clouduser > Add, Google, File path on RMM = $key" ;;
      esac
    else
      warn "The service-account key is not on the RMM yet (see the messages above)."
    fi
  fi
  if [ "$(tfo web_console_public)" != "true" ]; then
    echo
    warn "To open the web console through Google IAP from a PC with gcloud installed, run:"
    echo "     $(tfo iap_tunnel_command)"
    echo "   and open https://localhost:8443/"
  fi
  if [ -f network-team-requests.txt ]; then
    echo
    warn "Your network/cloud team still has to do what is listed in: $PWD/network-team-requests.txt"
  fi
}

# ----------------------------------------------------------------- deploy
create_sa_key() {
  local sa secret tmp
  sa="$(tfo autoprovision_sa_email)"; secret="$(tfo autoprovision_key_secret)"
  [ -n "$sa" ] || return 0
  if [ -n "$(gcloud secrets versions list "$secret" --project="$(tfo project_id)" --filter='state=ENABLED' --format='value(name)' 2>/dev/null || true)" ]; then
    ok "Auto-provisioning key already stored"; return 0
  fi
  tmp="$(mktemp -d)"; chmod 700 "$tmp"
  if gcloud iam service-accounts keys create "$tmp/key.json" --iam-account="$sa" --project="$(tfo project_id)" >/dev/null 2>"$tmp/err" \
     && grep -q '"private_key"' "$tmp/key.json"; then
    if gcloud secrets versions add "$secret" --data-file="$tmp/key.json" --project="$(tfo project_id)" >/dev/null 2>"$tmp/err"; then
      ok "Auto-provisioning key created and stored in Secret Manager ($secret)"
    else
      warn "Could not store the key in Secret Manager:"; sed 's/^/      /' "$tmp/err" | head -5
    fi
  else
    warn "Could not create a key for $sa:"
    sed 's/^/      /' "$tmp/err" | head -5
    warn "Your organization may block service-account keys (policy iam.disableServiceAccountKeyCreation)."
    warn "Ask your GCP admin for an exception on this project, then run: bash deploy.sh  again."
  fi
  rm -rf "$tmp"
}

# APIs Terraform and the RMM use (keep in sync with wizard.py). Service Usage and Cloud Resource
# Manager are often switched off in projects created by automation; Terraform then fails with
# "Service Usage API has not been used in project ... or it is disabled".
RMM_APIS="serviceusage.googleapis.com cloudresourcemanager.googleapis.com compute.googleapis.com iam.googleapis.com secretmanager.googleapis.com iap.googleapis.com"
TARGET_APIS="compute.googleapis.com iam.googleapis.com cloudresourcemanager.googleapis.com"

api_help() {   # project api...
  local p="$1" a; shift
  echo "  Someone with Owner, Editor or Service Usage Admin (roles/serviceusage.serviceUsageAdmin) on"
  echo "  project $p can enable them in Cloud Shell:"
  echo "     gcloud services enable $* --project=$p"
  echo "  or in the Google Cloud console (open each link and click Enable):"
  for a in "$@"; do echo "     https://console.cloud.google.com/apis/library/$a?project=$p"; done
  echo "  Then run this script again. A newly enabled API can take a few minutes to work everywhere."
}

ensure_apis() {   # project api...  -> enables the missing APIs, or explains how and returns 1
  local p="$1" enabled a err missing=(); shift
  err="$(mktemp)"
  if ! enabled="$(gcloud services list --enabled --project="$p" --format='value(config.name)' 2>"$err")"; then
    warn "Could not read the enabled APIs of $p ($(tail -1 "$err")); trying to enable them all."
    enabled=""
  fi
  for a in "$@"; do grep -qx "$a" <<<"$enabled" || missing+=("$a"); done
  if [ ${#missing[@]} -eq 0 ]; then rm -f "$err"; ok "All required APIs are enabled in $p"; return 0; fi
  echo "  Enabling in $p: ${missing[*]}"
  if gcloud services enable "${missing[@]}" --project="$p" >/dev/null 2>"$err"; then
    rm -f "$err"; ok "APIs enabled in $p"; return 0
  fi
  echo "  ${R}Could not enable them:${N} $(grep -m1 -iE 'denied|permission|error' "$err" || tail -1 "$err")"
  rm -f "$err"
  api_help "$p" "${missing[@]}"
  return 1
}

# Terraform failed on a disabled API (a project or API the checks above did not cover): say which.
explain_disabled_api() {
  local line api p
  line="$(grep -oE 'apis/api/[a-z0-9.-]+/overview\?project=[A-Za-z0-9_.:-]+' terraform.log | tail -1)" || return 0
  [ -n "$line" ] || return 0
  api="${line#apis/api/}"; api="${api%%/*}"; p="${line##*project=}"
  echo
  warn "Terraform needs the API $api, which is not enabled in project $p."
  api_help "$p" "$api"
}

tflist() { { sed -n "s/^$1 *= *\[\(.*\)\]/\1/p;T;q" terraform.tfvars 2>/dev/null || true; } | tr -d '" ' | tr ',' ' '; }

run_wizard() {
  local rc=0
  ensure_whiptail
  python3 wizard.py "$@" || rc=$?
  [ "$rc" -eq 0 ] || exit "$rc"
  [ -f terraform.tfvars ] || die "The wizard did not write terraform.tfvars."
}

tf_init() {
  if ! terraform init -input=false -upgrade >terraform.log 2>&1; then
    tail -20 terraform.log; die "terraform init failed (full output: $PWD/terraform.log)"
  fi
}

apply() {
  local project t try from
  [ -f terraform.tfvars ] || die "terraform.tfvars not found. Run: bash deploy.sh   (wizard)  or copy terraform.tfvars.example"
  project="$(tfvar project_id)"; [ -n "$project" ] || die "project_id is missing in terraform.tfvars"
  # -q -s: a match in any file counts even though user.auto.tfvars usually does not exist
  grep -qsE '^installer_url *= *"(ftp|https?)://' terraform.tfvars release.auto.tfvars user.auto.tfvars \
    || die "The RackWare download link (installer_url) is missing in terraform.tfvars.
  Run the wizard (rm terraform.tfvars; bash deploy.sh), or add the line from terraform.tfvars.example
  with the link from RackWare's email."
  chmod 600 terraform.tfvars
  [ ! -f user.auto.tfvars ] || chmod 600 user.auto.tfvars
  echo
  say "Checking the Google Cloud APIs (enabling missing ones takes about a minute)"
  # shellcheck disable=SC2086
  ensure_apis "$project" $RMM_APIS || die "Required APIs are not enabled in project $project (see above)."
  if grep -qE '^create_autoprovision_sa *= *true' terraform.tfvars; then
    for t in $(tflist autoprovision_projects); do
      [ "$t" = "$project" ] && continue
      # shellcheck disable=SC2086
      ensure_apis "$t" $TARGET_APIS || die "Required APIs are not enabled in the auto-provisioning project $t (see above).
  Or remove $t from autoprovision_projects in terraform.tfvars and run: bash deploy.sh apply"
    done
  fi

  echo
  say "Creating the resources (Terraform, about 2 minutes)"
  tf_init
  # The plan is long (it includes the install scripts), so it goes to a log file.
  # A freshly enabled API can take a few minutes to work everywhere: retry those errors twice.
  for try in 1 2 3; do
    from=$(( $(wc -l < terraform.log) + 1 ))
    terraform apply -input=false -auto-approve -no-color >>terraform.log 2>&1 && break
    if [ "$try" -lt 3 ] && tail -n +"$from" terraform.log | grep -E 'SERVICE_DISABLED|has not been used in project|it is disabled' >/dev/null; then
      warn "Google Cloud is still switching on an API; retrying in 90 seconds ($try of 2)"
      sleep 90; continue
    fi
    tail -n +"$from" terraform.log | sed -n '/^Error/,$p' | head -40
    explain_disabled_api
    die "terraform apply failed (full output: $PWD/terraform.log)"
  done
  grep -qE '^Apply complete' terraform.log && [ -n "$(tfo instance_name)" ] \
    || { tail -20 terraform.log; die "Terraform did not report a finished deployment (full output: $PWD/terraform.log)"; }
  ok "$(grep -E '^Apply complete' terraform.log | tail -1)"
  ok "RMM VM: $(tfo instance_name) in $(tfo zone), $( [ -n "$(tfo public_ip)" ] && echo "public IP $(tfo public_ip)" || echo "private IP $(tfo internal_ip)")"
  echo
  create_sa_key
  echo
  show_status
}

deploy() {
  if have_state; then
    say "This folder already has an RMM deployment: $(tfo instance_name) in project $(tfo project_id)."
    echo "  Re-applying its saved settings (terraform.tfvars). To start over with other settings, run"
    echo "  'bash deploy.sh destroy' first, or use another copy of this folder."
    apply
    return
  fi
  run_wizard
  apply
}

plan() {
  run_wizard --plan
  echo
  say "Terraform plan (nothing is created)"
  tf_init
  if ! terraform plan -input=false -no-color >>terraform.log 2>&1; then
    sed -n '/^Error/,$p' terraform.log | head -40; die "terraform plan failed (full output: $PWD/terraform.log)"
  fi
  grep -E '^  # .* will be created' terraform.log | sed 's/^  # /  + /; s/ will be created//'
  ok "$(grep -E '^Plan:' terraform.log | tail -1)   (details: $PWD/terraform.log)"
  echo "  To create it: bash deploy.sh apply"
}

destroy() {
  have_state || die "No deployment found in this folder."
  say "This deletes the RMM VM $(tfo instance_name), its disk, IP, firewall rules, Cloud NAT (if created),"
  say "secrets, service accounts and role bindings."
  local a; a="$(ask "Type the VM name to confirm: ")"
  [ "$a" = "$(tfo instance_name)" ] || die "Name does not match - nothing deleted."
  terraform destroy -input=false -auto-approve
  rm -f network-team-requests.txt
}

case "${1:-deploy}" in
  deploy)  deploy ;;
  plan)    plan ;;
  apply)   apply ;;
  status)  show_status ;;
  info)    show_info ;;
  ssh)     have_state || die "No deployment found."; exec gcloud compute ssh "$(tfo instance_name)" --zone="$(tfo zone)" --project="$(tfo project_id)" --tunnel-through-iap ;;
  destroy) destroy ;;
  *) sed -n '3,17p' "$0"; exit 1 ;;
esac
