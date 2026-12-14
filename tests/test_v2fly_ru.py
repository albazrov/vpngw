from pathlib import Path
import runpy
import subprocess

import pytest

module = runpy.run_path(str(Path(__file__).resolve().parents[1] / "vpn-v2fly-ru.py"))
SAMPLE = '''lists:
  - name: "category-ru"
    length: 3
    rules:
      - "domain:ru"
      - "full:mobile.example.com:@ads"
      - "domain:ru:@test"
  - name: "other"
    length: 1
    rules:
      - "domain:other.com"
'''


def test_compiled_category_only():
    assert module["render"](SAMPLE, "updateru") == (
        b"ipset=/mobile.example.com/updateru\nipset=/ru/updateru\n"
    )


@pytest.mark.parametrize("bad", [
    SAMPLE.replace("length: 3", "length: 33"),
    SAMPLE.replace("domain:ru", "keyword:ru"),
    SAMPLE.replace("mobile.example.com", "host/other"),
])
def test_bad_release_is_rejected(bad):
    with pytest.raises(ValueError):
        module["render"](bad, "updateru")


@pytest.mark.parametrize("previous", [None, b"old"])
def test_failed_restart_restores_configuration(tmp_path, previous):
    config = tmp_path / "list.conf"
    if previous:
        config.write_bytes(previous)
    active = []

    def run(command, check):
        if command[0] == "systemctl":
            active.append(config.read_bytes() if config.exists() else None)
            if len(active) == 1:
                raise subprocess.CalledProcessError(1, command)

    with pytest.raises(subprocess.CalledProcessError):
        module["publish"](config, b"candidate", run)
    assert active == [b"candidate", previous]


def test_unchanged_rules_keep_dns_running(tmp_path):
    config = tmp_path / "list.conf"
    config.write_bytes(b"same")
    module["publish"](config, b"same", lambda *args, **kwargs: pytest.fail("unexpected reload"))
