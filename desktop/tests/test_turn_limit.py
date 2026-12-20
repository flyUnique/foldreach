"""Pure scheduling checks. Do not open sockets or inspect packets."""
import unittest

from turn_limit import Queue, Path


class LoopbackTests(unittest.IsolatedAsyncioTestCase):

    async def test_linux_rate_change_can_move_across_a_scene_boundary(self):
        import contextlib
        import io
        import json

        for offset in (1, 46, 54, 120):
            path = Path(5500, following=1000, change_after=offset)
            path.queue.schedule(3.25, 1222)
            path.queue.schedule(3.24 + offset, 1222)
            self.assertEqual(path.queue.bps, 5_500_000)
            path.queue.schedule(3.25 + offset, 1222)
            self.assertEqual(path.queue.bps, 1_000_000)
            with contextlib.redirect_stdout(io.StringIO()) as output:
                path.report(require_complete=False)
            summary = json.loads(output.getvalue().split(" ", 1)[1])
            self.assertEqual(summary["change_after_s"], offset)
        self.assertEqual(Path(5500, following=1000).queue.change_after, 48)
        for offset in (-1, 0, 121, 1.5, True):
            with self.assertRaises(ValueError):
                Path(5500, following=1000, change_after=offset)
        with self.assertRaises(ValueError):
            Path(5500, change_after=50)
        with self.assertRaises(ValueError):
            Path(5500, following=1000, loopback_port=49011, change_after=50)
    async def test_short_paths_still_include_the_upload_queue_and_report_their_delay(self):
        import contextlib
        import io
        import json
        from unittest.mock import patch

        for options in ({}, {"delay_ms": 1}, {"delay_ms": 0}):
            base = options.get("delay_ms", 13)
            path = Path(1000, **options)
            path.peers[("127.0.0.1", 44001)] = None
            with patch.object(path.clock, "call_later") as schedule:
                path.forward(None, bytes(972), None)
                path.forward(None, bytes(972), ("127.0.0.1", 44001))
                up, down = schedule.call_args_list
                self.assertAlmostEqual(up.args[0], (base + 8) / 1000)
                self.assertAlmostEqual(down.args[0], base / 1000)
            with contextlib.redirect_stdout(io.StringIO()) as output:
                path.report()
            self.assertEqual(json.loads(output.getvalue().split(" ", 1)[1])["delay_ms"], base)
        for delay in (-1, 201, 0.5, True):
            with self.assertRaises(ValueError):
                Path(2500, delay_ms=delay)

    async def test_choose_a_loss_sequence_without_changing_the_default(self):
        default = Path(2500, jitter=True)
        same = Path(2500, jitter=True, seed=123)
        other = Path(2500, jitter=True, seed=891)
        first = default.random.getstate()
        self.assertEqual(first, same.random.getstate())
        self.assertNotEqual(first, other.random.getstate())
        for seed in (0, -1, 1000000):
            with self.assertRaises(ValueError):
                Path(2500, jitter=True, seed=seed)

    async def test_short_mac_scene_changes_rate_after_ten_seconds_not_at_start(self):
        path = Path(1000, following=14000, loopback_port=49011)
        path.queue.schedule(5.25, 1222)
        path.queue.schedule(15.24, 1222)
        self.assertEqual(path.queue.bps, 1_000_000)
        path.queue.schedule(15.25, 1222)
        self.assertEqual(path.queue.bps, 14_000_000)
        self.assertIsNone(path.queue.following)

    async def test_partial_diagnostics_do_not_replace_a_measurement_error(self):
        import contextlib
        import io

        path = Path(1000, following=14000, loopback_port=49011)
        path.packets = 2
        path.peers[("127.0.0.1", 43001)] = None
        with self.assertRaisesRegex(SystemExit, "after bandwidth change"):
            path.report()
        with contextlib.redirect_stdout(io.StringIO()) as output:
            path.report(require_complete=False)
        self.assertIn('"final_kbps": 1000', output.getvalue())

    async def test_local_mirror_cannot_redirect_a_datagram_to_an_external_address(self):
        path = Path(2500, jitter=True, loopback_port=49011)
        self.assertEqual(path.server, ("127.0.0.1", 49011))
        self.assertEqual(path.bind_address, ("127.0.0.1", 3478))
        self.assertTrue(path.allows("127.0.0.1"))
        for addr in ("0.0.0.0", "224.0.0.1", "255.255.255.255", "203.0.113.4"):
            self.assertFalse(path.allows(addr))
        for port in (0, 53, 3478, 65536):
            with self.assertRaises(ValueError):
                Path(2500, loopback_port=port)
        self.assertTrue(path.jitter)
        self.assertEqual(path.queue.bps, 2500000)


class LimitTests(unittest.TestCase):
    def test_single_fifo_accounts_for_headers_and_has_a_finite_backlog(self):
        queue = Queue(1000)
        self.assertAlmostEqual(queue.schedule(0, 1222), .010)
        self.assertAlmostEqual(queue.schedule(.004, 1222), .016)
        for _ in range(8):
            self.assertIsNotNone(queue.schedule(0.005, 1222))
        self.assertIsNone(queue.schedule(.005, 2472))
        self.assertAlmostEqual(queue.schedule(.005, 1222), .105)
        self.assertAlmostEqual(queue.schedule(.9, 1222), .010)
        self.assertEqual(queue.dropped, 1)

    def test_a_link_change_is_relative_to_the_first_packet_and_keeps_the_backlog(self):
        queue = Queue(1000, 2000)
        self.assertAlmostEqual(queue.schedule(73, 1222), .010)
        self.assertAlmostEqual(queue.schedule(120.999, 1222), .010)
        self.assertAlmostEqual(queue.schedule(121, 1222), .014)
        self.assertAlmostEqual(queue.schedule(190, 1222), .005)
        self.assertEqual(queue.bps, 2_000_000)

    def test_reject_invalid_model(self):
        for rate in (0, 999, 50001):
            with self.assertRaises(ValueError):
                Queue(rate)
            with self.assertRaises(ValueError):
                Queue(2500, rate)
