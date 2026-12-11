#!/usr/bin/env python3
"""Shared version classification and automatic-update eligibility policy.

Per-service maximum levels are configured in
`auto-update/auto-update.conf`:

    Traefik_level=patch
    Portainer_level=minor
    HomeAssistant_level=patch

`HomeAssistant` is a configuration alias for the canonical `Home Assistant`
service name used by the checker, health checks, and reports.

Valid levels, from least to most permissive:

    none   - never update automatically
    patch  - same major.minor   (v3.8.1 -> v3.8.5)
    minor  - same major         (v3.8.1 -> v3.9.0)
    major  - any newer release  (v3.8.1 -> v4.0.0)

The running version defines the comparison point, so a manual upgrade moves the
window with it. Missing keys fall back to the defaults below, which preserve
the original behavior.
"""

from pathlib import Path
import re


REPO_ROOT = Path(__file__).resolve().parent.parent
CONFIG_FILE = REPO_ROOT / "auto-update" / "auto-update.conf"

VALID_LEVELS = ("none", "patch", "minor", "major")
LEVEL_RANK = {
    name: rank
    for rank, name in enumerate(VALID_LEVELS)
}

DEFAULT_LEVELS = {
    "Traefik": "patch",
    "Portainer": "minor",
    "Home Assistant": "patch",
}

SERVICE_ALIASES = {
    "HomeAssistant": "Home Assistant",
}


def canonical_service(name):
    """Map a configuration alias to the canonical service name."""
    cleaned = str(name).strip()
    return SERVICE_ALIASES.get(cleaned, cleaned)


def load_config(path=None):
    """Parse KEY=value lines from the auto-update configuration."""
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


def update_levels(config=None):
    """Return the configured maximum level per service.

    Defaults are applied first, then any `*_level` keys override them. Unknown
    services are returned too so validation can reject typos.
    """
    if config is None:
        config = load_config()

    levels = {
        canonical_service(service): level
        for service, level in DEFAULT_LEVELS.items()
    }

    for key, value in config.items():
        if key.endswith("_level"):
            service = canonical_service(key[:-len("_level")])
            levels[service] = str(value).strip().lower()

    return levels


def parse_version(version):
    """Return a (major, minor, patch) tuple, or None if unparseable.

    Two-part versions (PostgreSQL uses major.minor) are padded with patch 0.
    """
    match = re.search(r"(\d+)\.(\d+)(?:\.(\d+))?", str(version or ""))
    if not match:
        return None
    major, minor, patch = match.groups()
    return (int(major), int(minor), int(patch or 0))


def change_level(current, latest):
    """Classify the change between two versions."""
    current_parts = parse_version(current)
    latest_parts = parse_version(latest)

    if current_parts is None or latest_parts is None:
        return "unknown"
    if latest_parts[0] != current_parts[0]:
        return "major"
    if latest_parts[1] != current_parts[1]:
        return "minor"
    if latest_parts[2] != current_parts[2]:
        return "patch"
    return "none"


def auto_update_decision(service, current, latest, status, level=None, config=None):
    """Return (eligible, reason) for automatic updates.

    `status` is the update checker's comparison result. `level` overrides the
    configured maximum for the service; otherwise it is read from the config.
    """
    if str(status).upper() != "UPDATE_AVAILABLE":
        return False, "no update available"

    change = change_level(current, latest)

    if change == "unknown":
        return False, "version could not be parsed"
    if change == "none":
        return False, "no version change"

    if level is None:
        level = update_levels(config).get(service, "none")

    level = str(level).strip().lower()

    if level not in LEVEL_RANK:
        return False, f"invalid configured level: {level}"

    if LEVEL_RANK[change] <= LEVEL_RANK[level]:
        return True, f"{change} release within configured {level} level"

    return False, f"{change} release exceeds configured {level} level"
