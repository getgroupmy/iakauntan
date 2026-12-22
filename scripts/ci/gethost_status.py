#!/usr/bin/env python3
"""Wait for GET.host to say how its deployment of a commit ended.

    gethost_status.py OWNER/REPO SHA BRANCH

GET.host, with a GitHub token in its settings, puts a commit status on
the commit each deployment builds: context ``GET.host: <application>``,
``pending`` once the build has checked the commit out, then ``success``
("Live at <domain>"), ``failure``, or ``error`` when the deployment was
cancelled. This reads those statuses with ``gh api`` and turns them into
the job's result, so a build that breaks on the Mac mini is red in CI
and not only in the dashboard -- including before any domain points at
it, which is when the domain check cannot say anything.

Exit 0: deployed; or a newer push has taken over; or GET.host has said
nothing (it has no token, or the token does not cover this repository --
reported as a warning, because silence is not evidence of a failure).
Exit 1: the deployment failed, or was cancelled while this commit was
still the branch's newest.

Preview deployments (context ending in `` preview``) are ignored. Set
GETHOST_STATUS_CONTEXT to follow one application by its exact context,
when one repository feeds more than one.
"""

from __future__ import annotations

import json
import os
import subprocess
import sys
import time
from dataclasses import dataclass

PREFIX = "GET.host: "

# How long to wait for the first word from GET.host. ``pending`` comes
# only after the build has fetched the commit, so this covers the queue.
FIRST_WORD_SECONDS = 20 * 60
# How long a deployment may stay pending. A cold build clones Flutter and
# precaches the web engine; a warm one reuses those layers.
DEADLINE_SECONDS = 40 * 60
POLL_SECONDS = 30


@dataclass(frozen=True)
class Verdict:
    kind: str  # wait | success | failure | cancelled | silent | slow
    statuses: tuple = ()


def ours(statuses: list[dict], context: str | None) -> list[dict]:
    """The GET.host statuses that speak for this commit's deployment."""
    picked = []
    for s in statuses:
        c = s.get("context") or ""
        if context:
            if c == context:
                picked.append(s)
        elif c.startswith(PREFIX) and not c.endswith(" preview"):
            picked.append(s)
    return picked


def decide(statuses: list[dict], elapsed: float, context: str | None = None) -> Verdict:
    """What the combined status (latest per context) says, at ``elapsed``."""
    mine = tuple(ours(statuses, context))
    if not mine:
        return Verdict("silent" if elapsed >= FIRST_WORD_SECONDS else "wait")
    states = {s.get("state") for s in mine}
    if "failure" in states:
        return Verdict("failure", tuple(s for s in mine if s.get("state") == "failure"))
    if "error" in states:
        return Verdict("cancelled", tuple(s for s in mine if s.get("state") == "error"))
    if states == {"success"}:
        return Verdict("success", mine)
    if elapsed >= DEADLINE_SECONDS:
        return Verdict("slow", tuple(s for s in mine if s.get("state") != "success"))
    return Verdict("wait", mine)


def describe(s: dict) -> str:
    text = f"{s.get('context')}: {s.get('state')}"
    if s.get("description"):
        text += f" -- {s['description']}"
    if s.get("target_url"):
        text += f" ({s['target_url']})"
    return text


def gh(path: str) -> dict:
    out = subprocess.run(["gh", "api", path], check=True, capture_output=True, text=True)
    return json.loads(out.stdout)


def main(argv: list[str]) -> int:
    if len(argv) != 4:
        print(__doc__.strip().splitlines()[2], file=sys.stderr)
        return 2
    repo, sha, branch = argv[1:]
    context = os.environ.get("GETHOST_STATUS_CONTEXT") or None
    started = time.monotonic()
    while True:
        try:
            combined = gh(f"repos/{repo}/commits/{sha}/status?per_page=100")
            statuses = combined.get("statuses") or []
        except (subprocess.CalledProcessError, json.JSONDecodeError) as e:
            # A failed read is not GET.host's answer; try again next time.
            print(f"could not read the commit's statuses: {e}", file=sys.stderr)
            statuses = None
        elapsed = time.monotonic() - started
        v = decide(statuses or [], elapsed, context) if statuses is not None else Verdict("wait")
        if v.kind == "wait" and statuses is None and elapsed >= FIRST_WORD_SECONDS:
            v = Verdict("silent")

        if v.kind == "success":
            for s in v.statuses:
                print(describe(s))
            return 0
        if v.kind == "failure":
            for s in v.statuses:
                print(f"::error::{describe(s)}")
            return 1
        if v.kind == "cancelled":
            head = gh(f"repos/{repo}/commits/{branch}").get("sha")
            if head != sha:
                print(f"::notice::GET.host cancelled this deployment; {branch} has moved on to {head}, whose own run follows it.")
                return 0
            for s in v.statuses:
                print(f"::error::{describe(s)}")
            print("::error::The deployment was cancelled while this commit was still the newest: the commit is not deployed.")
            return 1
        if v.kind == "silent":
            print(
                "::warning::GET.host has put no status on this commit in "
                f"{FIRST_WORD_SECONDS // 60} minutes. Either the deploy link did not "
                "start a deployment, or GET.host's GitHub token (Settings -> GitHub) "
                "does not cover this repository with 'Commit statuses: Read and write'. "
                "Look at the application's deployments at host.getcdn.link."
            )
            return 0
        if v.kind == "slow":
            for s in v.statuses:
                print(f"::warning::still not finished after {DEADLINE_SECONDS // 60} minutes: {describe(s)}")
            return 0
        now = ", ".join(describe(s) for s in v.statuses) or "nothing yet"
        print(f"{int(elapsed)}s: {now}", flush=True)
        time.sleep(POLL_SECONDS)


if __name__ == "__main__":
    sys.exit(main(sys.argv))
