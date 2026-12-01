#!/usr/bin/env python3
"""Run an explicit UI selection on the local desktop; retain every attempt."""
from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import plistlib
import signal
import subprocess
import sys
import time

SELECTOR = re.compile(r"TraceUITests/[A-Za-z_][A-Za-z_0-9]*/test[A-Za-z_0-9]+")


def load_selection(path: Path) -> list[str]:
    values = json.loads(path.read_text())
    if not isinstance(values, list) or not values:
        raise ValueError("Selection must be a nonempty JSON array of exact UI test identifiers")
    if any(not isinstance(v, str) or not SELECTOR.fullmatch(v) for v in values):
        raise ValueError("Use exact TraceUITests/Class/testMethod identifiers, without wildcards")
    if len(values) != len(set(values)):
        raise ValueError("Selection contains duplicate identifiers")
    return values


def discovered_identifiers(value: object) -> set[str]:
    if not isinstance(value, dict):
        raise ValueError("Compiled discovery must be a JSON object")
    result: set[str] = set()

    def visit(node: object, target: str = "", cls: str = "") -> None:
        if isinstance(node, list):
            for child in node:
                visit(child, target, cls)
        elif isinstance(node, dict):
            kind, name = node.get("kind"), node.get("name", "")
            if not isinstance(name, str):
                raise ValueError("Discovery names must be strings")
            if kind == "target":
                target = name
            elif kind == "class":
                cls = name
            elif kind == "test" and target and cls:
                result.add(f"{target}/{cls}/{name.removesuffix('()')}")
            for key in ("values", "children"):
                children = node.get(key, [])
                if not isinstance(children, list):
                    raise ValueError("Discovery children must be arrays")
                visit(children, target, cls)
        else:
            raise ValueError("Discovery entries must be objects")

    visit(value)
    return result


def validate_summary(summary: object) -> None:
    if not isinstance(summary, dict):
        raise ValueError("XCTest summary must be a JSON object")
    for key in ("passedTests", "failedTests", "skippedTests"):
        count = summary.get(key, 0)
        if type(count) is not int or count < 0:
            raise ValueError(f"XCTest {key} must be a nonnegative integer")


def require_executed(summary: object) -> None:
    validate_summary(summary)
    if summary.get("passedTests", 0) < 1 or summary.get("failedTests", 0) or summary.get("skippedTests", 0):
        raise ValueError("Selected test did not execute and pass without skips: " + json.dumps(summary))


class RunInterrupted(Exception):
    def __init__(self, signum: int):
        self.signum = signum
        super().__init__(f"Interrupted by {signal.Signals(signum).name}")


def error_description(error: BaseException) -> str:
    return f"{type(error).__name__}: {str(error) or ('Interrupted by SIGINT' if isinstance(error, KeyboardInterrupt) else 'No further details')}"


def capture_inputs(repo: Path, *, vendor: bool = False, runner=None) -> dict:
    check = runner.check_cancelled if runner is not None else lambda: None
    def git(*args: str) -> bytes:
        check()
        if runner is not None:
            return runner.capture("inputs", ["git", *args], 30, cwd=repo)
        return subprocess.check_output(["git", *args], cwd=repo, timeout=30)
    files, submodules = {}, {}
    for entry in git("ls-files", "--stage", "-z").split(b"\0"):
        if not entry:
            continue
        check()
        metadata, name = entry.split(b"\t", 1)
        mode, blob, stage = metadata.decode().split()
        name = os.fsdecode(name)
        path = repo / name
        if stage != "0":
            raise ValueError("Unmerged input: " + name)
        if mode == "160000":
            initialized = path.is_dir() and (path / ".git").exists()
            if initialized:
                boundary_bytes = (runner.capture("inputs", ["git", "rev-parse", "--show-toplevel"], 30, cwd=path)
                    if runner is not None else subprocess.check_output(["git", "rev-parse", "--show-toplevel"], cwd=path, timeout=30))
                boundary = Path(boundary_bytes.decode().strip())
                initialized = boundary.resolve() == path.resolve()
            submodules[name] = {"initialized": initialized, "gitlink": blob}
            if initialized:
                submodules[name]["inputs"] = capture_inputs(path, vendor=True, runner=runner)
        else:
            digest = (hashlib.sha256(os.fsencode(os.readlink(path))).hexdigest() if path.is_symlink()
                else file_sha256(path, check_cancelled=check) if path.is_file() else hashlib.sha256(b"").hexdigest())
            files[name] = {"mode": mode, "present": path.exists() or path.is_symlink(), "sha256": digest}
    untracked = {}
    for raw in git("ls-files", "--others", "--exclude-standard", "-z").split(b"\0"):
        if not raw:
            continue
        check()
        name = os.fsdecode(raw)
        path = repo / name
        if (vendor or name.split("/")[0] in ("Sources", "Tests", "Scripts")) and "__pycache__" not in path.parts:
            if path.is_file() and not path.is_symlink():
                untracked[name] = file_sha256(path, check_cancelled=check)
    return {"revision": git("rev-parse", "HEAD").decode().strip(), "files": files,
            "untrackedInputs": untracked, "submodules": submodules,
            "trackedDiffSHA256": hashlib.sha256(git("diff", "HEAD", "--binary")).hexdigest()}


class CleanupFailed(Exception):
    """Cleanup could not be confirmed; do not start another desktop command."""


def process_group_members(group: int) -> list[dict]:
    # ps is diagnostic-only, bounded, and never runs via the desktop command
    # runner. lstart distinguishes PID reuse across successive snapshots.
    value = subprocess.run(["/bin/ps", "-axo", "pid=,ppid=,pgid=,uid=,stat=,lstart="],
        capture_output=True, text=True, timeout=2, check=True, env={**os.environ, "LC_ALL": "C"})
    result = []
    for line in value.stdout.splitlines():
        fields = line.split(None, 5)
        if len(fields) != 6:
            raise CleanupFailed("Malformed process-state snapshot")
        pid, parent, pgid, uid = map(int, fields[:4])
        if pgid == group:
            result.append({"pid": pid, "parent": parent, "uid": uid,
                "state": fields[4], "start": fields[5]})
    return result


def cleanup_child(child: subprocess.Popen) -> None:
    try:
        _cleanup_child(child)
    except Exception as error:
        raise CleanupFailed(f"Could not confirm cleanup of process group {child.pid}: {error}") from error


def _cleanup_child(child: subprocess.Popen) -> None:
    known = set()
    anchor = None

    def inspect() -> bool:
        nonlocal anchor
        # poll()/wait() can release the PID which pins ownership of this PGID.
        # Keep the direct child unreaped until every live member has retired,
        # including descendants created by a TERM handler between snapshots.
        members = process_group_members(child.pid)
        live = [member for member in members if not member["state"].startswith("Z")]
        leader = next((member for member in members if member["pid"] == child.pid), None)
        if child.returncode is None:
            if leader is not None:
                identity = (leader["pid"], leader["start"])
                if anchor is not None and identity != anchor:
                    raise CleanupFailed("Process-group leader identity was recycled")
                if leader["parent"] != os.getpid():
                    raise CleanupFailed("Unreaped leader is not our direct child")
                if any(member["uid"] != os.getuid() for member in members):
                    raise CleanupFailed("Process group contains a different user")
                anchor = identity
                known.update((member["pid"], member["start"]) for member in members)
            elif live:
                raise CleanupFailed("Unreaped process-group ownership could not be verified")
            if not live:
                child.wait(timeout=2)
                remaining = process_group_members(child.pid)
                if any(not member["state"].startswith("Z") for member in remaining):
                    raise CleanupFailed("Live membership appeared after final child join")
                return True
        else:
            if not live:
                return True
            if leader is not None and not leader["state"].startswith("Z"):
                raise CleanupFailed("Process-group leader identity was recycled")
            # Never adopt an already-reaped group's strangers. An external
            # waiter may have retired our leader; only previously proved
            # identities and their still-observed ancestry remain admissible.
            pending = list(live)
            while pending:
                old_count = len(pending)
                live_known = {m["pid"] for m in live if (m["pid"], m["start"]) in known}
                for member in pending[:]:
                    identity = (member["pid"], member["start"])
                    if member["uid"] == os.getuid() and (identity in known or member["parent"] in live_known):
                        known.add(identity)
                        pending.remove(member)
                if len(pending) == old_count:
                    raise CleanupFailed("Live process-group membership could not be verified")
        return False

    for signum, allowance in ((signal.SIGTERM, 10), (signal.SIGKILL, 5)):
        if inspect():
            return
        try:
            os.killpg(child.pid, signum)
        except ProcessLookupError:
            pass
        except PermissionError:
            if inspect():
                return
            raise CleanupFailed("Permission denied for a verified live process group")
        deadline = time.monotonic() + allowance
        while time.monotonic() < deadline:
            if inspect():
                return
            time.sleep(.02)
    raise CleanupFailed("Command or process group remains after bounded SIGKILL cleanup")


def prepared_manifest(derived: Path, sdk: str, *, check_cancelled=lambda: None) -> Path:
    check_cancelled()
    expected = derived / "Build/Products" / f"Trace_macosx{sdk}-arm64.xctestrun"
    if not expected.is_file():
        raise ValueError("Compatible prepared UI manifest not found: " + str(expected) + "; prepare the full build first")
    value = plistlib.loads(expected.read_bytes())
    check_cancelled()
    configurations = value.get("TestConfigurations", [])
    targets = [value["TraceUITests"]] if "TraceUITests" in value else [
        target for config in configurations for target in config.get("TestTargets", [])
        if target.get("BlueprintName") == "TraceUITests"]
    if len(targets) != 1:
        raise ValueError("Prepared manifest must identify one TraceUITests target: " + str(expected))
    target = targets[0]
    for key in ("TestHostPath", "UITargetAppPath"):
        check_cancelled()
        path = target.get(key, "")
        if not isinstance(path, str) or not path.startswith("__TESTROOT__/Debug/"):
            raise ValueError("Prepared UI products must use Debug configuration: " + key)
        product = expected.parent / path.removeprefix("__TESTROOT__/")
        product.resolve().relative_to((expected.parent / "Debug").resolve())
        if not product.exists():
            raise ValueError("Prepared UI product is missing: " + path)
    host = expected.parent / target["TestHostPath"].removeprefix("__TESTROOT__/")
    referenced = [target.get("TestBundlePath", "")] + target.get("DependentProductPaths", [])
    for path in referenced:
        check_cancelled()
        if not isinstance(path, str):
            raise ValueError("Invalid prepared dependency path")
        if path.startswith("__TESTHOST__/"):
            product = host / path.removeprefix("__TESTHOST__/")
        elif path.startswith("__TESTROOT__/Debug/"):
            product = expected.parent / path.removeprefix("__TESTROOT__/")
        else:
            raise ValueError("Prepared dependency must belong to the Debug products: " + path)
        product.resolve().relative_to((expected.parent / "Debug").resolve())
        if not product.exists():
            raise ValueError("Prepared UI dependency is missing: " + path)
    check_cancelled()
    return expected


INCOMPLETE_AFTER_INTERRUPTION = "not completed after interruption"


def file_sha256(path: Path, *, check_cancelled=lambda: None) -> str:
    digest = hashlib.sha256()
    check_cancelled()
    with path.open("rb") as stream:
        while True:
            check_cancelled()
            block = stream.read(1024 * 1024)
            check_cancelled()
            if not block:
                break
            digest.update(block)
    return digest.hexdigest()


def manifest_hashes(derived: Path, *, check_cancelled=lambda: None) -> dict[str, str]:
    products = derived / "Build/Products"
    result = {}
    check_cancelled()
    for path in sorted(products.glob("*.xctestrun")):
        check_cancelled()
        result[path.relative_to(products).as_posix()] = file_sha256(path, check_cancelled=check_cancelled)
    check_cancelled()
    return result


PREPARATION_RECEIPT = "prepared-ui-build.json"


def native_inputs(inputs: dict) -> dict:
    # Revision and documentation can differ while every native/build input is identical.
    files = {name: value for name, value in inputs.get("files", {}).items()
             if not name.startswith(("docs/", "reviews_triage/", ".github/")) and not name.endswith(".md")}
    return {"files": files, "untrackedInputs": inputs.get("untrackedInputs", {}),
            "submodules": inputs.get("submodules", {})}


def product_hashes(derived: Path, *, check_cancelled=lambda: None) -> dict:
    check_cancelled()
    products = derived / "Build/Products"
    debug = products / "Debug"
    if not debug.is_dir():
        raise ValueError("Prepared Debug products are missing")
    result = {}
    def walk_error(error):
        raise error
    check_cancelled()
    for directory, directories, files in os.walk(debug, followlinks=False, onerror=walk_error):
        check_cancelled()
        directories.sort()
        files.sort()
        for leaf in directories + files:
            check_cancelled()
            path = Path(directory) / leaf
            name = path.relative_to(products).as_posix()
            if path.is_symlink():
                path.resolve(strict=True).relative_to(products.resolve())
                result[name] = {"symlink": os.readlink(path)}
            elif path.is_file():
                result[name] = {"sha256": file_sha256(path, check_cancelled=check_cancelled),
                                "mode": path.stat().st_mode & 0o777}
    if not result:
        raise ValueError("Prepared Debug product inventory is empty")
    return {"products": result, "manifests": manifest_hashes(derived, check_cancelled=check_cancelled)}


def build_context(runner, sdk: str) -> dict:
    return {"configuration": "Debug", "architecture": "arm64", "sdk": sdk,
            "toolchain": runner.receipt["toolchain"], "developerDirectory": os.environ.get("DEVELOPER_DIR", "default")}


def record_preparation(derived: Path, inputs: dict, context: dict, *, check_cancelled=lambda: None) -> dict:
    check_cancelled()
    receipt = {"format": 2, "revision": inputs["revision"], "nativeInputs": native_inputs(inputs),
               "context": context, "artifacts": product_hashes(derived, check_cancelled=check_cancelled)}
    check_cancelled()
    path = derived / PREPARATION_RECEIPT
    temporary = path.with_suffix(".json.tmp")
    temporary.write_text(json.dumps(receipt, indent=2) + "\n")
    temporary.replace(path)
    return receipt


def verify_preparation(derived: Path, inputs: dict, context: dict, *, check_cancelled=lambda: None) -> dict:
    check_cancelled()
    path = derived / PREPARATION_RECEIPT
    if not path.is_file():
        raise ValueError("Prepared build provenance is missing; run --prepare-only into a new DerivedData directory")
    receipt = json.loads(path.read_text())
    if not isinstance(receipt, dict) or receipt.get("format") != 2:
        raise ValueError("Unsupported prepared build provenance; reprepare with --prepare-only into a new DerivedData directory")
    if receipt.get("context") != context or receipt.get("nativeInputs") != native_inputs(inputs):
        raise ValueError("Prepared build does not match current native inputs/toolchain/Debug configuration")
    if receipt.get("artifacts") != product_hashes(derived, check_cancelled=check_cancelled):
        raise ValueError("Prepared product or manifest hashes changed since preparation")
    check_cancelled()
    return receipt


def wait_owned_child(child: subprocess.Popen, timeout: float, pending_signals: list[int]) -> int:
    """Observe exit without releasing the PID that proves process-group ownership."""
    deadline = time.monotonic() + timeout
    while True:
        if pending_signals:
            raise RunInterrupted(pending_signals[0])
        observed = os.waitid(os.P_PID, child.pid, os.WEXITED | os.WNOHANG | os.WNOWAIT)
        if observed is not None:
            return observed.si_status if observed.si_code == os.CLD_EXITED else -observed.si_status
        if time.monotonic() >= deadline:
            raise subprocess.TimeoutExpired(child.args, timeout)
        time.sleep(.02)


class VerificationEvidenceFailed(OSError):
    def __init__(self, outcome: dict, errors: list[BaseException]):
        self.exit_code = outcome["exitCode"] or 1
        self.command_outcome = dict(outcome)
        super().__init__("Command outcome: " + json.dumps(outcome) + "; evidence errors: " +
                         "; ".join(map(error_description, errors)))


class VerificationCommandFailed(Exception):
    def __init__(self, phase: dict):
        self.exit_code = phase["exitCode"]
        super().__init__("Metadata command failed: " + json.dumps(phase["commandOutcome"]) +
            "; inspect " + phase["log"] + " and " + phase["stderrLog"])


class Runner:
    def __init__(self, output: Path, metadata: dict):
        output.mkdir(parents=True, exist_ok=False)
        self.output, self.receipt = output, dict(metadata, phases=[], tests=[], status="running")
        self.pending_signals: list[int] = []
        self.capture_count = 0
        self.save()

    def observe_signal(self, error_or_signal):
        signum = error_or_signal.signum if isinstance(error_or_signal, RunInterrupted) else (
            signal.SIGINT if isinstance(error_or_signal, KeyboardInterrupt) else error_or_signal)
        if not self.pending_signals:
            self.pending_signals.append(signum)
        return RunInterrupted(self.pending_signals[0])

    def interrupt(self, signum, frame):
        raise self.observe_signal(signum)

    def check_cancelled(self):
        if self.pending_signals:
            raise self.observe_signal(self.pending_signals[0])

    def capture(self, label: str, args: list[str], timeout: int, *, cwd: Path) -> bytes:
        self.check_cancelled()
        self.capture_count += 1
        label = f"{label}-{self.capture_count:03d}"
        if self.command(label, args, timeout, cwd=cwd):
            raise VerificationCommandFailed(self.receipt["phases"][-1])
        self.check_cancelled()
        return (self.output / (label + ".log")).read_bytes()

    def report_error(self, message: str) -> None:
        try:
            print(message, file=sys.stderr)
        except (RunInterrupted, KeyboardInterrupt) as error:
            self.observe_signal(error)
        except Exception as error:
            self.receipt.setdefault("diagnosticErrors", []).append(error_description(error))

    def save(self) -> None:
        temporary = self.output / "verification.json.tmp"
        temporary.write_text(json.dumps(self.receipt, indent=2) + "\n")
        temporary.replace(self.output / "verification.json")

    def command(self, label: str, args: list[str], timeout: int, *, cwd: Path | None = None) -> int:
        phase = {"label": label, "command": args, "log": label + ".log", "stderrLog": label + ".stderr.log", "status": "running"}
        if cwd is not None:
            phase["cwd"] = str(cwd)
        admitted = False
        handlers, receipt_errors, restoration_errors, report_errors = {}, [], [], []
        child = None
        launch_attempted = False
        failure = cleanup_error = None
        code = 1
        start = time.monotonic()

        def collect(signum, frame):
            self.observe_signal(signum)

        def capture_outcome():
            if "commandOutcome" in phase:
                return
            if isinstance(failure, subprocess.TimeoutExpired):
                value = dict(status="timeout", exitCode=124, error=error_description(failure))
            elif isinstance(failure, (RunInterrupted, KeyboardInterrupt)):
                interruption = self.observe_signal(failure)
                value = dict(status="interrupted", exitCode=128 + interruption.signum, error=error_description(interruption))
            elif failure is not None:
                value = dict(status="launch-failed" if child is None else "failed", exitCode=1, error=error_description(failure))
            else:
                value = dict(status="passed" if code == 0 else "failed",
                    exitCode=128 - code if code < 0 else code, rawReturnCode=code)
            phase["commandOutcome"] = value

        def settle():
            capture_outcome()
            outcome = phase["commandOutcome"]
            phase.update(outcome)
            if receipt_errors:
                phase["receiptErrors"] = [error_description(error) for error in receipt_errors]
            if report_errors:
                phase["reportErrors"] = [error_description(error) for error in report_errors]
            if restoration_errors:
                phase["handlerRestorationErrors"] = [error_description(error) for error in restoration_errors]
            if cleanup_error is not None:
                phase["cleanupError"] = error_description(cleanup_error)
            if cleanup_error is not None or restoration_errors:
                phase.update(status="cleanup-failed", exitCode=1)
            if self.pending_signals:
                interruption = self.observe_signal(self.pending_signals[0])
                phase.update(status="interrupted", exitCode=128 + interruption.signum, error=error_description(interruption))
                if child is None and launch_attempted and failure is not None:
                    phase["launchError"] = str(failure) or error_description(failure)
            # Publish status/code before the clock read; a late signal cannot
            # strand a running phase or replace the already-observed signal.
            phase["elapsedSeconds"] = time.monotonic() - start

        def settle_safely():
            try:
                settle()
            except (RunInterrupted, KeyboardInterrupt) as error:
                interruption = self.observe_signal(error)
                phase.update(status="interrupted", exitCode=128 + interruption.signum,
                             error=error_description(interruption))
                phase.setdefault("elapsedSeconds", 0)

        def save_phase():
            try:
                self.save()
            except (RunInterrupted, KeyboardInterrupt) as error:
                self.observe_signal(error)
            except Exception as error:
                receipt_errors.append(error)

        def report(message, *, diagnostics=False):
            try:
                print(message, file=sys.stderr if diagnostics else sys.stdout, flush=True)
            except (RunInterrupted, KeyboardInterrupt) as error:
                self.observe_signal(error)
            except Exception as error:
                report_errors.append(error)

        try:
            try:
                # Installation belongs to the same terminal-outcome boundary as
                # launch, wait and owned-child retirement.
                for sig in (signal.SIGINT, signal.SIGTERM):
                    handlers[sig] = signal.getsignal(sig)
                    signal.signal(sig, collect)
                self.receipt["phases"].append(phase)
                admitted = True
                if self.pending_signals:
                    raise self.observe_signal(self.pending_signals[0])
                try:
                    self.save()
                except (RunInterrupted, KeyboardInterrupt):
                    raise
                except Exception as error:
                    receipt_errors.append(error)
                    raise
                print(f"Starting {label}", flush=True)
                with (self.output / phase["log"]).open("w") as log, (self.output / phase["stderrLog"]).open("w") as diagnostics:
                    launch_attempted = True
                    child = subprocess.Popen(args, stdout=log, stderr=diagnostics, start_new_session=True, cwd=cwd)
                    phase["processGroupID"] = child.pid
                    code = wait_owned_child(child, timeout, self.pending_signals)
            except BaseException as error:
                if not admitted:
                    self.receipt["phases"].append(phase)
                    admitted = True
                failure = error
                if isinstance(error, (RunInterrupted, KeyboardInterrupt)):
                    self.observe_signal(error)
            finally:
                if child is not None:
                    try:
                        cleanup_child(child)
                    except BaseException as error:
                        cleanup_error = error
                        if isinstance(error, (RunInterrupted, KeyboardInterrupt)):
                            self.observe_signal(error)
            settle_safely()
            save_phase()
        finally:
            mask = None
            try:
                # Read before mutation so failure during blocking still restores
                # the prior mask. Every installed handler is attempted regardless.
                mask = signal.pthread_sigmask(signal.SIG_BLOCK, set())
                signal.pthread_sigmask(signal.SIG_BLOCK, {signal.SIGINT, signal.SIGTERM})
            except (RunInterrupted, KeyboardInterrupt) as error:
                self.observe_signal(error)
            except BaseException as error:
                restoration_errors.append(error)
            try:
                for sig, handler in handlers.items():
                    try:
                        signal.signal(sig, handler)
                    except (RunInterrupted, KeyboardInterrupt) as error:
                        self.observe_signal(error)
                    except BaseException as error:
                        restoration_errors.append(error)
            finally:
                if mask is not None:
                    try:
                        signal.pthread_sigmask(signal.SIG_SETMASK, mask)
                    except (RunInterrupted, KeyboardInterrupt) as error:
                        self.observe_signal(error)
                    except BaseException as error:
                        restoration_errors.append(error)
        settle_safely()
        save_phase()
        settle_safely()
        if receipt_errors:
            report("Could not persist command receipt: " + "; ".join(map(error_description, receipt_errors)), diagnostics=True)
        report(f"Finished {label}: {phase['status']} ({phase['elapsedSeconds']:.1f}s)")
        # Re-adjudicate signals delivered during final reporting, without
        # repeating launch, cleanup, or an unbounded persistence loop.
        before = (phase["status"], phase["exitCode"])
        settle_safely()
        if before != (phase["status"], phase["exitCode"]):
            save_phase()
            settle_safely()
        if self.pending_signals:
            interruption = self.observe_signal(self.pending_signals[0])
            if cleanup_error is not None or restoration_errors:
                interruption.cleanup_error = "; ".join(map(error_description,
                    ([cleanup_error] if cleanup_error is not None else []) + restoration_errors))
            raise interruption from (receipt_errors[0] if receipt_errors else failure)
        if cleanup_error is not None or restoration_errors:
            detail = "; ".join(map(error_description,
                ([cleanup_error] if cleanup_error is not None else []) + restoration_errors))
            raise CleanupFailed(detail) from failure
        if receipt_errors or report_errors:
            raise VerificationEvidenceFailed(phase["commandOutcome"], receipt_errors + report_errors) from failure
        if failure is not None and not isinstance(failure, subprocess.TimeoutExpired):
            raise failure
        return phase["exitCode"]


class UnsupportedInterpreter(ValueError):
    pass


def require_supported_python() -> None:
    if sys.platform == "darwin" and (sys.version_info < (3, 13) or
            not all(hasattr(os, name) for name in ("waitid", "P_PID", "WEXITED", "WNOHANG", "WNOWAIT", "CLD_EXITED"))):
        raise UnsupportedInterpreter("UI verification requires Python 3.13 or later on macOS with os.waitid support; invoke this script with python3.13 or a newer interpreter")


def require_local_execution(environment: dict[str, str]) -> None:
    if environment.get("GITHUB_ACTIONS", "").lower() in ("true", "1") or environment.get("CI", "").lower() in ("true", "1"):
        raise ValueError("UI verification is local-only; CI execution is prohibited")


def run_case(runner: Runner, base: list[str], selector: str, index: int, timeout: int) -> None:
    runner.check_cancelled()
    label = f"ui-{index:03d}"
    bundle = runner.output / (label + ".xcresult")
    test = {"selector": selector, "result": bundle.name, "passed": False, "status": "running"}
    runner.receipt["tests"].append(test)
    runner.save()
    try:
        code = runner.command(label, base + ["test-without-building", "-only-testing:" + selector,
            "-resultBundlePath", str(bundle), "-test-timeouts-enabled", "YES",
            "-default-test-execution-time-allowance", "180", "-maximum-test-execution-time-allowance", "300"], timeout)
        test["exitCode"] = code
        if not bundle.exists():
            raise ValueError("XCTest result bundle was not created")
        export = label + "-export"
        if runner.command(export, ["xcrun", "xcresulttool", "get", "test-results", "summary", "--path", str(bundle)], 60):
            raise ValueError("Could not export XCTest result summary; inspect " + export + ".log and " + export + ".stderr.log")
        summary = json.loads((runner.output / (export + ".log")).read_text())
        validate_summary(summary)
        summary_path = runner.output / (label + "-summary.json")
        summary_path.write_text(json.dumps(summary, indent=2) + "\n")
        test["summary"] = summary_path.name
        require_executed(summary)
        test["passed"] = code == 0
        test["status"] = "passed" if test["passed"] else "failed"
    except (RunInterrupted, KeyboardInterrupt, CleanupFailed) as error:
        if isinstance(error, (RunInterrupted, KeyboardInterrupt)):
            runner.observe_signal(error)
        test.update(status="interrupted" if not isinstance(error, CleanupFailed) else "cleanup-failed", error=error_description(error))
        raise
    except Exception as error:
        test.update(status="failed", error=error_description(error))
    finally:
        active_error = sys.exception()
        try:
            runner.save()
        except (RunInterrupted, KeyboardInterrupt) as error:
            interruption = runner.observe_signal(error)
            if not isinstance(active_error, (RunInterrupted, KeyboardInterrupt)):
                if isinstance(active_error, CleanupFailed):
                    interruption.cleanup_error = error_description(active_error)
                raise interruption from active_error
            active_error.add_note("A later interruption arrived during case receipt persistence")
        except Exception as save_error:
            if not isinstance(active_error, (RunInterrupted, KeyboardInterrupt, CleanupFailed)):
                raise
            test["receiptWriteError"] = error_description(save_error)
            print("Could not persist case receipt: " + error_description(save_error), file=sys.stderr)
            active_error.add_note("Case receipt save failed: " + error_description(save_error))


def finalize_verification(runner, repo, derived_data, initial_inputs, original_artifacts, pending_signals, exit_code):
    failures = []
    for field, captured in [("finalInputVerification", initial_inputs),
                            ("finalArtifactVerification", original_artifacts)]:
        runner.receipt[field] = (INCOMPLETE_AFTER_INTERRUPTION if pending_signals else "not-completed") if captured is not None else "not-started"
    if initial_inputs is not None and not pending_signals:
        try:
            final_inputs = capture_inputs(repo, runner=runner)
            runner.receipt["inputsUnchanged"] = initial_inputs == final_inputs
            if initial_inputs != final_inputs:
                runner.receipt["finalInputs"] = final_inputs
                failures.append("Tested inputs changed during verification")
            runner.receipt["finalInputVerification"] = "completed"
        except (RunInterrupted, KeyboardInterrupt) as error:
            runner.observe_signal(error)
            runner.receipt["finalInputVerification"] = INCOMPLETE_AFTER_INTERRUPTION
        except Exception as error:
            failures.append(error_description(error))
    if original_artifacts is not None and not pending_signals:
        try:
            unchanged = original_artifacts == product_hashes(derived_data, check_cancelled=runner.check_cancelled)
            runner.receipt["preparedArtifactsUnchanged"] = unchanged
            runner.receipt["preparedManifestsUnchanged"] = original_artifacts["manifests"] == manifest_hashes(derived_data, check_cancelled=runner.check_cancelled)
            if not unchanged:
                failures.append("Prepared binaries/resources/manifests changed during verification")
            runner.receipt["finalArtifactVerification"] = "completed"
        except (RunInterrupted, KeyboardInterrupt) as error:
            runner.observe_signal(error)
            runner.receipt["finalArtifactVerification"] = INCOMPLETE_AFTER_INTERRUPTION
        except Exception as error:
            failures.append(error_description(error))
    elif original_artifacts is not None:
        runner.receipt["finalArtifactVerification"] = INCOMPLETE_AFTER_INTERRUPTION
    if not failures and not pending_signals and "executionOutcome" in runner.receipt:
        runner.receipt["status"] = runner.receipt["executionOutcome"]["status"]
    if failures:
        runner.receipt["finalizationErrors"] = failures
        if runner.receipt["status"] != "interrupted":
            runner.receipt["status"] = "failed"
        exit_code = exit_code or 1
    if pending_signals:
        error = RunInterrupted(pending_signals[0])
        runner.receipt.update(status="interrupted", error=error_description(error))
        exit_code = 128 + error.signum
    try:
        runner.save()
    except Exception as error:
        runner.receipt["receiptWriteError"] = error_description(error)
        if runner.receipt["status"] != "interrupted": runner.receipt["status"] = "failed"
        print("Could not finalize verification receipt: " + error_description(error), file=sys.stderr)
        exit_code = exit_code or 1
        try: runner.save()
        except Exception as final_error:
            print("Terminal receipt remains unwritable: " + error_description(final_error), file=sys.stderr)
    if pending_signals and runner.receipt["status"] != "interrupted":
        error = RunInterrupted(pending_signals[0])
        runner.receipt.update(status="interrupted", error=error_description(error))
        exit_code = 128 + error.signum
        try: runner.save()
        except Exception as error:
            print("Could not record final interruption: " + error_description(error), file=sys.stderr)
    return exit_code


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--selection", type=Path, required=True, help="Repository-relative selection, or an absolute path within it")
    parser.add_argument("--output", type=Path, required=True, help="New attempt directory; relative to the invocation directory")
    parser.add_argument("--prepare-only", action="store_true", help="Build/discover and record provenance; run no UI cases; requires a new DerivedData directory")
    parser.add_argument("--test-timeout", type=int, default=360, help="Outer per-case watchdog, at least 360 seconds")
    parser.add_argument("--derived-data", type=Path, help="Reuse-only prepared products; relative to the invocation directory; never rebuilds")
    args = parser.parse_args()
    try:
        require_local_execution(dict(os.environ))
    except ValueError as error:
        print(str(error), file=sys.stderr)
        return 2
    repo = Path(__file__).resolve().parent.parent
    output = args.output.resolve()
    derived_data = args.derived_data.resolve() if args.derived_data else output / "DerivedData"
    try:
        runner = Runner(output, {"uiExecution": "local-current-desktop", "performanceAcceptance": False,
            "requestedSelection": str(args.selection), "derivedData": str(derived_data)})
    except OSError as error:
        print(error_description(error), file=sys.stderr)
        return 2
    handlers = {}
    def interrupt(signum, frame):
        # Collection spans operational work and finalization. Explicit checks
        # interrupt owned waits and hashing without asynchronous boundary gaps.
        runner.observe_signal(signum)
    original_cwd = Path.cwd()
    initial_inputs = None
    original_artifacts = None
    exit_code = 1
    try:
        for sig in (signal.SIGINT, signal.SIGTERM):
            handlers[sig] = signal.getsignal(sig)
            signal.signal(sig, interrupt)
        require_supported_python()
        os.chdir(repo)
        selection = (repo / args.selection).resolve()
        selection.relative_to(repo)
        tests = load_selection(selection)
        if args.test_timeout < 360:
            raise ValueError("Test timeout must be at least 360 seconds (300 seconds XCTest plus overhead)")
        runner.receipt.update(selection=str(selection.relative_to(repo)),
            selectionSHA256=hashlib.sha256(selection.read_bytes()).hexdigest(), selectedTests=tests)
        initial_inputs = capture_inputs(repo, runner=runner)
        runner.receipt.update(revision=initial_inputs["revision"], testedInputs=initial_inputs)
        runner.save()
        for label, command in [("toolchain", ["xcodebuild", "-version"]), ("macOS", ["sw_vers"])]:
            if runner.command(label, command, 30):
                raise ValueError("Could not capture " + label + "; inspect its phase log")
            runner.receipt[label] = (runner.output / (label + ".log")).read_text().strip()
            runner.save()
        base = ["xcodebuild", "-project", "Trace.xcodeproj", "-scheme", "Trace", "-configuration", "Debug",
            "-destination", "platform=macOS,arch=arm64", "-derivedDataPath", str(derived_data), "-parallel-testing-enabled", "NO"]
        if runner.command("gui-session", ["launchctl", "print", f"gui/{os.getuid()}"], 15):
            raise ValueError("Runner has no GUI login session; log in locally before testing")
        sdk = runner.capture("sdk", ["xcrun", "--sdk", "macosx", "--show-sdk-version"], 30, cwd=repo).decode().strip()
        context = build_context(runner, sdk)
        if args.prepare_only and (not args.derived_data or derived_data.exists()):
            raise ValueError("--prepare-only requires a new, nonexistent --derived-data directory")
        if args.derived_data and not args.prepare_only:
            manifest = prepared_manifest(derived_data, sdk, check_cancelled=runner.check_cancelled)
            preparation = verify_preparation(derived_data, initial_inputs, context, check_cancelled=runner.check_cancelled)
            original_artifacts = preparation["artifacts"]
            runner.receipt.update(preparedManifest=str(manifest), preparedArtifacts=original_artifacts,
                preparationRevision=preparation["revision"], preparationContext=context, buildMode="reuse-only")
            base = ["xcodebuild", "-xctestrun", str(manifest), "-destination", "platform=macOS,arch=arm64",
                    "-parallel-testing-enabled", "NO"]
        else:
            runner.receipt["buildMode"] = "private-build"
            if runner.command("build", base + ["build-for-testing"], 1800):
                raise ValueError("UI build failed; inspect build.log and build.stderr.log")
            if native_inputs(capture_inputs(repo, runner=runner)) != native_inputs(initial_inputs):
                raise ValueError("Native inputs changed during preparation")
            prepared_manifest(derived_data, sdk, check_cancelled=runner.check_cancelled)
            original_artifacts = product_hashes(derived_data, check_cancelled=runner.check_cancelled)
        discovery = runner.output / "discovery.json"
        if runner.command("discovery", base + ["test-without-building", "-enumerate-tests", "-only-testing:TraceUITests",
                "-test-enumeration-format", "json", "-test-enumeration-output-path", str(discovery)], 180):
            raise ValueError("Compiled UI discovery failed")
        catalog = json.loads(discovery.read_text())
        catalog_ids = discovered_identifiers(catalog)
        if catalog.get("errors"):
            raise ValueError("Compiled discovery reported errors: " + str(catalog["errors"]))
        missing = set(tests) - catalog_ids
        if missing:
            raise ValueError("Selectors absent from compiled XCTest discovery: " + ", ".join(sorted(missing)))
        runner.receipt["identifiersVerified"] = True
        if runner.receipt["buildMode"] == "private-build":
            if original_artifacts != product_hashes(derived_data, check_cancelled=runner.check_cancelled):
                raise ValueError("Prepared artifacts changed during discovery")
            preparation = record_preparation(derived_data, initial_inputs, context, check_cancelled=runner.check_cancelled)
            runner.receipt.update(preparationRevision=preparation["revision"], preparationContext=context, preparedArtifacts=original_artifacts)
        runner.save()
        for index, selector in enumerate([] if args.prepare_only else tests, 1):
            verify_preparation(derived_data, initial_inputs, context, check_cancelled=runner.check_cancelled)
            run_case(runner, base, selector, index, args.test_timeout)
            verify_preparation(derived_data, initial_inputs, context, check_cancelled=runner.check_cancelled)
        runner.check_cancelled()
        outcome = "prepared" if args.prepare_only else "passed" if len(runner.receipt["tests"]) == len(tests) and all(t["passed"] for t in runner.receipt["tests"]) else "failed"
        runner.receipt.update(status="finalizing", executionOutcome={"status": outcome})
        exit_code = 0 if outcome in ("passed", "prepared") else 1
    except (RunInterrupted, KeyboardInterrupt) as error:
        interruption = runner.observe_signal(error)
        runner.receipt.update(status="interrupted", error=error_description(interruption))
        exit_code = 128 + interruption.signum
    except (VerificationEvidenceFailed, VerificationCommandFailed) as error:
        runner.receipt.update(status="failed", error=error_description(error))
        exit_code = error.exit_code
        runner.report_error(error_description(error))
    except UnsupportedInterpreter as error:
        runner.receipt.update(status="failed", error=error_description(error))
        exit_code = 2
        runner.report_error(str(error))
    except Exception as error:
        runner.receipt.update(status="failed", error=error_description(error))
        runner.report_error(error_description(error))
    finally:
        pending_signals = runner.pending_signals
        try:
            for sig in handlers:
                signal.signal(sig, lambda signum, frame: runner.observe_signal(signum))
            exit_code = finalize_verification(runner, repo, derived_data, initial_inputs,
                original_artifacts, pending_signals, exit_code)
        finally:
            restoration_errors = []
            for sig, handler in handlers.items():
                try:
                    signal.signal(sig, handler)
                except (RunInterrupted, KeyboardInterrupt) as error:
                    runner.observe_signal(error)
                except Exception as error:
                    restoration_errors.append(error_description(error))
            try:
                os.chdir(original_cwd)
            except Exception as error:
                restoration_errors.append(error_description(error))
            if restoration_errors:
                runner.receipt["handlerRestorationErrors"] = restoration_errors
                runner.receipt["status"] = "failed"
                exit_code = exit_code or 1
            if runner.pending_signals:
                runner.receipt.update(status="interrupted", error=error_description(RunInterrupted(runner.pending_signals[0])))
                exit_code = 128 + runner.pending_signals[0]
            if restoration_errors or runner.pending_signals:
                try: runner.save()
                except Exception as error: runner.report_error(error_description(error))
    return exit_code


if __name__ == "__main__":
    sys.exit(main())
