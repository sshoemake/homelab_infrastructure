#!/usr/bin/env python3
"""Apply eligible Portainer, Traefik, and Home Assistant updates.

This is the acting counterpart to the read-only update checker. It reads
updates/update_check.py output, selects only the updates allowed by
updates/update_policy.py, and runs the existing guarded deploy paths.

Default mode is a plan: it prints what would happen and changes nothing.
--apply performs the updates, one service at a time, stopping on the first
failure. Each deploy path already takes its own backup and rolls back on error.
Home Assistant updates pass the checker's exact version and digest so the
deploy path applies the version that was classified, not a later release.
"""

import argparse
from datetime import datetime, timezone
import fcntl
import json
import os
from pathlib import Path
import re
import subprocess
import sys


SCRIPT_DIR = Path(__file__).resolve().parent
REPO_ROOT = SCRIPT_DIR.parent
UPDATES_DIR = REPO_ROOT / "updates"

sys.path.insert(0, str(UPDATES_DIR))
from update_policy import (  # noqa: E402
    VALID_LEVELS,
    auto_update_decision,
    canonical_service,
    change_level,
    load_config as policy_load_config,
    update_levels,
)


UPDATE_CHECK = UPDATES_DIR / "update_check.sh"
HEALTH_CHECK = UPDATES_DIR / "health.sh"
NOTIFY_SCRIPT = REPO_ROOT / "notifications" / "notify.sh"
CONF_FILE = SCRIPT_DIR / "auto-update.conf"

STATE_DIR = Path.home() / ".local" / "state" / "homelab"
LOG_FILE = STATE_DIR / "auto_update.log"
LOCK_FILE = STATE_DIR / "auto-update.lock"
DEPLOY_LOCK_FILE = STATE_DIR / "deploy.lock"

DEFAULT_CONFIG = {
    "enabled": "1",
    "services": "Portainer Traefik HomeAssistant",
    "notify": "1",
    "deploy_timeout_minutes": "60",
}

DEPLOY_COMMANDS = {
    "Portainer": lambda item: [
        str(REPO_ROOT / "portainer" / "deploy.sh"),
        item["tag"],
        "--yes",
    ],
    "Traefik": lambda item: [
        str(REPO_ROOT / "meal_project" / "compose" / "deploy.sh"),
        "--traefik",
        item["tag"],
        "--yes",
    ],
    "Home Assistant": lambda item: [
        str(REPO_ROOT / "homeassistant" / "deploy.sh"),
        "upgrade",
        "--target-version",
        str(item["latest_version"]),
        "--target-digest",
        str(item["platform_digest"]),
    ],
}

APPLY_ORDER = ("Portainer", "Traefik", "Home Assistant")

HA_VERSION_PATTERN = re.compile(r"^[0-9]{4}\.[0-9]{1,2}\.[0-9]{1,2}$")
DIGEST_PATTERN = re.compile(r"^sha256:[a-f0-9]{64}$")


def log(message):
    """Write a timestamped line to stderr and the updater log."""
    line = f"[{datetime.now().strftime('%Y-%m-%d %H:%M:%S')}] {message}"
    print(line, file=sys.stderr, flush=True)
    try:
        STATE_DIR.mkdir(parents=True, exist_ok=True)
        with LOG_FILE.open("a", encoding="utf-8") as handle:
            handle.write(line + "\n")
    except OSError:
        pass


def load_config(path):
    """Load file values over the built-in defaults.

    Parsing is shared with the update checker so the daily email and the
    orchestrator always agree on the configured levels.
    """
    config = dict(DEFAULT_CONFIG)
    config.update(policy_load_config(path))
    return config


def configured_services(config):
    return {
        canonical_service(service)
        for service in config.get("services", "").split()
        if service.strip()
    }


def parse_timeout(config):
    raw = str(config.get("deploy_timeout_minutes", "60")).strip()
    minutes = int(raw)
    if minutes < 1:
        raise ValueError("deploy_timeout_minutes must be at least 1")
    return minutes * 60


def deploy_timeout(config):
    try:
        return parse_timeout(config)
    except (TypeError, ValueError):
        return 60 * 60


def run_json(script, *args, timeout=180):
    """Run a JSON-producing helper and return its parsed report."""
    try:
        result = subprocess.run(
            [str(script), *args],
            capture_output=True,
            text=True,
            timeout=timeout,
            check=False,
        )
    except (OSError, subprocess.TimeoutExpired) as error:
        raise RuntimeError(str(error)) from error

    try:
        return json.loads(result.stdout)
    except json.JSONDecodeError as error:
        detail = result.stderr.strip() or "returned invalid JSON"
        raise RuntimeError(detail) from error


def enrich(item, config):
    """Ensure policy fields exist even for older checker output."""
    current = item.get("current_version")
    latest = item.get("latest_version")

    if "change_level" not in item:
        item["change_level"] = change_level(current, latest)
    if "auto_update" not in item:
        eligible, reason = auto_update_decision(
            item.get("service", ""),
            current,
            latest,
            item.get("status", ""),
            config=config,
        )
        item["auto_update"] = eligible
        item["auto_update_reason"] = reason
    if "auto_update_reason" not in item:
        item["auto_update_reason"] = (
            "eligible" if item.get("auto_update") else "manual review"
        )

    return item


def available_updates(config):
    report = run_json(UPDATE_CHECK, "--json")
    items = [
        enrich(item, config)
        for item in report.get("updates", [])
        if str(item.get("status", "")).upper() == "UPDATE_AVAILABLE"
    ]
    return items


def service_health(service):
    try:
        report = run_json(HEALTH_CHECK, "--json", timeout=180)
    except RuntimeError as error:
        return f"UNKNOWN ({error})"

    for item in report.get("services", []):
        if str(item.get("name", "")).lower() == service.lower():
            return str(item.get("status", "UNKNOWN")).upper()

    return "UNKNOWN"


def valid_tag(tag):
    return bool(tag) and all(
        character.isalnum() or character in "._-"
        for character in str(tag)
    )


def valid_ha_target(item):
    """Require the pin fields needed to apply an exact HA version."""
    return all((
        item.get("repository") == "home-assistant/home-assistant",
        item.get("platform") == "linux/arm64",
        HA_VERSION_PATTERN.fullmatch(str(item.get("latest_version", ""))),
        DIGEST_PATTERN.fullmatch(str(item.get("platform_digest", ""))),
    ))


def print_plan(updates, config):
    enabled = configured_services(config)
    applies = config.get("enabled") == "1"
    levels = update_levels(config)

    print("Auto-update plan")
    print(f"  enabled: {'yes' if applies else 'no (plan only)'}")
    print(f"  services: {', '.join(sorted(enabled)) or 'none'}")
    print(
        "  levels:   "
        + (
            ", ".join(
                f"{service}={levels.get(service, 'none')}"
                for service in sorted(enabled)
            )
            or "none"
        )
    )
    print()

    if not updates:
        print("  No available updates.")
        return

    for item in updates:
        service = item.get("service", "Unknown")
        decision = "AUTO" if item.get("auto_update") else "MANUAL"
        note = item.get("auto_update_reason", "")
        if item.get("auto_update") and service not in enabled:
            decision = "MANUAL"
            note = "service is disabled in auto-update.conf"
        print(
            f"  {decision:<6} {service} "
            f"{item.get('current_version', '?')} -> "
            f"{item.get('latest_version', '?')} "
            f"({item.get('change_level', 'unknown')})"
            + (f" - {note}" if note else "")
        )


def run_deploy(service, item, timeout_seconds, capture):
    command = DEPLOY_COMMANDS[service](item)

    kwargs = {}
    if capture:
        kwargs = {
            "stdout": subprocess.PIPE,
            "stderr": subprocess.STDOUT,
        }

    try:
        result = subprocess.run(
            command,
            stdin=subprocess.DEVNULL,
            text=True,
            timeout=timeout_seconds,
            check=False,
            **kwargs,
        )
    except subprocess.TimeoutExpired:
        return 124, f"timed out after {timeout_seconds} seconds"
    except OSError as error:
        return 1, str(error)

    return result.returncode, (result.stdout or "")


def apply_updates(updates, config, capture):
    enabled = configured_services(config)
    timeout_seconds = deploy_timeout(config)
    results = {"applied": [], "failed": [], "skipped": []}

    def order_key(item):
        service = item.get("service", "")
        try:
            return APPLY_ORDER.index(service)
        except ValueError:
            return len(APPLY_ORDER)

    for item in sorted(updates, key=order_key):
        service = item.get("service", "Unknown")

        if not item.get("auto_update"):
            results["skipped"].append({
                "service": service,
                "reason": item.get("auto_update_reason", "manual review"),
            })
            continue

        if service not in enabled:
            results["skipped"].append({
                "service": service,
                "reason": "service is disabled in auto-update.conf",
            })
            continue

        if service not in DEPLOY_COMMANDS:
            results["skipped"].append({
                "service": service,
                "reason": "no deploy command is configured",
            })
            continue

        tag = item.get("tag", "")
        if service != "Home Assistant" and not valid_tag(tag):
            results["skipped"].append({
                "service": service,
                "reason": f"unsafe image tag: {tag!r}",
            })
            continue

        if service == "Home Assistant" and not valid_ha_target(item):
            results["skipped"].append({
                "service": service,
                "reason": "missing or invalid target version/digest",
            })
            continue

        health = service_health(service)
        if health != "HEALTHY":
            log(f"Skipping {service}: current health is {health}.")
            results["skipped"].append({
                "service": service,
                "reason": f"current health is {health}",
            })
            continue

        record = {
            "service": service,
            "current_version": item.get("current_version"),
            "latest_version": item.get("latest_version"),
            "change_level": item.get("change_level", "unknown"),
            "tag": tag,
        }

        log(
            f"Applying {service} "
            f"{record['current_version']} -> {record['latest_version']} "
            f"({record['change_level']})."
        )

        returncode, output = run_deploy(
            service,
            item,
            timeout_seconds,
            capture,
        )
        if capture and output:
            record["output"] = output[-4000:]

        if returncode != 0:
            record["error"] = f"deploy command exited {returncode}"
            results["failed"].append(record)
            log(f"ERROR: {service} update failed; stopping.")
            break

        record["post_health"] = service_health(service)
        results["applied"].append(record)

        if record["post_health"] != "HEALTHY":
            record["error"] = (
                f"update completed but health is {record['post_health']}"
            )
            results["failed"].append(results["applied"].pop())
            log(f"ERROR: {service} is {record['post_health']} after update; stopping.")
            break

        log(f"{service} is healthy after the update.")

    return results


def notify(config, updates, results):
    if config.get("notify") != "1":
        return
    if not results["applied"] and not results["failed"]:
        return

    failed = bool(results["failed"])
    status = "failure" if failed else "success"

    if failed:
        subject = f"Homelab auto-update failed: {len(results['failed'])} service(s)"
    else:
        subject = f"Homelab auto-update: {len(results['applied'])} service(s) updated"

    lines = [
        "Automatic infrastructure updates",
        "",
        f"Applied: {len(results['applied'])}",
        f"Failed:  {len(results['failed'])}",
    ]

    if results["applied"]:
        lines += ["", "UPDATED"]
        for item in results["applied"]:
            lines.append(
                f"- {item['service']} "
                f"{item['current_version']} -> {item['latest_version']}"
            )

    if results["failed"]:
        lines += ["", "FAILED"]
        for item in results["failed"]:
            lines.append(
                f"- {item['service']} "
                f"{item['current_version']} -> {item['latest_version']}"
                f" ({item.get('error', 'unknown error')})"
            )

    manual = [item for item in updates if not item.get("auto_update")]
    if manual:
        lines += [
            "",
            f"Manual review still pending: {len(manual)} update(s).",
            "See the daily infrastructure report for details.",
        ]

    try:
        result = subprocess.run(
            [str(NOTIFY_SCRIPT), status, subject, "\n".join(lines)],
            check=False,
        )
    except OSError as error:
        log(f"WARNING: notification failed: {error}")
        return

    if result.returncode == 0:
        log("Update notification sent.")
    else:
        log(f"WARNING: notification exited {result.returncode}.")


def check_preflight(config):
    failures = 0

    def ok(label):
        print(f"  ok   {label}")

    def fail(label):
        nonlocal failures
        failures += 1
        print(f"  FAIL {label}", file=sys.stderr)

    print("Auto-update preflight")

    required = (
        UPDATE_CHECK,
        HEALTH_CHECK,
        NOTIFY_SCRIPT,
        REPO_ROOT / "portainer" / "deploy.sh",
        REPO_ROOT / "meal_project" / "compose" / "deploy.sh",
        REPO_ROOT / "homeassistant" / "deploy.sh",
        UPDATES_DIR / "update_policy.py",
    )
    for path in required:
        if path.is_file():
            ok(str(path.relative_to(REPO_ROOT)))
        else:
            fail(f"missing {path.relative_to(REPO_ROOT)}")

    if os.access(REPO_ROOT / "portainer" / "deploy.sh", os.X_OK):
        ok("portainer deploy is executable")
    else:
        fail("portainer deploy is not executable")

    if os.access(REPO_ROOT / "meal_project" / "compose" / "deploy.sh", os.X_OK):
        ok("meal_project deploy is executable")
    else:
        fail("meal_project deploy is not executable")

    if os.access(REPO_ROOT / "homeassistant" / "deploy.sh", os.X_OK):
        ok("homeassistant deploy is executable")
    else:
        fail("homeassistant deploy is not executable")

    if config.get("enabled") in ("0", "1"):
        ok("enabled is valid")
    else:
        fail("enabled must be 0 or 1")

    if config.get("notify") in ("0", "1"):
        ok("notify is valid")
    else:
        fail("notify must be 0 or 1")

    unknown = configured_services(config) - set(DEPLOY_COMMANDS)
    if unknown:
        fail(f"unsupported services: {', '.join(sorted(unknown))}")
    else:
        ok("configured services are supported")

    levels = update_levels(config)
    invalid_levels = {
        service: level
        for service, level in levels.items()
        if level not in VALID_LEVELS
    }
    if invalid_levels:
        for service, level in sorted(invalid_levels.items()):
            fail(
                f"{service}_level must be one of "
                f"{', '.join(VALID_LEVELS)}; got {level!r}"
            )
    else:
        ok("configured update levels are valid")

    unknown_levels = set(levels) - set(DEPLOY_COMMANDS)
    if unknown_levels:
        fail(
            "level keys for unsupported services: "
            + ", ".join(sorted(unknown_levels))
        )
    else:
        ok("configured update levels are supported")

    try:
        parse_timeout(config)
        ok("deploy timeout is valid")
    except (TypeError, ValueError):
        fail("deploy timeout is invalid")

    if failures:
        print(f"Preflight failed: {failures} problem(s).", file=sys.stderr)
        return 1

    print("Preflight passed.")
    return 0


def main():
    parser = argparse.ArgumentParser(
        description=(
            "Apply eligible Portainer, Traefik, and Home Assistant updates."
        )
    )
    parser.add_argument(
        "--apply",
        action="store_true",
        help="Apply eligible updates (default is a plan)",
    )
    parser.add_argument(
        "--plan",
        action="store_true",
        help="Print what would be updated (default)",
    )
    parser.add_argument(
        "--json",
        action="store_true",
        help="Print machine-readable JSON",
    )
    parser.add_argument(
        "--check",
        action="store_true",
        help="Validate repository paths and configuration, then exit",
    )
    args = parser.parse_args()

    config = load_config(CONF_FILE)

    if args.check:
        return check_preflight(config)

    if args.plan and args.apply:
        parser.error("--plan and --apply are mutually exclusive")

    apply = args.apply
    capture = args.json

    print_mode = not args.json

    STATE_DIR.mkdir(parents=True, exist_ok=True)

    try:
        updates = available_updates(config)
    except RuntimeError as error:
        log(f"ERROR: update check failed: {error}")
        return 1

    if print_mode:
        print_plan(updates, config)

    if not apply:
        if args.json:
            levels = update_levels(config)
            services = sorted(configured_services(config))
            print(json.dumps({
                "mode": "plan",
                "timestamp": datetime.now(timezone.utc).isoformat(),
                "enabled": config.get("enabled") == "1",
                "services": services,
                "levels": {
                    service: levels.get(service, "none")
                    for service in services
                },
                "updates": updates,
            }, indent=2))
        return 0

    if config.get("enabled") != "1":
        log("Automatic updates are disabled (enabled=0); nothing applied.")
        if args.json:
            print(json.dumps({
                "mode": "apply",
                "enabled": False,
                "applied": [],
                "failed": [],
                "skipped": [
                    {"service": item.get("service"),
                     "reason": "automatic updates are disabled"}
                    for item in updates
                ],
            }, indent=2))
        return 0

    lock_handle = LOCK_FILE.open("w", encoding="utf-8")
    try:
        fcntl.flock(lock_handle.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        lock_handle.close()
        log("ERROR: another auto-update run is already in progress.")
        return 1

    # Release deploys and automatic updates must not change the host at the
    # same time. A shared lock blocks the poller's exclusive deploy lock and
    # lets this run yield when a release deploy is already in progress.
    deploy_lock_handle = DEPLOY_LOCK_FILE.open("w", encoding="utf-8")
    try:
        fcntl.flock(deploy_lock_handle.fileno(), fcntl.LOCK_SH | fcntl.LOCK_NB)
    except OSError:
        deploy_lock_handle.close()
        fcntl.flock(lock_handle.fileno(), fcntl.LOCK_UN)
        lock_handle.close()
        log("A release deploy is in progress; skipping automatic updates this run.")
        return 0

    try:
        if print_mode:
            print()
            print("Applying updates")
            print()

        results = apply_updates(updates, config, capture)
        notify(config, updates, results)

        if print_mode:
            print()
            print(
                f"Applied: {len(results['applied'])}  "
                f"Failed: {len(results['failed'])}  "
                f"Skipped: {len(results['skipped'])}"
            )

        if args.json:
            print(json.dumps({
                "mode": "apply",
                "timestamp": datetime.now(timezone.utc).isoformat(),
                "enabled": True,
                **results,
            }, indent=2))

        return 1 if results["failed"] else 0
    finally:
        fcntl.flock(deploy_lock_handle.fileno(), fcntl.LOCK_UN)
        deploy_lock_handle.close()
        fcntl.flock(lock_handle.fileno(), fcntl.LOCK_UN)
        lock_handle.close()


if __name__ == "__main__":
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        print("\nAuto-update interrupted.", file=sys.stderr)
        sys.exit(130)
