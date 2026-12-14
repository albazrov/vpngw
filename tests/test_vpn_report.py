import importlib.util
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[1] / "vpn-report.py"
SPEC = importlib.util.spec_from_file_location("vpn_report", SCRIPT)
report = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(report)


def test_period_uses_completed_checks_and_one_proxy_sample_per_minute(tmp_path, monkeypatch):
    runtime = tmp_path / "watchdog"
    runtime.mkdir()
    monkeypatch.setattr(report, "RUNTIME", runtime)
    (tmp_path / "report-adguard.1").write_text("3600 1 0\n3610 0 0\n3620 1 1\n")
    (tmp_path / "report-adguard.2").write_text("7200 1 0\n")
    (runtime / "report-route.0").write_text("3590 AdGuard\n")
    (runtime / "report-route.1").write_text("3620 Mihomo\n3650 Mihomo\n3660 AdGuard\n")
    (tmp_path / "report-proxy.1").write_text(
        "3645 1 10.00\n3650 1 20.00\n3705 1 -\n3765 0 -\n3825 1 40.00\n"
    )
    passed, checks, reconnects, transitions, samples, speeds, latest = report.summarize(
        tmp_path, 3600, 7200,
    )
    assert (passed, checks, reconnects) == (2, 3, 1)
    assert transitions == {"AdGuard": 1, "Mihomo": 1}
    assert (len(samples), sum(ok for _, ok, _ in samples.values())) == (4, 3)
    assert speeds == [20.0, 40.0]
    assert latest == (3825, True, "40.00")


def test_report_formats_active_route_and_average(tmp_path, monkeypatch):
    monkeypatch.setattr(report, "RUNTIME", tmp_path)
    monkeypatch.setattr(report.time, "time", lambda: 7200)
    (tmp_path / "report-health").write_text(
        '{"state":"AdGuard","forced":false,"checked_at":7199}'
    )
    (tmp_path / "report-proxy.1").write_text("7065 1 32.60\n7125 1 53.00\n7185 1 -\n")
    output = report.render(
        tmp_path, 7200, 60, "RPi4", "130.195.243.138", "LT", "✅ OK", "49",
        "1795", "47", "52G", "96", "190",
    )
    assert "Маршрут клиентов IPv4 · AdGuard" in output
    assert "✅ Доступен · проверка в" in output
    assert "Проверено · 3 из 60 минут, HTTPS успешен в 3" in output
    assert "Средняя скорость загрузки · 42,8 Мбит/с по 2 замерам" in output


def test_report_displays_missing_data_separately_from_failed_checks(tmp_path, monkeypatch):
    monkeypatch.setattr(report, "RUNTIME", tmp_path)
    output = report.render(
        tmp_path, 7200, 60, "RPi4", "unknown", "??", "✅ OK", "49",
        "1795", "47", "52G", "96", "190",
    )
    assert "Сторож · нет свежих данных" in output
    assert "Нет замеров за период" in output
    assert "Проверено · 0 из 60 минут" in output
    assert "Средняя скорость загрузки · нет пригодных замеров" in output


def test_incomplete_watchdog_snapshot_leaves_role_unknown(tmp_path, monkeypatch):
    monkeypatch.setattr(report, "RUNTIME", tmp_path)
    monkeypatch.setattr(report.time, "time", lambda: 7200)
    (tmp_path / "report-health").write_text('{"state":"Mihomo","checked_at":7199}')
    output = report.render(tmp_path, 7200, 60, "Pi", "unknown", "??", "OK", "49",
                           "100", "40", "52G", "96", "190")
    assert "Прокси(Mihomo) · роль неизвестна" in output


def test_pruning_without_rendering_preserves_current_history(tmp_path, monkeypatch):
    monkeypatch.setattr(report, "RUNTIME", tmp_path)
    for name in ("proxy", "route", "adguard"):
        for bucket in (1, 200):
            (tmp_path / f"report-{name}.{bucket}").touch()
    report.prune(tmp_path, 200 * 3600, 60)
    assert sorted(p.name for p in tmp_path.iterdir()) == [
        "report-adguard.200", "report-proxy.200", "report-route.200",
    ]
