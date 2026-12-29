"""Server state: JMAP state/changelog (RFC 8620 §5.2) and id counters.

Counters and state deliberately live in mutable containers (dicts) instead of
plain module-level ints - that way other modules can mutate them via dict
access, without needing a `global` per caller here.
"""

import os

STATE = {"n": 1}
COUNTERS = {"mailbox": 0, "email": 0, "push": 0}

# Change log for Email/changes and Mailbox/changes (RFC 8620 §5.2). Each entry
# records which objects were touched by the transition to state n.
CHANGELOG = []

# Test switch: with MOCK_FAIL_WRITES=1 the server hard-aborts every write call
# (Email/set). Lets the app's offline behavior be checked - changes then have
# to land in the outbox instead of being lost.
FAIL_WRITES = os.environ.get("MOCK_FAIL_WRITES") == "1"


class SimulatedNetworkFailure(Exception):
    """Signals to the handler that the connection should be dropped instead of answered."""


def state():
    return f"s{STATE['n']}"


def bump_state():
    STATE["n"] += 1


def record_change(kind, created=None, updated=None, destroyed=None):
    bump_state()
    CHANGELOG.append({
        "n": STATE["n"],
        "kind": kind,
        "created": list(created or []),
        "updated": list(updated or []),
        "destroyed": list(destroyed or []),
    })


def changes_since(kind, since_state, max_changes):
    """Aggregates the log from `since_state`. An unknown state (too old or never
    issued) returns cannotCalculateChanges - just like a real server whose log
    doesn't reach back far enough."""
    if not since_state.startswith("s"):
        return None
    try:
        since = int(since_state[1:])
    except ValueError:
        return None
    if since > STATE["n"]:
        return None
    # Nothing logged and the state is older than the first entry: no delta possible.
    relevant = [entry for entry in CHANGELOG if entry["n"] > since]
    if relevant and since < min(entry["n"] for entry in CHANGELOG) - 1:
        return None

    created, updated, destroyed = [], [], []
    for entry in relevant:
        if entry["kind"] != kind:
            continue
        for eid in entry["created"]:
            if eid in destroyed:
                destroyed.remove(eid)
            if eid not in created:
                created.append(eid)
        for eid in entry["updated"]:
            if eid in created or eid in destroyed:
                continue
            if eid not in updated:
                updated.append(eid)
        for eid in entry["destroyed"]:
            if eid in created:
                created.remove(eid)
            elif eid in updated:
                updated.remove(eid)
            if eid not in destroyed:
                destroyed.append(eid)

    total = len(created) + len(updated) + len(destroyed)
    has_more = total > max_changes
    if has_more:
        # For simplicity the state doesn't advance when truncating - the client then
        # asks again with the same state. Fine for the mock since the data sets are small.
        created = created[:max_changes]
        updated = updated[:max(0, max_changes - len(created))]
        destroyed = destroyed[:max(0, max_changes - len(created) - len(updated))]
    return {
        "created": created,
        "updated": updated,
        "destroyed": destroyed,
        "hasMoreChanges": has_more,
    }
