# Cost and cleanup

## What it costs

Approximate pay-as-you-go prices in Central India, in USD, checked in
December 2026. Prices change, so check the
[Azure pricing calculator](https://azure.microsoft.com/pricing/calculator/)
before you deploy.

| Resource | Size | Approx. cost | Billed when |
|---|---|---|---|
| Linux VM | Standard_B2s (2 vCPU, 4 GiB) | ~US$0.045/hour, ~US$33/month | VM is running |
| Container registry | Basic (10 GB included) | US$0.167/day, ~US$5/month | Always |
| Public IP | Standard, static | ~US$3.65/month | Always |
| OS disk | 30 GB Standard SSD | ~US$2–3/month | Always |
| Azure Monitor | 3 metric alert rules, email | A few cents/month | Always |
| Budget, identity, VNet, NSG | | Free | |
| **Total** | | **~US$45/month (~₹3,800) running all month** | |

The VM is most of the cost. Deallocating it when you are not using it
(`az vm deallocate`, see [operations](operations.md#pause-and-resume-save-money))
brings the idle cost down to about US$11 a month.

Ways to cut cost further:

- Run it only for demos and drills, then `terraform destroy`. Re-creating it takes about 10 minutes.
- New Azure accounts get free credit. Students can apply for **Azure for Students** credit without a credit card.
- `vm_size = "Standard_B2als_v2"` is a newer burstable size that is often cheaper. Check the calculator for your region.

The budget in Terraform emails you at 80% of `monthly_budget_amount` (actual
spend) and at 100% (forecast).

## Delete everything

**This is permanent.** It deletes the VM and its disk (including Prometheus
history and generated secrets), every image in the registry, and the public
IP. There is no undo.

```bash
cd infra/terraform
terraform plan -destroy        # read the list first
terraform destroy
```

Then confirm nothing is left and tidy up GitHub:

```bash
az group list --query "[?starts_with(name, 'rg-acop')].name" -o tsv   # should print nothing
gh variable list                                                    # remove with: gh variable delete <NAME>
```

If `terraform destroy` fails part-way (for example because of a lock or a
timeout), run it again. As a last resort, `az group delete -n rg-acop-dev`
removes everything in the resource group. Afterwards, delete the local
`terraform.tfstate` files, because they no longer match anything real.
