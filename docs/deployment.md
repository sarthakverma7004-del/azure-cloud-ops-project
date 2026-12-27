# First-time deployment

This takes you from an empty Azure subscription to the API running on a VM,
with CI/CD, monitoring and recovery active. It takes about 45 minutes. Run
the commands on your Ubuntu development machine.

> **Cost:** step 4 creates billable resources, about US$45 a month while the
> VM runs (see [cost and cleanup](cost-and-cleanup.md)). Nothing before step 4
> costs anything.

## 1. Install the tools

```bash
# Azure CLI (Microsoft's official install script for Ubuntu)
curl -sL https://aka.ms/InstallAzureCLIDeb | sudo bash

# Terraform from HashiCorp's apt repository
wget -O- https://apt.releases.hashicorp.com/gpg | sudo gpg --dearmor -o /usr/share/keyrings/hashicorp-archive-keyring.gpg
echo "deb [signed-by=/usr/share/keyrings/hashicorp-archive-keyring.gpg] https://apt.releases.hashicorp.com $(lsb_release -cs) main" \
  | sudo tee /etc/apt/sources.list.d/hashicorp.list
sudo apt update && sudo apt install -y terraform

# An SSH key for the VM (skip if you already have ~/.ssh/id_ed25519)
ssh-keygen -t ed25519 -C "acop-vm"

az version && terraform version
```

If HashiCorp's repository has no packages for your Ubuntu release yet,
replace `$(lsb_release -cs)` with `noble`.

## 2. Sign in to Azure

```bash
az login
az account show --query "{name:name, id:id}" -o table
```

If you have several subscriptions, pick one with `az account set --subscription <id>`.

## 3. Configure Terraform

```bash
cd infra/terraform
cp terraform.tfvars.example terraform.tfvars
curl -s https://ifconfig.me; echo      # your public IP
cat ~/.ssh/id_ed25519.pub              # your public key
```

Edit `terraform.tfvars`:

| Variable | Value |
|---|---|
| `subscription_id` | The `id` from step 2 |
| `admin_ssh_public_key` | The whole line from `id_ed25519.pub` |
| `admin_source_cidr` | Your IP followed by `/32`, e.g. `203.0.113.7/32` |
| `alert_email` | Where Azure alert and budget emails go |
| `monthly_budget_amount` | e.g. `4000` (in your billing currency; INR for Indian accounts) |
| `budget_start_date` | The first day of the current month, e.g. `2027-01-01T00:00:00Z` |

`terraform.tfvars` is git-ignored. It holds no passwords, but keep it out of the repo anyway.

## 4. Create the infrastructure

```bash
terraform init
git add .terraform.lock.hcl   # pins provider checksums; commit it
terraform plan -out tfplan
```

Read the plan. It should say **26 to add, 0 to change, 0 to destroy**: the
resource group, network, NSG and its 5 rules, public IP, NIC, VM, container
registry, the GitHub identity and its 4 role assignments, 3 Azure Monitor
alerts, an action group and a budget. Then:

```bash
terraform apply tfplan        # about 5 minutes
terraform output
```

Wait for first-boot setup (Docker install) to finish:

```bash
ssh azureuser@$(terraform output -raw vm_public_ip) 'cloud-init status --wait; sudo docker version --format "{{.Server.Version}}"'
```

If `apply` fails with `MissingSubscriptionRegistration`, register the
provider it names (e.g. `az provider register --namespace Microsoft.ContainerRegistry`)
and run `terraform apply` again.

## 5. Connect GitHub Actions

Create the protected environment: on GitHub, open **Settings → Environments →
New environment**, name it `production`, tick **Required reviewers** and add
yourself. Azure only trusts deploy jobs that run in this environment, so every
deployment waits for your approval.

Set the repository variables from the Terraform outputs (none of them are secret):

```bash
terraform output -json github_actions_variables \
  | python3 -c 'import json,sys; [print(k, v) for k, v in json.load(sys.stdin).items()]' \
  | while read -r name value; do gh variable set "$name" --body "$value"; done
gh variable list
```

You should see six variables: `AZURE_CLIENT_ID`, `AZURE_TENANT_ID`,
`AZURE_SUBSCRIPTION_ID`, `AZURE_RESOURCE_GROUP`, `AZURE_VM_NAME` and `ACR_NAME`.
No passwords or client secrets go into GitHub: login uses OpenID Connect.

## 6. First deployment

Merge your branch into `main` (or run **Actions → Deploy → Run workflow**).
The Deploy workflow runs all of CI, then waits. Open the run and click
**Review deployments → Approve**. It then:

1. logs in to Azure with OIDC,
2. builds and pushes `acop-api:<commit-sha>` to ACR,
3. installs the ops bundle on the VM (monitoring stack, watchdog, secrets),
4. starts the container and checks `/health`, rolling back if it fails.

## 7. Check that it works

From your machine (your IP is allowed through the NSG):

```bash
curl http://<vm-ip>:8000/health
curl http://<vm-ip>:8000/system-info
```

Open the admin UIs through the SSH tunnel (keep this terminal open):

```bash
$(terraform output -raw admin_tunnel_command)
```

- Grafana: <http://localhost:3000>. The user is `admin`; get the password with
  `ssh azureuser@<vm-ip> sudo cat /etc/acop/secrets/grafana_admin_password`.
  The **Azure Cloud Ops → Overview** dashboard should show live data.
- Prometheus targets: <http://localhost:9090/targets>. `api`, `node`,
  `cadvisor`, `prometheus` and `alertmanager` should all be **UP**.
- Alertmanager: <http://localhost:9093>.

## 8. Optional: email for Prometheus alerts

Azure Monitor already emails you about the VM. To also get the in-VM alerts
(API down, errors, disk, deploy and watchdog) by email, use any SMTP account.
For Gmail, create an [app password](https://myaccount.google.com/apppasswords)
(it needs 2-step verification), then on the VM:

```bash
sudo tee /etc/acop/alerting.env >/dev/null <<'EOF'
ALERT_EMAIL_TO=you@gmail.com
SMTP_SMARTHOST=smtp.gmail.com:587
SMTP_FROM=you@gmail.com
SMTP_USERNAME=you@gmail.com
EOF
sudo sh -c 'read -rs -p "SMTP app password: " p; echo; printf %s "$p" > /etc/acop/secrets/smtp_password'
sudo /opt/acop/bin/install.sh /opt/acop
```

The password goes straight into a root-only file on the VM. Never paste it
into chat, Git or GitHub.

## When your IP address changes

Hostel, campus and home connections often change public IP. When SSH or the
API stops answering from your machine, check `curl -s https://ifconfig.me`,
update `admin_source_cidr` in `terraform.tfvars`, and run `terraform apply`.
Only the NSG rules change.

## Optional: remote Terraform state

State is local (`terraform.tfstate`, git-ignored). It holds no passwords, but
it is the only record of what Terraform created, so back it up. To share it or
run Terraform from CI, move it to an Azure Storage backend: create a storage
account, add a `backend "azurerm" {}` block in `versions.tf`, and run
`terraform init -migrate-state`.
