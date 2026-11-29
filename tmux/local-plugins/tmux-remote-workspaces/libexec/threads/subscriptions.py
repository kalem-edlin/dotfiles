"""subscriptions -- wake-up registrations for the global on_status hook (I35).

STUB from the scaffold; the subscriptions unit implements it. Not a script:
rwthreads.py injects `rt`.
"""

from __future__ import annotations

from typing import Any

rt: Any = None  # rwthreads


def claim_locked(env, st, event):
    """Under the authority lock, right after `event` was committed: remove
    and return the matching registrations as hook payload entries."""
    return []


def cmd_subscribe(env, args):
    rt.err("subscribe is not built yet")
    return rt.EX_FAIL


def cmd_unsubscribe(env, args):
    rt.err("unsubscribe is not built yet")
    return rt.EX_FAIL
