"""Synthetic monotonic timestamps only. No Mac or live video is needed here."""
from pathlib import Path
import runpy
import unittest

summary = runpy.run_path(str(Path(__file__).resolve().parents[2] / "scripts/test-mac-resources.py"))


class PageLatencyTests(unittest.TestCase):
    def test_report_actual_decoded_resolution_separately_from_capture_size(self):
        host = dict(points=[dict(t=i * 10**9, cpu=i / 8, memory=7, bytes=100 * i,
                                 codec="AV1", efficient=False) for i in range(17)], frames=[[1, 0]], start=0)
        viewer = dict(points=[dict(t=i * 10**9, cpu=i / 16, memory=4, edge=e)
                              for i, e in enumerate([0, 960] + [1280] * 15)], frames=[[1, 9000]])
        row = summary["summarize"](host, viewer)
        self.assertEqual((row["min_edge"], row["last_edge"]), (960, 1280))

    def test_full_timing_includes_the_cold_resize_before_the_steady_window(self):
        host = dict(points=[dict(t=i * 10**9, cpu=0, memory=1, bytes=1000 * i, codec="AV1", efficient=False)
                            for i in range(25)], frames=[[1, 0], [2, 10**9], [3, 9 * 10**9], [4, 9 * 10**9 + 30_000_000]], start=0)
        viewer = dict(points=[dict(t=i * 10**9, cpu=0, memory=2, edge=640 if i < 2 else 1920) for i in range(25)],
                      frames=[[1, 300_000_000], [2, 10**9 + 500_000_000], [3, 9 * 10**9 + 1000], [4, 9 * 10**9 + 30_001_000]])
        row = summary["summarize"](host, viewer)
        self.assertEqual(row["full_peak_ms"], 500)
        self.assertGreater(row["full_max_gap_ms"], 7000)
        self.assertEqual(row["max_gap_ms"], 30)
        self.assertEqual((row["first_edge"], row["min_edge"], row["last_edge"]), (640, 1920, 1920))

    def test_report_each_page_delay_in_switch_order(self):
        # Include one large second switch so a sorted list cannot pass.
        times = [8, 270, 7, 12, 45, 280, 28, 44, 55, 89, 31]
        host = dict(points=[dict(t=i * 10**9, cpu=0, memory=1, bytes=1000 * i,
                                 codec="AV1", efficient=False) for i in range(17)],
                    frames=[[i, i * 10**9] for i in range(11)], changes=list(range(11)), start=0)
        viewer = dict(points=[dict(t=i * 10**9, cpu=0, memory=1) for i in range(17)],
                      frames=[[i, i * 10**9 + d * 10**6] for i, d in enumerate(times)])
        row = summary["summarize"](host, viewer)
        self.assertEqual(row["switch_ms"], times)
        self.assertEqual((row["switch_max_ms"], row["missed"]), (280, 0))

        # Losing an interior page must not shift every following timestamp.
        del viewer["frames"][3]
        row = summary["summarize"](host, viewer)
        self.assertEqual(row["switch_ms"], times[:3] + [None] + times[4:])
        self.assertEqual((row["switches"], row["missed"]), (10, 1))
        self.assertEqual((row["switch_max_ms"], row["switch_p50_ms"]), (280, 44.5))

    def test_measure_first_matching_decoded_frame_after_a_switch(self):
        # Decode of frame 3 belongs to the previous layout, frame 4 was skipped.
        host = [[3, 1900], [4, 2000], [5, 2420], [6, 4010], [7, 6030]]
        received = [[3, 2100], [5, 2500], [7, 6140], [6, 6200]]
        self.assertEqual(summary["page_delays"](host, received, [4, 6, 7]), [500, None, 110])

    def test_unknown_and_early_markers_do_not_count_as_a_switch(self):
        self.assertEqual(summary["page_delays"]([[5, 100]], [[7, 125], [5, 75]], [5]), [None])


class MacOptionsTests(unittest.TestCase):
    def test_controlled_latency_requires_a_rate_limited_relay(self):
        import contextlib
        import io

        args = summary["parse_args"]
        self.assertEqual(args(["--weak=2500", "--delay-ms=1"]).delay_ms, 1)
        self.assertEqual(args(["--weak=1000", "--delay-ms=0"]).delay_ms, 0)
        for flags in [["--delay-ms=0"], ["--weak=2500", "--delay-ms=-1"], ["--weak=2500", "--delay-ms=201"]]:
            with self.assertRaises(SystemExit), contextlib.redirect_stderr(io.StringIO()):
                args(flags)

    def test_still_can_run_on_a_link_that_recovers_and_invalid_options_do_not_launch(self):
        import contextlib
        import io

        args = summary["parse_args"]
        self.assertTrue(args(["--weak=1000", "--then=14000", "--still"]).still)
        for argv in [["--then=14000"], ["--weak=999"], ["--weak=3000", "--then=50001"],
                     ["--pages", "--still"], ["--jitter"]]:
            with self.assertRaises(SystemExit), contextlib.redirect_stderr(io.StringIO()):
                args(argv)


class RelayFailureTests(unittest.IsolatedAsyncioTestCase):
    async def test_report_shaper_counters_on_a_missed_layout_and_preserve_the_failure(self):
        import contextlib
        from unittest.mock import AsyncMock, Mock, patch
        script = Path(__file__).resolve().parents[2] / "scripts/qa/mac_relay.py"
        exercise = runpy.run_path(str(script))["exercise"]
        route = Mock(open=AsyncMock(), close=AsyncMock(), packets=123)
        config = contextlib.nullcontext((49831, "fixture"))
        with patch.dict(exercise.__globals__, relay=lambda root: config, Route=lambda *a, **kw: route):
            with self.assertRaisesRegex(ValueError, "missed"):
                await exercise(Mock(side_effect=ValueError("missed")), script, 2500, True, ["pages"])
        route.close.assert_awaited_once()
        route.report.assert_called_once_with(require_complete=False)
