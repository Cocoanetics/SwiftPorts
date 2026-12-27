#!/usr/bin/env python3
"""Prepare an SDK-matched simulator and bound discovery, boot and test launch."""

import codecs
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import re
import selectors
import signal
import subprocess
import sys
import threading
import time


DEVICE = "iPhone 16"
SIMULATOR_BOOT_TIMEOUT = 300
SIMULATOR_SHUTDOWN_TIMEOUT = 60
SIMULATOR_SERVICE_TIMEOUT = 30
DESTINATION_DISCOVERY_TIMEOUT = 300
PACKAGE_RESOLUTION_TIMEOUT = 1500
TEST_SESSION_TIMEOUT = 1500
TEST_ACTIVITY_TIMEOUT = 300
# A cold first boot keeps the runner busy for minutes before the first test.
TEST_LAUNCH_TIMEOUT = 900
# How long a signalled command gets to exit and close its output.
TERMINATION_TIMEOUT = 10
# Launchd jobs left off for the test boot. On image 20261216.0451.1, chronod
# started every WidgetKit extension and, with diagnosticd and apsd, left the
# runner with no idle CPU (#344). SpringBoard and testmanagerd stay enabled:
# XCTest uses them to launch the test runner. diskimagesiod is a host process
# and has no simulator job to disable.
DISABLED_BOOT_JOBS = (
    "com.apple.chronod",
    "com.apple.diagnosticd",
    "com.apple.apsd",
)
# The runner has three cores and little memory. Build no more than the test run
# needs: nothing reads the index store or debug symbols here (#344).
SMALLER_BUILD = (
    "-jobs", "2",
    "COMPILER_INDEX_STORE_ENABLE=NO",
    "ONLY_ACTIVE_ARCH=YES",
    "GCC_GENERATE_DEBUGGING_SYMBOLS=NO",
    "DEBUG_INFORMATION_FORMAT=dwarf",
)
TELEMETRY_INTERVAL = 30
# How long one telemetry command may take on a starved runner.
TELEMETRY_COMMAND_TIMEOUT = 20
TELEMETRY_FILE = "SwiftPorts-iOS-telemetry.log"  # Uploaded by swift.yml.


def wait_for_tests(process, command, timeout, activity_timeout, launch_timeout=None):
    """Stream test output, bounding the launch, inactivity and the complete session."""
    deadline = time.monotonic() + timeout
    activity_limit = launch_timeout or activity_timeout
    activity_deadline = time.monotonic() + activity_limit
    decoder = codecs.getincrementaldecoder("utf-8")(errors="replace")
    pending = ""
    # Swift Testing and XCTest progress, rather than generic Xcode diagnostics.
    activity = re.compile(r"(?:^|[◇✔✘] )(?:Test|Suite) .+ (?:started|passed|failed)\b"
                          r"|^Test (?:Case|Suite) '")
    with selectors.DefaultSelector() as selector:
        selector.register(process.stdout, selectors.EVENT_READ)
        while True:
            now = time.monotonic()
            if now >= deadline:
                raise subprocess.TimeoutExpired(command, timeout)
            if now >= activity_deadline:
                raise subprocess.TimeoutExpired(command, activity_limit)
            if not selector.select(min(deadline, activity_deadline) - now):
                continue
            chunk = os.read(process.stdout.fileno(), 65536)
            output = decoder.decode(chunk, final=not chunk)
            print(output, end="", flush=True)
            pending += output
            lines = pending.split("\n")
            pending = lines.pop()
            if any(activity.search(line) for line in lines):
                activity_limit = activity_timeout
                activity_deadline = time.monotonic() + activity_timeout
            if not chunk:
                # EOF can precede process exit; keep the remaining wait bounded.
                try:
                    process.wait(timeout=max(0, min(deadline, activity_deadline) - time.monotonic()))
                except subprocess.TimeoutExpired:
                    limit = timeout if deadline <= activity_deadline else activity_limit
                    raise subprocess.TimeoutExpired(command, limit)
                return


def signal_command(process, sig):
    """Signal the command's process group, or the command itself if macOS refuses the group."""
    try:
        os.killpg(process.pid, sig)
    except ProcessLookupError:
        pass
    except PermissionError:
        # macOS answers EPERM when every member of the group has exited or is
        # still exiting: a killed xcodebuild on a starved runner, or a command
        # whose helper in another session keeps its output open (#344).
        try:
            process.send_signal(sig)
        except OSError:
            pass


def stop(process):
    """Kill a timed-out command and collect what it printed, waiting only briefly."""
    signal_command(process, signal.SIGTERM)
    try:
        process.wait(timeout=TERMINATION_TIMEOUT)
    except subprocess.TimeoutExpired:
        pass
    # Include child test runners, which otherwise survive xcodebuild.
    signal_command(process, signal.SIGKILL)
    try:
        output, _ = process.communicate(timeout=TERMINATION_TIMEOUT)
    except subprocess.TimeoutExpired as error:
        # The command may still be exiting, or a helper can hold the pipe open.
        output = (error.output or b"").decode(errors="replace")
    return output


def run(*command, timeout=120, capture=False, test_activity_timeout=None, test_launch_timeout=None):
    print("+ " + " ".join(command), flush=True)
    process = subprocess.Popen(
        command, start_new_session=True, text=True,
        stdout=subprocess.PIPE if capture or test_activity_timeout else None,
        stderr=subprocess.STDOUT if capture or test_activity_timeout else None,
    )
    try:
        if test_activity_timeout:
            wait_for_tests(process, command, timeout, test_activity_timeout, test_launch_timeout)
            output = ""
        else:
            output, _ = process.communicate(timeout=timeout)
    except subprocess.TimeoutExpired as error:
        output = stop(process)
        if output:
            print(output, flush=True)
        inactive = error.timeout in (test_activity_timeout, test_launch_timeout)
        reason = " without test activity" if inactive else ""
        raise RuntimeError(f"Timed out after {error.timeout}s{reason}: {' '.join(command)}")
    finally:
        if process.stdout:
            process.stdout.close()
    if process.returncode:
        if output:
            print(output, flush=True)
        raise RuntimeError(f"Exit {process.returncode}: {' '.join(command)}")
    return (output or "").strip()


def measure(*command):
    """Return a telemetry command's output, or why there is none, without waiting long."""
    try:
        process = subprocess.Popen(command, start_new_session=True, text=True, errors="replace",
                                   stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    except OSError as error:
        return f"{command[0]} failed: {error}"
    try:
        return process.communicate(timeout=TELEMETRY_COMMAND_TIMEOUT)[0]
    except subprocess.TimeoutExpired:
        stop(process)
        return f"{command[0]} timed out after {TELEMETRY_COMMAND_TIMEOUT}s"
    finally:
        process.stdout.close()


def parse_processes(listing):
    """Parse `ps -o pid=,ppid=,%cpu=,rss=,time=,comm=`; executable paths may contain spaces."""
    processes = []
    for line in listing.splitlines():
        fields = line.split(None, 5)
        try:
            pid, ppid, cpu, rss = int(fields[0]), int(fields[1]), float(fields[2]), int(fields[3])
            processes.append({"pid": pid, "ppid": ppid, "cpu": cpu, "mb": rss // 1024,
                              "time": fields[4], "name": os.path.basename(fields[5])})
        except (IndexError, ValueError):
            continue
    return processes


def snapshot():
    """Measure the runner once: a one-line summary for the job log and the full details."""
    now = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    load = "/".join(f"{value:.0f}" for value in os.getloadavg())
    # `ps` and `vm_stat` read counters once. `top` timed out on the starved runner.
    memory = measure("sysctl", "vm.swapusage", "kern.memorystatus_vm_pressure_level")
    pages = measure("vm_stat")
    listing = measure("ps", "-Axo", "pid=,ppid=,%cpu=,rss=,time=,comm=")
    processes = parse_processes(listing)
    by_cpu = sorted(processes, key=lambda process: process["cpu"], reverse=True)[:10]
    by_memory = sorted(processes, key=lambda process: process["mb"], reverse=True)[:10]
    # Shows whether the jobs disabled for the boot really stay off.
    names = {job.rpartition(".")[2] for job in DISABLED_BOOT_JOBS}
    disabled = [process for process in processes if process["name"] in names]

    def table(title, rows):
        return [title] + ["{pid:>6} {ppid:>6} {cpu:>6.1f}% {mb:>6} MB {time:>10} {name}".format(**row)
                          for row in rows]

    details = "\n".join([f"=== {now} load {load}, {len(processes)} processes",
                         memory.strip(), pages.strip(),
                         *([] if processes else [listing.strip()]),
                         *table("Most CPU (pid, ppid, CPU, memory, CPU time, name):", by_cpu),
                         *table("Most memory:", by_memory),
                         *table("Jobs disabled for the simulator boot:", disabled)])

    def megabytes(label):
        size = re.search(r"page size of (\d+) bytes", pages)
        count = re.search(re.escape(label) + r":\s+(\d+)", pages)
        return int(count[1]) * int(size[1]) // 2**20 if size and count else "?"

    swapouts = re.search(r"Swapouts:\s+(\d+)", pages)
    summary = (f"[telemetry] {now} load {load}, free {megabytes('Pages free')} MB, "
               f"compressor {megabytes('Pages occupied by compressor')} MB, "
               f"swapouts {swapouts[1] if swapouts else '?'}; "
               "CPU: " + ", ".join(f"{row['name']} {row['cpu']:.0f}%" for row in by_cpu[:3])
               + "; memory: " + ", ".join(f"{row['name']} {row['mb']} MB" for row in by_memory[:3]))
    return summary, details


class Telemetry:
    """Record the runner's state every 30 s, from package resolution to the test run (#344).

    The file has the details. The job log gets one line per sample, because a
    runner that dies mid-build never uploads the file.
    """

    def __init__(self, path):
        self.path = path
        self.finished = threading.Event()
        # A daemon thread, so a stuck sample cannot keep the job alive.
        self.thread = threading.Thread(target=self.record, daemon=True)

    def record(self):
        while True:
            try:
                summary, details = snapshot()
                print(summary, flush=True)
                with open(self.path, "a", encoding="utf-8") as file:
                    file.write(details + "\n\n")
            except Exception as error:  # Telemetry must never decide the job's result.
                print(f"Telemetry failed: {error}", flush=True)
            if self.finished.wait(TELEMETRY_INTERVAL):
                return

    def __enter__(self):
        self.thread.start()
        return self

    def __exit__(self, *_):
        self.finished.set()
        self.thread.join(timeout=TERMINATION_TIMEOUT)


def version(value):
    # CoreSimulator may spell the SDK's 27.1 as 27.1.0.
    parts = [int(part) for part in value.split(".")]
    while len(parts) > 1 and parts[-1] == 0:
        parts.pop()
    return parts


def select_runtime(runtimes, sdk):
    """The runtime of the SDK's version that can run DEVICE.

    One version can be installed twice: the iPhone Duo has a runtime of its own
    that runs no other device, and it may come first in the list (#361).
    """
    for runtime in runtimes:
        if (runtime.get("isAvailable")
                and runtime["identifier"].startswith("com.apple.CoreSimulator.SimRuntime.iOS-")
                and version(runtime["version"]) == version(sdk)
                and any(device["name"] == DEVICE for device in runtime.get("supportedDeviceTypes", []))):
            return runtime["identifier"]
    raise RuntimeError(f"No available iOS runtime matches selected SDK {sdk} and runs an {DEVICE}")


def available_runtime(sdk):
    runtimes = json.loads(run("xcrun", "simctl", "list", "runtimes", "--json", capture=True))
    try:
        runtime = select_runtime(runtimes["runtimes"], sdk)
    except RuntimeError:
        return None
    print(f"Found available iOS {sdk} runtime: {runtime}", flush=True)
    return runtime


def prepare_simulator(udid):
    """Persist launchd overrides on this job's fresh device, then verify the test boot."""
    # --disabledJob is accepted by simctl but leaves these jobs enabled on the
    # affected image (#344). Disable them in launchd's persistent store instead.
    # Do this immediately after boot, before chronod starts the widget flood.
    run("xcrun", "simctl", "boot", udid, timeout=SIMULATOR_BOOT_TIMEOUT)
    for job in DISABLED_BOOT_JOBS:
        run("xcrun", "simctl", "spawn", udid, "launchctl", "disable", f"system/{job}",
            timeout=SIMULATOR_SERVICE_TIMEOUT)
    # Disabling prevents the next launch; it does not stop an existing process.
    run("xcrun", "simctl", "shutdown", udid, timeout=SIMULATOR_SHUTDOWN_TIMEOUT)
    run("xcrun", "simctl", "boot", udid, timeout=SIMULATOR_BOOT_TIMEOUT)
    disabled = run("xcrun", "simctl", "spawn", udid, "launchctl", "print-disabled", "system",
                   timeout=SIMULATOR_SERVICE_TIMEOUT, capture=True)
    listing = run("xcrun", "simctl", "spawn", udid, "launchctl", "list",
                  timeout=SIMULATOR_SERVICE_TIMEOUT, capture=True)
    print(disabled, flush=True)
    print(listing, flush=True)
    for job in DISABLED_BOOT_JOBS:
        if not re.search(r'"' + re.escape(job) + r'"\s*=>\s*true\b', disabled):
            raise RuntimeError(f"Simulator service is not disabled: {job}")
        for line in listing.splitlines():
            fields = line.split()
            if len(fields) == 3 and fields[2] == job and fields[0] != "-":
                raise RuntimeError(f"Disabled simulator service is still running: {job}")
    print("Verified disabled simulator services: " + ", ".join(DISABLED_BOOT_JOBS), flush=True)


def test():
    sdk = run("xcrun", "--sdk", "iphonesimulator", "--show-sdk-version", capture=True)
    runtime = available_runtime(sdk)
    if runtime is None:
        raise RuntimeError(f"No available iOS runtime matches selected SDK {sdk} and runs an {DEVICE}")
    # Runner images can contain devices created by a newer Xcode. Create one
    # with the selected Xcode so stale or incompatible image state is irrelevant.
    udid = run(
        "xcrun", "simctl", "create", "ci-iphone", DEVICE, runtime, capture=True,
    )
    print(f"Testing iOS SDK {sdk}, runtime {runtime}, simulator {udid}", flush=True)

    # Keep all Xcode products outside the checkout, including destination probes.
    build_root = Path(os.environ.get("RUNNER_TEMP", "/tmp")) / "SwiftPorts-iOS"
    common = ("xcodebuild", "-scheme", "SwiftPorts-Package",
              "-derivedDataPath", str(build_root / "DerivedData"))
    # A clean runner resolves and downloads the full package graph here. Keep
    # that work out of the shorter destination-discovery budget.
    run(*common, "-resolvePackageDependencies", timeout=PACKAGE_RESOLUTION_TIMEOUT)
    # The new device is an eligible destination while it is still shut down.
    destinations = run(
        *common, "-showdestinations", timeout=DESTINATION_DISCOVERY_TIMEOUT, capture=True,
    )
    print(destinations, flush=True)
    if not any(re.search(r"platform:iOS Simulator\s*[,}]", line)
               and re.search(r"id:" + re.escape(udid) + r"\s*[,}]", line)
               and "error:" not in line for line in destinations.splitlines()):
        raise RuntimeError(f"SDK {sdk} simulator {udid} is absent from eligible scheme destinations")
    destination = ("-destination", f"platform=iOS Simulator,id={udid}", "-destination-timeout", "60")
    run(*common, *destination, *SMALLER_BUILD, "build-for-testing", timeout=1500)
    # First-boot background work must not compete with package resolution or
    # compilation. Only prepare the simulator after the build succeeds (#344).
    # bootstatus hangs on some images; the test launch below is the readiness gate.
    prepare_simulator(udid)
    # This is also the readiness gate for the simulator finishing that boot, so
    # the first test activity may take fifteen minutes. Afterwards, bound silent
    # stalls to five minutes while active suites can run longer. Keep a separate
    # overall cap even if tests continually make progress.
    run(*common, *destination, "-parallel-testing-enabled", "NO",
        "test-without-building", timeout=TEST_SESSION_TIMEOUT,
        test_activity_timeout=TEST_ACTIVITY_TIMEOUT, test_launch_timeout=TEST_LAUNCH_TIMEOUT)
    # Leave the job's cleanup steps an idle runner. A failed run keeps the
    # simulator up, so the diagnostics see the load it causes.
    try:
        run("xcrun", "simctl", "shutdown", udid, timeout=SIMULATOR_SHUTDOWN_TIMEOUT)
    except (RuntimeError, OSError) as error:
        print(f"Simulator shutdown failed: {error}", flush=True)


def main():
    with Telemetry(Path(os.environ.get("RUNNER_TEMP", "/tmp")) / TELEMETRY_FILE):
        return test_and_diagnose()


def test_and_diagnose():
    image = f"{os.environ.get('ImageOS', 'unknown')} {os.environ.get('ImageVersion', 'unknown')}"
    print(f"Runner image: {image}", flush=True)
    try:
        test()
    except (RuntimeError, ValueError, KeyError, OSError) as error:
        print(f"::error::iOS Simulator CI failed on image {image}: {error}", flush=True)
        # Load, memory, swap and the busiest processes show what starves the runner.
        for command in (("top", "-l", "2", "-s", "1", "-n", "15", "-o", "cpu",
                         "-stats", "pid,ppid,command,cpu,mem,state,time"),
                        ("top", "-l", "1", "-n", "15", "-o", "mem",
                         "-stats", "pid,ppid,command,mem,cpu,state"),
                        ("xcrun", "simctl", "list", "runtimes"),
                        ("xcodebuild", "-showsdks"), ("xcode-select", "-p")):
            try:
                run(*command, timeout=30)
            except (RuntimeError, OSError) as diagnostic_error:
                print(f"Diagnostic failed: {diagnostic_error}", flush=True)
        return 1
    return 0


if __name__ == "__main__":
    if len(sys.argv) == 3 and sys.argv[1] == "--check-runtime":
        raise SystemExit(0 if available_runtime(sys.argv[2]) else 1)
    raise SystemExit(main())
