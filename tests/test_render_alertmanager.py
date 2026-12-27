from pathlib import Path

import pytest
import yaml

from render_alertmanager import main, parse_env, render

TEMPLATE = (
    Path(__file__).parents[1] / "ops/monitoring/alertmanager/alertmanager.yml.tmpl"
).read_text()
EMAIL = {
    "ALERT_EMAIL_TO": "me@example.com",
    "SMTP_SMARTHOST": "smtp.gmail.com:587",
    "SMTP_FROM": "me@example.com",
    "SMTP_USERNAME": "me@example.com",
}


def test_without_email_is_valid_yaml_with_no_notifier():
    text, email = render(TEMPLATE, {})
    cfg = yaml.safe_load(text)
    assert email is False
    assert cfg["receivers"] == [{"name": "default"}]
    assert "smtp_smarthost" not in cfg["global"]


def test_with_email_uses_password_file_not_password():
    text, email = render(TEMPLATE, EMAIL)
    cfg = yaml.safe_load(text)
    assert email is True
    assert cfg["global"]["smtp_auth_password_file"] == "/run/secrets/smtp_password"
    assert "smtp_auth_password" not in cfg["global"]
    assert cfg["receivers"][0]["email_configs"][0]["to"] == "me@example.com"


def test_partial_settings_leave_email_off():
    _, email = render(TEMPLATE, {"ALERT_EMAIL_TO": "me@example.com"})
    assert email is False


@pytest.mark.parametrize("value", ["a'b@x.y", "a b@x.y", "a@x.y\nroute: {}", "$(id)@x.y"])
def test_injection_is_rejected(value):
    with pytest.raises(ValueError):
        render(TEMPLATE, {**EMAIL, "ALERT_EMAIL_TO": value})


def test_parse_env_handles_comments_and_quotes(tmp_path):
    f = tmp_path / "alerting.env"
    f.write_text("# comment\nALERT_EMAIL_TO=\"me@example.com\"\n\nSMTP_FROM='x@y.z'\n")
    assert parse_env(f) == {"ALERT_EMAIL_TO": "me@example.com", "SMTP_FROM": "x@y.z"}
    assert parse_env(tmp_path / "missing.env") == {}


def test_cli_writes_file(tmp_path):
    (tmp_path / "alertmanager.yml.tmpl").write_text(TEMPLATE)
    assert main([str(tmp_path)]) == 0
    assert (
        yaml.safe_load((tmp_path / "alertmanager.yml").read_text())["route"]["receiver"]
        == "default"
    )
