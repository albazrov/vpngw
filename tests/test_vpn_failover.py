from concurrent.futures import Future
import importlib.util
import subprocess
from pathlib import Path
from tempfile import TemporaryDirectory
from types import SimpleNamespace
import unittest
from unittest.mock import patch

SCRIPT = Path(__file__).resolve().parents[1] / "vpn-failover.py"
SPEC = importlib.util.spec_from_file_location("vpn_failover", SCRIPT)
failover = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(failover)


class FailoverHealthTests(unittest.TestCase):
    def test_short_outage_does_not_trigger_failover(self):
        health = failover.Health(fail_after=10, recover_after=25)
        self.assertFalse(health.update(False, 3, 0))
        self.assertFalse(health.update(False, 9, 6))
        self.assertFalse(health.update(True, 10, 9))
        self.assertFalse(health.update(False, 13, 10))

    def test_failover_requires_sustained_failure_and_recovery(self):
        health = failover.Health(fail_after=10, recover_after=25)
        self.assertFalse(health.update(False, 3, 0))
        self.assertTrue(health.update(False, 10, 7))
        self.assertTrue(health.update(True, 11, 10))
        self.assertTrue(health.update(False, 36, 33))
        self.assertTrue(health.update(True, 37, 36))
        self.assertTrue(health.update(True, 61, 60))
        self.assertFalse(health.update(True, 62, 61))


class RoutingModeTests(unittest.TestCase):
    def test_missing_wan_route_is_restored_on_the_configured_interface(self):
        with patch.object(failover, "run", side_effect=[
            SimpleNamespace(stdout=""),
            SimpleNamespace(stdout="eth0\n192.168.3.1\n", returncode=0),
            SimpleNamespace(returncode=0),
        ]) as run:
            self.assertTrue(failover.ensure_wan_route("eth0"))
        self.assertEqual(run.call_args.args,
                         ("ip", "-4", "route", "add", "default", "via", "192.168.3.1",
                          "dev", "eth0", "table", "100"))

    def test_missing_wan_route_is_not_created_via_another_interface(self):
        with patch.object(failover, "run", side_effect=[
            SimpleNamespace(stdout=""),
            SimpleNamespace(stdout="wlan0\n192.168.1.1\n", returncode=0),
        ]) as run:
            self.assertFalse(failover.ensure_wan_route("eth0"))
        self.assertEqual(run.call_count, 2)

    def test_slow_sample_shortens_next_interval_without_delaying_faster_schedule(self):
        speed = failover.Throughput(5)
        speed.update(4, 9)
        self.assertEqual(speed.next_interval(60), 30)
        self.assertEqual(speed.next_interval(20), 20)
        speed.update(5, 9)
        self.assertEqual(speed.next_interval(60), 60)
        speed.update(None, 9)
        self.assertEqual(speed.next_interval(60), 60)

    def test_speed_failover_requires_sustained_slow_tunnel_and_fast_backup(self):
        speed = failover.Throughput(5)
        speed.update(4, 9)
        self.assertFalse(speed.backup_ready())
        speed.update(4, 4)
        self.assertTrue(speed.low)
        self.assertFalse(speed.backup_ready())
        speed.update(4, 5)
        self.assertTrue(speed.backup_ready())
        speed.update(6, 8)
        self.assertTrue(speed.backup_ready())
        speed.update(None, 8)
        speed.update(7, 8)
        self.assertTrue(speed.backup_ready())
        speed.update(5, 8)
        self.assertFalse(speed.backup_ready())

    def test_only_automatic_route_changes_queue_notifications(self):
        with patch.object(failover, "run") as run:
            failover.notify_route_change(None, "AdGuard", False)
            failover.notify_route_change("AdGuard", "Mihomo", True)
            failover.notify_route_change("AdGuard", "Mihomo", False)
            failover.notify_route_change("Mihomo", "Mihomo", False)
            failover.notify_route_change("Mihomo", "AdGuard", False)

        calls = [call.args[1:] for call in run.call_args_list]
        self.assertEqual(len(calls), 2)
        self.assertEqual(calls[0][0], "--queue-only")
        self.assertIn("переключены на Mihomo", calls[0][1])
        self.assertEqual(calls[1][0], "--queue-only")
        self.assertIn("переключены обратно на AdGuard", calls[1][1])

    def test_force_proxy_with_healthy_tunnel_then_return_to_auto(self):
        with TemporaryDirectory() as runtime:
            path = Path(runtime)
            mode = path / "force-proxy"
            mode.touch()
            routes = []
            waiting = []

            def finish_cycle(*_):
                state = (path / "status").read_text().split(" | ")[0]
                if state == "waiting-link":
                    waiting.append(state)
                    probe.assert_not_called()
                    routing.return_value.setup.assert_not_called()
                    return
                apply = routing.return_value.apply
                routes.append((state, apply.call_args.args))
                apply.reset_mock()
                if len(routes) == 2:
                    mode.unlink()

            with (
                patch.object(failover, "RUNTIME", path),
                patch.object(failover, "OWNED", path / "routing-owned"),
                patch.object(failover, "LISTENER_OWNED", path / "listener-owned"),
                patch("sys.argv", [str(SCRIPT), "--apply", "--dns-uid", "123", "--min-speed", "0"]),
                patch.object(failover.os, "geteuid", return_value=0),
                patch.object(failover, "gateway_targets", return_value=("1.1.1.1",)),
                patch.object(failover, "run", return_value=SimpleNamespace(stdout="root")),
                patch.object(failover, "Routing") as routing,
                patch.object(failover, "lan_link_ready", side_effect=lambda _: bool(waiting)),
                patch.object(failover, "probe", side_effect=[True, True, True, False, True]) as probe,
                patch.object(failover, "transparent_ready", return_value=True),
                patch.object(failover, "cleanup"),
                patch.object(failover.signal, "signal"),
                patch.object(failover, "threading") as threading_module,
            ):
                stop = threading_module.Event.return_value
                stop.is_set.side_effect = [False, False, False, False, True]
                stop.wait.side_effect = finish_cycle
                failover.main()

            self.assertEqual(waiting, ["waiting-link"])
            self.assertEqual(routes, [
                ("Mihomo", (True, True, True)),
                ("blocked", (True, False, True)),
                ("AdGuard", (False, False, False)),
            ])

    def test_https_probe_keeps_a_success_when_another_target_times_out(self):
        timed_out = Future()
        timed_out.set_exception(subprocess.TimeoutExpired("curl", 5))
        succeeded = Future()
        succeeded.set_result(SimpleNamespace(returncode=0))
        pool = SimpleNamespace(submit=None)
        with patch.object(pool, "submit", side_effect=[timed_out, succeeded]):
            self.assertTrue(failover.probe(pool, ("1.1.1.1", "8.8.8.8")))


if __name__ == "__main__":
    unittest.main()
