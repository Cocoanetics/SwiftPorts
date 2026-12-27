"""Regression checks for runner images carrying runtimes newer than Xcode."""

import contextlib
import errno
import importlib.util
import io
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest.mock import Mock, patch


spec = importlib.util.spec_from_file_location(
    "ci_ios_simulator", Path(__file__).with_name("ci-ios-simulator.py"),
)
ci = importlib.util.module_from_spec(spec)
spec.loader.exec_module(ci)
RUNTIME = "com.apple.CoreSimulator.SimRuntime.iOS-27-1"
UDID = "469F5BD3-0000-0000-0000-000000000000"


def runtime(version="27.1", available=True, devices=("iPhone 16", "iPhone 17"), suffix=""):
    return {"identifier": "com.apple.CoreSimulator.SimRuntime.iOS-" + version.replace(".", "-") + suffix,
            "version": version, "isAvailable": available,
            "supportedDeviceTypes": [{"name": name} for name in devices]}


def duo_runtime(version="27.1"):
    """The iPhone Duo's runtime: the same iOS version, but no other device."""
    return runtime(version, devices=("iPhone Duo",), suffix="-iPhone19-4")


class SimulatorTests(unittest.TestCase):
    def test_xcode_27_0_sdk_ignores_27_1_and_27_2_runtimes(self):
        self.assertEqual(ci.select_runtime(
            [runtime("27.2"), runtime("27.1"), runtime("27.0")], "27.0",
        ), "com.apple.CoreSimulator.SimRuntime.iOS-27-0")

    def test_sdk_match_wins_over_newer_runtime(self):
        self.assertEqual(ci.select_runtime([runtime("27.2"), runtime()], "27.1"), RUNTIME)
        self.assertEqual(ci.select_runtime([runtime()], "27.1.0"), RUNTIME)

    def test_missing_or_unavailable_match_fails(self):
        for runtimes in ([], [runtime("27.2")], [runtime(available=False)]):
            with self.subTest(runtimes=runtimes), self.assertRaisesRegex(RuntimeError, "SDK 27.1"):
                ci.select_runtime(runtimes, "27.1")

    def test_available_runtime_accepts_an_installed_match(self):
        runtimes = json.dumps({"runtimes": [runtime("27.2"), runtime("27.0")]})
        with patch.object(ci, "run", return_value=runtimes), contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(ci.available_runtime("27.0"),
                             "com.apple.CoreSimulator.SimRuntime.iOS-27-0")

    def test_available_runtime_rejects_a_missing_match(self):
        runtimes = json.dumps({"runtimes": [runtime("27.2"), runtime("27.0", available=False)]})
        with patch.object(ci, "run", return_value=runtimes), contextlib.redirect_stdout(io.StringIO()):
            self.assertIsNone(ci.available_runtime("27.0"))

    def test_runtime_of_another_device_is_skipped(self):
        self.assertEqual(ci.select_runtime([duo_runtime(), runtime()], "27.1"), RUNTIME)
        runtimes = json.dumps({"runtimes": [duo_runtime(), runtime()]})
        with patch.object(ci, "run", return_value=runtimes), contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(ci.available_runtime("27.1"), RUNTIME)

    def test_version_match_that_cannot_run_the_device_is_none(self):
        without_list = runtime()
        del without_list["supportedDeviceTypes"]
        for listed in (duo_runtime(), without_list):
            with self.subTest(listed=listed):
                with self.assertRaisesRegex(RuntimeError, "iPhone 16"):
                    ci.select_runtime([listed], "27.1")
                with patch.object(ci, "run", return_value=json.dumps({"runtimes": [listed]})):
                    self.assertIsNone(ci.available_runtime("27.1"))

    def simulate(self, *, destinations=None, fail=()):
        def run(*command, **kwargs):
            for word in fail:
                if word in command:
                    raise RuntimeError("Timed out: " + word)
            if "--show-sdk-version" in command:
                return "27.1"
            if "runtimes" in command:
                return json.dumps({"runtimes": [runtime("27.2"), duo_runtime(), runtime()]})
            if "devices" in command:
                return json.dumps({"devices": {
                    RUNTIME: [{"name": "iPhone 18 Pro", "udid": "seeded-image-device",
                               "state": "Shutdown", "isAvailable": True}],
                    runtime("27.2")["identifier"]: [{"name": "iPhone 17", "udid": "wrong",
                                                     "isAvailable": True}],
                }})
            if "print-disabled" in command:
                return "disabled services = {\n" + "".join(
                    f'    "{job}" => true\n' for job in ci.DISABLED_BOOT_JOBS) + "}"
            if command[-2:] == ("launchctl", "list"):
                return "PID Status Label\n" + "".join(
                    f"- 0 {job}\n" for job in ci.DISABLED_BOOT_JOBS)
            if "create" in command:
                return UDID
            if "-showdestinations" in command:
                return destinations if destinations is not None else (
                    "{ platform:iOS Simulator, arch:arm64, id:" + UDID + ", OS:27.1, name:iPhone 16 }")
            return ""
        return patch.object(ci, "run", side_effect=run)

    def test_simulator_boots_only_after_resolution_discovery_and_build(self):
        # Image 20261216.0451.1 slowed to a crawl minutes after the boot (#344).
        with self.simulate() as run, contextlib.redirect_stdout(io.StringIO()):
            ci.test()
        commands = [call.args for call in run.call_args_list]
        resolution = next(i for i, command in enumerate(commands)
                          if "-resolvePackageDependencies" in command)
        discovery = next(i for i, command in enumerate(commands) if "-showdestinations" in command)
        build = next(i for i, command in enumerate(commands) if "build-for-testing" in command)
        boot = next(i for i, command in enumerate(commands)
                    if command[:4] == ("xcrun", "simctl", "boot", UDID))
        test = next(i for i, command in enumerate(commands) if "test-without-building" in command)
        shutdown = max(i for i, command in enumerate(commands)
                       if command == ("xcrun", "simctl", "shutdown", UDID))
        self.assertLess(resolution, discovery)
        self.assertLess(discovery, build)
        self.assertLess(build, boot)
        self.assertLess(boot, test)
        self.assertEqual(shutdown, len(commands) - 1)
        self.assertEqual(run.call_args_list[boot].kwargs["timeout"], 300)
        self.assertFalse(any("bootstatus" in command for command in commands))
        self.assertEqual(run.call_args_list[resolution].kwargs["timeout"], 1500)
        self.assertEqual(run.call_args_list[discovery].kwargs["timeout"], 300)
        self.assertEqual(run.call_args_list[build].kwargs["timeout"], 1500)
        self.assertEqual(run.call_args_list[test].kwargs["timeout"], 1500)
        self.assertEqual(run.call_args_list[test].kwargs["test_activity_timeout"], 300)
        self.assertEqual(run.call_args_list[test].kwargs["test_launch_timeout"], 900)
        self.assertIn("platform=iOS Simulator,id=" + UDID, commands[test])
        self.assertEqual(run.call_args_list[shutdown].kwargs["timeout"], 60)

    def test_build_makes_only_what_the_test_run_needs(self):
        with self.simulate() as run, contextlib.redirect_stdout(io.StringIO()):
            ci.test()
        build = next(call.args for call in run.call_args_list if "build-for-testing" in call.args)
        self.assertEqual(build[build.index("-jobs") + 1], "2")
        for setting in ("COMPILER_INDEX_STORE_ENABLE=NO", "ONLY_ACTIVE_ARCH=YES",
                        "GCC_GENERATE_DEBUGGING_SYMBOLS=NO", "DEBUG_INFORMATION_FORMAT=dwarf"):
            self.assertIn(setting, build)

    def test_telemetry_keeps_sampling_through_the_build_and_the_test_run(self):
        sampled = threading.Event()
        covered = []

        def snapshot():
            sampled.set()
            return "[telemetry] summary", "=== details"

        with tempfile.TemporaryDirectory() as directory, self.simulate() as run:
            simulated = run.side_effect

            def observe(*command, **kwargs):
                for phase in ("build-for-testing", "test-without-building"):
                    if phase in command:
                        sampled.clear()
                        if sampled.wait(10):
                            covered.append(phase)
                return simulated(*command, **kwargs)

            run.side_effect = observe
            output = io.StringIO()
            with patch.object(ci, "snapshot", snapshot), patch.object(ci, "TELEMETRY_INTERVAL", 0.01), \
                    patch.dict(os.environ, {"RUNNER_TEMP": directory}), contextlib.redirect_stdout(output):
                self.assertEqual(ci.main(), 0)
            recorded = Path(directory, ci.TELEMETRY_FILE).read_text()
        self.assertEqual(covered, ["build-for-testing", "test-without-building"])
        self.assertIn("=== details", recorded)
        self.assertIn("[telemetry] summary", output.getvalue())

    def test_failing_telemetry_does_not_fail_the_job(self):
        output = io.StringIO()
        with tempfile.TemporaryDirectory() as directory, self.simulate(), \
                patch.object(ci, "snapshot", side_effect=OSError("no process table")), \
                patch.dict(os.environ, {"RUNNER_TEMP": directory}), contextlib.redirect_stdout(output):
            self.assertEqual(ci.main(), 0)
        self.assertIn("Telemetry failed: no process table", output.getvalue())

    def test_snapshot_reports_memory_swap_and_the_ten_largest_processes(self):
        listing = "".join(f"{pid} 1 {pid}.5 {pid * 1024} 0:01.00 /usr/bin/tool{pid}\n"
                          for pid in range(1, 21))
        listing += "30 24137 0.0 512 5:19.95 /Runtime Root/usr/libexec/apsd\n"
        outputs = {
            "sysctl": "vm.swapusage: total = 0.00M  used = 0.00M\n",
            "vm_stat": "Mach Virtual Memory Statistics: (page size of 16384 bytes)\n"
                       "Pages free:                     6400.\n"
                       "Pages occupied by compressor:  64000.\n"
                       "Swapouts:                        384.\n",
            "ps": listing,
        }
        with patch.object(ci, "measure", side_effect=lambda *command: outputs[command[0]]), \
                patch.object(ci.os, "getloadavg", return_value=(423.4, 412.0, 338.1)):
            summary, details = ci.snapshot()
        self.assertIn("load 423/412/338, free 100 MB, compressor 1000 MB, swapouts 384", summary)
        self.assertIn("CPU: tool20 20%", summary)
        self.assertIn("memory: tool20 20 MB", summary)
        self.assertIn("vm.swapusage", details)
        self.assertEqual(details.count("tool11"), 2)
        self.assertNotIn("tool10", details)
        self.assertIn("apsd", details.split("Jobs disabled for the simulator boot:")[1])

    def test_stuck_telemetry_command_is_bounded(self):
        with patch.object(ci, "TELEMETRY_COMMAND_TIMEOUT", 0.05):
            self.assertIn("timed out after 0.05s",
                          ci.measure(sys.executable, "-c", "import time; time.sleep(30)"))
        self.assertIn("missing-tool failed", ci.measure("missing-tool"))

    def test_boot_persists_overrides_and_verifies_services_before_testing(self):
        with self.simulate() as run, contextlib.redirect_stdout(io.StringIO()):
            ci.test()
        commands = [call.args for call in run.call_args_list]
        boot = ("xcrun", "simctl", "boot", UDID)
        first = commands.index(boot)
        expected = [boot] + [
            ("xcrun", "simctl", "spawn", UDID, "launchctl", "disable", f"system/{job}")
            for job in ci.DISABLED_BOOT_JOBS
        ] + [
            ("xcrun", "simctl", "shutdown", UDID), boot,
            ("xcrun", "simctl", "spawn", UDID, "launchctl", "print-disabled", "system"),
            ("xcrun", "simctl", "spawn", UDID, "launchctl", "list"),
        ]
        self.assertEqual(commands[first:first + len(expected)], expected)
        self.assertIn("test-without-building", commands[first + len(expected)])
        for call in run.call_args_list:
            if "spawn" in call.args:
                self.assertEqual(call.kwargs["timeout"], 30)

    def test_missing_false_or_running_override_stops_before_tests(self):
        for job in ci.DISABLED_BOOT_JOBS:
            for state in ("missing", "false", "running"):
                with self.subTest(job=job, state=state), self.simulate() as run:
                    simulated = run.side_effect

                    def observe(*command, **kwargs):
                        output = simulated(*command, **kwargs)
                        if "print-disabled" in command:
                            if state == "missing":
                                output = output.replace(f'"{job}" => true', "")
                            elif state == "false":
                                output = output.replace(f'"{job}" => true', f'"{job}" => false')
                        if command[-2:] == ("launchctl", "list") and state == "running":
                            output = output.replace(f"- 0 {job}", f"123 0 {job}")
                        return output

                    run.side_effect = observe
                    with contextlib.redirect_stdout(io.StringIO()), self.assertRaisesRegex(RuntimeError, job):
                        ci.test()
                    self.assertFalse(any("test-without-building" in call.args for call in run.call_args_list))

    def test_preparation_failure_stops_before_tests(self):
        for fail in ("disable", "shutdown", "print-disabled", "list"):
            with self.subTest(fail=fail), self.simulate(fail=(fail,)) as run:
                # 'list' also matches runtime discovery; either way no tests may run.
                with contextlib.redirect_stdout(io.StringIO()), self.assertRaises(RuntimeError):
                    ci.test()
                self.assertFalse(any("test-without-building" in call.args for call in run.call_args_list))

    def test_failures_before_the_test_run_never_boot_the_simulator(self):
        for fail in ("-resolvePackageDependencies", "-showdestinations", "build-for-testing"):
            with self.subTest(fail=fail), self.simulate(fail=(fail,)) as run:
                with contextlib.redirect_stdout(io.StringIO()), self.assertRaisesRegex(RuntimeError, fail):
                    ci.test()
                self.assertFalse(any("boot" in call.args for call in run.call_args_list))

    def test_failed_test_run_leaves_the_simulator_up_for_diagnostics(self):
        with self.simulate(fail=("test-without-building",)) as run:
            with contextlib.redirect_stdout(io.StringIO()), self.assertRaises(RuntimeError):
                ci.test()
        self.assertEqual(sum("shutdown" in call.args for call in run.call_args_list), 1)

    def test_shutdown_failure_does_not_fail_a_passing_run(self):
        output = io.StringIO()
        with self.simulate() as run, contextlib.redirect_stdout(output):
            simulated = run.side_effect
            shutdowns = 0

            def observe(*command, **kwargs):
                nonlocal shutdowns
                if "shutdown" in command:
                    shutdowns += 1
                    if shutdowns == 2:
                        raise RuntimeError("Timed out: shutdown")
                return simulated(*command, **kwargs)

            run.side_effect = observe
            ci.test()
        self.assertIn("Simulator shutdown failed: Timed out: shutdown", output.getvalue())

    def test_creates_fresh_device_on_matched_runtime(self):
        with self.simulate() as run, contextlib.redirect_stdout(io.StringIO()):
            ci.test()
        run.assert_any_call("xcrun", "simctl", "create", "ci-iphone", "iPhone 16", RUNTIME, capture=True)
        self.assertFalse(any("devices" in call.args for call in run.call_args_list))

    def test_absent_or_ineligible_destination_stops_before_build(self):
        for destinations in ("{ platform:macOS, id:" + UDID + " }",
                             "{ platform:iOS Simulator, id:another-device }",
                             "{ platform:iOS Simulator, id:" + UDID + ", error:unavailable }"):
            with self.subTest(destinations=destinations), self.simulate(destinations=destinations) as run:
                with contextlib.redirect_stdout(io.StringIO()), self.assertRaisesRegex(RuntimeError, "absent"):
                    ci.test()
                self.assertFalse(any("build-for-testing" in call.args for call in run.call_args_list))
                self.assertFalse(any("boot" in call.args for call in run.call_args_list))

    def test_failure_reports_image_and_diagnostics(self):
        for fail in ("boot", "-resolvePackageDependencies",
                     "-showdestinations", "build-for-testing", "test-without-building"):
            output = io.StringIO()
            with self.simulate(fail=(fail,)) as run, patch.object(ci, "Telemetry"), \
                    patch.dict(os.environ, {"ImageVersion": "20261119.0378.1"}):
                with contextlib.redirect_stdout(output):
                    self.assertEqual(ci.main(), 1)
            self.assertIn("::error::", output.getvalue())
            self.assertIn("20261119.0378.1", output.getvalue())
            self.assertEqual(sum(call.args[0] == "top" and call.kwargs == {"timeout": 30}
                                 for call in run.call_args_list), 2)
            run.assert_any_call("xcrun", "simctl", "list", "runtimes", timeout=30)
            run.assert_any_call("xcodebuild", "-showsdks", timeout=30)
            run.assert_any_call("xcode-select", "-p", timeout=30)

    def test_command_timeout_reaps_process(self):
        processes = []
        popen = subprocess.Popen

        def start(*args, **kwargs):
            process = popen(*args, **kwargs)
            processes.append(process)
            return process

        for activity_timeout in (None, 0.05):
            with self.subTest(activity_timeout=activity_timeout):
                with contextlib.redirect_stdout(io.StringIO()), patch.object(ci.subprocess, "Popen", side_effect=start):
                    with self.assertRaisesRegex(RuntimeError, "Timed out"):
                        ci.run(sys.executable, "-c", "import time; time.sleep(30)",
                               timeout=1 if activity_timeout else 0.05,
                               test_activity_timeout=activity_timeout, capture=True)
                self.assertIsNotNone(processes[-1].returncode)

    def test_timeout_signals_the_command_itself_when_its_group_is_refused(self):
        processes = []
        popen = subprocess.Popen

        def start(*args, **kwargs):
            process = popen(*args, **kwargs)
            processes.append(process)
            return process

        refused = Mock(side_effect=PermissionError(errno.EPERM, "Operation not permitted"))
        for activity_timeout in (None, 0.05):
            with self.subTest(activity_timeout=activity_timeout):
                with contextlib.redirect_stdout(io.StringIO()), patch.object(ci.subprocess, "Popen", side_effect=start), \
                        patch.object(ci.os, "killpg", refused):
                    with self.assertRaisesRegex(RuntimeError, "Timed out"):
                        ci.run(sys.executable, "-c", "import time; time.sleep(30)",
                               timeout=1 if activity_timeout else 0.05,
                               test_activity_timeout=activity_timeout, capture=True)
                self.assertEqual(processes[-1].returncode, -signal.SIGTERM)
                self.assertEqual([call.args[1] for call in refused.call_args_list[-2:]],
                                 [signal.SIGTERM, signal.SIGKILL])

    def test_timeout_survives_a_group_macos_refuses_to_signal(self):
        # The command exits but a helper it started in another session keeps its
        # output pipe open. The unreaped command is then its group's only member,
        # and macOS refuses to signal that group with EPERM (#344).
        killpg = os.killpg
        refused = []

        def observe(pid, sig):
            try:
                killpg(pid, sig)
            except PermissionError:
                refused.append(sig)
                raise

        with tempfile.TemporaryDirectory() as directory:
            helper_pid = Path(directory, "helper.pid")
            command = (sys.executable, "-c",
                       "import pathlib, subprocess, sys; helper = subprocess.Popen("
                       "[sys.executable, '-c', 'import time; time.sleep(60)'], start_new_session=True); "
                       f"pathlib.Path({str(helper_pid)!r}).write_text(str(helper.pid))")
            started = time.monotonic()
            try:
                with contextlib.redirect_stdout(io.StringIO()), patch.object(ci.os, "killpg", observe), \
                        patch.object(ci, "TERMINATION_TIMEOUT", 0.5):
                    with self.assertRaisesRegex(RuntimeError, "Timed out after 2s"):
                        ci.run(*command, timeout=2, capture=True)
            finally:
                if helper_pid.exists():
                    os.kill(int(helper_pid.read_text()), signal.SIGKILL)
        self.assertLess(time.monotonic() - started, 10)
        if sys.platform == "darwin":
            self.assertEqual(refused, [signal.SIGTERM])

    def test_timeout_handler_bounds_every_wait_for_a_command_that_never_exits(self):
        # On a starved runner a killed xcodebuild can stay mid-exit: no signal
        # reaches it, it does not exit and it does not close its output.
        refused = PermissionError(errno.EPERM, "Operation not permitted")
        process = Mock(pid=4242, stdout=None)
        process.communicate.side_effect = subprocess.TimeoutExpired(("xcodebuild",), 1500)
        process.wait.side_effect = subprocess.TimeoutExpired(("xcodebuild",), ci.TERMINATION_TIMEOUT)
        process.send_signal.side_effect = refused
        with contextlib.redirect_stdout(io.StringIO()), patch.object(ci.subprocess, "Popen", return_value=process), \
                patch.object(ci.os, "killpg", side_effect=refused):
            with self.assertRaisesRegex(RuntimeError, "Timed out after 1500s: xcodebuild"):
                ci.run("xcodebuild", "-resolvePackageDependencies", timeout=1500)
        self.assertEqual([call.args[0] for call in process.send_signal.call_args_list],
                         [signal.SIGTERM, signal.SIGKILL])
        waits = process.wait.call_args_list + process.communicate.call_args_list
        self.assertEqual(len(waits), 3)
        self.assertTrue(all(call.kwargs.get("timeout") is not None for call in waits))

    def test_monitored_command_streams_output_and_preserves_exit_status(self):
        for status in (0, 7):
            output = io.StringIO()
            command = (sys.executable, "-c",
                       "import sys; print('◇ Test bridge() started.'); "
                       f"print('runner diagnostic', file=sys.stderr); sys.exit({status})")
            with self.subTest(status=status), contextlib.redirect_stdout(output):
                if status:
                    with self.assertRaisesRegex(RuntimeError, "Exit 7"):
                        ci.run(*command, timeout=5, test_activity_timeout=1)
                else:
                    ci.run(*command, timeout=5, test_activity_timeout=1)
            self.assertIn("◇ Test bridge() started.", output.getvalue())
            self.assertIn("runner diagnostic", output.getvalue())

    @contextlib.contextmanager
    def simulate_test_session(self, events):
        """Drive pipe readiness and a monotonic clock without real five-minute waits."""
        clock = [0]
        chunks = []

        def select(timeout):
            if events and events[0][0] <= clock[0] + timeout:
                when, chunk = events.pop(0)
                clock[0] = when
                chunks.append(chunk)
                return [True]
            clock[0] += timeout
            return []

        selector = Mock()
        selector.select.side_effect = select
        process = Mock()
        output = io.StringIO()
        with patch.object(ci.time, "monotonic", side_effect=lambda: clock[0]), \
                patch.object(ci.selectors, "DefaultSelector") as factory, \
                patch.object(ci.os, "read", side_effect=lambda *args: chunks.pop(0)), \
                contextlib.redirect_stdout(output):
            factory.return_value.__enter__.return_value = selector
            yield process, clock, output

    def test_active_session_can_exceed_five_minutes(self):
        events = [(100, '◇ Suite "GitKitSSHBridge threading" started.\n'.encode()),
                  (350, '◇ Test bridge() started.\n'.encode()),
                  (600, '✔ Test bridge() passed after 250 seconds.\n'.encode()),
                  (650, b"")]
        with self.simulate_test_session(events) as (process, clock, output):
            ci.wait_for_tests(process, ("xcodebuild",), 1500, 300)
            self.assertEqual(clock[0], 650)
            self.assertIn("passed after 250 seconds", output.getvalue())

    def test_silent_launch_fails_within_five_minutes(self):
        with self.simulate_test_session([]) as (process, clock, _):
            with self.assertRaises(subprocess.TimeoutExpired) as error:
                ci.wait_for_tests(process, ("xcodebuild",), 1500, 300)
            self.assertEqual(error.exception.timeout, 300)
            self.assertEqual(clock[0], 300)

    def test_cold_boot_may_use_the_launch_allowance_before_the_first_test(self):
        # Job 154750930198: nothing ran for five minutes after a cold boot (#344).
        events = [(600, '◇ Test run started.\n'.encode()), (700, b"")]
        with self.simulate_test_session(events) as (process, clock, _):
            ci.wait_for_tests(process, ("xcodebuild",), 1500, 300, 900)
            self.assertEqual(clock[0], 700)

    def test_silent_cold_launch_fails_after_the_launch_allowance(self):
        with self.simulate_test_session([]) as (process, clock, _):
            with self.assertRaises(subprocess.TimeoutExpired) as error:
                ci.wait_for_tests(process, ("xcodebuild",), 1500, 300, 900)
            self.assertEqual(error.exception.timeout, 900)
            self.assertEqual(clock[0], 900)

    def test_stall_after_the_first_test_keeps_the_activity_timeout(self):
        events = [(600, b"Test Case '-[Tests bridge]' started.\n")]
        with self.simulate_test_session(events) as (process, clock, _):
            with self.assertRaises(subprocess.TimeoutExpired) as error:
                ci.wait_for_tests(process, ("xcodebuild",), 1500, 300, 900)
            self.assertEqual(error.exception.timeout, 300)
            self.assertEqual(clock[0], 900)

    def test_silent_launch_reports_missing_test_activity(self):
        with contextlib.redirect_stdout(io.StringIO()):
            with self.assertRaisesRegex(RuntimeError, r"Timed out after 0\.1s without test activity"):
                ci.run(sys.executable, "-c", "import time; time.sleep(30)", timeout=5,
                       test_activity_timeout=0.05, test_launch_timeout=0.1)

    def test_xcode_diagnostics_do_not_extend_launch_timeout(self):
        events = [(100, b"Preparing test runner\n"), (250, b"Simulator diagnostics\n")]
        with self.simulate_test_session(events) as (process, clock, _):
            with self.assertRaises(subprocess.TimeoutExpired):
                ci.wait_for_tests(process, ("xcodebuild",), 1500, 300)
            self.assertEqual(clock[0], 300)

    def test_stalled_session_fails_after_five_minutes_without_activity(self):
        events = [(100, b"Test Case '-[Tests bridge]' started.\n")]
        with self.simulate_test_session(events) as (process, clock, _):
            with self.assertRaises(subprocess.TimeoutExpired):
                ci.wait_for_tests(process, ("xcodebuild",), 1500, 300)
            self.assertEqual(clock[0], 400)

    def test_active_session_still_has_an_overall_bound(self):
        events = [(when, b"Test Case '-[Tests bridge]' passed.\n")
                  for when in range(100, 1600, 100)]
        with self.simulate_test_session(events) as (process, clock, _):
            with self.assertRaises(subprocess.TimeoutExpired) as error:
                ci.wait_for_tests(process, ("xcodebuild",), 1500, 300)
            self.assertEqual(error.exception.timeout, 1500)
            self.assertEqual(clock[0], 1500)

    def test_activity_split_across_pipe_reads_is_recognized(self):
        events = [(100, b'\xe2'), (150, b'\x97\x87 Test bridge() star'),
                  (200, b'ted.\n'), (450, b"")]
        with self.simulate_test_session(events) as (process, clock, output):
            ci.wait_for_tests(process, ("xcodebuild",), 1500, 300)
            self.assertEqual(clock[0], 450)
            self.assertEqual(output.getvalue(), "◇ Test bridge() started.\n")

    def test_closed_output_does_not_remove_timeout(self):
        with self.simulate_test_session([(100, b"")]) as (process, _, _):
            process.wait.side_effect = subprocess.TimeoutExpired(("xcodebuild",), 200)
            with self.assertRaises(subprocess.TimeoutExpired) as error:
                ci.wait_for_tests(process, ("xcodebuild",), 1500, 300)
            process.wait.assert_called_once_with(timeout=200)
            self.assertEqual(error.exception.timeout, 300)


if __name__ == "__main__":
    unittest.main()
