#!/usr/bin/env python3
"""Report this host's container health to healthchecks.io.

Run every 5 minutes by docker-check@<host>.timer. Sends a success ping when every container
is running and, if it has a healthcheck, healthy. Sends a failure ping with the reasons when:

  - the Docker daemon does not respond,
  - a container is not running, or is running but unhealthy
    (checked a second time after 60 s, to ride out deploys and watchtower updates),
  - a container was restarted by its restart policy since the last run
    (catches crash loops that a single snapshot every 5 minutes would miss),
  - this script itself crashes (the traceback is sent).

If this script stops running at all, healthchecks.io alerts on the missing ping.

Environment:
  HC_CONTAINERS_URL  ping URL, e.g. https://hc-ping.com/<uuid>
                     (from the host's healthcheck.secret, loaded by the unit's EnvironmentFile=)
  STATE_DIRECTORY    set by systemd (StateDirectory=); keeps restart counts between runs

Usage:
  docker-check.py            check and ping
  docker-check.py --dry-run  check and print the report; no ping, restart counts not saved

Exits 0 when the report was delivered (healthy or not), 1 when the ping could not be sent.
Uses only the Python standard library and the docker CLI.
"""

import json
import os
import subprocess
import sys
import time
import traceback
import urllib.request
from pathlib import Path

RECHECK_DELAY_SECONDS = 60
STATE_FILE = Path(os.environ.get("STATE_DIRECTORY", "/var/lib/docker-check")) / "restarts.json"


# --- Docker -----------------------------------------------------------------------------------

def docker_is_responding():
    result = subprocess.run(["docker", "info"], capture_output=True, timeout=60)
    return result.returncode == 0


def list_containers():
    """Return `docker inspect` data for every container on the host, running or not."""
    ps = subprocess.run(["docker", "ps", "--all", "--quiet"],
                        capture_output=True, text=True, timeout=60, check=True)
    ids = ps.stdout.split()
    if not ids:
        return []

    inspect = subprocess.run(["docker", "inspect", *ids], capture_output=True, text=True, timeout=60)
    containers = json.loads(inspect.stdout or "[]")
    # A container removed between `ps` and `inspect` makes inspect exit non-zero, but it still
    # prints the others. Only treat it as an error when nothing came back at all.
    if inspect.returncode != 0 and not containers:
        raise RuntimeError(f"docker inspect failed: {inspect.stderr.strip()}")
    return containers


def name_of(container):
    return container["Name"].lstrip("/")


# --- Checks -----------------------------------------------------------------------------------

def find_unhealthy(containers):
    """One line per container that is not running, or running but unhealthy."""
    problems = []
    for container in containers:
        state = container["State"]
        if state["Status"] != "running":
            problems.append(f"{name_of(container)}: {state['Status']} (exit code {state['ExitCode']})")
        elif state.get("Health", {}).get("Status") == "unhealthy":
            problems.append(f"{name_of(container)}: unhealthy{last_health_output(state)}")
    return problems


def last_health_output(state):
    """The output of the most recent failed healthcheck, shortened, to include in the alert."""
    log = state.get("Health", {}).get("Log") or []
    if not log:
        return ""
    output = " ".join(log[-1].get("Output", "").split())
    return f" ({output[:200]})" if output else ""


def find_new_restarts(containers, previous_counts):
    """One line per container whose restart count went up since the last run.

    RestartCount only counts restarts done by the restart policy (not `docker restart` or a
    reboot). It is tracked per container ID, so a container recreated by compose or watchtower
    gets a new ID and starts from zero instead of being reported.
    """
    restarts = []
    for container in containers:
        before = previous_counts.get(container["Id"])
        now = container["RestartCount"]
        if before is not None and now > before:
            restarts.append(f"{name_of(container)}: restarted {now - before}x since the last check")
    return restarts


# --- State (restart counts from the previous run) ---------------------------------------------

def load_restart_counts():
    try:
        return json.loads(STATE_FILE.read_text())
    except (FileNotFoundError, json.JSONDecodeError):
        return {}  # first run, or a damaged file: start over without reporting restarts


def save_restart_counts(containers):
    counts = {container["Id"]: container["RestartCount"] for container in containers}
    STATE_FILE.parent.mkdir(parents=True, exist_ok=True)
    temporary = STATE_FILE.with_suffix(".tmp")
    temporary.write_text(json.dumps(counts, indent=2))
    temporary.replace(STATE_FILE)  # atomic, so a crash mid-write never leaves half a file


# --- healthchecks.io --------------------------------------------------------------------------

def ping(healthy, message):
    url = os.environ["HC_CONTAINERS_URL"] + ("" if healthy else "/fail")
    request = urllib.request.Request(url, data=message.encode(), method="POST")
    for attempt in range(1, 4):
        try:
            with urllib.request.urlopen(request, timeout=10):
                return
        except OSError:  # network errors and HTTP errors are both OSError subclasses
            if attempt == 3:
                raise
            time.sleep(5)


# --- Main -------------------------------------------------------------------------------------

def check(save_state):
    """Return (healthy, message)."""
    if not docker_is_responding():
        return False, "docker daemon is not responding"

    containers = list_containers()
    problems = find_unhealthy(containers)
    if problems:
        time.sleep(RECHECK_DELAY_SECONDS)
        containers = list_containers()
        problems = find_unhealthy(containers)

    problems += find_new_restarts(containers, load_restart_counts())
    if save_state:
        save_restart_counts(containers)

    if problems:
        return False, "\n".join(problems)
    running = sum(1 for container in containers if container["State"]["Status"] == "running")
    return True, f"{running} containers running, all healthy"


def main():
    dry_run = "--dry-run" in sys.argv[1:]

    try:
        healthy, message = check(save_state=not dry_run)
    except Exception:
        healthy, message = False, "docker-check crashed:\n" + traceback.format_exc()

    if dry_run:
        print("OK" if healthy else "FAIL")
        print(message)
        return 0

    try:
        ping(healthy, message)
    except Exception:
        print(message, file=sys.stderr)
        traceback.print_exc()
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
