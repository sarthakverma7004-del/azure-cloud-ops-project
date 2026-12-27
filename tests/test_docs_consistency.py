"""Keep alerts, runbooks and docs in step: every alert must have a runbook."""

import re
from pathlib import Path

import yaml

ROOT = Path(__file__).parents[1]


def runbook_anchors() -> set[str]:
    text = (ROOT / "docs/runbooks.md").read_text()
    # GitHub anchors: lowercase heading, spaces to dashes, punctuation dropped.
    return {
        re.sub(r"[^a-z0-9 -]", "", h.lower()).replace(" ", "-")
        for h in re.findall(r"^## (.+)$", text, re.M)
    }


def prometheus_rules() -> list[dict]:
    rules = yaml.safe_load((ROOT / "ops/monitoring/prometheus/alerts.yml").read_text())
    return [r for g in rules["groups"] for r in g["rules"]]


def test_every_prometheus_alert_links_to_an_existing_runbook():
    anchors = runbook_anchors()
    for rule in prometheus_rules():
        link = rule["annotations"]["runbook"]
        assert link.startswith("docs/runbooks.md#"), rule["alert"]
        assert link.split("#", 1)[1] in anchors, f"{rule['alert']}: no section for {link}"


def test_every_azure_alert_links_to_an_existing_runbook():
    anchors = runbook_anchors()
    tf = (ROOT / "infra/terraform/monitoring.tf").read_text()
    links = re.findall(r"docs/runbooks\.md#([a-z0-9-]+)", tf)
    assert links, "Azure alerts should reference runbooks"
    for anchor in links:
        assert anchor in anchors, f"monitoring.tf links to missing runbook #{anchor}"


def test_every_alert_has_summary_severity_and_unit_test():
    tests = (ROOT / "ops/monitoring/prometheus/tests/alerts.test.yml").read_text()
    for rule in prometheus_rules():
        assert rule["labels"]["severity"] in {"warning", "critical"}, rule["alert"]
        assert rule["annotations"].get("summary"), rule["alert"]
        assert f"alertname: {rule['alert']}" in tests, f"{rule['alert']} has no promtool test"
