# RackWare RMM 7.7 – POC deployment on Google Cloud

This package creates a RackWare Management Module (RMM) in your Google Cloud organization and installs the RackWare software on it automatically. A setup wizard shows your real projects, networks and zones, and you pick from the lists.

## What you need
- The zip from your RackWare contact. Version packages (`rackware-rmm-gcp-poc-<version>.zip`) already include the RackWare software download; with a package that does not, the wizard asks for the download link (`ftp://...rackware-v7.7.x-x86_64.sh`) from your RackWare contact.
- **Owner** on the project where the RMM will run. The wizard checks this.
- For a Shared VPC: permission to use the subnet (Compute Network User). If you can't create firewall rules or Cloud NAT in the host project, the wizard writes the request for your network team.
- For a **Disaster Recovery** POC: the total **used** space of the POC source servers, in GB (add up the used space of their file systems). The RMM gets an extra disk of that size for the source images. A migration POC needs nothing extra.
- About **20 minutes**. Most of it is the automatic install, and you can close the browser meanwhile.

## Deploy
1. Open **Google Cloud Shell** (the `>_` icon at the top of the Google Cloud console).
2. Upload the zip (Cloud Shell menu ⋮ → **Upload**), then run:
   ```bash
   cd ~ && unzip -o 'rackware-rmm-gcp-poc*.zip' -d rackware-rmm && cd rackware-rmm && bash deploy.sh
   ```
   On the first run the script installs Terraform into `.tools/` in this folder (Cloud Shell no longer includes it; downloaded from releases.hashicorp.com and checksum-verified) and the wizard's dialog boxes (whiptail).
3. Follow the wizard. Use the arrows to move and Enter to choose; Esc or **Back** returns to the previous step. In the text boxes (licenses, summary), press Tab and then Enter to continue.

| Step | You choose | The wizard checks |
|---|---|---|
| Licenses | Accept the RackWare EULA and the Microsoft ADK license | – |
| RackWare software | Nothing with a version package; otherwise paste the download link from RackWare | That the download works |
| 1. Project | Any project you can see, with its folder. A search box appears when you have many projects. | Billing, your permissions, and the org policies that would block the RMM (Shielded VM, trusted images, external IPs, service-account keys, locations) |
| 2. Network | Your project's own subnets **and** the Shared VPC subnets shared with you | Subnets restricted by policy are hidden |
| 3. VM | Name; use case **Migration** or **Disaster Recovery** (DR asks the total used space of the source servers); size (4 vCPU/16 GB by default), boot disk, and zone | Zones that offer that size; names of the VM and DR disk not already used |
| 4. Access | **Public IP** or **no public IP** (IAP tunnel, VPN, Interconnect). With a public IP, who may open the web console: **only your IP addresses** (web console and SSH), **anyone on the Internet** (port 443 only, like RackWare's Marketplace RMM; SSH stays IAP-only), or **nobody directly** (IAP tunnel) | Without a public IP: whether a Cloud NAT exists; it offers to create one |
| 5. Firewall | Create the 22/443 rules, or leave them to your network team | Whether you can create rules in the network's project (the host project for a Shared VPC) |
| 6. Auto-provisioning | Projects where RackWare may create target VMs | Your rights to grant roles in them; Compute Network User on the Shared VPC host |
| Summary | **Deploy** or go Back | – |

Then wait for `ready`. Each install step shows an estimated percentage and what the VM is doing now (for example the installer download in GB), refreshed every 15 seconds. At the end the script shows the web console address, the `admin` password and the **license request file**.

`bash deploy.sh plan` runs the same wizard and only shows what would be created.

## After the install
| Task | How |
|---|---|
| Show address, password, license file again | `bash deploy.sh info` |
| Follow the install | `bash deploy.sh status` |
| SSH to the RMM | `bash deploy.sh ssh` |
| Get a license | Email the `rwlicense_preinstall_*` file to licensing@rackwareinc.com, saying whether it is a migration or a Disaster Recovery POC |
| Apply the license | `bash deploy.sh ssh`, copy the license file to `/etc/rackware/`, then `sudo -i rwadm restart all` |
| Let RMM create target VMs (auto-provisioning) | Nothing to do: within 2 minutes after the license is applied, the RMM adds the RackWare cloud user by itself (`rw clouduser add ... -p gcp`), named **GCP**, or **GCP-&lt;project&gt;** with several target projects. `bash deploy.sh info` shows it. |
| Web console without public IP | `gcloud compute start-iap-tunnel <vm> 443 --local-host-port=localhost:8443 --zone=<zone> --project=<project>`, then open https://localhost:8443 (`bash deploy.sh info` prints the exact command) |
| Delete everything | `bash deploy.sh destroy` |

## What gets created
| Resource | Where | Details |
|---|---|---|
| VM `<name>` | RMM project | Rocky Linux 8, Secure Boot off, on the subnet you chose |
| Disk `<name>-zfs` | RMM project | Only for Disaster Recovery: empty disk, sized at the total used space of the source servers, attached to the VM. During the install the RackWare installer adds it to its ZFS pool `rwzpool` (`/srv/images`), where the source images are kept. Check with `sudo -i rw pool show`. |
| Static public IP `<name>-ip` | RMM project | Only with "Public IP" |
| Firewall rules `<name>-<id>-iap` / `-admin` / `-web` | Network's project (host for a Shared VPC) | tcp 22/443 from Google IAP (`35.235.240.0/20`) and from your IPs; with "anyone on the Internet", `-web` allows tcp 443 only from `0.0.0.0/0` |
| Cloud NAT `<name>-<id>-nat` + router | Network's project | Only if you asked for it (no public IP, no existing NAT) |
| Service account `<name>-vm` | RMM project | Identity of the VM; can only read its two secrets and write logs |
| Secrets | RMM project | `<name>-admin-password`, `<name>-autoprovision-key` |
| Service account `<name>-ap` | RMM project | Auto-provisioning: custom role *RackWare Autoprovision* (the permissions from RackWare's GCP guide) and *Service Account User* in each target project, plus *Compute Network User* on the Shared VPC host. Its key is copied to the RMM, which adds it as a RackWare cloud user after licensing. |
| APIs enabled (never disabled) | RMM project; target projects | RMM project: Service Usage, Cloud Resource Manager, Compute Engine, IAM, Secret Manager, IAP. Target projects: Compute Engine, IAM, Cloud Resource Manager. The wizard and `deploy.sh` enable the missing ones when you are allowed to (Owner, Editor or Service Usage Admin); otherwise they print the `gcloud services enable` command and save it in `enable-apis.txt`. |

If something had to be left to your network team, it is listed in `network-team-requests.txt`.

## Without the wizard (automation)
Copy `terraform.tfvars.example` to `terraform.tfvars`, edit it, and run `bash deploy.sh apply`.

## Troubleshooting
- **"Your Google Cloud sign-in has expired".** Your organization limits how long a sign-in lasts. Run `gcloud auth login --update-adc` (or close and reopen Cloud Shell), then run the script again.
- **The wizard says you are missing permissions.** Ask for the Owner role on the project. You can also continue anyway, but Terraform will fail on those steps.
- **"The download link could not be checked".** Copy the whole link again from RackWare's email; if the password was refused or the file is not found, ask your RackWare contact for a current link. A timeout can also mean Cloud Shell blocks FTP: choose *Use it* — the RMM VM downloads the file itself.
- **"... API has not been used in project ... or it is disabled" / "Required APIs are not enabled".** An API is switched off and your account cannot enable it. Someone with Owner, Editor or Service Usage Admin on that project runs the `gcloud services enable ...` command shown (also in `enable-apis.txt`); wait 2 minutes, then run `bash deploy.sh` again.
- **"Could not create a key".** Your organization blocks service-account keys (`iam.disableServiceAccountKeyCreation`). Ask your admin for an exception on this project and run `bash deploy.sh` again; nothing else is affected.
- **No progress for 15 minutes with no public IP.** The VM can't reach the Internet. Check the Cloud NAT, proxy or firewall appliance.
- **No cloud user 5 minutes after licensing.** Run `bash deploy.sh ssh`, then `sudo grep clouduser /var/log/rackware-gcp-bootstrap.log` for the reason. Add it yourself in the web console: **Configuration → Clouduser → Add**, Provider **Google**, GCP Service File **File path on RMM** = `/root/rackware-gcp-autoprovision.json`, Project ID = the target project.
- **"The installer did not accept ... for the ZFS pool" (DR).** The DR disk was not added to the RackWare pool. Run `bash deploy.sh ssh` and send `/root/rackware-install/install-rmm77-*.log` to your RackWare contact. To retry, run `bash deploy.sh destroy`, then `bash deploy.sh` again.
- **The DR images pool is full.** RackWare warns below 15 % free and stops image syncs below 5 %. Add another empty disk to the VM, then run `sudo -i rwadm zfs configure` on the RMM to add it to the pool (a pool can grow, not shrink).
- **Install error.** Run `bash deploy.sh ssh`, then `sudo tail -50 /var/log/rackware-gcp-bootstrap.log` and look in `/root/rackware-install/install-rmm77-*.log`.
- **The web console does not open.** Check that the IP you entered is the one https://ifconfig.me shows, and that the firewall rules exist (see `network-team-requests.txt`). If you chose "nobody directly", use the IAP tunnel command from `bash deploy.sh info`. Don't switch on "Allow HTTP/HTTPS traffic" on the VM: in the default network that opens ports 80 and 443 to everyone through `default-allow-http(s)`. To open the console to the Internet, run `bash deploy.sh` again with that choice, which opens port 443 only.
- **No dialog boxes, or the screen looks broken.** whiptail could not be installed or the window is too small; the numbered text menus work the same way. Force them with `RW_PLAIN=1 bash deploy.sh`.
- **"Could not download Terraform".** The shell cannot reach releases.hashicorp.com. Use Cloud Shell, or install Terraform yourself.
- **Keep this folder.** It holds the Terraform state used by `info` and `destroy`. Re-running `bash deploy.sh` here re-applies the same settings; to start over, run `destroy` first.
