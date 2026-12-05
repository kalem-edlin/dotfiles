"""peer_config -- roster, self identity and membership fingerprint (B4-B6).

`thread_mirroring.topology: "peer"` makes this host a member of an ordered
roster of equal peers (and optional observers). This module only reads the
configuration and the persisted host ID; it never writes (peer-init is the
one writer, in peer_cli).

Roster (B4): `thread_mirroring.peers`, an ordered list of
`{"alias", "host_id", "role"}`; role is `peer` or `observer`, `alias` the SSH
destination and display name, `host_id` a lowercase UUID. Order is routing
order only. Duplicate aliases or IDs, a bad role or a bad ID make the whole
roster invalid; an invalid roster blocks every mutation (exit 7) while reads
still run.

Self (B5): the roster entry whose host_id equals `$STATE/peer/host-id`.
`RW_THREADS_HOST=<alias>` selects the entry instead (tests and sandboxes) and
must agree with an existing host-id file. A host in no roster entry is a
client (D21). With an unusable roster a host that has an alias or a host-id
file still counts as a peer for reads (role `peer`), never for mutations.

Membership fingerprint (B6): sha256 of the canonical JSON of the roster
(alias, host_id, role, in order).

Not a script: rwthreads.py injects `rt`.
"""

from __future__ import annotations

import hashlib
import json
import os
from typing import Any

rt: Any = None  # rwthreads

ROLES = ("peer", "observer")
CLIENT = "client"


def host_id_path(env):
    return env.p("peer", "host-id")


def fingerprint_of(roster):
    """sha256 hex of the canonical roster JSON."""
    doc = [{"alias": e["alias"], "host_id": e["host_id"], "role": e["role"]} for e in roster]
    return hashlib.sha256(
        json.dumps(doc, sort_keys=True, separators=(",", ":")).encode("utf-8")).hexdigest()


class PeerConfig:
    def __init__(self, env):
        self.env = env
        self.problems = []  # [{"code", "detail"}] -- roster, then identity
        self.roster = []
        self.fingerprint = None
        self._parse_roster(env.tm.get("peers"))
        self.alias_env = None
        self.file_id = None
        self.entry = None
        self.role = CLIENT
        self.self_id = None
        self._identify()

    # --- roster (B4) ------------------------------------------------------
    def _problem(self, code, detail=""):
        self.problems.append({"code": code, "detail": detail})

    def _parse_roster(self, raw):
        if not isinstance(raw, list) or not raw:
            self._problem("roster_missing", "thread_mirroring.peers must be a non-empty list")
            return
        roster, aliases, ids = [], set(), set()
        bad = False
        for i, e in enumerate(raw):
            if not isinstance(e, dict):
                self._problem("roster_invalid", "entry %d is not an object" % i)
                bad = True
                continue
            alias, hid, role = e.get("alias"), e.get("host_id"), e.get("role")
            if not (isinstance(alias, str) and rt.HOST_RE.match(alias)):
                self._problem("roster_invalid", "entry %d: bad alias" % i)
                bad = True
                continue
            if rt.norm_uuid(hid) != hid:
                self._problem("roster_invalid", "entry %d (%s): host_id must be a lowercase UUID" % (i, alias))
                bad = True
                continue
            if role not in ROLES:
                self._problem("roster_invalid", "entry %d (%s): role must be peer or observer" % (i, alias))
                bad = True
                continue
            if alias in aliases:
                self._problem("roster_invalid", "duplicate alias %s" % alias)
                bad = True
            if hid in ids:
                self._problem("roster_invalid", "duplicate host_id %s" % hid)
                bad = True
            aliases.add(alias)
            ids.add(hid)
            roster.append({"alias": alias, "host_id": hid, "role": role})
        if bad:
            return
        self.roster = roster
        self.fingerprint = fingerprint_of(roster)

    @property
    def roster_valid(self):
        return self.fingerprint is not None

    def by_alias(self, alias):
        for e in self.roster:
            if e["alias"] == alias:
                return e
        return None

    def by_id(self, host_id):
        for e in self.roster:
            if e["host_id"] == host_id:
                return e
        return None

    def alias_of(self, host_id):
        e = self.by_id(host_id)
        return e["alias"] if e else None

    # --- identity (B5) ----------------------------------------------------
    def _identify(self):
        env = self.env
        h = os.environ.get("RW_THREADS_HOST", "")
        self.alias_env = h if rt.HOST_RE.match(h) else None
        path = host_id_path(env)
        if os.path.exists(path):
            try:
                with open(path) as f:
                    self.file_id = rt.norm_uuid(f.read().strip())
            except OSError:
                self.file_id = None
            if self.file_id is None:
                self._problem("identity_unreadable", "%s does not hold a lowercase UUID" % path)
        entry = None
        if self.alias_env:
            entry = self.by_alias(self.alias_env)
            expect = entry["host_id"] if entry else None
            if self.file_id is not None and (
                    (expect is not None and self.file_id != expect)
                    or (expect is None and self.by_id(self.file_id) is not None)):
                self._problem("identity_mismatch",
                              "RW_THREADS_HOST=%s disagrees with the persisted host ID %s" % (
                                  self.alias_env, self.file_id))
        elif self.file_id is not None:
            entry = self.by_id(self.file_id)
        self.entry = entry
        if entry is not None:
            self.role = entry["role"]
            self.self_id = entry["host_id"]
        elif not self.roster_valid and (self.alias_env or self.file_id):
            self.role = "peer"  # unknown roster: reads stay local, mutations are blocked
            self.self_id = self.file_id
        else:
            self.role = CLIENT
            self.self_id = None

    def host_alias(self):
        if self.entry is not None:
            return self.entry["alias"]
        return self.alias_env or CLIENT

    # --- queries ----------------------------------------------------------
    def peers(self, include_self=False):
        """Peer-role entries in roster order (observers excluded)."""
        return [e for e in self.roster if e["role"] == "peer"
                and (include_self or e["host_id"] != self.self_id)]

    def observers(self):
        return [e for e in self.roster if e["role"] == "observer" and e["host_id"] != self.self_id]

    def block_reason(self):
        """None when this host may mutate, else a one-line reason (exit 7)."""
        for p in self.problems:
            return "%s: %s" % (p["code"], p["detail"]) if p["detail"] else p["code"]
        return None

    def membership_ok(self, fp):
        return self.fingerprint is not None and fp == self.fingerprint


def whoami_fields(env):
    pc = env.peer()
    return {"topology": "peer", "role": pc.role, "host_id": pc.self_id,
            "membership": pc.fingerprint, "roster_valid": pc.roster_valid,
            "problems": [p["code"] for p in pc.problems]}
