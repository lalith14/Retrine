import importlib.util
import io
import json
import os
import plistlib
import signal
import subprocess
import sys
import threading
import time
from contextlib import nullcontext, redirect_stderr, redirect_stdout
from pathlib import Path
from tempfile import TemporaryDirectory
from types import MappingProxyType, SimpleNamespace
import unittest
from unittest.mock import patch


ROOT = Path(__file__).resolve().parent.parent
spec = importlib.util.spec_from_file_location("harness_plan", ROOT / "scripts/harness-plan.py")
planner = importlib.util.module_from_spec(spec)
spec.loader.exec_module(planner)


def setUpModule():
    env = patch.dict(os.environ, VITRINE_BUILD_LEASE_BIN=os.devnull, VITRINE_BUILD_LEASE_HELD="0")
    env.start()
    unittest.addModuleCleanup(env.stop)


class BuildLease(unittest.TestCase):
    def test_slots_for_selected_harnesses(self):
        with patch.dict(os.environ, OPT_IN="1", OPT_OUT="0"):
            for entry, slots in [
                ({"simulator": True}, 2), ({"simulator": "OPT_IN"}, 2), ({"simulator": "OPT_OUT"}, 1),
                ({"kind": "simulator"}, 2), ({"tier": "sim"}, 2), ({"kind": "catalyst"}, 1),
            ]:
                with self.subTest(entry=entry):
                    self.assertEqual(planner.build_lease_slots([{}, entry]), slots)
        self.assertEqual(planner.build_lease_slots([{}, {}, {}]), 2)

    def test_wraps_entire_selection_with_original_cli(self):
        with TemporaryDirectory() as home:
            lease = Path(home) / ".local/bin/vitrine-build-lease"
            lease.parent.mkdir(parents=True)
            lease.touch(mode=0o700)
            for held, names, slots, summary in [
                ("0", "DJ queue,dj-queue,Flag catalog", "1", "DJ queue +1"),
                ("0", "Tab organizer backup", "2", "Tab organizer backup"),
                ("1", "DJ queue,Flag catalog,Fluid clips", "2", "DJ queue +2"),
            ]:
                argv = ["run", "--shard", "1/2", "--fail-fast", "-j3", "--names", names]
                with self.subTest(names=names), patch.dict(os.environ, HOME=home,
                                                           VITRINE_BUILD_LEASE_BIN=str(lease) if held == "1" else "",
                                                           VITRINE_BUILD_LEASE_HELD=held), \
                        patch.object(planner, "run_harness", side_effect=AssertionError("unleased harness")), \
                        patch.object(os, "execve", side_effect=SystemExit) as execute, self.assertRaises(SystemExit):
                    planner.main(argv)
                command = execute.call_args.args[1]
                self.assertEqual(command[:4], [str(lease), "run", "--slots", slots])
                self.assertEqual(command[command.index("--name") + 1], "harness-plan:" + summary)
                if held == "1":
                    self.assertGreater(float(command[command.index("--timeout") + 1]), 0)
                else:
                    self.assertNotIn("--timeout", command)
                self.assertEqual(command[command.index("--") + 1:], [sys.executable, planner.__file__, *argv])

    def test_held_slots_and_missing_binary_respect_jobs(self):
        entries = [dict(name=n, dir=n, run=n, weight=1) for n in ("A", "B")]
        with TemporaryDirectory() as home:
            for held, flags, parallel in [("0", [], True), ("1", [], False), ("1", ["--jobs", "2"], True),
                                          ("2", [], True)]:
                lease = sys.executable if held != "0" else str(Path(home) / "missing")
                modes = set()

                def run(command, **kwargs):
                    modes.add(kwargs.get("output") is not None)
                    return 0

                with self.subTest(held=held, flags=flags), patch.object(planner, "HARNESSES", entries), \
                        patch.dict(os.environ, HOME=home, GITHUB_STEP_SUMMARY="", VITRINE_BUILD_LEASE_BIN=lease,
                                   VITRINE_BUILD_LEASE_HELD=held), patch.object(planner, "DEFAULT_JOBS", 2), \
                        patch.object(os, "execve", side_effect=AssertionError("unexpected lease")), \
                        patch.object(planner, "run_harness", run), redirect_stdout(io.StringIO()):
                    self.assertEqual(planner.main(["run", *flags, "--names", "A,B"]), 0)
                    self.assertEqual(modes, {parallel})


class CrashDiagnostics(unittest.TestCase):
    def test_late_report_watch_is_bounded_and_only_for_possible_crashes(self):
        for name, status, publish, expect_report in [
            ("Fluid clips", -5, True, True), ("Fluid clips", 133, True, True),
            ("SponsorBlock screens", 1, True, True), ("Player visualizer shuffle and heat", 1, False, False),
            ("Fluid clips", 1, True, False),
        ]:
            with self.subTest(name=name, status=status), TemporaryDirectory() as home:
                reports = Path(home) / "Library/Logs/DiagnosticReports"
                reports.mkdir(parents=True)
                elapsed = 0.0

                def advance(seconds):
                    nonlocal elapsed
                    elapsed += seconds
                    self.assertLessEqual(elapsed, 10)
                    if publish and elapsed >= 3 and not (reports / "late.ips").exists():
                        (reports / "late.ips").write_text('{}\n{"procName":"LateApp"}')

                output = io.StringIO()
                with patch.dict(planner.os.environ, HOME=home, GITHUB_STEP_SUMMARY=""), \
                        patch.object(planner, "build_index", side_effect=AssertionError("cmd_run must not call build_index")), \
                        patch.object(planner, "check_preference_lock_coverage"), \
                        patch.object(planner, "harness_locks", return_value=nullcontext()), \
                        patch.object(planner, "run_harness", return_value=status), \
                        patch.object(planner.time, "monotonic", side_effect=lambda: elapsed), \
                        patch.object(planner.time, "sleep", side_effect=advance), redirect_stdout(output):
                    self.assertEqual(planner.cmd_run(SimpleNamespace(names=[name], shard="unit")), 1)
                self.assertEqual(output.getvalue().count("Process: LateApp"), int(expect_report))
                if expect_report:
                    self.assertLess(elapsed, 10)
                else:
                    self.assertEqual(elapsed, 0 if publish else 10)

    def test_failed_harness_prints_only_its_new_reports(self):
        with TemporaryDirectory() as home:
            reports = Path(home) / "Library/Logs/DiagnosticReports"
            reports.mkdir(parents=True)

            def report(name, triggered=False):
                body = {
                    "procName": name,
                    "exception": {"type": "EXC_BREAKPOINT", "signal": "SIGTRAP", "message": "fixture trap"},
                    "termination": {"namespace": "SIGNAL", "code": 5, "indicator": "Trace/BPT trap: 5"},
                    "usedImages": [{"name": "HarnessKit"}],
                    "threads": [{"frames": [{"symbol": "OtherThread"}]},
                                {"frames": [{"imageIndex": 0, "symbol": f"check{i}"} for i in range(16)]}],
                    "privateData": "not part of the summary",
                }
                if triggered:
                    body["threads"][1]["triggered"] = True
                else:
                    body["faultingThread"] = 1
                (reports / (name + ".ips")).write_text('{"bug_type":"309"}\n' + json.dumps(body))

            report("BeforeRun")
            entries = [dict(name=n, dir=n, run=n) for n in ("Pass", "Fail")]

            def run(command):
                if command == "Pass":
                    report("DuringSuccess")
                    return 0
                # Appending to an older report does not make it a new crash.
                with (reports / "BeforeRun.ips").open("a") as f:
                    f.write("\n")
                report("HostCrash")
                report("SimulatorCrash", triggered=True)
                return 1

            output = io.StringIO()
            with patch.dict(planner.os.environ, HOME=home, GITHUB_STEP_SUMMARY=""), \
                    patch.object(planner, "HARNESSES", entries), \
                    patch.object(planner, "build_index", side_effect=AssertionError("cmd_run must not call build_index")), \
                    patch.object(planner, "check_preference_lock_coverage"), \
                    patch.object(planner, "harness_locks", return_value=nullcontext()), \
                    patch.object(planner, "run_harness", side_effect=run), redirect_stdout(output):
                result = planner.cmd_run(SimpleNamespace(names=["Pass,Fail"], shard="unit"))
            self.assertEqual(result, 1)
            text = output.getvalue()
            for expected in ("HostCrash", "SimulatorCrash", "EXC_BREAKPOINT", "SIGTRAP",
                             "fixture trap", "Trace/BPT trap: 5", "HarnessKit", "check14"):
                self.assertIn(expected, text)
            for excluded in ("BeforeRun", "DuringSuccess", "OtherThread", "check15", "not part of the summary"):
                self.assertNotIn(excluded, text)
            self.assertEqual(len(list(reports.glob("*.ips"))), 4)


class BuildInputSelection(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.index = tuple(MappingProxyType({key: tuple(value) if isinstance(value, list) else value
                                            for key, value in entry.items()})
                          for entry in planner.build_index())

    def test_fast_shared_header_selection_keeps_host_and_catalyst(self):
        with patch.dict(os.environ, HEAD_GESTURES_SIM="1"):
            paths = ["tweak/Sources/Core/SGPrefs.h"]
            full, _, _ = planner.plan(self.index, paths, False)
            fast, matrix, _ = planner.plan(self.index, paths, False, tier="fast")
        deferred = {"Tab organizer backup", "Head gestures"}
        self.assertTrue(deferred <= {h["name"] for h in full})
        names = {h["name"] for h in fast}
        self.assertTrue({"Player title notification", "Flag catalog", "Sing model-free"} <= names)
        self.assertTrue(deferred.isdisjoint(names))
        self.assertFalse(any(shard["simulator"] for shard in matrix))

    def test_fast_covers_direct_sing_changes(self):
        paths = ["tweak/Sources/Shared/Sing/SGSingEngine.m"]
        full, _, _ = planner.plan(self.index, paths, False, tier="full")
        fast, _, _ = planner.plan(self.index, paths, False, tier="fast")
        self.assertIn("Sing model-free", [h["name"] for h in full])
        self.assertIn("Sing model-free", [h["name"] for h in fast])

    def test_certification_excludes_only_weekly_subset(self):
        full, _, _ = planner.plan(self.index, [], True, tier="full")
        weekly, _, _ = planner.plan(self.index, [], True, tier="weekly")
        self.assertCountEqual([h["name"] for h in weekly], [h["name"] for h in planner.HARNESSES])
        self.assertCountEqual([h["name"] for h in weekly if h not in full], [
            "Header decoder suspension", "Legacy sheet menus", "Legacy tab bar", "Player background sheet",
            "Artist logo editor", "Page playing bars", "Local cover election", "Page zoom",
        ])

    def test_tier_manifest_matches_selected_matrix(self):
        registered = 145
        for tier, count in (("full", 137), ("weekly", registered)):
            with self.subTest(tier=tier), TemporaryDirectory() as tmp, \
                    patch.object(planner, "build_index", return_value=self.index), redirect_stdout(io.StringIO()) as out:
                path = Path(tmp) / "output"
                self.assertEqual(planner.main(["plan", "--all", "--tier", tier, "--github-output", str(path)]), 0)
                lines = path.read_text().splitlines()
                manifest = {"tier": tier, "scope": "all", "selected": count, "eligible": count, "registered": registered}
                self.assertEqual(json.loads(next(s[10:] for s in out.getvalue().splitlines() if s.startswith("manifest: "))), manifest)
                self.assertEqual(json.loads(next(s[9:] for s in lines if s.startswith("manifest="))), manifest)
                shards = json.loads(lines[lines.index("matrix<<HARNESS_MATRIX") + 1])["include"]
                self.assertEqual(len({name for shard in shards for name in shard["harnesses"].split(",")}), count)

    def test_bulk_translation_session_and_page_layout_select_host_check(self):
        for source in ("Redesigned/BulkTranslation/BulkSession.m", "Redesigned/BulkTranslation/BulkTracks.m",
                       "Shared/ContextMenu/MenuLayout.m"):
            selected, _, _ = planner.plan(self.index, ["tweak/Sources/" + source], False)
            self.assertIn("Bulk lyrics translation", {entry["name"] for entry in selected}, source)

    def test_local_cover_election_inputs(self):
        for name in ("Kit/SGRAnimatedCovers.m", "Kit/SGRPlayingBarsView.m", "Kit/SGRHeaderClip.m", "Library/LibraryRows.x",
                     "NowPlayingBar/NowPlayingBar.x", "Player/PlayerQueue.m", "Player/PlayerMorph.x"):
            selected, _, _ = planner.plan(self.index, ["tweak/Sources/Redesigned/" + name], False)
            self.assertIn("Local cover election", {entry["name"] for entry in selected}, name)

    def test_artist_logo_choices_inputs_independently_select_host_check(self):
        groups = {
            "tweak/Sources/Shared/AnimatedArtwork": ["SGArtistLogos.h", "SGArtistLogos.m", "SGArtistLogoMedia.h", "SGArtistLogoMedia.m"],
            "tweak/Sources/Redesigned/Artist": ["ArtistLogoBinding.h", "ArtistLogoBinding.m"],
            "tweak/Sources/App/About": ["AboutSettings.m"],
            "harness/artist-logos": ["check.py", "check.m"],
        }
        for directory, files in groups.items():
            for filename in files:
                path = f"{directory}/{filename}"
                with self.subTest(path=path):
                    selected, _, _ = planner.plan(self.index, [path], False)
                    self.assertIn("Artist logo choices", {entry["name"] for entry in selected})

    def test_artist_logo_editor_inputs_independently_select_its_simulator(self):
        groups = {
            "tweak/Sources/Redesigned/Artist": ["ArtistHeader.x", "ArtistLogoBinding.h", "ArtistLogoBinding.m", "ArtistLogoEditor.m"],
            "tweak/Sources/Redesigned/Kit": ["SGRHeaderInfo.h", "SGRHeaderInfo.m"],
            "tweak/Sources/Shared/AnimatedArtwork": ["SGArtistLogos.h", "SGArtistLogos.m", "SGArtistLogoMedia.h", "SGArtistLogoMedia.m"],
            "harness/artist": ["build.sh", "main.m", "logo-check.h", "logo-editor-fixture.m", "title-check.py"],
        }
        for directory, files in groups.items():
            for filename in files:
                path = f"{directory}/{filename}"
                with self.subTest(path=path):
                    selected, _, _ = planner.plan(self.index, [path], False)
                    self.assertIn("Artist logo editor", {entry["name"] for entry in selected})

    def test_layout_hooks_select_their_catalyst_checks(self):
        for source, name in [
            ("Playlist/PlaylistRows.x", "Playlist chip row"),
            ("Kit/SGRPlayingBarsView.m", "Page playing bars"),
            ("Kit/SGRPlayingBarsView.m", "Queue playing bars"),
            ("Player/PlayerLyricLine.x", "Player lyric preview margin"),
            ("Player/PlayerFooter.x", "Player lyric preview margin"),
        ]:
            with self.subTest(source=source):
                selected, _, _ = planner.plan(self.index, ["tweak/Sources/Redesigned/" + source], False)
                self.assertIn(name, {entry["name"] for entry in selected})

    def test_arrangement_changes_select_all_three_tab_consumers(self):
        selected, _, _ = planner.plan(self.index, ["tweak/Sources/Redesigned/Navbar/NavbarLayout.m"], False)
        self.assertLessEqual({"Tab organizer backup", "Tab organizer editor", "Tab bar rendering"}, {entry["name"] for entry in selected})

    def test_reading_source_does_not_compile_its_imports(self):
        for path, expected in [
            ("tweak/Sources/Redesigned/Lyrics/SGRKaraokeView.m", True),
            ("tweak/Sources/Redesigned/Lyrics/SGRKaraokeView.h", False),
        ]:
            with self.subTest(path=path):
                selected, _, _ = planner.plan(self.index, [path], False)
                self.assertEqual(expected, "Sing model-free" in {entry["name"] for entry in selected})

    def test_clover_host_checks_cover_rust_and_native_inputs(self):
        for path in ("vendor/clover-wgsl/src/lib.rs", "vendor/clover-wgsl/Cargo.lock",
                     "tweak/CloverShaders/Fonts/bungee/OFL.txt",
                     "harness/shader-port/card-cues.c", "harness/shader-port/fixtures/cards/solid.json",
                     "tweak/Sources/Shared/ShaderPort/SGPortCardDrawing.m",
                     "tweak/Sources/Shared/ShaderPort/SGPortRenderer.m", "tweak/Sources/Shared/ShaderPort/Draft.m"):
            with self.subTest(path=path):
                self.assertIn("Clover shaders", planner.selected_for(path, self.index))

    def test_player_python_runner_keeps_its_compiled_inputs(self):
        paths = [
            "tweak/Sources/Redesigned/Player/PlayerMix.x",
            "tweak/Sources/Redesigned/Player/PlayerSettings.m",
            "tweak/Sources/Redesigned/Player/PlayerBackgroundSheet.m",
            "tweak/Sources/Redesigned/Player/PlayerControls.x",
            "tweak/Sources/Redesigned/Player/PlayerQueue.m",
            "tweak/Sources/Redesigned/Player/PlayerArtwork.x",
            "tweak/Sources/Redesigned/Player/PlayerCoverCD.m",
            "tweak/Sources/Shared/AutoMix/AutoMixSettings.m",
        ]
        for path in paths:
            with self.subTest(path=path):
                selected, _, _ = planner.plan(self.index, [path], False)
                self.assertLessEqual(
                    {"Player settings", "Player background sheet", "Player AutoMix UI", "Player CD cover"},
                    {entry["name"] for entry in selected},
                )

    def test_include_dir_does_not_pull_unrelated_siblings(self):
        selected, _, _ = planner.plan(self.index, ["tweak/Sources/Redesigned/Kit/SGRBridges.x"], False)
        names = {entry["name"] for entry in selected}
        self.assertNotIn("Explicit badges", names)
        self.assertNotIn("Album cover", names)
        self.assertIn("Player settings", names)

        badge_selected, _, _ = planner.plan(self.index, ["tweak/Sources/Native/Appearance/ExplicitBadge.x"], False)
        self.assertIn("Explicit badges", {entry["name"] for entry in badge_selected})

    def test_shared_harness_dir_isolates_per_harness_files_and_keeps_indirect_deps(self):
        pills, _, _ = planner.plan(self.index, ["harness/player/floating-pills-check.m"], False)
        self.assertEqual([entry["name"] for entry in pills], ["Player floating pills"])

        field, _, _ = planner.plan(self.index, ["tweak/Sources/Redesigned/Kit/SGRField.m"], False)
        field_names = {entry["name"] for entry in field}
        self.assertIn("Player backdrop ink", field_names)
        self.assertIn("Player settings", field_names)
        self.assertNotIn("Player floating pills", field_names)
        self.assertNotIn("Player title notification", field_names)

        fixture, _, _ = planner.plan(
            self.index, ["harness/data-migration/fixtures/Vitrine-listening-history.json"], False,
        )
        fixture_names = {entry["name"] for entry in fixture}
        self.assertIn("Data migration", fixture_names)
        self.assertNotIn("Unavailable clip storage", fixture_names)

        shim, _, _ = planner.plan(self.index, ["harness/sing/shim/Core/SGLog.h"], False)
        self.assertIn("Sing render regressions", {entry["name"] for entry in shim})

        for path, expected in [
            ("tweak/Sources/Redesigned/Player/PlayerVolume.m", "Player volume layout"),
            ("tweak/Sources/Redesigned/Player/PlayerLyricsStage.inc", "Player lyrics layout"),
            ("tweak/Sources/Redesigned/NowPlayingBar/BarTransition.x", "Player lyrics layout"),
            ("tweak/Sources/Redesigned/Artist/ArtistHeader.x", "Artist photo"),
            ("tweak/Sources/Redesigned/Navbar/Navbar.x", "Tab bar rendering"),
            ("tweak/Sources/Shared/AdBlock/AdHubs.x", "Ad block hubs"),
            ("tweak/Sources/Redesigned/Player/PlayerMenu.m", "Podcast chapters menu"),
            ("harness/player/seek-deadline.inc", "Player lyrics layout"),
            ("harness/player/seek-deadline.inc", "Player settings"),
            ("harness/player/seek-deadline.inc", "Player AutoMix UI"),
            ("harness/playlist/build.sh", "Page playing bars"),
        ]:
            with self.subTest(path=path, expected=expected):
                selected, _, _ = planner.plan(self.index, [path], False)
                self.assertIn(expected, {entry["name"] for entry in selected})


class SimulatorLifecycle(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.home = Path(tmp.name)
        self.devices = self.home / "devices"
        self.devices.mkdir()
        (self.home / "apps").write_bytes(plistlib.dumps({
            "fixture": {"ApplicationType": "User"}, "system": {"ApplicationType": "System"},
        }))
        for tool, body in [("plutil", "cat"), ("sh", "exit 0"), ("xcrun", """
cd "$HOME/devices"
case "$2" in
    create) echo create >> "$HOME/events"; id=$(mktemp -d "$4-$5.XXXXXX"); echo "$id" ;;
    clone) test -d "$3"; mktemp -d clone.XXXXXX ;;
    list)
        case "$3" in
            -j) if test -f "$HOME/inventory"; then cat "$HOME/inventory"; else echo '{}'; fi ;;
            runtimes) echo '{"runtimes":[{"isAvailable":true,"identifier":"com.apple.CoreSimulator.SimRuntime.iOS-26-5"}]}' ;;
            devices) echo '{"devices":{"ios":[{"name":"iPad Pro 13-inch (M5)","udid":"source"}]}}' ;;
        esac ;;
    bootstatus) mkdir "$3/booted" ;;
    install) test -d "$3/booted" ;;
    listapps) cat "$HOME/apps" ;;
    uninstall) rmdir "$3/$4" ;;
    ui) echo "$5" > "$3/$4" ;;
    delete) mv "$3" "$HOME/"; echo delete >> "$HOME/events" ;;
    *) exit 2 ;;
esac
if [ "$2" = "${INTERRUPT_AT:-}" ]; then
    echo "$3" > "$HOME/interrupted"
    kill "-$INTERRUPT_SIGNAL" "$PPID"
fi
""")]:
            executable = self.home / tool
            executable.write_text("#!/bin/sh\nset -eu\n" + body)
            executable.chmod(0o700)
        env = patch.dict(os.environ, HOME=tmp.name, PATH=tmp.name + os.pathsep + os.environ["PATH"],
                         GITHUB_STEP_SUMMARY="", HARNESS_SIM_POOL="")
        env.start()
        self.addCleanup(env.stop)

    def run_scripts(self, *commands, fail_fast=False):
        entries = [dict(name=str(i), dir="pool", run=command, simulator=True)
                   for i, command in enumerate(commands)]
        with patch.object(planner, "HARNESSES", entries), patch.object(planner, "CRASH_REPORT_WAIT_SECONDS", 0), \
                redirect_stdout(io.StringIO()):
            flags = ["--fail-fast"] if fail_fast else []
            return planner.main(["run", *flags, "--names", *(entry["name"] for entry in entries)])

    def test_reuse_booted_phone_only_after_container_and_ui_reset(self):
        acquire = 'set -e; id=$(python3 harness/sim-pool.py create Test phone ios); cd "$HOME/devices/$id"; '
        self.assertEqual(self.run_scripts(
            acquire + 'mkdir fixture; echo dark > appearance; echo enabled > increase_contrast; '
                      'echo accessibility-extra-extra-extra-large > content_size; echo "$id" > "$HOME/first"',
            acquire + 'test "$id" = "$(cat "$HOME/first")"; test -d booted; test ! -d fixture; '
                      'test "$(cat appearance)" = light; test "$(cat increase_contrast)" = disabled; '
                      'test "$(cat content_size)" = large'), 0)
        self.assertEqual(list(self.devices.iterdir()), [])

    def test_distinct_device_types_and_runtimes(self):
        self.assertEqual(self.run_scripts(
            'mkdir -p "$HARNESS_APP_CACHE" && touch "$HARNESS_APP_CACHE/app" && '
            'python3 harness/sim-pool.py create Test phone ios >> "$HOME/ids"',
            'python3 harness/sim-pool.py create Test tablet ios >> "$HOME/ids"',
            'python3 harness/sim-pool.py create Test tablet newer >> "$HOME/ids" && '
            'test -f "$HARNESS_APP_CACHE/app"'), 0)
        self.assertEqual(len(set((self.home / "ids").read_text().splitlines())), 3)
        self.assertEqual((self.home / "events").read_text().splitlines(), ["create", "delete"] * 3)
        self.assertEqual(list(self.devices.iterdir()), [])

    def test_interrupt_during_eviction_stops_before_replacement(self):
        with patch.dict(os.environ, INTERRUPT_AT="delete", INTERRUPT_SIGNAL="TERM"):
            self.assertEqual(self.run_scripts(
                'python3 harness/sim-pool.py create Test phone ios',
                'python3 harness/sim-pool.py create Test tablet ios'), 143)
        self.assertEqual(list(self.devices.iterdir()), [])
        self.assertEqual(list(self.home.glob("tablet-*")), [])

    def test_simulator_profiles_group_execution_not_summary(self):
        names = ["Player settings", "Legacy tab bar", "Player CD cover", "Legacy sheet menus",
                 "Tab organizer editor", "Player lyrics layout"]
        out = io.StringIO()
        with patch.object(planner, "run_harness", return_value=0), \
                patch.object(planner, "harness_locks", return_value=nullcontext()), redirect_stdout(out):
            self.assertEqual(planner.main(["run", "--names", *names]), 0)
        lines = out.getvalue().splitlines()
        order = [line.split(":")[0][4:] for line in lines if ": PASS (" in line]
        self.assertEqual(order, ["Legacy tab bar", "Legacy sheet menus", "Player settings", "Player CD cover",
                                 "Player lyrics layout", "Tab organizer editor"])
        phases = [line.split("HARNESS_DEVICE_PHASE=")[1].split(";")[0] for line in lines if "HARNESS_DEVICE_PHASE=" in line]
        self.assertEqual(phases, ["iphone", "iphone", "ipad", "ipad"])
        self.assertEqual([line.split(" | ")[0][2:] for line in lines if "| PASS |" in line], names)

    def test_mixed_failure_is_not_overwritten_by_second_phase(self):
        out = io.StringIO()
        with patch.object(planner, "run_harness", side_effect=[1, 0]), \
                patch.object(planner, "print_new_crashes"), redirect_stdout(out):
            self.assertEqual(planner.main(["run", "--names", "Tab organizer editor"]), 1)
        self.assertEqual(out.getvalue().count("| Tab organizer editor | FAIL |"), 1)

    def test_resolved_profiles_share_boot_across_runtime_selectors(self):
        phone = "com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro"
        older = "com.apple.CoreSimulator.SimRuntime.iOS-26-4"
        newer = "com.apple.CoreSimulator.SimRuntime.iOS-26-5"
        (self.home / "inventory").write_text(json.dumps({
            "runtimes": [{"identifier": identifier, "version": version, "isAvailable": True,
                          "platform": "iOS", "supportedDeviceTypes": [{"identifier": phone}]}
                         for identifier, version in [(older, "26.4"), (newer, "26.5")]],
            "devicetypes": [{"identifier": phone, "productFamily": "iPhone"}],
        }))
        profiles = [("Legacy tab bar", newer), ("Artist logo editor", older),
                    ("Player settings", newer), ("Page playing bars", newer)]
        entries = [dict(planner.find_harness(name, planner.HARNESSES),
                        run=f'set -e; id=$(python3 harness/sim-pool.py create Test {phone} {runtime}); '
                            'mkdir "$HOME/devices/$id/fixture"') for name, runtime in profiles]
        out = io.StringIO()
        with patch.object(planner, "HARNESSES", entries), \
                patch.object(planner, "harness_locks", return_value=nullcontext()), redirect_stdout(out):
            self.assertEqual(planner.main(["run", "--names", *(name for name, _ in profiles)]), 0)
        self.assertEqual((self.home / "events").read_text().splitlines(), ["create", "delete"] * 2)
        self.assertEqual([line.split(" | ")[0][2:] for line in out.getvalue().splitlines()
                          if "| PASS |" in line], [name for name, _ in profiles])

    def test_fail_fast_releases_failed_simulator_and_skips_next(self):
        self.assertEqual(self.run_scripts(
            'python3 harness/sim-pool.py create Test phone ios && exit 1',
            'touch "$HOME/unexpected"', fail_fast=True), 1)
        self.assertEqual((self.home / "events").read_text().splitlines(), ["create", "delete"])
        self.assertFalse((self.home / "unexpected").exists())

    def test_failed_and_interrupted_runs_delete_owned_devices(self):
        for ending, code in [("exit 1", 1), ("kill -TERM $PPID", 143), ("kill -INT $PPID", 130)]:
            with self.subTest(ending=ending):
                self.assertEqual(self.run_scripts(
                    'python3 harness/sim-pool.py create Test phone ios > "$HOME/id" && ' + ending), code)
                self.assertTrue((self.home / (self.home / "id").read_text().strip() / "booted").is_dir())
                self.assertEqual(list(self.devices.iterdir()), [])

    def test_standalone_owns_device_until_release(self):
        helper = [sys.executable, ROOT / "harness/sim-pool.py"]
        udid = subprocess.check_output([*helper, "create", "Test", "phone", "ios"], text=True).strip()
        self.assertTrue((self.devices / udid / "booted").is_dir())
        subprocess.run([*helper, "release", udid], check=True)
        self.assertEqual(list(self.devices.iterdir()), [])

    def check_standalone_interruptions(self, phase, commands):
        source = self.devices / "source"
        source.mkdir()
        for command in commands:
            for signum in (signal.SIGTERM, signal.SIGINT):
                with self.subTest(command=command, signum=signum):
                    result = subprocess.run([sys.executable, *command], cwd=ROOT, timeout=10,
                                            env=dict(os.environ, INTERRUPT_AT=phase,
                                                     INTERRUPT_SIGNAL=signum.name[3:]))
                    self.assertEqual(result.returncode, 128 + signum)
                    owned = (self.home / "interrupted").read_text().strip()
                    self.assertTrue((self.home / owned / "booted").is_dir())
                    self.assertEqual(list(self.devices.iterdir()), [source])
                    self.assertEqual(list(source.iterdir()), [])

    def test_standalone_helper_interrupt_during_boot_deletes_only_owned_device(self):
        self.check_standalone_interruptions("bootstatus", [
            ["harness/sim-pool.py", "create", "Test", "phone", "ios"],
            ["harness/sim-pool.py", "clone", "Test", "source"],
        ])

    def test_standalone_runner_interrupt_after_acquisition_deletes_only_owned_device(self):
        self.check_standalone_interruptions("install", [
            ["harness/page-zoom/check.py"],
            ["harness/player/ipad-check.py", "--screenshots", str(self.home / "frames")],
        ])


class ShardMatrix(unittest.TestCase):
    def test_tier_env_cli_override_and_invalid_values(self):
        entries = [dict(name="Host", dir="a", weight=1, always=False),
                   dict(name="Sim", dir="b", weight=1, always=False, simulator=True)]
        with patch.object(planner, "HARNESSES", entries), patch.object(planner, "build_index", return_value=entries), \
                patch.dict(os.environ, HARNESS_PLAN_TIER="fast"), redirect_stderr(io.StringIO()):
            with redirect_stdout(io.StringIO()) as out:
                self.assertEqual(planner.main(["plan", "--all"]), 0)
            self.assertIn("tier fast: selected 1, deferred 1", out.getvalue())
            os.environ["HARNESS_PLAN_TIER"] = "invalid"
            self.assertEqual(planner.main(["plan", "--all"]), 2)
            with self.assertRaises(SystemExit) as error:
                planner.main(["plan", "--all", "--tier", "invalid"])
            self.assertEqual(error.exception.code, 2)
            with redirect_stdout(io.StringIO()) as out:
                self.assertEqual(planner.main(["plan", "--all", "--tier", "full"]), 0)
            self.assertIn("selected (2 of 2)", out.getvalue())

    def test_full_matrix_balances_across_five_shards(self):
        entries = [dict(name=name, weight=weight, theos=name == "F")
                   for name, weight in zip("ABCDEF", (5, 4, 3, 2, 1, 1))]
        with patch.object(planner, "HARNESSES", entries):
            matrix = planner.shard_matrix(entries)
        self.assertEqual([(s["shard"], s["harnesses"], s["theos"], s["simulator"]) for s in matrix], [
            ("1/5", "A", False, False), ("2/5", "B", False, False), ("3/5", "C", False, False),
            ("4/5", "D", False, False), ("5/5", "E,F", True, False),
        ])

    def test_max_shards_and_simulator_flag(self):
        entries = [
            {"name": "Host", "dir": "host", "run": "true", "weight": 2, "theos": False},
            {"name": "Sim", "dir": "sim", "run": "true", "weight": 10, "theos": True, "simulator": True},
        ]
        with patch.object(planner, "HARNESSES", entries):
            single = planner.shard_matrix(entries, max_shards=1)
            host_only = planner.shard_matrix([entries[0]], max_shards=1)
        self.assertEqual(single, [{"shard": "1/1", "harnesses": "Host,Sim", "theos": True, "simulator": True}])
        self.assertEqual(host_only, [{"shard": "1/1", "harnesses": "Host", "theos": False, "simulator": False}])

    def test_cmd_plan_honors_max_shards_env_and_rejects_invalid(self):
        entries = [
            {"name": "A", "dir": "a", "run": "a", "weight": 2, "always": False, "deps": ()},
            {"name": "B", "dir": "b", "run": "b", "weight": 2, "always": False, "deps": (), "simulator": True},
        ]
        with patch.object(planner, "HARNESSES", entries), patch.object(planner, "build_index", return_value=entries):
            with patch.dict(planner.os.environ, {"HARNESS_MAX_SHARDS": "1"}):
                buf = io.StringIO()
                with redirect_stdout(buf):
                    rc = planner.cmd_plan(SimpleNamespace(all=True, changed_from=None, github_output=None, max_shards=None))
                self.assertEqual(rc, 0)
                self.assertIn('"shard":"1/1"', buf.getvalue())
                self.assertIn('"simulator":true', buf.getvalue())
            for bad in ("0", "-2", "abc"):
                with self.subTest(bad=bad), patch.dict(planner.os.environ, {"HARNESS_MAX_SHARDS": bad}):
                    err = io.StringIO()
                    with patch.object(planner.sys, "stderr", err):
                        rc = planner.cmd_plan(SimpleNamespace(all=True, changed_from=None, github_output=None, max_shards=None))
                    self.assertEqual(rc, 2)

    def test_all_simulator_harnesses_have_calibrated_weights(self):
        unweighted = [h["name"] for h in planner.HARNESSES
                      if h.get("simulator") is True and h.get("weight", 0) < 8]
        self.assertEqual(unweighted, [])


class HarnessEnvironment(unittest.TestCase):
    def test_sdk_lookup_failure_stops_sequential_and_parallel_runs(self):
        entries = [dict(name=name, dir=name, run="true") for name in ("Alpha", "Beta")]
        with patch.object(sys, "platform", "darwin"), TemporaryDirectory() as tmp:
            xcrun = Path(tmp) / "xcrun"
            xcrun.write_text("#!/bin/sh\nexit 7\n")
            xcrun.chmod(0o700)
            for jobs in ("1", "2"):
                err = io.StringIO()
                with self.subTest(jobs=jobs), patch.object(planner, "HARNESSES", entries), \
                        patch.dict(os.environ, PATH=tmp + os.pathsep + os.environ["PATH"], HOME=tmp), \
                        redirect_stdout(io.StringIO()), redirect_stderr(err):
                    self.assertEqual(planner.main(["run", "-j", jobs, "--names", "Alpha", "Beta"]), 2)
                    self.assertIn("xcrun", err.getvalue())
                    self.assertIn("exit status 7", err.getvalue())

    def test_only_host_commands_use_xcode_macos_sdk(self):
        with patch.object(sys, "platform", "darwin"), TemporaryDirectory() as tmp:
            xcrun = Path(tmp) / "xcrun"
            xcrun.write_text('#!/bin/sh\n[ "$*" = "--sdk macosx --show-sdk-path" ] && echo /Xcode/MacOSX.sdk\n')
            xcrun.chmod(0o700)
            with patch.dict(os.environ, PATH=tmp + os.pathsep + os.environ["PATH"], SDKROOT="/caller.sdk"):
                self.assertEqual(planner.run_harness('test "$SDKROOT" = /Xcode/MacOSX.sdk'), 0)
                with planner.simulator_pool() as pool:
                    self.assertEqual(planner.run_harness('test "$SDKROOT" = /caller.sdk', pool=pool), 0)


class AppBuildCache(unittest.TestCase):
    def test_simulator_pool_exports_and_cleans_app_cache(self):
        captured = {}
        with planner.simulator_pool() as pool:
            cache_dir = pool.app_cache
            self.assertIsNotNone(cache_dir)
            with planner.tempfile.TemporaryFile() as out:
                rc = planner.run_harness('printf "%s" "$HARNESS_APP_CACHE"', output=out, pool=pool)
                self.assertEqual(rc, 0)
                out.seek(0)
                captured["env"] = out.read().decode()
            self.assertEqual(captured["env"], str(cache_dir))
            cache_dir.mkdir(parents=True, exist_ok=True)
            (cache_dir / "marker").write_text("ok")
        self.assertFalse(Path(captured["env"]).exists())

    def test_app_build_scripts_reuse_cache_and_bypass_on_overrides(self):
        cases = [
            ("harness/player/build.sh", "PlayerHarness.app", "OUT", {"SRC": "/nonexistent-src"}),
            ("harness/player/build.sh", "PlayerHarness.app", "OUT", {"PLAYER_MAIN": "/nonexistent-main.m"}),
            ("harness/player/build.sh", "PlayerHarness.app", "OUT", {"SG_DRIVER": "0"}),
            ("harness/album/build.sh", "AlbumHarness.app", "HARNESS_BUILD_DIR", {"HARNESS_SRC": "/nonexistent-src"}),
            ("harness/playlist/build.sh", "PlaylistHarness.app", "HARNESS_BUILD_DIR", {"HARNESS_SRC": "/nonexistent-src"}),
            ("harness/tabbar/build.sh", "TabBarHarness.app", "OUT", {"SRC": "/nonexistent-src"}),
            ("harness/tabbar/build.sh", "TabBarHarness.app", "OUT", {"HARNESS_COMPOSED": "1"}),
            ("harness/tabbar/build.sh", "TabBarHarness.app", "OUT", {"HARNESS_LEGACY": "1"}),
            ("harness/artist/build.sh", "ArtistHarness.app", "HARNESS_BUILD_DIR", {"HARNESS_HEADER_SOURCE": "/nonexistent.x"}),
        ]
        for script, app_name, out_var, override_env in cases:
            with self.subTest(script=script, override=override_env), TemporaryDirectory() as tmp:
                cache = Path(tmp) / "cache"
                cached_app = cache / ("TabBarHarness-0-0.app" if app_name == "TabBarHarness.app" else app_name)
                cached_app.mkdir(parents=True)
                (cached_app / "marker.txt").write_text("cached-binary")
                out_dir = Path(tmp) / "out"
                env = {
                    "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
                    "HARNESS_APP_CACHE": str(cache),
                    out_var: str(out_dir),
                }
                hit = subprocess.run(["sh", str(planner.REPO / script)], env=env,
                                     capture_output=True, text=True, check=False)
                self.assertEqual(hit.returncode, 0, hit.stderr)
                self.assertIn("cached ", hit.stdout)
                self.assertEqual((out_dir / app_name / "marker.txt").read_text(), "cached-binary")

                # Override env must bypass the cache and attempt a real build (which fails cleanly
                # because the fake override/THEOS path does not exist).
                bypass_out = Path(tmp) / "bypass"
                bypass_env = dict(env, **override_env)
                bypass_env[out_var] = str(bypass_out)
                bypass_env["THEOS"] = str(Path(tmp) / "missing-theos")
                miss = subprocess.run(["sh", str(planner.REPO / script)], env=bypass_env,
                                      capture_output=True, text=True, check=False)
                self.assertNotEqual(miss.returncode, 0)
                self.assertNotIn("cached ", miss.stdout)


class ParallelExecution(unittest.TestCase):
    def test_fail_fast_stops_hosts_and_simulators_and_summarizes_in_input_order(self):
        for jobs in (1, 2):
            with self.subTest(jobs=jobs), TemporaryDirectory() as home:
                summary = Path(home) / "summary"
                entries = [
                    dict(name="Fail", dir="first", run="exit 1"),
                    dict(name="Sim", dir="sim", run='touch "$HOME/unexpected"', simulator=True),
                    dict(name="Later", dir="first", run='touch "$HOME/unexpected"'),
                ]
                if jobs == 2:
                    os.mkfifo(Path(home) / "ready")
                    entries[0]["run"] = 'read -t 10 ready <>"$HOME/ready" && exit 1'
                    entries.append(dict(name="Sibling", dir="second", run=(
                        'sleep 30 & echo "$$ $!" > "$HOME/pids"; echo ready > "$HOME/ready"; wait')))
                out = io.StringIO()
                with patch.dict(os.environ, HOME=home, GITHUB_STEP_SUMMARY=str(summary)), \
                        patch.object(planner, "HARNESSES", entries), redirect_stdout(out):
                    self.assertEqual(planner.main(["run", "--fail-fast", "-j", str(jobs), "--names",
                                                   *(h["name"] for h in entries)]), 1)
                self.assertFalse((Path(home) / "unexpected").exists())
                expected = ["| Fail | FAIL", "| Sim | SKIPPED", "| Later | SKIPPED"]
                if jobs == 2:
                    expected.append("| Sibling | SKIPPED")
                    for pid in (Path(home) / "pids").read_text().split():
                        with self.assertRaises(ProcessLookupError):
                            os.kill(int(pid), 0)
                for text in (out.getvalue(), summary.read_text()):
                    self.assertEqual([line.rsplit(" | ", 1)[0] for line in text.splitlines()
                                      if line.startswith("| ")][2:], expected)

    def test_external_interrupt_is_not_fail_fast(self):
        entries = [dict(name="Interrupt", dir="first", run="kill -INT $PPID"),
                   dict(name="Later", dir="first", run="true")]
        with patch.object(planner, "HARNESSES", entries), redirect_stdout(io.StringIO()), \
                redirect_stderr(io.StringIO()):
            self.assertEqual(planner.main(["run", "--fail-fast", "-j", "2", "--names", "Interrupt,Later"]), 130)

    def test_parallel_host_harnesses_overlap_and_preserve_summary_and_blocks(self):
        entries = [
            {"name": "Alpha", "dir": "alpha-unique", "run": "alpha"},
            {"name": "Beta", "dir": "beta-unique", "run": "beta"},
        ]
        barrier = threading.Barrier(2, timeout=5)

        def fake_run(command, *, output=None, cancel_event=None):
            barrier.wait()
            if output is not None:
                output.write(f"line1-{command}\nline2-{command}\n".encode())
            return 0 if command == "alpha" else 1

        with TemporaryDirectory() as tmp:
            summary = Path(tmp) / "summary.md"
            reports = Path(tmp) / "Library/Logs/DiagnosticReports"
            reports.mkdir(parents=True)
            out = io.StringIO()
            with patch.dict(planner.os.environ, HOME=tmp, GITHUB_STEP_SUMMARY=str(summary)), \
                    patch.object(planner, "HARNESSES", entries), \
                    patch.object(planner, "build_index", side_effect=AssertionError("must not call build_index")), \
                    patch.object(planner, "check_preference_lock_coverage"), \
                    patch.object(planner, "harness_locks", return_value=nullcontext()), \
                    patch.object(planner, "run_harness", side_effect=fake_run), redirect_stdout(out):
                rc = planner.cmd_run(SimpleNamespace(names=["Alpha,Beta"], shard="1/2", jobs=2))
        self.assertEqual(rc, 1)
        text = out.getvalue()
        # Each harness's buffered lines appear contiguously between its own header and footer.
        self.assertIn("=== Alpha: alpha\nline1-alpha\nline2-alpha\n=== Alpha: PASS", text)
        self.assertIn("=== Beta: beta\nline1-beta\nline2-beta\n=== Beta: FAIL", text)
        # Summary preserves original chosen order: Alpha before Beta.
        alpha_row = text.index("| Alpha | PASS |")
        beta_row = text.index("| Beta | FAIL |")
        self.assertLess(alpha_row, beta_row)

    def test_longest_ready_host_runs_first(self):
        entries = [dict(name=name, run=name, dir="same", weight=weight)
                   for name, weight in (("Short", 1), ("Long", 10), ("Medium", 5))]
        with patch.object(planner, "HARNESSES", entries), patch.object(planner, "run_harness", return_value=0), \
                redirect_stdout(io.StringIO()) as out:
            self.assertEqual(planner.main(["run", "-j", "2", "--names", "Short,Long,Medium"]), 0)
        self.assertEqual([line.split(":")[0][4:] for line in out.getvalue().splitlines() if ": PASS (" in line],
                         ["Long", "Medium", "Short"])

    def test_parallel_host_harnesses_never_overlap_shared_locks(self):
        # Same directory (dir-same) and cross-directory shared preference domain (prefs + update -> prefs-check).
        entries = [
            {"name": "Same1", "dir": "same-dir", "run": "same1"},
            {"name": "Same2", "dir": "same-dir", "run": "same2"},
            {"name": "PrefA", "dir": "prefs", "run": "sh harness/prefs/check.sh"},
            {"name": "PrefB", "dir": "update", "run": "sh harness/update/offline-check.sh"},
        ]
        lock = threading.Lock()
        active_by_cmd = set()
        overlaps = []

        def fake_run(command, *, output=None, cancel_event=None):
            with lock:
                for other in active_by_cmd:
                    overlaps.append(tuple(sorted((command, other))))
                active_by_cmd.add(command)
            time.sleep(0.08)
            with lock:
                active_by_cmd.remove(command)
            return 0

        with TemporaryDirectory() as tmp:
            reports = Path(tmp) / "Library/Logs/DiagnosticReports"
            reports.mkdir(parents=True)
            with patch.dict(planner.os.environ, HOME=tmp, GITHUB_STEP_SUMMARY=""), \
                    patch.object(planner, "HARNESSES", entries), \
                    patch.object(planner, "check_preference_lock_coverage"), \
                    patch.object(planner, "harness_locks", return_value=nullcontext()), \
                    patch.object(planner, "run_harness", side_effect=fake_run), redirect_stdout(io.StringIO()):
                rc = planner.cmd_run(SimpleNamespace(names=["Same1,Same2,PrefA,PrefB"], shard="unit", jobs=4))
        self.assertEqual(rc, 0)
        self.assertNotIn(("same1", "same2"), overlaps)
        self.assertNotIn(("sh harness/prefs/check.sh", "sh harness/update/offline-check.sh"), overlaps)
        # Non-conflicting pairs (same-dir vs prefs/update) should overlap.
        self.assertTrue(any(pair[0].startswith("same") and pair[1].startswith("sh harness/") for pair in overlaps))

    def test_simulator_harnesses_never_overlap_host_or_each_other(self):
        entries = [
            {"name": "Host1", "dir": "h1", "run": "h1"},
            {"name": "Sim1", "dir": "s1", "run": "s1", "simulator": True},
            {"name": "Host2", "dir": "h2", "run": "h2"},
            {"name": "Sim2", "dir": "s2", "run": "s2", "simulator": True},
        ]
        lock = threading.Lock()
        active = set()
        sim_overlaps = []

        def fake_run(command, *, output=None, cancel_event=None, pool=None):
            with lock:
                if command.startswith("s") or any(a.startswith("s") for a in active):
                    if active:
                        sim_overlaps.append((command, set(active)))
                active.add(command)
            time.sleep(0.05)
            with lock:
                active.remove(command)
            return 0

        with TemporaryDirectory() as tmp:
            reports = Path(tmp) / "Library/Logs/DiagnosticReports"
            reports.mkdir(parents=True)
            with patch.dict(planner.os.environ, HOME=tmp, GITHUB_STEP_SUMMARY=""), \
                    patch.object(planner, "HARNESSES", entries), \
                    patch.object(planner, "check_preference_lock_coverage"), \
                    patch.object(planner, "harness_locks", return_value=nullcontext()), \
                    patch.object(planner, "run_harness", side_effect=fake_run), redirect_stdout(io.StringIO()):
                with patch.object(subprocess, "check_output", return_value=b"{}"):
                    rc = planner.cmd_run(SimpleNamespace(names=["Host1,Sim1,Host2,Sim2"], shard="unit", jobs=4))
        self.assertEqual(rc, 0)
        self.assertEqual(sim_overlaps, [])

    def test_parallel_sigterm_terminates_all_child_process_groups(self):
        with TemporaryDirectory() as tmp:
            pid_file = Path(tmp) / "pids.txt"
            driver = (
                "import importlib.util, sys\n"
                "from pathlib import Path\n"
                "from types import SimpleNamespace\n"
                f"spec = importlib.util.spec_from_file_location('hp', {str(ROOT / 'scripts/harness-plan.py')!r})\n"
                "hp = importlib.util.module_from_spec(spec)\n"
                "spec.loader.exec_module(hp)\n"
                f"cmd = 'sleep 30 & echo $! >> {str(pid_file)}; wait'\n"
                "hp.HARNESSES[:] = [\n"
                "  {'name': 'SleepA', 'dir': 'sig-a', 'run': cmd},\n"
                "  {'name': 'SleepB', 'dir': 'sig-b', 'run': cmd},\n"
                "]\n"
                "hp.check_preference_lock_coverage = lambda: None\n"
                "sys.exit(hp.cmd_run(SimpleNamespace(names=['SleepA,SleepB'], shard='sig', jobs=2)))\n"
            )
            env = dict(os.environ, HOME=tmp, GITHUB_STEP_SUMMARY="")
            proc = subprocess.Popen([sys.executable, "-c", driver], env=env,
                                    stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
            deadline = time.monotonic() + 5.0
            pids = []
            while time.monotonic() < deadline:
                if pid_file.exists():
                    lines = [line.strip() for line in pid_file.read_text().splitlines() if line.strip()]
                    if len(lines) >= 2:
                        pids = [int(p) for p in lines]
                        break
                time.sleep(0.05)
            self.assertEqual(len(pids), 2, "expected both child process groups to start")
            proc.send_signal(signal.SIGTERM)
            _, stderr = proc.communicate(timeout=10)
            self.assertEqual(proc.returncode, 128 + signal.SIGTERM)
            self.assertIn("SIGTERM", stderr)
            for pid in pids:
                with self.assertRaises(ProcessLookupError):
                    os.kill(pid, 0)

    def test_parallel_host_failure_does_not_claim_other_harness_crash_report(self):
        cases = [
            (
                "attributed",
                "crash-a-bin-2026-12-09.ips",
                {"procName": "crash-a-bin", "procPath": "/tmp/harness/crash-a/build/crash-a-bin"},
                "crash-a-bin",
                True,
            ),
            (
                "unattributed",
                "UnknownHelper-2026-12-09.ips",
                {"procName": "UnknownHelper"},
                "UnknownHelper",
                False,
            ),
        ]
        entries = [
            {"name": "CrashA", "dir": "crash-a", "run": "harness/crash-a/build/crash-a-bin"},
            {"name": "FailB", "dir": "fail-b", "run": "harness/fail-b/build/fail-b-bin"},
        ]
        for label, filename, payload, proc_name, expect_under_crasha in cases:
            with self.subTest(case=label), TemporaryDirectory() as tmp:
                reports = Path(tmp) / "Library/Logs/DiagnosticReports"
                reports.mkdir(parents=True)
                started = threading.Barrier(2, timeout=5)
                crash_written = threading.Event()
                failb_done = threading.Event()

                def fake_run(command, *, output=None, cancel_event=None):
                    started.wait()
                    if "crash-a" in command:
                        (reports / filename).write_text('{"bug_type":"309"}\n' + json.dumps(payload))
                        crash_written.set()
                        # Keep CrashA running until FailB finishes so FailB scans while the report is unclaimed.
                        failb_done.wait(timeout=5)
                        return 134
                    crash_written.wait(timeout=5)
                    return 1

                class NotifyBuffer(io.StringIO):
                    def write(self, s):
                        n = super().write(s)
                        if "=== FailB: FAIL" in self.getvalue():
                            failb_done.set()
                        return n

                out = NotifyBuffer()
                with patch.dict(planner.os.environ, HOME=tmp, GITHUB_STEP_SUMMARY=""), \
                        patch.object(planner, "HARNESSES", entries), \
                        patch.object(planner, "check_preference_lock_coverage"), \
                        patch.object(planner, "harness_locks", return_value=nullcontext()), \
                        patch.object(planner, "run_harness", side_effect=fake_run), \
                        patch.object(planner, "CRASH_REPORT_WAIT_SECONDS", 0.1), \
                        patch.object(planner, "CRASH_REPORT_QUIET_SECONDS", 0.02), \
                        patch.object(planner, "CRASH_REPORT_POLL_SECONDS", 0.01), \
                        redirect_stdout(out):
                    rc = planner.cmd_run(SimpleNamespace(names=["CrashA,FailB"], shard="unit", jobs=2))

                self.assertEqual(rc, 1)
                text = out.getvalue()
                self.assertEqual(text.count(f"Process: {proc_name}"), 1, text)
                failb_block = text.split("=== FailB: ", 1)[1].split("=== FailB: FAIL", 1)[0]
                self.assertNotIn("Crash report", failb_block)
                self.assertNotIn(proc_name, failb_block)
                crasha_block = text.split("=== CrashA: ", 1)[1].split("=== CrashA: FAIL", 1)[0]
                if expect_under_crasha:
                    self.assertIn(f"Process: {proc_name}", crasha_block)
                    self.assertNotIn("=== Unattributed crash reports:", text)
                else:
                    self.assertNotIn(proc_name, crasha_block)
                    self.assertIn("=== Unattributed crash reports:", text)

    def test_parallel_host_crash_prefers_harness_dir_over_shared_check_basename(self):
        entries = [
            {"name": "Preferences and counters", "dir": "prefs", "run": "sh harness/prefs/check.sh"},
            {"name": "Lyrics translation and AI", "dir": "lyrics-translation",
             "run": "sh harness/lyrics-translation/build.sh && harness/lyrics-translation/build/check --auto-retry-only"},
        ]
        with TemporaryDirectory() as tmp:
            reports = Path(tmp) / "Library/Logs/DiagnosticReports"
            reports.mkdir(parents=True)
            started = threading.Barrier(2, timeout=5)

            def fake_run(command, *, output=None, cancel_event=None):
                started.wait()
                if "harness/prefs/" in command:
                    payload = {"procName": "check", "procPath": "/tmp/repo/harness/prefs/build/check"}
                    (reports / "check-2026-12-09.ips").write_text('{"bug_type":"309"}\n' + json.dumps(payload))
                    return 134
                return 0

            out = io.StringIO()
            with patch.dict(planner.os.environ, HOME=tmp, GITHUB_STEP_SUMMARY=""), \
                    patch.object(planner, "HARNESSES", entries), \
                    patch.object(planner, "SHARED_PREFERENCE_DOMAINS", {}), \
                    patch.object(planner, "check_preference_lock_coverage"), \
                    patch.object(planner, "harness_locks", return_value=nullcontext()), \
                    patch.object(planner, "run_harness", side_effect=fake_run), \
                    patch.object(planner, "CRASH_REPORT_WAIT_SECONDS", 0.1), \
                    patch.object(planner, "CRASH_REPORT_QUIET_SECONDS", 0.02), \
                    patch.object(planner, "CRASH_REPORT_POLL_SECONDS", 0.01), \
                    redirect_stdout(out):
                rc = planner.cmd_run(SimpleNamespace(
                    names=["Preferences and counters,Lyrics translation and AI"], shard="unit", jobs=2,
                ))

        self.assertEqual(rc, 1)
        text = out.getvalue()
        self.assertEqual(text.count("Process: check"), 1, text)
        prefs_block = text.split("=== Preferences and counters: ", 1)[1].split("=== Preferences and counters: FAIL", 1)[0]
        lyrics_block = text.split("=== Lyrics translation and AI: ", 1)[1].split("=== Lyrics translation and AI: PASS", 1)[0]
        self.assertIn("Process: check", prefs_block)
        self.assertNotIn("Crash report", lyrics_block)
        self.assertNotIn("=== Unattributed crash reports:", text)

    def test_parallel_host_crash_without_birthtime_survives_coarse_mtime_lag(self):
        entries = [
            {"name": "CrashA", "dir": "crash-a", "run": "harness/crash-a/build/crash-a-bin"},
            {"name": "FailB", "dir": "fail-b", "run": "harness/fail-b/build/fail-b-bin"},
        ]
        with TemporaryDirectory() as tmp:
            reports = Path(tmp) / "Library/Logs/DiagnosticReports"
            reports.mkdir(parents=True)
            preexisting = reports / "BeforeRun-2026-12-09.ips"
            preexisting.write_text('{"bug_type":"309"}\n' + json.dumps({"procName": "BeforeRun"}))
            started = threading.Barrier(2, timeout=5)

            batch_started = 1_700_000_000.000
            worker_started = 1_700_000_000.004
            clock_ticks = iter((batch_started,))

            def fake_run(command, *, output=None, cancel_event=None):
                started.wait()
                if "crash-a" in command:
                    with preexisting.open("a") as f:
                        f.write("\n")
                    report = reports / "crash-a-bin-2026-12-09.ips"
                    payload = {"procName": "crash-a-bin", "procPath": "/tmp/harness/crash-a/build/crash-a-bin"}
                    report.write_text('{"bug_type":"309"}\n' + json.dumps(payload))
                    os.utime(report, (batch_started, batch_started))
                    return 134
                return 1

            real_lstat = Path.lstat

            def lstat_without_birthtime(path):
                st = real_lstat(path)
                if path.suffix == ".ips":
                    return SimpleNamespace(st_mode=st.st_mode, st_mtime=st.st_mtime)
                return st

            out = io.StringIO()
            with patch.dict(planner.os.environ, HOME=tmp, GITHUB_STEP_SUMMARY=""), \
                    patch.object(planner, "HARNESSES", entries), \
                    patch.object(planner, "check_preference_lock_coverage"), \
                    patch.object(planner, "harness_locks", return_value=nullcontext()), \
                    patch.object(planner, "run_harness", side_effect=fake_run), \
                    patch.object(planner.time, "time", side_effect=lambda: next(clock_ticks, worker_started)), \
                    patch.object(Path, "lstat", lstat_without_birthtime), \
                    patch.object(planner, "CRASH_REPORT_WAIT_SECONDS", 0.1), \
                    patch.object(planner, "CRASH_REPORT_QUIET_SECONDS", 0.02), \
                    patch.object(planner, "CRASH_REPORT_POLL_SECONDS", 0.01), \
                    redirect_stdout(out):
                rc = planner.cmd_run(SimpleNamespace(names=["CrashA,FailB"], shard="unit", jobs=2))

        self.assertEqual(rc, 1)
        text = out.getvalue()
        crasha_block = text.split("=== CrashA: ", 1)[1].split("=== CrashA: FAIL", 1)[0]
        self.assertIn("Process: crash-a-bin", crasha_block)
        self.assertNotIn("BeforeRun", text)
        self.assertNotIn("=== Unattributed crash reports:", text)


class GlobalSelection(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name)
        self.entries = [{"name": n, "dir": n, "run": n} for n in ("A", "B", "C")]
        self.index = [dict(h, always=False, deps=set(), weight=1) for h in self.entries]
        for key, value in (("REPO", root), ("HARNESSES", self.entries)):
            override = patch.object(planner, key, value)
            override.start()
            self.addCleanup(override.stop)
        for path in (planner.PLANNER_PATH, "harness/B/input", ".github/workflows/release.yml",
                     ".github/workflows/harness.yml", ".github/actions/test/action.yml"):
            (root / path).parent.mkdir(parents=True, exist_ok=True)
            (root / path).touch()
        self.source = root / planner.PLANNER_PATH
        self.source.write_bytes(self.registry(self.entries))

    def registry(self, entries):
        return ("HARNESSES = %r\n" % entries).encode()

    def selection(self, *paths):
        selected, _, reasons = planner.plan(self.index, list(paths), False)
        return [entry["name"] for entry in selected], " ".join(reasons)

    def with_base(self, old, *paths):
        with patch.object(planner, "read_base_planner", return_value=old):
            return self.selection(planner.PLANNER_PATH, *paths)

    def test_new_entry_and_path_selection(self):
        names, reason = self.with_base(self.registry(self.entries[1:]), "harness/B/input")
        self.assertEqual(names, ["A", "B"])
        self.assertIn("selects: A", reason)

    def test_entry_edits(self):
        for field, value in (("run", "other"), ("weight", 4), ("theos", True)):
            with self.subTest(field=field):
                old = [dict(self.entries[0], **{field: value}), *self.entries[1:]]
                self.assertEqual(self.with_base(self.registry(old))[0], ["A"])

    def test_removal(self):
        old = self.registry([*self.entries, {"name": "removed"}])
        self.assertEqual(self.with_base(old)[0], [])

    def test_reordered_common_entries_run_all(self):
        names, reason = self.with_base(self.registry(self.entries[::-1]))
        self.assertEqual(names, ["A", "B", "C"])
        self.assertIn("relative order", reason)

    def test_runtime_entry_derived_from_literal_runs_all(self):
        # C exists in the running registry but is derived rather than literal.
        derive = b"HARNESSES.append(dict(HARNESSES[0], name='C', dir='C'))\n"
        self.source.write_bytes(self.registry(self.entries[:2]) + derive)
        planner.HARNESSES[2]["run"] = "A"
        old = [dict(self.entries[0], run="old"), self.entries[1]]
        names, reason = self.with_base(self.registry(old) + derive)
        self.assertEqual(names, ["A", "B", "C"])
        self.assertIn("runtime HARNESSES", reason)

    def test_unsafe_comparison_on_either_side(self):
        valid = self.source.read_bytes()
        for bad in (valid.rstrip() + b"  # outside\n", b"HARNESSES = [entry()]\n",
                    b"HARNESSES = [{'name':'A', 'extra':set()}]\n",
                    self.registry(self.entries * 2), b"HARNESSES = ["):
            for old, new in ((bad, valid), (valid, bad)):
                with self.subTest(old=old, new=new):
                    self.source.write_bytes(new)
                    names, reason = self.with_base(old)
                    self.assertEqual(names, ["A", "B", "C"])
                    self.assertIn("run all:", reason)

    def test_missing_invalid_or_unreadable_base(self):
        for base in ("", "HEAD~1", "0" * 40):
            with self.subTest(base=base), patch.dict(planner.os.environ, HARNESS_PLAN_BASE=base):
                names, reason = self.selection(planner.PLANNER_PATH)
                self.assertEqual(names, ["A", "B", "C"])
                self.assertIn("run all:", reason)

    def test_github_paths(self):
        unrelated = ".github/workflows/release.yml"
        self.assertEqual(self.selection(unrelated)[0], [])
        self.index[1]["deps"].add(unrelated)
        self.assertEqual(self.selection(unrelated)[0], ["B"])
        for path in (".github/workflows/harness.yml", ".github/actions/test/action.yml"):
            self.assertEqual(self.selection(path)[0], ["A", "B", "C"])


class PreferenceLockCoverage(unittest.TestCase):
    def test_bare_check_isolated_from_bundled_and_distinct_outputs(self):
        def locks(name):
            return set(planner.harness_lock_resources(planner.find_harness(name, planner.HARNESSES)))
        for name in ("Local file Find Info", "Ad block hubs", "Player repeat transitions", "Update offline"):
            self.assertIn("prefs-check", locks(name), name)
        self.assertTrue(locks("Queue playing bars").isdisjoint(locks("Lyrics state and concurrent walk")))
        self.assertNotIn("prefs-check", locks("Queue playing bars"))
        self.assertNotIn("prefs-check", locks("Lyrics state and concurrent walk"))
        self.assertIn("prefs-state-check", locks("Lyrics state and concurrent walk") & locks("Moving artwork"))

    def test_repository_scripts_satisfy_preference_lock_audit(self):
        planner.check_preference_lock_coverage()


if __name__ == "__main__":
    unittest.main()
