# Azure-level monitoring: covers failures that in-VM monitoring cannot report,
# such as the whole VM being down or unreachable.

resource "azurerm_monitor_action_group" "email" {
  name                = "ag-${local.name}-email"
  resource_group_name = azurerm_resource_group.main.name
  short_name          = substr("${var.project}${var.environment}", 0, 12)
  tags                = local.tags

  email_receiver {
    name                    = "admin"
    email_address           = var.alert_email
    use_common_alert_schema = true
  }
}

resource "azurerm_monitor_metric_alert" "vm_unavailable" {
  name                = "alert-${local.name}-vm-unavailable"
  resource_group_name = azurerm_resource_group.main.name
  scopes              = [azurerm_linux_virtual_machine.main.id]
  description         = "VM availability dropped below 100% (host down, rebooting or unresponsive). Runbook: docs/runbooks.md#vmunavailable"
  severity            = 1
  frequency           = "PT1M"
  window_size         = "PT5M"
  tags                = local.tags

  criteria {
    metric_namespace = "Microsoft.Compute/virtualMachines"
    metric_name      = "VmAvailabilityMetric"
    aggregation      = "Average"
    operator         = "LessThan"
    threshold        = 1
  }

  action {
    action_group_id = azurerm_monitor_action_group.email.id
  }
}

resource "azurerm_monitor_metric_alert" "vm_cpu_high" {
  name                = "alert-${local.name}-vm-cpu-high"
  resource_group_name = azurerm_resource_group.main.name
  scopes              = [azurerm_linux_virtual_machine.main.id]
  description         = "Host CPU above 90% for 15 minutes. B-series VMs throttle once CPU credits run out. Runbook: docs/runbooks.md#hostcpuhigh"
  severity            = 2
  frequency           = "PT5M"
  window_size         = "PT15M"
  tags                = local.tags

  criteria {
    metric_namespace = "Microsoft.Compute/virtualMachines"
    metric_name      = "Percentage CPU"
    aggregation      = "Average"
    operator         = "GreaterThan"
    threshold        = 90
  }

  action {
    action_group_id = azurerm_monitor_action_group.email.id
  }
}

resource "azurerm_monitor_metric_alert" "vm_cpu_credits_low" {
  name                = "alert-${local.name}-vm-cpu-credits-low"
  resource_group_name = azurerm_resource_group.main.name
  scopes              = [azurerm_linux_virtual_machine.main.id]
  description         = "B-series CPU credits nearly exhausted: the VM will soon be throttled to its baseline. Runbook: docs/runbooks.md#hostcpuhigh"
  severity            = 3
  frequency           = "PT15M"
  window_size         = "PT1H"
  tags                = local.tags

  criteria {
    metric_namespace = "Microsoft.Compute/virtualMachines"
    metric_name      = "CPU Credits Remaining"
    aggregation      = "Average"
    operator         = "LessThan"
    threshold        = 20
  }

  action {
    action_group_id = azurerm_monitor_action_group.email.id
  }
}

# Cost guardrail: email before the month's spend gets out of hand.
resource "azurerm_consumption_budget_resource_group" "monthly" {
  name              = "budget-${local.name}-monthly"
  resource_group_id = azurerm_resource_group.main.id
  amount            = var.monthly_budget_amount
  time_grain        = "Monthly"

  time_period {
    start_date = var.budget_start_date
  }

  notification {
    enabled        = true
    operator       = "GreaterThanOrEqualTo"
    threshold      = 80
    threshold_type = "Actual"
    contact_emails = [var.alert_email]
  }

  notification {
    enabled        = true
    operator       = "GreaterThanOrEqualTo"
    threshold      = 100
    threshold_type = "Forecasted"
    contact_emails = [var.alert_email]
  }

  lifecycle {
    # Azure rejects start dates in the past, so never try to change it later.
    ignore_changes = [time_period]
  }
}
