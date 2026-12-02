# Maintaining the GCP POC package

Not part of the customer zip (see `.gitattributes`).

## Branches
| Branch | What it is | Zip (GitHub Release) |
|---|---|---|
| `main` | Wizard, Terraform and scripts. No download link: the wizard asks for one. | Tag `vX.Y.Z` → release `vX.Y.Z`, `rackware-rmm-gcp-poc.zip` |
| `7.7.6.5`, … (one per RackWare version) | `main` + `release.auto.tfvars` with that version's download link. The wizard does not ask for it. | Every push → release `rmm-<version>`, `rackware-rmm-gcp-poc-<version>.zip` |

The zip is built with `git archive`, so it contains exactly the committed files of the branch, nothing that points back to this repository. The workflow checks that the link's file name matches the branch name.

## Give a customer a package
Download `rackware-rmm-gcp-poc-<version>.zip` from the release `rmm-<version>` and send it with the Quick Start guide:
```bash
gh release download rmm-7.7.6.5 -R rodolfo-rackware/rackware-poc-gcp
```
Or let the customer download it in Cloud Shell (no upload, no sign-in; replace the version in 3 places):
```bash
cd ~ && curl -fLO https://github.com/rodolfo-rackware/rackware-poc-gcp/releases/download/rmm-7.7.6.5/rackware-rmm-gcp-poc-7.7.6.5.zip && unzip -o rackware-rmm-gcp-poc-7.7.6.5.zip -d rackware-rmm && cd rackware-rmm && bash deploy.sh
```

## New RackWare version
```bash
bash tools/new-version.sh 'ftp://<user>:<password>@ftp.rackwareinc.com/my_releases/rackware-v7.7.7.0-x86_64.sh'
```
It creates the branch from `main`, writes the link, and pushes. Run it again with a new link to update an existing version branch.

## Fix in the wizard or scripts
Commit to `main`, push, then bring the fix to every version branch, which rebuilds their zips:
```bash
bash tools/sync-versions.sh
```
Never edit code on a version branch; only `release.auto.tfvars` differs from `main`.
