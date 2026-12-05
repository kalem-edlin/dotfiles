"""peer_watch -- watch with opaque cursors in the peer topology (B10, B12).

Same contract as rwthreads.watch_run (streaming watch, blocking one-shot
`--until`, no polling: the only blocking call is select() on a FIFO that
ingest and peer import wake, registered inside the lock that read the
state), but positions are per-origin cursors instead of one integer:

- `--after <cursor>` selects events whose origin_sequence exceeds the
  cursor's entry for their origin (an absent origin means 0);
- every event, snapshot and `cursor_expired` record printed carries
  `cursor`, the serving peer's per-origin position at that point;
- a watch without `--after` starts at the journal head.

A peer's journal holds each origin's events in origin_sequence order, so a
cursor taken from one peer is valid on any other peer.

Not a script: rwthreads.py injects `rt` and `ps` (peer_store).
"""

from __future__ import annotations

import json
import os
import select
from typing import Any

rt: Any = None  # rwthreads
ps: Any = None  # peer_store


class Reader:
    """Whole journal lines newer than a per-origin position, read outside the
    lock. A pruned (rewritten) journal is a new inode: rescan it."""

    def __init__(self, path, ino=None, offset=0):
        self.path, self.ino, self.off = path, ino, offset

    def read_new(self, pos):
        """-> events above `pos`; each is a (event, cursor_after_it) pair and
        `pos` is advanced in place."""
        try:
            stt = os.stat(self.path)
        except OSError:
            return []
        if self.ino != stt.st_ino or stt.st_size < self.off:
            self.ino, self.off = stt.st_ino, 0
        if stt.st_size == self.off:
            return []
        try:
            with open(self.path, "rb") as f:
                f.seek(self.off)
                data = f.read()
        except OSError:
            return []
        end = data.rfind(b"\n")
        if end == -1:
            return []
        self.off += end + 1
        out = []
        for line in data[:end].split(b"\n"):
            try:
                ev = json.loads(line.decode("utf-8", "replace"))
            except ValueError:
                continue
            if not isinstance(ev, dict):
                continue
            o, seq = ev.get("origin_host_id"), ev.get("origin_sequence")
            if isinstance(o, str) and rt._is_int(seq) and seq > pos.get(o, 0):
                pos[o] = seq
                out.append((ev, ps.encode_cursor(pos)))
        return out


def events_after(st, after):
    """Committed events above the cursor `after` (a dict), in journal order,
    as (event, cursor) pairs. The caller holds st.lock() when the answer must
    be atomic with a decision."""
    pos = dict(after)
    return Reader(st.journal).read_new(pos)


def write_record(out, obj):
    out.write(rt.jdump(obj) + "\n")
    out.flush()


def watch_run(env, flt, after, until, out):
    """Streaming watch (until is None) or blocking one-shot. -> exit code.
    `after` is a decoded cursor dict or None."""
    st = rt.Store(env)
    waiter = None
    immediate = None
    snapshots = []
    expired = False
    try:
        with st.lock():
            if flt.thread_id is not None and st.load_thread(flt.thread_id) is None:
                rt.err("unknown thread %s" % flt.thread_id)
                return rt.EX_UNKNOWN_THREAD
            meta = st.meta()
            head = ps.read_origins(st)
            expired = after is not None and ps.cursor_expired(meta, after)
            if expired and until is not None:
                write_record(out, {"record": "cursor_expired", "after": ps.encode_cursor(after),
                                   "first_by_origin": meta.get("first_by_origin") or {},
                                   "cursor": ps.encode_cursor(head)})
                return rt.EX_EXPIRED
            if until is not None and after is None:
                t = st.load_thread(flt.thread_id)
                if t.get("status") in until:
                    immediate = t
            if immediate is None:
                waiter = rt.Waiter(st)
                try:
                    jst = os.stat(st.journal)
                    ino, size = jst.st_ino, jst.st_size
                except OSError:
                    ino, size = None, 0
                if expired:
                    snapshots = sorted(
                        (dict(rt.snapshot_of(t), cursor=ps.encode_cursor(head), owner_host_id=t.get("owner_host_id"))
                         for t in st.list_threads() if flt.thread(t)),
                        key=lambda s: s["status_event_sequence"] or 0)
        if immediate is not None:
            ev = st.find_event(immediate.get("status_event_sequence"), immediate.get("status_event_origin")) \
                or rt.snapshot_of(immediate)
            write_record(out, dict(ev, cursor=ps.encode_cursor(head)))
            return 0

        if after is None or expired:
            pos, reader = dict(head), Reader(st.journal, ino, size)
        else:
            pos, reader = dict(after), Reader(st.journal)
        if expired:
            write_record(out, {"record": "cursor_expired", "after": ps.encode_cursor(after),
                               "first_by_origin": meta.get("first_by_origin") or {},
                               "cursor": ps.encode_cursor(head)})
            for s in snapshots:
                write_record(out, s)

        # stdin is never read (`ssh -n` gives the remote side an immediate EOF).
        while True:
            waiter.drain()  # before the read: a byte after this is not lost
            for ev, cur in reader.read_new(pos):
                if flt.event(ev):
                    write_record(out, dict(ev, cursor=cur))
                    if until is not None:
                        return 0
            select.select([waiter.rfd], [], [])
    except (BrokenPipeError, ConnectionResetError):
        return 0
    finally:
        if waiter is not None:
            waiter.close()
