#!/usr/bin/env python3
"""
RackWare RMM 7.7 - Google Cloud POC setup wizard.

Shows the customer's real projects, subnets (including Shared VPC subnets) and
zones, checks the organization policies and permissions that would block the
deployment, and writes terraform.tfvars. Called by deploy.sh; it creates nothing
except (with consent) enabling the Google Cloud APIs the deployment needs.

The RackWare download link (with its password) is not part of this package: RackWare
sends it to each customer, the wizard asks for it and keeps it only in terraform.tfvars.

UI: whiptail dialog boxes when available, numbered text menus otherwise
(force the text menus with RW_PLAIN=1).
"""
import concurrent.futures as cf
import hashlib
import ipaddress
import json
import os
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
TFVARS = os.path.join(HERE, "terraform.tfvars")
STATE = os.path.join(HERE, ".wizard.json")
REQUESTS = os.path.join(HERE, "network-team-requests.txt")
LICENSES = [("RackWare EULA", os.path.join(HERE, "licenses", "RackWare_EULA.txt")),
            ("Microsoft ADK license", os.path.join(HERE, "licenses", "Microsoft_ADK_License.txt"))]
IAP_RANGE = "35.235.240.0/20"
IMAGE_PROJECT = "rocky-linux-cloud"
SIZES = [("e2-standard-4", "4 vCPU, 16 GB  - POC (recommended)"),
         ("e2-standard-8", "8 vCPU, 32 GB  - bigger POC"),
         ("n2-standard-4", "4 vCPU, 16 GB  - faster CPU"),
         ("n2-standard-8", "8 vCPU, 32 GB  - production-like")]
DISKS = [("200", "200 GB (recommended)"), ("300", "300 GB"), ("500", "500 GB")]
WEB_ACCESS = [("ips", "Only my IP addresses  - web console and SSH from the addresses you enter (recommended)"),
              ("internet", "Anyone on the Internet - web console only (port 443), protected by the admin password"),
              ("iap", "Nobody directly        - only through a Google IAP tunnel from a PC with gcloud")]
USE_CASES = [("migration", "Migration            - no extra disk"),
             ("dr", "Disaster Recovery    - adds a disk for the source server images (ZFS pool)")]
NAME_RE = re.compile(r"^[a-z][a-z0-9-]{2,24}[a-z0-9]$")
SUBNET_RE = re.compile(r"projects/([^/]+)/regions/([^/]+)/subnetworks/([^/]+)$")
NETWORK_RE = re.compile(r"projects/([^/]+)/global/networks/([^/]+)$")
URL_RE = re.compile(r"^(ftp|https?)://\S+\.sh$")

BACK = "<back>"
PLAN_ONLY = "--plan" in sys.argv


class Quit(Exception):
    pass


# =============================================================================== UI
class UI:
    def __init__(self):
        self.wt = (shutil.which("whiptail") and sys.stdin.isatty() and sys.stdout.isatty()
                   and os.environ.get("RW_PLAIN") != "1")
        self.title = "RackWare RMM 7.7 - Google Cloud POC"
        self.step = ""
        self.env = None          # environment for whiptail (private terminfo), see start()
        self._tidir = None
        self.active = False

    # ---------------------------------------------------------------- screen
    def start(self):
        """Keep the wizard on screen for the whole run.

        whiptail normally switches back to the normal terminal screen each time a box closes, so
        'please wait' boxes vanish at once and the shell shows while gcloud runs. We give whiptail a
        private terminfo entry without the screen-switch codes (smcup/rmcup) and hold the alternate
        screen ourselves: the last box stays visible until the next one is drawn."""
        if not self.wt:
            return
        try:
            term = os.environ.get("TERM") or "xterm"
            src = subprocess.run(["infocmp", "-x", "-1", term], capture_output=True, text=True)
            if src.returncode != 0:
                src = subprocess.run(["infocmp", "-x", "-1", "xterm"], capture_output=True, text=True, check=True)
            out, named = [], False
            for line in src.stdout.splitlines():
                s = line.strip()
                if not s or s.startswith("#"):
                    continue
                if not named:
                    out.append("rwwizard|RackWare setup wizard terminal,")
                    named = True
                    continue
                if s.startswith(("smcup=", "rmcup=")):
                    continue
                if s.startswith("colors#"):      # 8 colours are enough; keeps the classic terminfo format
                    s = "colors#8,"
                elif s.startswith("pairs#"):
                    s = "pairs#64,"
                out.append("\t" + s)
            d = tempfile.mkdtemp(prefix="rw-wizard-")
            with open(os.path.join(d, "rwwizard.src"), "w") as f:
                f.write("\n".join(out) + "\n")
            subprocess.run(["tic", "-x", "-o", d, os.path.join(d, "rwwizard.src")],
                           capture_output=True, check=True)
            self._tidir = d
            self.env = dict(os.environ, TERM="rwwizard", TERMINFO=d)
        except Exception:
            self.env = None              # whiptail still works, boxes just do not persist
        sys.stdout.write("\033[?1049h\033[H\033[2J")   # alternate screen, cleared
        sys.stdout.flush()
        self.active = True
        self.info("Starting the setup wizard ...")

    def stop(self):
        if self.active:
            self.active = False
            try:
                sys.stdout.write("\033[0m\033[H\033[2J\033[?1049l\033[?25h")
                sys.stdout.flush()
            except OSError:              # terminal already gone
                pass
        if self._tidir:
            shutil.rmtree(self._tidir, ignore_errors=True)
            self._tidir = None

    # ---------------------------------------------------------------- whiptail
    def _dims(self, lines=0, text=""):
        """Box height/width: 'lines' extra rows (menu items) plus the text, counting wrapped lines."""
        cols, rows = shutil.get_terminal_size((100, 30))
        w = max(60, min(cols - 4, 118))
        t = sum(max(1, -(-len(l) // (w - 4))) for l in text.split("\n")) if text else 0
        h = max(14, min(rows - 2, lines + t + 8))
        return h, w, max(3, h - t - 8)          # list height leaves room for the whole text

    def _wt(self, args):
        cmd = ["whiptail", "--title", self.title + (f" - {self.step}" if self.step else ""),
               "--backtitle", "RackWare RMM setup wizard   (arrows/Tab to move, Enter to choose, Esc = back)"] + args
        p = subprocess.run(cmd, stderr=subprocess.PIPE, text=True, env=self.env)
        return p.returncode, p.stderr.strip()

    # ---------------------------------------------------------------- plain text
    @staticmethod
    def _ask(prompt):
        try:
            return input(prompt)
        except EOFError:
            raise Quit("no more input")

    def _head(self):
        print("\n" + "=" * 78 + f"\n {self.title}" + (f" - {self.step}" if self.step else "") + "\n" + "=" * 78)

    # ---------------------------------------------------------------- API
    def msg(self, text):
        if self.wt:
            h, w, _ = self._dims(1, text)
            self._wt(["--msgbox", text, str(h), str(w)])
        else:
            self._head(); print(text); self._ask("\n[Enter] to continue ")

    def info(self, text):
        """Non-blocking 'please wait' message (stays on screen until the next box)."""
        if self.wt:
            _, w, _ = self._dims()
            n = sum(max(1, -(-len(l) // (w - 4))) for l in text.split("\n"))
            self._wt(["--infobox", text, str(max(8, n + 6)), str(w)])
        else:
            print(f"... {text}")

    def checks(self, header, tasks):
        """Run {label: callable} in parallel, showing a live list of what is being checked.
        Returns {label: result}; a task that raises returns None."""
        done, res = set(), {}

        def show():
            if self.wt:
                lines = [f"  {'[ok]' if l in done else '[..]'}  {l}" for l in tasks]
                self.info(f"{header}\n\n" + "\n".join(lines) + f"\n\n{len(done)} of {len(tasks)} done")
        if not self.wt:
            print(f"... {header} ({', '.join(tasks)})")
        show()

        def safe(fn):
            try:
                return fn()
            except Exception:
                return None
        with cf.ThreadPoolExecutor(min(12, len(tasks))) as ex:
            fut = {ex.submit(safe, fn): l for l, fn in tasks.items()}
            for f in cf.as_completed(fut):
                res[fut[f]] = f.result()
                done.add(fut[f])
                show()
        return res

    def yesno(self, text, yes="Yes", no="Back", default_no=False):
        if self.wt:
            h, w, _ = self._dims(1, text)
            args = ["--yes-button", yes, "--no-button", no] + (["--defaultno"] if default_no else [])
            rc, _ = self._wt(args + ["--yesno", text, str(h), str(w)])
            return rc == 0
        self._head(); print(text)
        d = "n" if default_no else "y"
        while True:
            a = self._ask(f"\n  y = {yes},  n = {no}  [{d}]: ").strip().lower() or d
            if a in ("y", "n"):
                return a == "y"

    def textbox(self, path):
        if self.wt:
            h, w, _ = self._dims(200)
            step, self.step = self.step, f"{self.step}  (Tab, then Enter to continue)"
            try:
                self._wt(["--scrolltext", "--textbox", path, str(h), str(w)])
            finally:
                self.step = step
        else:
            self._head()
            with open(path, encoding="utf-8", errors="replace") as f:
                print(f.read())
            self._ask("\n[Enter] to continue ")

    def menu(self, text, items, default=None):
        """items: [(tag, description)] -> tag or BACK"""
        if not items:
            return BACK
        if self.wt:
            h, w, lh = self._dims(len(items) + 1, text)
            args = ["--cancel-button", "Back", "--ok-button", "Select", "--notags"]
            if default is not None:
                args += ["--default-item", str(default)]
            flat = []
            for t, d in items:
                flat += [str(t), d]
            rc, out = self._wt(args + ["--menu", text, str(h), str(w), str(lh)] + flat)
            return out if rc == 0 else BACK
        while True:
            self._head(); print(text + "\n")
            for i, (t, d) in enumerate(items, 1):
                print(f"  {'*' if str(t) == str(default) else ' '}{i:3}) {d}")
            dflt = next((i for i, (t, _) in enumerate(items, 1) if str(t) == str(default)), None)
            a = self._ask(f"\nNumber{f' [{dflt}]' if dflt else ''}, b = back: ").strip().lower()
            if a == "" and dflt:
                return items[dflt - 1][0]
            if a == "b":
                return BACK
            if a.isdigit() and 1 <= int(a) <= len(items):
                return items[int(a) - 1][0]

    def checklist(self, text, items):
        """items: [(tag, description, on)] -> [tags] or BACK"""
        if self.wt:
            h, w, lh = self._dims(len(items) + 2, text)
            flat = []
            for t, d, on in items:
                flat += [str(t), d, "ON" if on else "OFF"]
            rc, out = self._wt(["--cancel-button", "Back", "--notags", "--separate-output",
                                "--checklist", text + "\n(Space to select/unselect)", str(h), str(w), str(lh)] + flat)
            return [l for l in out.splitlines() if l] if rc == 0 else BACK
        self._head(); print(text + "\n")
        for i, (t, d, on) in enumerate(items, 1):
            print(f"  [{'x' if on else ' '}] {i:3}) {d}")
        dflt = ",".join(str(i) for i, (_, _, on) in enumerate(items, 1) if on)
        while True:
            a = self._ask(f"\nNumbers separated by commas [{dflt}], b = back: ").strip().lower() or dflt
            if a == "b":
                return BACK
            try:
                idx = [int(x) for x in a.replace(" ", "").split(",") if x]
                if all(1 <= i <= len(items) for i in idx):
                    return [items[i - 1][0] for i in idx]
            except ValueError:
                pass

    def input(self, text, default=""):
        if self.wt:
            h, w, _ = self._dims(2, text)
            rc, out = self._wt(["--cancel-button", "Back", "--inputbox", text, str(h), str(w), default])
            return out.strip() if rc == 0 else BACK
        self._head(); print(text)
        a = self._ask(f"\n[{default}] (b = back): ").strip()
        if a.lower() == "b":
            return BACK
        return a or default


ui = UI()


# =============================================================================== gcloud
class GcloudError(Exception):
    pass


def gc(args, project=None, fmt="json", check=False):
    cmd = ["gcloud"] + args + ["--quiet"]
    if project:
        cmd += ["--project", project]
    if fmt:
        cmd += ["--format", fmt]
    p = subprocess.run(cmd, capture_output=True, text=True)
    if p.returncode != 0:
        if check:
            raise GcloudError(p.stderr.strip().splitlines()[-1] if p.stderr.strip() else "gcloud failed")
        return None
    if fmt and fmt.startswith("json"):
        return json.loads(p.stdout or "null")
    return p.stdout.strip()


_token = None


def api(url, body=None):
    """Direct Google API call with the gcloud token (much faster than gcloud for some lists)."""
    global _token
    if _token is None:
        _token = gc(["auth", "print-access-token"], fmt=None, check=True)
    req = urllib.request.Request(url, data=None if body is None else json.dumps(body).encode(),
                                 headers={"Authorization": f"Bearer {_token}", "Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=30) as r:
        return json.load(r)


def test_perms(project, perms):
    """Return the subset of perms the user has on the project, or None if unknown."""
    try:
        return set(api(f"https://cloudresourcemanager.googleapis.com/v1/projects/{project}:testIamPermissions",
                       {"permissions": sorted(perms)}).get("permissions", []))
    except Exception:
        return None


def zones_offering(project, region, machine_type):
    """Zones of the region that offer the machine type. One server-side filtered API call (~2 s);
    'gcloud compute machine-types list' reads every zone of the world first (~45 s)."""
    try:
        zones, tok = set(), ""
        while True:
            d = api(f"https://compute.googleapis.com/compute/v1/projects/{project}/aggregated/machineTypes"
                    f"?filter=name%3D{machine_type}&returnPartialSuccess=true" + (f"&pageToken={tok}" if tok else ""))
            zones |= {k.split("/", 1)[1] for k, v in d.get("items", {}).items()
                      if v.get("machineTypes") and k.startswith(f"zones/{region}-")}
            tok = d.get("nextPageToken")
            if not tok:
                return sorted(zones)
    except Exception:
        out = gc(["compute", "machine-types", "list", f"--filter=name={machine_type} AND zone~^{region}-"],
                 project=project, fmt="value(zone)") or ""
        return sorted(set(out.split()))


def policy(project, constraint):
    return gc(["resource-manager", "org-policies", "describe", constraint, "--effective"], project=project) or {}


def enforced(pol):
    return bool(pol.get("booleanPolicy", {}).get("enforced"))


def list_allows(pol, value):
    """True / False / None (unknown) for a list constraint."""
    lp = pol.get("listPolicy")
    if not lp:
        return True
    if lp.get("allValues") == "DENY":
        return False
    if lp.get("allValues") == "ALLOW":
        return True
    vals = [v.replace("is:", "") for v in lp.get("allowedValues", [])]
    if vals:
        return any(value == v or value.startswith(v.replace("under:", "")) for v in vals)
    if value in [v.replace("is:", "") for v in lp.get("deniedValues", [])]:
        return False
    return True


def uid(project):
    return hashlib.sha1(project.encode()).hexdigest()[:6]


# APIs Terraform and the RMM use. Service Usage and Cloud Resource Manager are often switched off in
# projects created by automation; Terraform then fails with "Service Usage API has not been used ...".
API_NAMES = {"serviceusage.googleapis.com": "Service Usage API",
             "cloudresourcemanager.googleapis.com": "Cloud Resource Manager API",
             "compute.googleapis.com": "Compute Engine API",
             "iam.googleapis.com": "Identity and Access Management (IAM) API",
             "secretmanager.googleapis.com": "Secret Manager API",
             "iap.googleapis.com": "Cloud Identity-Aware Proxy API"}
RMM_APIS = list(API_NAMES)                     # in the RMM project (keep in sync with deploy.sh)
TARGET_APIS = ["compute.googleapis.com", "iam.googleapis.com", "cloudresourcemanager.googleapis.com"]
APIS_FILE = os.path.join(HERE, "enable-apis.txt")
API_NOTES = {}                                 # project -> instructions, printed if the wizard is cancelled


def enabled_apis(project):
    """Set of enabled API names, or None if they cannot be read."""
    out = gc(["services", "list", "--enabled"], project=project, fmt="value(config.name)")
    return None if out is None else set(out.split())


def api_instructions(project, missing):
    return (f"Project {project} - missing: " + ", ".join(API_NAMES.get(a, a) for a in missing) + "\n"
            f"Someone with Owner, Editor or Service Usage Admin (roles/serviceusage.serviceUsageAdmin)\n"
            f"on {project} can enable them in Cloud Shell:\n\n"
            f"  gcloud services enable {' '.join(missing)} --project={project}\n\n"
            f"or in the Google Cloud console (open each link and click Enable):\n"
            + "\n".join(f"  https://console.cloud.google.com/apis/library/{a}?project={project}" for a in missing))


def save_api_notes():
    if API_NOTES:
        with open(APIS_FILE, "w") as f:
            f.write("RackWare RMM POC - enable these Google Cloud APIs, then run 'bash deploy.sh' again.\n\n"
                    + "\n\n".join(API_NOTES.values()) + "\n")


def offer_apis(project, missing, can_enable, why, otherwise):
    """Offer to enable the missing APIs. True when they are enabled now. Otherwise explains who can
    enable them and how (also saved in enable-apis.txt), and returns False."""
    names = "\n".join(f"   - {API_NAMES.get(a, a)}  ({a})" for a in missing)
    if can_enable is False:
        err = "Your account cannot enable APIs in this project (permission serviceusage.services.enable)."
    else:
        if not ui.yesno(f"These Google Cloud APIs are not enabled in {project}:\n\n{names}\n\n{why}\n\n"
                        f"Enable them now? It takes about a minute.", yes="Enable", no="Back"):
            return False
        ui.info(f"Enabling {len(missing)} API(s) in {project} ...\n\nThis takes about a minute.")
        try:
            gc(["services", "enable", *missing], project=project, fmt=None, check=True)
            API_NOTES.pop(project, None)
            return True
        except GcloudError as e:
            err = f"Enabling them failed: {e}"
    API_NOTES[project] = api_instructions(project, missing)
    save_api_notes()
    ui.msg(f"These Google Cloud APIs are not enabled in {project}:\n\n{names}\n\n{err}\n\n"
           f"Ask someone with Owner, Editor or Service Usage Admin on {project} to run:\n\n"
           f"  gcloud services enable {' '.join(missing)} --project={project}\n\n"
           f"(console links too are in {APIS_FILE})\n\n{otherwise}")
    return False


# =============================================================================== state
S = {}
_projects = None


def projects():
    global _projects
    if _projects is None:
        ui.info("Reading your Google Cloud projects ...")
        lst = gc(["projects", "list"], fmt="json(projectId,name,parent)") or []
        lst.sort(key=lambda p: p["projectId"])
        folders = {p["parent"]["id"] for p in lst if p.get("parent", {}).get("type") == "folder"}
        names = {}
        if 0 < len(folders) <= 60:
            ui.info(f"Reading the folders of your {len(lst)} projects ...")
            with cf.ThreadPoolExecutor(12) as ex:
                for fid, n in zip(folders, ex.map(lambda f: gc(["resource-manager", "folders", "describe", f],
                                                                fmt="value(displayName)"), folders)):
                    names[fid] = n or f"folder {fid}"
        for p in lst:
            par = p.get("parent", {})
            p["where"] = (f"folder: {names.get(par.get('id'), par.get('id'))}" if par.get("type") == "folder"
                          else "organization" if par.get("type") == "organization" else "no organization")
        _projects = lst
    return _projects


def pick_project(text, default=None):
    """Project menu with a search box for long lists."""
    allp = projects()
    if not allp:
        ui.msg("No Google Cloud projects are visible to your account.\n\nCheck that you are signed in "
               "with the right account (gcloud auth list). If your sign-in expired, run:\n\n"
               "   gcloud auth login --update-adc")
        raise Quit("no projects")
    while True:
        lst = allp
        if len(allp) > 25:
            q = ui.input(f"You have access to {len(allp)} projects.\n\nType part of the project ID, name or "
                         f"folder to search, or leave empty to list all.", "")
            if q == BACK:
                return BACK
            ql = q.lower()
            lst = [p for p in allp if ql in p["projectId"].lower() or ql in p.get("name", "").lower()
                   or ql in p["where"].lower()]
            if not lst:
                ui.msg(f"No project matches '{q}'.")
                continue
        w = max(len(p["projectId"]) for p in lst)
        items = [(p["projectId"], f"{p['projectId']:<{w}}  {p.get('name', '')[:28]:<28}  {p['where'][:30]}") for p in lst]
        r = ui.menu(text, items, default if any(p["projectId"] == default for p in lst) else lst[0]["projectId"])
        if r == BACK and len(allp) > 25:
            continue
        return r


# =============================================================================== steps
def step_welcome():
    ui.step = "Welcome"
    ok = ui.yesno(
        "This wizard prepares a RackWare RMM (Management Module) for a Proof of Concept in your\n"
        "Google Cloud organization." + ("" if tfvars_installer_url(RELEASE) else
                                         " Have the RackWare download link from RackWare's email ready.") +
        "\nYou will choose:\n\n"
        "   1. the project for the RMM\n   2. the network / subnet (your own or a Shared VPC)\n"
        "   3. the VM size and zone\n   4. how you reach the RMM (public IP or private)\n"
        "   5. the projects where RackWare may create target VMs (auto-provisioning)\n\n"
        "Nothing is created until you confirm the summary at the end.\n"
        "The RackWare install then runs by itself (about 20 minutes).",
        yes="Start", no="Quit")
    if not ok:
        raise Quit("cancelled")


def step_licenses():
    ui.step = "Licenses"
    for title, path in LICENSES:
        if os.path.exists(path):
            ui.textbox(path)
    ok = ui.yesno("The RackWare installer requires you to accept:\n\n   - the RackWare End User License Agreement\n"
                  "   - the Microsoft ADK license (used for Windows migrations)\n\n"
                  "Both texts are also in the licenses/ folder.\n\nDo you accept both licenses?",
                  yes="I accept", no="Back")
    if not ok:
        return BACK
    S["accept_eula"] = True


RELEASE = os.path.join(HERE, "release.auto.tfvars")
OVERRIDE = os.path.join(HERE, "user.auto.tfvars")


def tfvars_installer_url(path):
    try:
        with open(path) as f:
            for line in f:
                m = re.match(r'\s*installer_url\s*=\s*(".*")\s*$', line)
                if m:
                    return json.loads(m.group(1))
    except (OSError, ValueError):
        pass
    return ""


def saved_installer_url():
    """Link from RW_INSTALLER_URL or from an earlier run of the wizard (terraform.tfvars)."""
    if os.environ.get("RW_INSTALLER_URL"):
        return os.environ["RW_INSTALLER_URL"].strip()
    return tfvars_installer_url(TFVARS)


CURL_ERRORS = {6: "the server name could not be found", 7: "the server did not answer",
               28: "no answer within 25 seconds", 67: "the user name or password was refused",
               78: "the file was not found on the server", 22: "the web server refused the download",
               9: "access to the folder was denied", 10: "access to the folder was denied"}


def check_installer_url(url):
    """None when the file is reachable, else a short reason. The link goes to curl on stdin,
    so its password never appears in the process list."""
    if not shutil.which("curl"):
        return None
    esc = url.replace("\\", "\\\\").replace('"', '\\"')
    p = subprocess.run(["curl", "-sSfI", "--max-time", "25", "-K", "-"], input=f'url = "{esc}"\n',
                       capture_output=True, text=True)
    if p.returncode == 0:
        return None
    return CURL_ERRORS.get(p.returncode, f"curl error {p.returncode}") + \
        (" (Cloud Shell may also block FTP; the RMM VM downloads the file itself)" if p.returncode in (7, 28) else "")


def installer_name(url):
    return os.path.basename(url.split("?")[0])


def step_download():
    ui.step = "RackWare software"
    packaged = tfvars_installer_url(RELEASE)     # version packages carry the link in release.auto.tfvars
    if packaged and S.get("installer_url") in (None, packaged):
        ui.info(f"Checking the RackWare download ({installer_name(packaged)}) ...")
        err = check_installer_url(packaged)
        if not err or ui.yesno(f"The RackWare download included in this package could not be checked:\n\n"
                               f"   {err}\n\nContinue with it anyway? (Choose 'Other link' to paste a link "
                               f"from your RackWare contact instead.)", yes="Continue", no="Other link"):
            S["installer_url"] = packaged
            return
    url = S.get("installer_url") if S.get("installer_url") != packaged else ""
    url = url or saved_installer_url()
    while True:
        u = ui.input("Paste the RackWare download link that RackWare sent you. It starts with ftp://\n"
                     "and ends with .sh, for example:\n\n"
                     "   ftp://<user>:<password>@ftp.rackwareinc.com/my_releases/rackware-v7.7.6.5-x86_64.sh\n\n"
                     "Paste in Cloud Shell with Ctrl+V or right-click > Paste. The link is kept only in\n"
                     "terraform.tfvars in this folder and in the RMM VM's metadata.", url)
        if u == BACK:
            return BACK
        u = u.strip().strip("'\"")
        if not URL_RE.match(u):
            ui.msg("That does not look like the RackWare download link. It must start with ftp:// (or https://)\n"
                   "and end with .sh. Copy the whole link from RackWare's email, or ask your RackWare contact.")
            url = u
            continue
        ui.info(f"Checking the download link ({installer_name(u)}) ...")
        err = check_installer_url(u)
        if err and not ui.yesno(f"The download link could not be checked:\n\n   {err}\n\n"
                                f"Check the link in RackWare's email. Use it anyway?",
                                yes="Use it", no="Back", default_no=True):
            url = u
            continue
        S["installer_url"] = u
        return


DEPLOY_PERMS = ["compute.instances.create", "compute.addresses.create", "iam.serviceAccounts.create",
                "iam.roles.create", "iam.serviceAccountKeys.create", "resourcemanager.projects.setIamPolicy",
                "secretmanager.secrets.create", "secretmanager.secrets.setIamPolicy", "serviceusage.services.enable"]


def step_project():
    ui.step = "1/6 Project"
    default = S.get("project") or os.environ.get("PROJECT") or os.environ.get("GOOGLE_CLOUD_PROJECT") \
        or gc(["config", "get-value", "project"], fmt=None)
    while True:
        p = pick_project("Choose the project where the RMM VM will be created:", default)
        if p == BACK:
            return BACK
        default = p
        blockers, notes, missing = [], [], []
        POLS = {"Secure Boot policy": "compute.requireShieldedVm",
                "Allowed images policy": "compute.trustedImageProjects",
                "Public IP policy": "compute.vmExternalIpAccess",
                "Service-account key policy": "iam.disableServiceAccountKeyCreation",
                "Allowed locations policy": "gcp.resourceLocations",
                "Shared VPC subnet policy": "compute.restrictSharedVpcSubnetworks"}
        tasks = {"Billing": lambda: gc(["billing", "projects", "describe", p], fmt="value(billingEnabled)"),
                 "Your permissions": lambda: test_perms(p, DEPLOY_PERMS),
                 "Google Cloud APIs": lambda: enabled_apis(p),
                 "Shared VPC": lambda: gc(["compute", "shared-vpc", "get-host-project", p], fmt="value(name)")}
        tasks.update({label: (lambda c=c: policy(p, c)) for label, c in POLS.items()})
        res = ui.checks(f"Checking project {p}:", tasks)
        pol = {c: res[label] or {} for label, c in POLS.items()}

        if res["Billing"] == "False":
            blockers.append("Billing is not enabled on this project.")
        have = res["Your permissions"]
        if have is None:
            notes.append("Could not check your permissions; Owner on the project is required.")
        else:
            missing = sorted(set(DEPLOY_PERMS) - have)
        if enforced(pol["compute.requireShieldedVm"]):
            blockers.append("Organization policy compute.requireShieldedVm is enforced. RackWare needs Secure "
                            "Boot OFF on the RMM VM.\n      Ask your GCP admin for an exception on this project.")
        if list_allows(pol["compute.trustedImageProjects"], f"projects/{IMAGE_PROJECT}") is False:
            blockers.append(f"Organization policy compute.trustedImageProjects does not allow images from "
                            f"'{IMAGE_PROJECT}'.\n      Ask your GCP admin to add projects/{IMAGE_PROJECT}.")
        S["ext_ip_policy"] = pol["compute.vmExternalIpAccess"]
        S["keys_blocked"] = enforced(pol["iam.disableServiceAccountKeyCreation"])
        S["locations"] = pol["gcp.resourceLocations"].get("listPolicy", {}).get("allowedValues", [])
        S["shared_policy"] = pol["compute.restrictSharedVpcSubnetworks"]

        if blockers:
            ui.msg(f"Project {p} cannot be used yet:\n\n  - " + "\n\n  - ".join(blockers)
                   + ("\n\n  - You also miss permissions: " + ", ".join(missing) if missing else "")
                   + "\n\nChoose another project, or fix this and run the wizard again.")
            continue
        if missing:
            # testIamPermissions can under-report (e.g. IAM conditions), so let the user decide.
            if not ui.yesno(f"In project {p} you do not have all the permissions the deployment needs\n"
                            f"(the Owner role has them all). Missing:\n\n  " + "\n  ".join(missing)
                            + "\n\nTerraform will fail on these steps. Continue anyway?",
                            yes="Continue", no="Back", default_no=True):
                continue
            notes.append("Missing permissions in " + p + ": " + ", ".join(missing))

        host = res["Shared VPC"] or ""
        apis = res["Google Cloud APIs"]
        if apis is None:
            notes.append(f"Could not read the enabled APIs of {p}; deploy.sh checks them again before Terraform.")
        missing_apis = [a for a in RMM_APIS if apis is not None and a not in apis]
        if missing_apis:
            if not offer_apis(p, missing_apis, None if have is None else "serviceusage.services.enable" in have,
                              "The deployment (Terraform) and the RMM need them.",
                              "Choose another project, or enable the APIs and run 'bash deploy.sh' again."):
                continue
            if "compute.googleapis.com" in missing_apis:
                ui.info(f"Checking whether {p} uses a Shared VPC ...")
                host = gc(["compute", "shared-vpc", "get-host-project", p], fmt="value(name)") or ""

        S["project"] = p
        S["host"] = host
        S["notes"] = notes
        return


def step_subnet():
    ui.step = "2/6 Network"
    p, host = S["project"], S.get("host")
    ui.info("Reading the subnets you can use" + (f" (including Shared VPC host {host})" if host else "") + " ...")
    subs = gc(["compute", "networks", "subnets", "list-usable"], project=p) or []
    if host:
        subs += gc(["compute", "networks", "subnets", "list-usable", "--service-project", p], project=host) or []
    seen, rows = set(), []
    for s in subs:
        m = SUBNET_RE.search(s.get("subnetwork", ""))
        if not m or s["subnetwork"] in seen or s.get("purpose", "PRIVATE") != "PRIVATE" \
                or s.get("stackType") == "IPV6_ONLY":
            continue
        seen.add(s["subnetwork"])
        nproj, region, sname = m.groups()
        shared = nproj != p
        if shared and list_allows(S.get("shared_policy", {}), f"projects/{nproj}/regions/{region}/subnetworks/{sname}") is False:
            continue
        rows.append(dict(url=s["subnetwork"], network=s["network"], net_project=nproj, region=region,
                         name=sname, net=NETWORK_RE.search(s["network"]).group(2), cidr=s.get("ipCidrRange", ""),
                         shared=shared))
    if not rows:
        ui.msg(f"There is no subnet you can use in {p}" + (f" or in its Shared VPC host {host}" if host else "")
               + ".\n\nCreate a VPC network/subnet, or ask your network team for access to a Shared VPC subnet "
                 "(role Compute Network User), then run the wizard again.")
        return BACK
    rows.sort(key=lambda r: (r["shared"], r["net"], r["region"], r["name"]))
    lst = rows
    if len(rows) > 30:
        q = ui.input(f"{len(rows)} subnets are available.\n\nType part of a network, subnet or region name "
                     f"(for example southamerica) or leave empty to list all.", "")
        if q == BACK:
            return BACK
        lst = [r for r in rows if q.lower() in (r["net"] + r["name"] + r["region"]).lower()] or rows
    wn = max(len(f"{r['net']} / {r['name']}") for r in lst)
    wr = max(len(r["region"]) for r in lst)
    items = [(str(i), f"{(r['net'] + ' / ' + r['name']):<{wn}}  {r['region']:<{wr}}  {r['cidr']:<16}"
                      + (f"Shared VPC ({r['net_project']})" if r["shared"] else "this project"))
             for i, r in enumerate(lst)]
    prev = next((str(i) for i, r in enumerate(lst) if r["url"] == S.get("subnet", {}).get("url")), None)
    if prev is None:
        prev = next((str(i) for i, r in enumerate(lst) if r["region"] == "us-central1" and not r["shared"]), "0")
    r = ui.menu("Choose the subnet for the RMM (network / subnet, region, IP range, owner).\n"
                "The RMM must reach the source servers and the targets, usually the subnet used for migrations.",
                items, prev)
    if r == BACK:
        return BACK
    S["subnet"] = lst[int(r)]
    sub = S["subnet"]
    locs = S.get("locations") or []
    if locs and not any(sub["region"] in l or "global" in l for l in locs):
        if not ui.yesno(f"Your organization restricts resource locations (gcp.resourceLocations):\n  "
                        f"{', '.join(locs)}\n\nRegion {sub['region']} may not be allowed. Continue anyway?",
                        yes="Continue", no="Back"):
            return BACK


def step_vm():
    ui.step = "3/6 VM"
    p, region = S["project"], S["subnet"]["region"]
    sub = 0
    while True:
        if sub == 0:
            n = ui.input("Name of the RMM VM (also the prefix of the other resources).\n"
                         "4-26 characters: lowercase letters, digits and '-'.", S.get("name", "rackware-rmm"))
            if n == BACK:
                return BACK
            if not NAME_RE.match(n):
                ui.msg(f"'{n}' is not a valid name: use 4-26 lowercase letters, digits or '-', starting with a letter.")
                continue
            ui.info(f"Checking that the name '{n}' is not already used in {p} ...")
            if gc(["secrets", "describe", f"{n}-admin-password"], project=p, fmt="value(name)"):
                ui.msg(f"Project {p} already has an RMM deployment named '{n}' (secret {n}-admin-password).\n\n"
                       f"Choose another name, or remove the old one first (bash deploy.sh destroy in its folder).")
                continue
            S["name"] = n
            sub = 1
        elif sub == 1:
            u = ui.menu("What is this POC for?", USE_CASES, S.get("use_case", "migration"))
            if u == BACK:
                sub = 0; continue
            S["use_case"] = u
            if u == "migration":
                S["dr_disk_gb"] = 0
            sub = 2 if u == "dr" else 3
        elif sub == 2:
            g = ui.input("Disaster Recovery keeps an image of every source server on the RMM, in a ZFS pool on\n"
                         "an extra disk. RackWare sizes that disk at the total USED space of the source servers.\n\n"
                         "Total used space of all the POC source servers, in GB (add up the used space of\n"
                         "their file systems, not the disk sizes; 10 to 65536):",
                         str(S.get("dr_disk_gb") or ""))
            if g == BACK:
                sub = 1; continue
            g = g.strip().upper().removesuffix("GB").strip()
            if not g.isdigit() or not 10 <= int(g) <= 65536:
                ui.msg(f"'{g}' is not a number of GB between 10 and 65536. Example: 500")
                continue
            S["dr_disk_gb"] = int(g)
            sub = 3
        elif sub == 3:
            m = ui.menu("Size of the RMM VM:", SIZES, S.get("machine_type", "e2-standard-4"))
            if m == BACK:
                sub = 2 if S.get("use_case") == "dr" else 1; continue
            S["machine_type"] = m
            sub = 4
        elif sub == 4:
            d = ui.menu("Size of the boot disk (logs, ISO files, RMM database):", DISKS, str(S.get("disk_size_gb", 200)))
            if d == BACK:
                sub = 3; continue
            S["disk_size_gb"] = int(d)
            sub = 5
        else:
            ui.info(f"Finding the zones of {region} that offer {S['machine_type']} ...")
            zones = zones_offering(p, region, S["machine_type"])
            if not zones:
                ui.msg(f"{S['machine_type']} is not offered in {region}. Choose another size, or go back and "
                       f"choose a subnet in another region.")
                sub = 3; continue
            z = ui.menu(f"Zone for the RMM VM (region {region}):", [(z, z) for z in zones],
                        S.get("zone") if S.get("zone") in zones else zones[0])
            if z == BACK:
                sub = 4; continue
            ui.info(f"Checking that no VM named {S['name']} exists in {z} ...")
            if gc(["compute", "instances", "describe", S["name"], f"--zone={z}"], project=p, fmt="value(name)"):
                ui.msg(f"A VM named {S['name']} already exists in {z}. Go back and choose another name.")
                sub = 0; continue
            if S.get("use_case") == "dr" and gc(["compute", "disks", "describe", f"{S['name']}-zfs", f"--zone={z}"],
                                                project=p, fmt="value(name)"):
                ui.msg(f"A disk named {S['name']}-zfs already exists in {z}. Go back and choose another name.")
                sub = 0; continue
            S["zone"] = z
            return


def nat_covers(routers, network, subnet_url):
    for r in routers or []:
        if r.get("network", "").split("/")[-1] != network.split("/")[-1]:
            continue
        for nat in r.get("nats", []):
            rng = nat.get("sourceSubnetworkIpRangesToNat", "")
            if rng.startswith("ALL_SUBNETWORKS"):
                return True
            if any(s.get("name", "").endswith(subnet_url.split("/compute/v1/")[-1]) for s in nat.get("subnetworks", [])):
                return True
    return False


def step_access():
    ui.step = "4/6 Access"
    p, sub = S["project"], S["subnet"]
    future_vm = f"projects/{p}/zones/{S['zone']}/instances/{S['name']}"
    ext_ok = list_allows(S.get("ext_ip_policy", {}), future_vm) is not False
    items = []
    if ext_ok:
        items.append(("public", "Public IP - on the next screen you choose who may open the web console (simplest)"))
    items.append(("private", "No public IP - reach the RMM through an IAP tunnel, VPN or Interconnect"))
    text = "How will you reach the RMM web console?"
    if not ext_ok:
        text += "\n\n(Public IPs are blocked by your organization policy compute.vmExternalIpAccess.)"
    sub_step = 0
    while True:
        if sub_step == 0:
            a = ui.menu(text, items, S.get("access", items[0][0]))
            if a == BACK:
                return BACK
            S["access"] = a
            sub_step = 1
        elif sub_step == 1 and S["access"] == "public":
            w = ui.menu("Who may open the RMM web console (https://<public IP>/)?", WEB_ACCESS,
                        S.get("web_access", "ips"))
            if w == BACK:
                sub_step = 0; continue
            if w == "internet" and not ui.yesno(
                    "The RackWare login page will be reachable from the whole Internet (TCP 443 only).\n"
                    "Anyone who finds the address can try to log in; only the admin password protects it.\n"
                    "SSH stays closed to the Internet (Google IAP only).\n\n"
                    "Fine for a short POC. Delete the RMM (bash deploy.sh destroy) when the POC ends.",
                    yes="Open it", no="Back", default_no=True):
                continue
            S["web_access"] = w
            S["open_web_console"] = w == "internet"
            S["create_nat"] = False
            S["egress"] = "public IP"
            if w == "ips":
                sub_step = 2; continue
            S["admin_cidrs"] = []
            return
        elif sub_step == 2:
            v = ui.input("Public IP address(es) allowed to open the web console and SSH, comma separated.\n"
                         "Find yours at https://ifconfig.me on your PC. Ranges like 203.0.113.0/24 are fine.",
                         ",".join(S.get("admin_cidrs", [])))
            if v == BACK:
                sub_step = 1; continue
            try:
                cidrs = [str(ipaddress.IPv4Network(x.strip() if "/" in x else x.strip() + "/32", strict=False))
                         for x in v.split(",") if x.strip()]
            except ValueError as e:
                ui.msg(f"Not a valid IPv4 address or range: {e}")
                continue
            if not cidrs:
                ui.msg("Enter at least one IP address (from https://ifconfig.me), or go Back and choose "
                       "another option.")
                continue
            if "0.0.0.0/0" in cidrs:
                ui.msg("0.0.0.0/0 would also open SSH to the whole Internet. Go Back and choose "
                       "'Anyone on the Internet' instead: it opens the web console only.")
                continue
            S["admin_cidrs"] = cidrs
            return
        else:
            S["admin_cidrs"] = []
            S["open_web_console"], S["web_access"] = False, "private"
            ui.info(f"Checking Internet access (Cloud NAT) for {sub['name']} in {sub['region']} ...")
            routers = gc(["compute", "routers", "list", f"--filter=region:{sub['region']}"], project=sub["net_project"])
            if routers is not None and nat_covers(routers, sub["network"], sub["url"]):
                S["create_nat"], S["egress"] = False, "existing Cloud NAT"
                ui.info(f"Found a Cloud NAT for {sub['name']}: the RMM can reach the Internet for the install.")
                return
            ui.info(f"No Cloud NAT found. Checking whether you can create one in {sub['net_project']} ...")
            can = (test_perms(sub["net_project"], ["compute.routers.create"]) or set())
            opts = []
            if "compute.routers.create" in can:
                opts.append(("create", f"Create a Cloud NAT for this subnet in {sub['net_project']} (recommended)"))
            opts.append(("other", "My network already reaches the Internet another way (proxy, firewall appliance)"))
            t = ("Without a public IP the RMM still needs outbound Internet access during the install\n"
                 "(RackWare download, Linux updates).\n\n")
            t += ("No Cloud NAT was found for this subnet." if routers is not None
                  else f"Could not check the Cloud NAT of {sub['net_project']} (no permission).")
            if "compute.routers.create" not in can:
                t += f"\nYou cannot create one in {sub['net_project']}; the request is saved for your network team."
            c = ui.menu(t, opts, "create" if opts[0][0] == "create" else "other")
            if c == BACK:
                sub_step = 0; continue
            S["create_nat"] = c == "create"
            S["egress"] = "new Cloud NAT" if S["create_nat"] else "customer network (no Cloud NAT)"
            S.setdefault("requests_nat", None)
            S["requests_nat"] = None if S["create_nat"] or "compute.routers.create" in can else (
                f"Outbound Internet access (for example Cloud NAT) for subnet {sub['name']} "
                f"({sub['region']}) of network {sub['net']}")
            return


def step_firewall():
    ui.step = "5/6 Firewall"
    p, sub = S["project"], S["subnet"]
    tag = f"{S['name']}-{uid(p)}"
    rules = [(f"{tag}-iap", IAP_RANGE, "tcp:22,443", "SSH and web console through Google IAP, no Internet exposure")]
    if S.get("admin_cidrs"):
        rules.append((f"{tag}-admin", ", ".join(S["admin_cidrs"]), "tcp:22,443",
                      "web console and SSH from your IP addresses"))
    if S.get("open_web_console"):
        rules.append((f"{tag}-web", "0.0.0.0/0", "tcp:443", "web console from the whole Internet"))
    desc = "\n".join(f"  {n}\n      allow {ports} from {src} to VMs with network tag '{tag}'\n      ({why})"
                     for n, src, ports, why in rules)
    ui.info(f"Checking whether you can create firewall rules in {sub['net_project']} ...")
    can = test_perms(sub["net_project"], ["compute.firewalls.create"])
    where = f"network {sub['net']} in project {sub['net_project']}"
    if can is not None and "compute.firewalls.create" not in can:
        ui.msg(f"The RMM needs these firewall rules in {where}:\n\n{desc}\n\n"
               f"You cannot create firewall rules there, so they are saved in network-team-requests.txt for "
               f"your network team. The install still runs; you reach the RMM once the rules exist.")
        S["create_firewall"] = False
    else:
        c = ui.menu(f"The RMM needs these firewall rules in {where}:\n\n{desc}", [
            ("create", "Create these rules (recommended)"),
            ("skip", "Do not create them - my network team manages the firewall")], "create" if S.get("create_firewall", True) else "skip")
        if c == BACK:
            return BACK
        S["create_firewall"] = c == "create"
    S["fw_rules_text"] = None if S["create_firewall"] else desc
    S["tag"] = tag


AP_PERMS = ["iam.roles.create", "resourcemanager.projects.setIamPolicy"]


def step_autoprov():
    ui.step = "6/6 Auto-provisioning"
    p, host = S["project"], S.get("host")
    text = ("RackWare can create the target VMs for you (auto-provisioning). For that the wizard\n"
            "creates a service account with only the permissions RackWare needs and puts its key\n"
            "on the RMM.")
    if S.get("keys_blocked"):
        text += ("\n\nWARNING: your organization blocks service-account keys (iam.disableServiceAccountKeyCreation)."
                 "\nThe account is created, but its key cannot be until your admin allows it on this project.")
    while True:
        c = ui.menu(text, [("this", f"Yes - target VMs will be created in {p}  (recommended)"),
                           ("choose", "Yes - let me choose the target projects"),
                           ("no", "No - I will configure the GCP credentials in RackWare myself")],
                    S.get("ap_mode", "this"))
        if c == BACK:
            return BACK
        S["ap_mode"] = c
        if c == "no":
            S["ap_projects"], S["network_user"] = [], None
            return
        if c == "this":
            targets = [p]
        else:
            allp = projects()
            pre = set(S.get("ap_projects") or [p])
            cand = allp
            if len(allp) > 40:
                q = ui.input(f"Type part of the project ID, name or folder to narrow the list of {len(allp)} "
                             f"projects (empty = all):", "")
                if q == BACK:
                    continue
                cand = [x for x in allp if q.lower() in (x["projectId"] + x.get("name", "") + x["where"]).lower()
                        or x["projectId"] in pre] or allp
            w = max(len(x["projectId"]) for x in cand)
            targets = ui.checklist("Projects where RackWare may create target VMs and disks:",
                                   [(x["projectId"], f"{x['projectId']:<{w}}  {x.get('name', '')[:28]:<28} {x['where'][:28]}",
                                     x["projectId"] in pre) for x in cand])
            if targets == BACK:
                continue
            if not targets:
                ui.msg("Select at least one project, or choose 'No'.")
                continue
            others = [t for t in targets if t != p]       # the RMM project was checked in step 1
            tasks = {t: (lambda t=t: test_perms(t, AP_PERMS + ["serviceusage.services.enable"])) for t in targets}
            tasks.update({f"APIs of {t}": (lambda t=t: enabled_apis(t)) for t in others})
            res = ui.checks("Checking your permissions and the APIs of the selected projects:", tasks)
            bad = [t for t in targets if res[t] is not None and set(AP_PERMS) - res[t]]
            if bad:
                ui.msg("You cannot grant roles in these projects (Owner or Role Administrator + Project IAM Admin "
                       "needed), so they were removed:\n\n  " + "\n  ".join(bad))
                targets = [t for t in targets if t not in bad]
                if not targets:
                    continue
            dropped = []
            for t in [t for t in others if t in targets]:
                have = res[f"APIs of {t}"]
                missing = [a for a in TARGET_APIS if have is not None and a not in have]
                if missing and not offer_apis(
                        t, missing, None if res[t] is None else "serviceusage.services.enable" in res[t],
                        "RackWare creates the target VMs there, and the deployment grants its role there.",
                        f"{t} is removed from the target projects for now."):
                    dropped.append(t)
            targets = [t for t in targets if t not in dropped]
            if not targets:
                continue
        S["ap_projects"] = targets
        # Targets on Shared VPC subnets need Compute Network User on the host project.
        hosts = {S["subnet"]["net_project"]} - {p} if S["subnet"]["shared"] else set()
        if host:
            hosts.add(host)
        S["network_user"], S["network_user_request"] = None, None
        if hosts:
            ui.info("Checking that you can let RackWare use the Shared VPC of " + ", ".join(sorted(hosts)) + " ...")
        for h in sorted(hosts):
            have = test_perms(h, ["resourcemanager.projects.setIamPolicy"])
            if have and "resourcemanager.projects.setIamPolicy" in have:
                S["network_user"] = h
            else:
                S["network_user_request"] = h
        return


def summary_text():
    sub = S["subnet"]
    L = []
    L.append(f"Project            : {S['project']}" + (f"   (Shared VPC service project of {S['host']})" if S.get("host") else ""))
    L.append(f"RMM VM             : {S['name']}  {S['machine_type']}  {S['disk_size_gb']} GB  zone {S['zone']}")
    if S.get("use_case") == "dr":
        L.append(f"Use case           : Disaster Recovery - extra {S['dr_disk_gb']} GB disk {S['name']}-zfs for the "
                 f"ZFS image pool")
    else:
        L.append("Use case           : Migration (no extra disk)")
    L.append(f"Subnet             : {sub['net']} / {sub['name']}  {sub['cidr']}  "
             + (f"(Shared VPC, host {sub['net_project']})" if sub["shared"] else "(this project)"))
    if S["access"] == "public":
        if S.get("open_web_console"):
            L.append("Access             : public IP; web console (443) open to the WHOLE INTERNET; SSH through IAP")
        else:
            L.append(f"Access             : public IP; web console/SSH open for "
                     + (", ".join(S["admin_cidrs"]) if S["admin_cidrs"] else "nobody (IAP tunnel only)"))
    else:
        L.append("Access             : no public IP (IAP tunnel, VPN or Interconnect)")
    L.append(f"Internet (install) : {S['egress']}")
    L.append(f"RackWare software  : {installer_name(S['installer_url'])}")
    L.append(f"Firewall rules     : " + ("created in " + sub["net_project"] if S["create_firewall"] else "NOT created (network team)"))
    if S["ap_projects"]:
        L.append(f"Auto-provisioning  : service account {S['name']}-ap, custom role in " + ", ".join(S["ap_projects"]))
        if S.get("network_user"):
            L.append(f"                     + Compute Network User on Shared VPC host {S['network_user']}")
    else:
        L.append("Auto-provisioning  : no")
    L.append("")
    L.append("Created in your project: the VM, its service account, 2 secrets (admin password,")
    L.append("auto-provisioning key)" + (", a static IP" if S["access"] == "public" else "")
             + (", the DR disk" if S.get("use_case") == "dr" else "") + ", and the items above.")
    L.append("Everything is removed with: bash deploy.sh destroy")
    for n in S.get("notes", []):
        L.append(f"\nNote: {n}")
    req = requests_text()
    if req:
        L.append("\nACTION FOR YOUR NETWORK/CLOUD TEAM (saved in network-team-requests.txt):\n" + req)
    return "\n".join(L)


def requests_text():
    out = []
    if S.get("fw_rules_text"):
        out.append(f"Firewall rules in network {S['subnet']['net']} (project {S['subnet']['net_project']}):\n"
                   + S["fw_rules_text"])
    if S.get("requests_nat"):
        out.append(S["requests_nat"])
    if S.get("network_user_request"):
        h = S["network_user_request"]
        out.append(f"Allow RackWare to place target VMs on the Shared VPC of {h}:\n"
                   f"  gcloud projects add-iam-policy-binding {h} \\\n"
                   f"    --member=serviceAccount:{S['name']}-ap@{S['project']}.iam.gserviceaccount.com \\\n"
                   f"    --role=roles/compute.networkUser")
    return "\n\n".join(f"- {x}" for x in out)


def step_summary():
    ui.step = "Summary"
    with tempfile.NamedTemporaryFile("w", suffix=".txt", delete=False) as f:
        f.write(summary_text() + "\n")
    try:
        ui.textbox(f.name)
    finally:
        os.unlink(f.name)
    if not ui.yesno("Create the RMM with these settings?" if not PLAN_ONLY else
                    "Run 'terraform plan' with these settings? (nothing is created)",
                    yes="Plan" if PLAN_ONLY else "Deploy", no="Back"):
        return BACK


def hcl(v):
    if isinstance(v, bool):
        return "true" if v else "false"
    if isinstance(v, (int, float)):
        return str(v)
    if isinstance(v, list):
        return "[" + ", ".join(hcl(x) for x in v) + "]"
    return json.dumps(v).replace("${", "$${").replace("%{", "%%{")   # no HCL template sequences


def write_outputs():
    sub = S["subnet"]
    vals = [
        ("project_id", S["project"]), ("region", sub["region"]), ("zone", S["zone"]), ("name", S["name"]),
        ("machine_type", S["machine_type"]), ("disk_size_gb", S["disk_size_gb"]),
        ("use_case", S.get("use_case", "migration")), ("dr_disk_gb", S.get("dr_disk_gb", 0)),
        ("network", sub["network"]), ("subnetwork", sub["url"]),
        ("network_project", sub["net_project"] if sub["shared"] else ""),
        ("public_ip", S["access"] == "public"), ("admin_cidrs", S.get("admin_cidrs", [])),
        ("open_web_console", bool(S.get("open_web_console")) and S["access"] == "public"),
        ("create_firewall", S["create_firewall"]), ("create_nat", S.get("create_nat", False)),
        ("create_autoprovision_sa", bool(S["ap_projects"])), ("autoprovision_projects", S["ap_projects"]),
        ("network_user_project", S.get("network_user") or ""), ("accept_eula", True),
    ]
    packaged = tfvars_installer_url(RELEASE)
    if not packaged:
        vals.append(("installer_url", S["installer_url"]))
    # Terraform reads *.auto.tfvars after terraform.tfvars, in name order: another link than the packaged
    # one must go to a file named after release.auto.tfvars to win.
    if packaged and S["installer_url"] != packaged:
        fd = os.open(OVERRIDE, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd, "w") as f:
            f.write("# Written by the setup wizard: RackWare download link used instead of the one in "
                    "release.auto.tfvars.\n" f"installer_url = {hcl(S['installer_url'])}\n")
    elif os.path.exists(OVERRIDE):
        os.unlink(OVERRIDE)
    w = max(len(k) for k, _ in vals)
    fd = os.open(TFVARS, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    os.chmod(TFVARS, 0o600)                 # holds the RackWare download password
    with os.fdopen(fd, "w") as f:
        f.write("# Written by the setup wizard (wizard.py). Run 'bash deploy.sh' again to change it.\n"
                "# Contains the RackWare download link with its password: do not share this file.\n")
        for k, v in vals:
            f.write(f"{k:<{w}} = {hcl(v)}\n")
    req = requests_text()
    if req:
        with open(REQUESTS, "w") as f:
            f.write(f"RackWare RMM '{S['name']}' in project {S['project']} needs the following from the "
                    f"network/cloud team:\n\n{req}\n")
    elif os.path.exists(REQUESTS):
        os.unlink(REQUESTS)
    if not API_NOTES and os.path.exists(APIS_FILE):
        os.unlink(APIS_FILE)
    with open(STATE, "w") as f:
        json.dump({"project": S["project"], "summary": summary_text()}, f, indent=1)


def main():
    if not shutil.which("gcloud"):
        print("gcloud not found. Run this in Google Cloud Shell.", file=sys.stderr)
        return 1
    steps = [step_welcome, step_licenses, step_download, step_project, step_subnet, step_vm, step_access,
             step_firewall, step_autoprov, step_summary]
    def _closed(signum, frame):          # terminal closed / killed: restore the screen, remove temp files
        raise KeyboardInterrupt
    for sig in (signal.SIGHUP, signal.SIGTERM):
        signal.signal(sig, _closed)
    i = 0
    ui.start()
    try:
        while i < len(steps):
            r = steps[i]()
            if r == BACK:
                i = max(0, i - 1)
                # step_firewall/step_access depend on earlier answers; going back re-runs them
            else:
                i += 1
        ui.info("Saving your settings ...")
        write_outputs()
    except (Quit, KeyboardInterrupt) as e:
        ui.stop()
        print(f"Setup cancelled ({e or 'interrupted'}) - nothing was created.")
        if API_NOTES:
            print("\nGoogle Cloud APIs to enable first (also saved in " + APIS_FILE + "):\n\n"
                  + "\n\n".join(API_NOTES.values()))
        return 2
    finally:
        ui.stop()
    print(summary_text())
    print(f"\nSettings saved to {TFVARS}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
