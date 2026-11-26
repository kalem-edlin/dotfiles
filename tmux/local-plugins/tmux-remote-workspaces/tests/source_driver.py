#!/usr/bin/python3
"""Test driver for mirror_source (test_threads_source_generation.sh,
test_threads_generation_atomicity.sh).

  source_driver.py capture <thread_id> [--epoch N] [--controller HOST]
                   [--mutate FILE] [--allow-size]
      capture_source() with the thread read from the authority. --epoch and
      --controller replace those fields (a stale controller's view);
      --mutate appends a byte to FILE after the payload is built and before
      the second fingerprint (the mid-capture mutation seam).
  source_driver.py fp-live <root>
      The semantic fingerprint of a live root under its merged rules.
  source_driver.py fp-dir <dir> <git|plain> <manifest_fingerprint> [skip...]
      The semantic fingerprint of a reconstructed directory.
  source_driver.py manifest-fp <root>
  source_driver.py tree-lines <dir> [excluded-name...]
      An independent listing (not the fingerprint code) of every file and
      symlink under <dir>: `type exec sha256-or-target path`, sorted, `.git`
      and any path component named in excluded-name skipped.
  source_driver.py tree-bytes <dir> [excluded-name...]
      Sum of regular file sizes (same exclusions).
Prints one JSON line (tree-lines and tree-bytes print text).
"""
import importlib.util
import json
import os
import sys

sys.dont_write_bytecode = True
HERE = os.path.dirname(os.path.abspath(__file__))
SRC = os.path.join(HERE, "..", "libexec", "threads", "rwthreads.py")
spec = importlib.util.spec_from_file_location("rwthreads", SRC)
rt = importlib.util.module_from_spec(spec)
sys.modules["rwthreads"] = rt
spec.loader.exec_module(rt)
src, mr = rt.mirror_source, rt.mirror_rules

os.umask(0o077)
env = rt.Env()
cmd = sys.argv[1]
if cmd == "capture":
    tid = sys.argv[2]
    opts = sys.argv[3:]
    facts, why = src._fetch_facts(env, {"thread_id": tid})
    if facts is None:
        print(rt.jdump({"status": "error", "detail": why}))
        sys.exit(0)
    thread = facts["thread"]
    allow = "--allow-size" in opts
    if "--epoch" in opts:
        thread["control_epoch"] = int(opts[opts.index("--epoch") + 1])
    if "--controller" in opts:
        thread["controller"] = opts[opts.index("--controller") + 1]
    if "--mutate" in opts:
        target = opts[opts.index("--mutate") + 1]

        def hook():
            with open(target, "ab") as f:
                f.write(b"x")

        src.CAPTURE_HOOK = hook
    status, detail = src.capture_source(env, thread, allow_size=allow, facts=facts)
    print(rt.jdump({"status": status, "detail": detail}))
elif cmd == "fp-live":
    print(rt.jdump({"fingerprint": src.fingerprint_live(env, sys.argv[2])}))
elif cmd == "fp-dir":
    print(rt.jdump({"fingerprint": src.fingerprint_dir(sys.argv[2], sys.argv[3], sys.argv[4], skip=sys.argv[5:])}))
elif cmd == "manifest-fp":
    print(rt.jdump({"manifest_fingerprint": mr.resolve_rules(env, os.path.realpath(sys.argv[2])).manifest_fingerprint}))
elif cmd == "tree-lines":
    import hashlib
    top, excl = sys.argv[2], set(sys.argv[3:])
    lines = []
    for dp, dns, fns in os.walk(top):
        dns[:] = [d for d in dns if d != ".git" and d not in excl]
        for n in dns + fns:
            full = os.path.join(dp, n)
            if n in excl or n == ".git":
                continue
            rel = os.path.relpath(full, top)
            if os.path.islink(full):
                lines.append("l 0 %s %s" % (os.readlink(full), rel))
            elif os.path.isfile(full):
                ex = 1 if os.stat(full).st_mode & 0o111 else 0
                lines.append("f %d %s %s" % (ex, hashlib.sha256(open(full, "rb").read()).hexdigest(), rel))
    for ln in sorted(lines):
        sys.stdout.write(ln.replace("\n", "\\n") + "\n")
elif cmd == "tree-bytes":
    top, excl = sys.argv[2], set(sys.argv[3:])
    total = 0
    for dp, dns, fns in os.walk(top):
        dns[:] = [d for d in dns if d != ".git" and d not in excl]
        for n in fns:
            full = os.path.join(dp, n)
            if n not in excl and not os.path.islink(full):
                total += os.path.getsize(full)
    print(total)
else:
    sys.exit(64)
