#!/usr/bin/env python3
"""
Release-driven deployment poller.

Watches GitHub tags for release artifacts and deploys new releases through the
repository's existing validation, backup, and rollback helpers.

Discovery uses `git ls-remote` rather than the GitHub REST API, so the poller
needs no token and has no API rate limit. Only release tags are deployed;
branch pushes are never picked up.

Infrastructure releases are converged first, and only after a supervised converge
has recorded a deployed tag. If the converge fails, the Meal_Project deploy waits
for the next cycle. The infrastructure converge path is deploy/converge.sh.

Run from cron every two minutes, or manually:

    ./deploy/poll.sh --check
    ./deploy/poll.sh --plan
    ./deploy/poll.sh --apply
    ./deploy/poll.sh --status
    ./deploy/poll.sh --clear-block meal
    ./deploy/poll.sh --clear-block infra
    ./deploy/poll.sh --pause
    ./deploy/poll.sh --resume
"""

import argparse
import fcntl
import json
import os
from pathlib import Path
import re
import signal
import socket
import subprocess
import sys
import time
from datetime import datetime, timezone
import urllib.error
import urllib.request


REPO_ROOT = Path(
    os.environ.get(
        "HOMELAB_REPO_ROOT",
        str(Path(__file__).resolve().parent.parent),
    )
)
CONFIG_FILE = Path(
    os.environ.get("DEPLOY_CONFIG", str(REPO_ROOT / "deploy" / "deploy.conf"))
)

STATE_DIR = Path(
    os.environ.get(
        "HOMELAB_STATE_DIR",
        str(Path.home() / ".local" / "state" / "homelab"),
    )
)
LOG_FILE = STATE_DIR / "deploy.log"
LOCK_FILE = STATE_DIR / "deploy.lock"
STATE_FILE = STATE_DIR / "deploy_state.json"
PAUSE_FILE = STATE_DIR / "deploy.pause"
AUTO_UPDATE_LOCK_FILE = STATE_DIR / "auto-update.lock"

MEAL_DEPLOY = REPO_ROOT / "meal_project" / "compose" / "deploy.sh"
INFRA_CONVERGE = REPO_ROOT / "deploy" / "converge.sh"
INSTALL_SCRIPT = REPO_ROOT / "deploy" / "install.sh"
NOTIFY_SCRIPT = REPO_ROOT / "notifications" / "notify.sh"

DEFAULT_CONFIG = {
    "enabled": "1",
    "notify": "1",
    "deploy_timeout_minutes": "30",
    "meal_enabled": "1",
    "meal_repo_url": "https://github.com/sshoemake/Meal_Project.git",
    "meal_tag_pattern": r"^v[0-9]+\.[0-9]+\.[0-9]+$",
    "meal_version_url": "https://sshoemake.com/api/v1/version/",
    # Infrastructure releases are tagged X.Y.Z without the "v" prefix.
    "infra_enabled": "1",
    "infra_repo_url": "https://github.com/sshoemake/homelab_infrastructure.git",
    "infra_tag_pattern": r"^[0-9]+\.[0-9]+\.[0-9]+$",
}

SUPPORTED_SERVICES = ("meal", "infra")


def utc_now():
    return datetime.now(timezone.utc).isoformat()


def log(message):
    """Write a timestamped line to stderr and the deploy log."""
    line = f"[{datetime.now().strftime('%Y-%m-%d %H:%M:%S')}] {message}"
    print(line, file=sys.stderr, flush=True)
    try:
        STATE_DIR.mkdir(parents=True, exist_ok=True)
        with LOG_FILE.open("a", encoding="utf-8") as handle:
            handle.write(line + "\n")
    except OSError:
        pass


def load_config(path=None):
    """Parse KEY=value lines from the deploy configuration."""
    config_path = Path(path) if path is not None else CONFIG_FILE
    config = {}

    if not config_path.is_file():
        return config

    for raw in config_path.read_text(encoding="utf-8").splitlines():
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        if line.startswith("export "):
            line = line[len("export "):]
        if "=" not in line:
            continue
        key, value = line.split("=", 1)
        config[key.strip()] = value.strip().strip('"').strip("'")

    return config


def merged_config():
    config = dict(DEFAULT_CONFIG)
    config.update(load_config())
    return config


def enabled(config, key):
    return str(config.get(key, "0")).strip() == "1"


def deploy_timeout_seconds(config):
    raw = str(config.get("deploy_timeout_minutes", "30")).strip()
    try:
        minutes = int(raw)
    except ValueError as error:
        raise ValueError(
            "deploy_timeout_minutes must be an integer"
        ) from error
    if minutes < 1:
        raise ValueError("deploy_timeout_minutes must be at least 1")
    return minutes * 60


def version_key(tag):
    """Return a (major, minor, patch) tuple, or None if unparseable."""
    match = re.fullmatch(r"v?(\d+)\.(\d+)\.(\d+)", str(tag or "").strip())
    if not match:
        return None
    return tuple(int(part) for part in match.groups())


def remote_tags(repo_url, tag_pattern):
    """Return release tags from a remote repository, newest first."""
    try:
        pattern = re.compile(tag_pattern)
    except re.error as error:
        raise RuntimeError(f"invalid tag pattern {tag_pattern!r}: {error}") from error

    environment = os.environ.copy()
    environment["GIT_TERMINAL_PROMPT"] = "0"
    environment["GIT_ASKPASS"] = "true"

    try:
        result = subprocess.run(
            ["git", "ls-remote", "--tags", "--refs", repo_url],
            capture_output=True,
            text=True,
            timeout=60,
            check=False,
            env=environment,
        )
    except FileNotFoundError as error:
        raise RuntimeError("git is not installed") from error
    except subprocess.TimeoutExpired as error:
        raise RuntimeError("git ls-remote timed out") from error

    if result.returncode != 0:
        detail = result.stderr.strip() or "git ls-remote failed"
        raise RuntimeError(detail)

    tags = set()
    for line in result.stdout.splitlines():
        parts = line.split()
        if len(parts) != 2:
            continue
        ref = parts[1]
        if not ref.startswith("refs/tags/"):
            continue
        tag = ref[len("refs/tags/"):]
        if pattern.fullmatch(tag) and version_key(tag) is not None:
            tags.add(tag)

    return sorted(tags, key=version_key, reverse=True)


def read_state_value(path, key):
    """Read the last KEY=value entry from a deploy state file."""
    path = Path(path)
    if not path.is_file():
        return ""
    value = ""
    for raw in path.read_text(encoding="utf-8").splitlines():
        if raw.startswith(key + "="):
            value = raw.split("=", 1)[1]
    return value


def meal_state_path():
    override = os.environ.get("MEAL_PROJECT_BACKUP_DIR")
    base = Path(override) if override else Path.home() / "backups" / "meal_project"
    return base / "deploy.state"


def infra_state_path():
    return STATE_DIR / "infra_deploy.state"


def read_infra_value(key):
    return read_state_value(infra_state_path(), key).strip()


def load_state():
    if not STATE_FILE.is_file():
        return {}
    try:
        return json.loads(STATE_FILE.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return {}


def save_state(state):
    STATE_DIR.mkdir(parents=True, exist_ok=True)
    temp = STATE_FILE.with_suffix(".tmp")
    temp.write_text(json.dumps(state, indent=2) + "\n", encoding="utf-8")
    os.chmod(temp, 0o600)
    os.replace(temp, STATE_FILE)


def service_state(state, service):
    entry = state.get(service)
    if not isinstance(entry, dict):
        entry = {}
        state[service] = entry
    return entry


def blocked_tag(state, service):
    return str(service_state(state, service).get("blocked_tag") or "")


def set_blocked_tag(state, service, tag, error):
    entry = service_state(state, service)
    entry["blocked_tag"] = tag
    entry["last_attempt"] = utc_now()
    entry["last_result"] = "failure"
    entry["last_error"] = error


def clear_blocked_tag(state, service):
    entry = service_state(state, service)
    entry["blocked_tag"] = ""
    entry["last_error"] = ""
    entry["last_result"] = "unblocked"
    entry["last_attempt"] = utc_now()


def clear_infra_failure():
    """Clear the failed tag recorded by deploy/converge.sh."""
    path = infra_state_path()
    if not path.is_file():
        return

    updates = {
        "FAILED_TAG": "",
        "FAILED_AT": "",
        "LAST_RESULT": "unblocked",
    }
    seen = set()
    lines = []

    for raw in path.read_text(encoding="utf-8").splitlines():
        key = raw.split("=", 1)[0] if "=" in raw else ""
        if key in updates:
            lines.append(f"{key}={updates[key]}")
            seen.add(key)
        else:
            lines.append(raw)

    for key, value in updates.items():
        if key not in seen:
            lines.append(f"{key}={value}")

    temp = path.with_suffix(".tmp")
    temp.write_text("\n".join(lines) + "\n", encoding="utf-8")
    os.chmod(temp, 0o600)
    os.replace(temp, path)


def note_poll_error(state, service, message):
    """Record a poll error, logging it only when it changes."""
    entry = service_state(state, service)
    previous = str(entry.get("last_poll_error") or "")
    entry["last_poll_error"] = message
    if message != previous:
        log(message)
        save_state(state)
        return True
    return False


def clear_poll_error(state, service):
    entry = service_state(state, service)
    if entry.get("last_poll_error"):
        entry["last_poll_error"] = ""
        save_state(state)
        return True
    return False


def file_lock_held(path):
    """Return True when another process holds a flock on path."""
    path = Path(path)
    try:
        handle = path.open("a", encoding="utf-8")
    except OSError:
        return False

    try:
        try:
            fcntl.flock(handle.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            return True
        fcntl.flock(handle.fileno(), fcntl.LOCK_UN)
        return False
    finally:
        handle.close()


def deferral_reason():
    """Explain why a deploy should wait, or return an empty string."""
    if file_lock_held(AUTO_UPDATE_LOCK_FILE):
        return "an automatic update run is in progress"
    operation_lock = meal_state_path().parent / "operation.lock"
    if file_lock_held(operation_lock):
        return "a Meal_Project backup or deploy is in progress"
    return ""


def set_deferred(state, service, reason):
    """Record a deferral, logging it only when the reason changes."""
    entry = service_state(state, service)
    previous = str(entry.get("last_deferred") or "")
    if reason == previous:
        return False
    entry["last_deferred"] = reason
    if reason:
        log(reason)
    save_state(state)
    return True


def notify(config, status, subject, message):
    if not enabled(config, "notify"):
        return
    if not NOTIFY_SCRIPT.is_file():
        log(f"WARNING: notification script not found: {NOTIFY_SCRIPT}")
        return
    try:
        subprocess.run(
            [str(NOTIFY_SCRIPT), status, subject, message],
            check=False,
            timeout=60,
        )
    except (OSError, subprocess.TimeoutExpired) as error:
        log(f"WARNING: could not send notification: {error}")


def fetch_version(url, timeout=20):
    request = urllib.request.Request(
        url,
        headers={"User-Agent": "homelab-release-deploy/1.0"},
    )
    with urllib.request.urlopen(request, timeout=timeout) as response:
        return json.load(response)


def verify_meal_version(config, tag, attempts=6, delay=5):
    """Assert that the public version endpoint reports the deployed tag."""
    url = str(config.get("meal_version_url", "")).strip()
    if not url:
        return True, "version check disabled"

    last_detail = "no response"
    for attempt in range(1, attempts + 1):
        try:
            report = fetch_version(url)
            actual = str(report.get("version", "")).strip()
            if actual == tag:
                return True, f"public version confirmed: {actual}"
            last_detail = f"public version {actual!r} does not match {tag!r}"
        except (OSError, ValueError, urllib.error.URLError) as error:
            last_detail = str(error)

        if attempt < attempts:
            time.sleep(delay)

    return False, last_detail


def run_deploy(command, timeout_seconds, env=None):
    """Run a deploy command, streaming output to the cron log."""
    log("Running: " + " ".join(command))
    try:
        process = subprocess.Popen(
            command,
            stdin=subprocess.DEVNULL,
            start_new_session=True,
            env=env,
        )
    except OSError as error:
        log(f"Could not start deploy command: {error}")
        return 1

    try:
        return process.wait(timeout=timeout_seconds)
    except subprocess.TimeoutExpired:
        log(
            f"Deploy exceeded {timeout_seconds} seconds; "
            "terminating it and recording a failure."
        )
        try:
            os.killpg(process.pid, signal.SIGTERM)
        except ProcessLookupError:
            pass
        # Allow a timed-out converge to finish its automatic rollback.
        try:
            process.wait(timeout=300)
        except subprocess.TimeoutExpired:
            log("Deploy did not stop after 5 minutes; sending SIGKILL.")
            try:
                os.killpg(process.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            process.wait()
        return 124


def deploy_meal(config, state):
    """Deploy a newer Meal_Project release.

    Returns True on a successful deploy, False on a failed deploy, and None
    when there was nothing to do.
    """
    if not enabled(config, "meal_enabled"):
        return None

    entry = service_state(state, "meal")
    state_path = meal_state_path()
    deployed = read_state_value(state_path, "CURRENT_TAG").strip()

    if not deployed:
        note_poll_error(
            state,
            "meal",
            (
                "Meal_Project: deployed tag not found in "
                f"{state_path}; automatic deploy requires a recorded state file."
            ),
        )
        return None

    try:
        tags = remote_tags(
            str(config["meal_repo_url"]),
            str(config["meal_tag_pattern"]),
        )
    except RuntimeError as error:
        note_poll_error(
            state,
            "meal",
            f"Meal_Project: could not list release tags: {error}",
        )
        return None

    if not tags:
        note_poll_error(
            state,
            "meal",
            "Meal_Project: no matching release tags found.",
        )
        return None

    clear_poll_error(state, "meal")

    latest = tags[0]
    latest_key = version_key(latest)
    deployed_key = version_key(deployed)

    if latest_key is None or deployed_key is None:
        note_poll_error(
            state,
            "meal",
            f"Meal_Project: could not compare versions {deployed!r} -> {latest!r}.",
        )
        return None

    if latest_key <= deployed_key:
        return None

    if blocked_tag(state, "meal") == latest:
        return None

    reason = deferral_reason()
    if reason:
        set_deferred(
            state,
            "meal",
            f"Meal_Project: waiting to deploy {latest}; {reason}.",
        )
        return None
    set_deferred(state, "meal", "")

    try:
        timeout_seconds = deploy_timeout_seconds(config)
    except ValueError as error:
        note_poll_error(state, "meal", f"Meal_Project: {error}")
        return None

    log(f"Meal_Project: deploying {deployed} -> {latest}.")
    returncode = run_deploy(
        [str(MEAL_DEPLOY), latest, "--yes"],
        timeout_seconds,
    )

    if returncode != 0:
        # A concurrent backup or manual deploy can make deploy.sh exit before
        # it starts. Retry on the next poll instead of blocking the release.
        reason = deferral_reason()
        if reason:
            set_deferred(
                state,
                "meal",
                f"Meal_Project: deploy of {latest} deferred; {reason}.",
            )
            return None

        error = f"Meal_Project deploy of {latest} failed with exit code {returncode}."
        log(error)
        set_blocked_tag(state, "meal", latest, error)
        save_state(state)
        notify(
            config,
            "failure",
            f"Meal_Project {latest} deploy failed",
            (
                f"Meal_Project deploy FAILED on {socket.gethostname()}.\n"
                f"Previous release: {deployed}\n"
                f"Attempted release: {latest}\n"
                f"Exit code: {returncode}\n\n"
                "The release is blocked from automatic retries so the poller "
                "cannot loop. After fixing the release, clear the block with:\n"
                "  ./deploy/poll.sh --clear-block meal\n\n"
                f"Logs: {LOG_FILE}\n"
                f"Backups: {Path(meal_state_path()).parent}\n"
            ),
        )
        return False

    version_ok, detail = verify_meal_version(config, latest)
    if not version_ok:
        error = f"Meal_Project deploy of {latest} failed version verification: {detail}"
        log(error)
        set_blocked_tag(state, "meal", latest, error)
        save_state(state)
        notify(
            config,
            "failure",
            f"Meal_Project {latest} version check failed",
            (
                f"Meal_Project deploy completed but FAILED validation on "
                f"{socket.gethostname()}.\n"
                f"Previous release: {deployed}\n"
                f"Attempted release: {latest}\n"
                f"Detail: {detail}\n\n"
                "The release is blocked from automatic retries so the poller "
                "cannot loop. After fixing the release, clear the block with:\n"
                "  ./deploy/poll.sh --clear-block meal\n\n"
                f"Logs: {LOG_FILE}\n"
                f"Backups: {Path(meal_state_path()).parent}\n"
            ),
        )
        return False

    entry["blocked_tag"] = ""
    entry["last_tag"] = latest
    entry["last_attempt"] = utc_now()
    entry["last_result"] = "success"
    entry["last_error"] = ""
    entry["last_poll_error"] = ""
    entry["last_deferred"] = ""
    save_state(state)

    log(f"Meal_Project: deployed {latest} successfully ({detail}).")
    notify(
        config,
        "success",
        f"Meal_Project {latest} deployed",
        (
            f"Meal_Project deployed successfully on {socket.gethostname()}.\n"
            f"Previous release: {deployed}\n"
            f"Deployed release: {latest}\n"
            f"Validation: {detail}\n"
        ),
    )
    return True


def deploy_infra(config, state):
    """Converge the host to a newer infrastructure release.

    Returns True on a successful converge, False on a failed converge, and None
    when there was nothing to do. The converge script owns its own success and
    failure notifications, so this function only records the result.
    """
    if not enabled(config, "infra_enabled"):
        return None

    entry = service_state(state, "infra")
    state_path = infra_state_path()
    deployed = read_infra_value("DEPLOYED_TAG")
    failed_tag = read_infra_value("FAILED_TAG")

    if not deployed:
        note_poll_error(
            state,
            "infra",
            (
                "Infrastructure: deployed tag not found in "
                f"{state_path}; run ./deploy/converge.sh <tag> once to record it."
            ),
        )
        return None

    try:
        tags = remote_tags(
            str(config["infra_repo_url"]),
            str(config["infra_tag_pattern"]),
        )
    except RuntimeError as error:
        note_poll_error(
            state,
            "infra",
            f"Infrastructure: could not list release tags: {error}",
        )
        return None

    if not tags:
        note_poll_error(
            state,
            "infra",
            "Infrastructure: no matching release tags found.",
        )
        return None

    clear_poll_error(state, "infra")

    latest = tags[0]
    latest_key = version_key(latest)
    deployed_key = version_key(deployed)

    if latest_key is None or deployed_key is None:
        note_poll_error(
            state,
            "infra",
            f"Infrastructure: could not compare versions {deployed!r} -> {latest!r}.",
        )
        return None

    if latest_key <= deployed_key:
        return None

    if blocked_tag(state, "infra") == latest or failed_tag == latest:
        return None

    reason = deferral_reason()
    if reason:
        set_deferred(
            state,
            "infra",
            f"Infrastructure: waiting to converge {latest}; {reason}.",
        )
        return None
    set_deferred(state, "infra", "")

    try:
        timeout_seconds = deploy_timeout_seconds(config)
    except ValueError as error:
        note_poll_error(state, "infra", f"Infrastructure: {error}")
        return None

    if not INFRA_CONVERGE.is_file() or not os.access(INFRA_CONVERGE, os.X_OK):
        error = f"Infrastructure converge helper is missing or not executable: {INFRA_CONVERGE}"
        log(error)
        set_blocked_tag(state, "infra", latest, error)
        save_state(state)
        return False

    log(f"Infrastructure: converging {deployed} -> {latest}.")

    environment = os.environ.copy()
    environment["HOMELAB_DEPLOY_LOCK_HELD"] = "1"

    returncode = run_deploy(
        [str(INFRA_CONVERGE), latest, "--yes"],
        timeout_seconds,
        env=environment,
    )

    if returncode != 0:
        error = f"Infrastructure converge to {latest} failed with exit code {returncode}."
        log(error)
        set_blocked_tag(state, "infra", latest, error)
        save_state(state)
        return False

    entry["blocked_tag"] = ""
    entry["last_tag"] = latest
    entry["last_attempt"] = utc_now()
    entry["last_result"] = "success"
    entry["last_error"] = ""
    entry["last_poll_error"] = ""
    entry["last_deferred"] = ""
    save_state(state)

    deployed_now = read_infra_value("DEPLOYED_TAG") or latest
    log(f"Infrastructure: converged to {deployed_now} successfully.")
    return True


def acquire_lock():
    STATE_DIR.mkdir(parents=True, exist_ok=True)
    handle = LOCK_FILE.open("w", encoding="utf-8")
    try:
        fcntl.flock(handle.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        handle.close()
        return None
    return handle


def release_lock(handle):
    try:
        fcntl.flock(handle.fileno(), fcntl.LOCK_UN)
    finally:
        handle.close()


def poll(config):
    if not enabled(config, "enabled"):
        return 0
    if PAUSE_FILE.exists():
        return 0

    lock = acquire_lock()
    if lock is None:
        return 0

    state = load_state()
    failures = 0
    try:
        try:
            infra_result = deploy_infra(config, state)
            if infra_result is False:
                failures += 1
            elif deploy_meal(config, state) is False:
                failures += 1
        except Exception as error:  # noqa: BLE001 - cron must log, not traceback
            log(f"Unexpected release deploy error: {error}")
            failures += 1
    finally:
        release_lock(lock)

    return 1 if failures else 0


def print_plan(config):
    print("Release deploy plan")
    print(f"  enabled: {'yes' if enabled(config, 'enabled') else 'no'}")
    print(f"  paused:  {'yes' if PAUSE_FILE.exists() else 'no'}")
    print()

    if not enabled(config, "meal_enabled"):
        print("  Meal_Project: disabled")
    else:
        state = load_state()
        state_path = meal_state_path()
        deployed = read_state_value(state_path, "CURRENT_TAG").strip()
        print("  Meal_Project")
        print(f"    repo:     {config['meal_repo_url']}")
        print(f"    deployed: {deployed or 'unknown'}")
        try:
            tags = remote_tags(
                str(config["meal_repo_url"]),
                str(config["meal_tag_pattern"]),
            )
            latest = tags[0] if tags else ""
        except RuntimeError as error:
            print(f"    latest:   ERROR ({error})")
            print("    status:   UNKNOWN")
            latest = ""

        if latest and deployed:
            print(f"    latest:   {latest}")
            if blocked_tag(state, "meal") == latest:
                print("    status:   BLOCKED (deploy failed; clear with --clear-block meal)")
            elif version_key(latest) > version_key(deployed):
                reason = deferral_reason()
                if reason:
                    print(f"    status:   WAITING ({reason})")
                else:
                    print("    status:   READY")
            else:
                print("    status:   UP TO DATE")
        elif not deployed:
            print("    status:   UNKNOWN (missing deployed state)")
        elif latest:
            print("    status:   UNKNOWN")

    print()
    if not enabled(config, "infra_enabled"):
        print("  Infrastructure: disabled")
        return

    state = load_state()
    deployed = read_infra_value("DEPLOYED_TAG")
    failed = read_infra_value("FAILED_TAG")

    print("  Infrastructure")
    print(f"    repo:     {config['infra_repo_url']}")
    print(f"    deployed: {deployed or 'unknown'}")
    if failed:
        print(f"    failed:   {failed}")
    try:
        tags = remote_tags(
            str(config["infra_repo_url"]),
            str(config["infra_tag_pattern"]),
        )
        latest = tags[0] if tags else ""
    except RuntimeError as error:
        print(f"    latest:   ERROR ({error})")
        print("    status:   UNKNOWN")
        return

    if latest and deployed:
        print(f"    latest:   {latest}")
        if blocked_tag(state, "infra") == latest or failed == latest:
            print("    status:   BLOCKED (clear with --clear-block infra)")
        elif version_key(latest) > version_key(deployed):
            reason = deferral_reason()
            if reason:
                print(f"    status:   WAITING ({reason})")
            else:
                print("    status:   READY")
        else:
            print("    status:   UP TO DATE")
    elif not deployed:
        print("    status:   UNKNOWN (missing deployed state; run ./deploy/converge.sh <tag>)")
    elif latest:
        print("    status:   UNKNOWN")
    else:
        print("    latest:   none")
        print("    status:   UNKNOWN (no matching release tags)")


def check(config):
    failures = 0

    def ok(label):
        print(f"  ok   {label}")

    def fail(label):
        nonlocal failures
        failures += 1
        print(f"  FAIL {label}", file=sys.stderr)

    print("Release deploy preflight")

    for command in ("git", "python3"):
        if subprocess.run(
            ["sh", "-c", f"command -v {command}"],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            check=False,
        ).returncode == 0:
            ok(command)
        else:
            fail(f"required command not found: {command}")

    for key in ("enabled", "notify", "meal_enabled", "infra_enabled"):
        value = str(config.get(key, "")).strip()
        if value in ("0", "1"):
            ok(f"{key} is valid")
        else:
            fail(f"{key} must be 0 or 1 (found {value!r})")

    try:
        seconds = deploy_timeout_seconds(config)
        ok(f"deploy timeout is valid ({seconds // 60} minutes)")
    except ValueError as error:
        fail(str(error))

    for key in ("meal_tag_pattern", "infra_tag_pattern"):
        try:
            re.compile(str(config.get(key, "")))
            ok(f"{key} is valid")
        except re.error as error:
            fail(f"{key} is not a valid regular expression: {error}")

    for key in ("meal_repo_url", "infra_repo_url"):
        value = str(config.get(key, "")).strip()
        if value.startswith("https://") and " " not in value:
            ok(f"{key} is valid")
        else:
            fail(f"{key} must be an HTTPS URL without spaces")

    if not enabled(config, "meal_enabled"):
        ok("Meal_Project deploys are disabled")
    else:
        if MEAL_DEPLOY.is_file() and os.access(MEAL_DEPLOY, os.X_OK):
            ok("Meal_Project deploy script is executable")
        elif MEAL_DEPLOY.is_file():
            fail(f"Meal_Project deploy script is not executable: {MEAL_DEPLOY}")
        else:
            fail(f"Meal_Project deploy script not found: {MEAL_DEPLOY}")

        state_path = meal_state_path()
        if not state_path.is_file():
            print(
                f"  note deployed state not found ({state_path}); "
                "automatic deploys will skip until a manual deploy records it."
            )

    if enabled(config, "notify"):
        if NOTIFY_SCRIPT.is_file() and os.access(NOTIFY_SCRIPT, os.X_OK):
            ok("notification script is executable")
        elif NOTIFY_SCRIPT.is_file():
            fail(f"notification script is not executable: {NOTIFY_SCRIPT}")
        else:
            fail(f"notification script not found: {NOTIFY_SCRIPT}")
    else:
        ok("notifications are disabled")

    if not enabled(config, "infra_enabled"):
        ok("Infrastructure deploys are disabled")
    else:
        for label, path in (
            ("infrastructure converge script", INFRA_CONVERGE),
            ("release deploy installer", INSTALL_SCRIPT),
        ):
            if path.is_file() and os.access(path, os.X_OK):
                ok(f"{label} is executable")
            elif path.is_file():
                fail(f"{label} is not executable: {path}")
            else:
                fail(f"{label} not found: {path}")

        infra_state = infra_state_path()
        if not infra_state.is_file():
            print(
                f"  note infrastructure state not found ({infra_state}); "
                "automatic deploys will skip until ./deploy/converge.sh records it."
            )

    try:
        STATE_DIR.mkdir(parents=True, exist_ok=True)
        probe = STATE_DIR / ".deploy-write-test"
        probe.write_text("", encoding="utf-8")
        probe.unlink()
        ok(f"state directory is writable: {STATE_DIR}")
    except OSError as error:
        fail(f"state directory is not writable: {STATE_DIR}: {error}")

    print()
    if failures:
        print(f"Deploy preflight failed: {failures} error(s).", file=sys.stderr)
        return 1

    print("Deploy preflight passed.")
    return 0


def print_status():
    state = load_state()
    print(f"State file:  {STATE_FILE}")
    print(f"Infra state: {infra_state_path()}")
    print(f"Paused:      {'yes' if PAUSE_FILE.exists() else 'no'}")
    print(f"Meal state:  {meal_state_path()}")
    print()

    infra_state = infra_state_path()
    if infra_state.is_file():
        print("Infrastructure state:")
        print(infra_state.read_text(encoding="utf-8").rstrip())
        print()

    if not state:
        print("No deploy state recorded.")
        return 0

    print(json.dumps(state, indent=2))
    return 0


def main():
    parser = argparse.ArgumentParser(
        description=(
            "Deploy new Meal_Project and infrastructure release tags and "
            "record their result."
        )
    )
    action = parser.add_mutually_exclusive_group()
    action.add_argument(
        "--apply",
        action="store_true",
        help="Deploy available releases (default)",
    )
    action.add_argument(
        "--plan",
        action="store_true",
        help="Show what would be deployed",
    )
    action.add_argument(
        "--check",
        action="store_true",
        help="Validate configuration and required paths, then exit",
    )
    action.add_argument(
        "--status",
        action="store_true",
        help="Show recorded deploy state",
    )
    action.add_argument(
        "--pause",
        action="store_true",
        help="Create the pause marker so cron runs do nothing",
    )
    action.add_argument(
        "--resume",
        action="store_true",
        help="Remove the pause marker",
    )
    action.add_argument(
        "--clear-block",
        metavar="SERVICE",
        help="Clear a failed release block (supported: meal, infra)",
    )
    args = parser.parse_args()

    config = merged_config()

    if args.check:
        return check(config)

    if args.plan:
        print_plan(config)
        return 0

    if args.status:
        return print_status()

    if args.pause:
        STATE_DIR.mkdir(parents=True, exist_ok=True)
        PAUSE_FILE.touch()
        print(f"Deploy poller paused: {PAUSE_FILE}")
        return 0

    if args.resume:
        try:
            PAUSE_FILE.unlink()
        except FileNotFoundError:
            pass
        print("Deploy poller resumed.")
        return 0

    if args.clear_block:
        service = args.clear_block.strip().lower()
        if service not in SUPPORTED_SERVICES:
            parser.error(
                f"unsupported service {service!r}; "
                f"choose from: {', '.join(SUPPORTED_SERVICES)}"
            )
        state = load_state()
        clear_blocked_tag(state, service)
        save_state(state)
        if service == "infra":
            clear_infra_failure()
        print(f"Cleared the blocked release for {service}.")
        return 0

    return poll(config)


if __name__ == "__main__":
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        print("\nRelease deploy interrupted.", file=sys.stderr)
        sys.exit(130)
    except Exception as error:  # noqa: BLE001 - cron must log, not traceback
        log(f"Unexpected release deploy error: {error}")
        sys.exit(1)
