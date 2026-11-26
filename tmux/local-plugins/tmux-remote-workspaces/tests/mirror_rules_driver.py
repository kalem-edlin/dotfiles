#!/usr/bin/python3
"""Test driver for mirror_rules (test_threads_mirror_rules.sh,
test_threads_generation_size.sh, test_threads_never_mirror.sh).

  mirror_rules_driver.py scan <root>
      {tracked, untracked, included_ignored, excluded_present, symlinks,
       lfs_pointer_files, bytes, contributors}
  mirror_rules_driver.py size <root>
  mirror_rules_driver.py cap <root> <first 0|1> <allow 0|1>
  mirror_rules_driver.py notice <dest> <lfs 0|1|auto> <excluded>...
      Prints the notice line (nothing when None). `auto` asks lfs_unsmudged
      with the pointer files named by the env var DRV_LFS_FILES (NUL list).
  mirror_rules_driver.py lfs-unsmudged <dest> <path>...
  mirror_rules_driver.py eligibility <root-or-rel>
  mirror_rules_driver.py take-refusal <thread-root-rel>
  mirror_rules_driver.py parse <manifest-file>
Every JSON result is one ASCII line. HOME and the config come from the
environment, so the same driver runs on either fake host.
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
mr = rt.mirror_rules

os.umask(0o077)
env = rt.Env()
cmd = sys.argv[1]
if cmd == "scan":
    sc = mr.scan(env, sys.argv[2])
    acct = mr.size_account(sc, sys.argv[2])
    print(rt.jdump({
        "tracked": sc.tracked, "untracked": sc.untracked, "included_ignored": sc.included_ignored,
        "excluded_present": sc.excluded_present, "symlinks": sc.symlinks,
        "lfs_pointer_files": sc.lfs_pointer_files, "bytes": acct["bytes"],
        "contributors": acct["contributors"], "root_kind": sc.root_kind}))
elif cmd == "size":
    print(rt.jdump(mr.size_account(mr.scan(env, sys.argv[2]), sys.argv[2])))
elif cmd == "cap":
    print(rt.jdump(mr.cap_check(env, sys.argv[2], sys.argv[3] == "1", sys.argv[4] == "1")))
elif cmd == "notice":
    dest, lfs, excluded = sys.argv[2], sys.argv[3], sys.argv[4:]
    if lfs == "auto":
        files = [p for p in os.environ.get("DRV_LFS_FILES", "").split("\0") if p]
        flag = mr.lfs_unsmudged(dest, files)
    else:
        flag = lfs == "1"
    line = mr.notice(excluded, dest, flag)
    if line is not None:
        print(line)
elif cmd == "lfs-unsmudged":
    print("true" if mr.lfs_unsmudged(sys.argv[2], sys.argv[3:]) else "false")
elif cmd == "eligibility":
    print(rt.jdump(mr.eligibility(env, sys.argv[2])))
elif cmd == "take-refusal":
    r = mr.take_refusal(env, {"root": sys.argv[2]})
    print(rt.jdump(None if r is None else [r[0], r[1]]))
elif cmd == "parse":
    with open(sys.argv[2]) as f:
        print(rt.jdump(mr.parse_manifest(f.read())))
else:
    sys.exit(64)
