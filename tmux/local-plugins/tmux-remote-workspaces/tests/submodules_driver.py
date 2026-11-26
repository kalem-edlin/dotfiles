#!/usr/bin/python3
"""Test driver for nested submodule generations (test_threads_submodules.sh).

  submodules_driver.py fp-live <root>
      {"fingerprint": superproject fp, "units": {path: unit fp}} of a live
      root under its merged rules (the unit tree, not the record).
  submodules_driver.py fp-dir <dest> <manifest_fp> <generation.json> [skip...]
      The same for a reconstruction, descending through the record's units.
  submodules_driver.py validate <generation-dir> <kind>...
      Copy a promoted generation into a scratch staging directory, tamper
      with it as <kind> says, re-declare the payload hashes and run the
      destination validator. Prints {"result": "valid"} or
      {"kind", "result": "rejected", "reason": slug, "detail": text} (one
      line per kind). Kinds: none,
      entry-gitlink, entry-head, entry-fingerprint, state-gitlink, unit-mode,
      entry-name, entry-parent, stray-unit-file.
"""
import importlib.util
import json
import os
import shutil
import sys

sys.dont_write_bytecode = True
HERE = os.path.dirname(os.path.abspath(__file__))
SRC = os.path.join(HERE, "..", "libexec", "threads", "rwthreads.py")
spec = importlib.util.spec_from_file_location("rwthreads", SRC)
rt = importlib.util.module_from_spec(spec)
sys.modules["rwthreads"] = rt
spec.loader.exec_module(rt)
src, mr, ms = rt.mirror_source, rt.mirror_rules, rt.mirror_store


def validate(gen_dir, kind):
    stg = ms.new_staging(env, "root", "tamper")
    try:
        shutil.rmtree(stg)
        shutil.copytree(gen_dir, stg)
        rec = load(os.path.join(stg, ms.RECORD_NAME))
        ents = {e["path"]: e for e in rec["submodules"]}
        top = ents["lib/FairPlayed"]
        nested = ents["lib/FairPlayed/vendor/nested"]
        if kind == "entry-gitlink":
            top["gitlink"] = nested["head"]
        elif kind == "entry-head":
            top["head"] = nested["head"]
        elif kind == "entry-fingerprint":
            nested["fingerprint"] = top["fingerprint"]
        elif kind == "state-gitlink":
            p = os.path.join(stg, "git", "state.json")
            st = load(p)
            for g in st["gitlinks"]:
                if g["path"] == "lib/FairPlayed":
                    g["sha"] = nested["head"]
            os.chmod(p, 0o600)
            rt.write_json_atomic(p, st)
        elif kind == "unit-mode":
            p = os.path.join(stg, "submodules", "lib/FairPlayed", ".git", "tree.json")
            tr = load(p)
            for e in tr["entries"]:
                if e["type"] == "file":
                    e["mode"] = "755" if e["mode"] == "644" else "644"
                    break
            os.chmod(p, 0o600)
            rt.write_json_atomic(p, tr)
        elif kind == "entry-name":
            top["name"] = "../escape"
        elif kind == "entry-parent":
            nested["parent"] = "lib/rea"
        elif kind == "stray-unit-file":
            d = os.path.join(stg, "submodules", "lib/rea", ".git")
            os.makedirs(d)
            with open(os.path.join(d, "tree.json"), "w") as f:
                f.write("{}")
        elif kind != "none":
            raise SystemExit("unknown kind " + kind)
        rec["payload"] = ms.hash_payload(stg)
        ms.write_record(stg, rec)
        try:
            src.validate_root(env, stg)
            return {"kind": kind, "result": "valid"}
        except ms.PromotionError as e:
            return {"kind": kind, "result": "rejected", "reason": e.reason, "detail": e.detail}
    finally:
        ms.discard(stg)


os.umask(0o077)
env = rt.Env()
cmd = sys.argv[1]


def load(path):
    with open(path) as f:
        return json.load(f)


if cmd == "fp-live":
    root = os.path.realpath(sys.argv[2])
    rules = mr.resolve_rules(env, root)
    ut = src.scan_tree(env, root, rules)
    src.hash_tree(ut, rules.manifest_fingerprint)
    print(rt.jdump({"fingerprint": ut.fp,
                    "units": {u.path: u.fp for u in src.walk_units(ut) if u.path}}))
elif cmd == "fp-dir":
    dest, mfp, recpath = sys.argv[2], sys.argv[3], sys.argv[4]
    rec = load(recpath)
    fps = {}
    fp = src.fingerprint_dir(dest, rec["root_kind"], mfp, skip=sys.argv[5:], submodules=rec["submodules"],
                             unit_fps=fps)
    print(rt.jdump({"fingerprint": fp, "units": {k: v for k, v in fps.items() if k}}))
elif cmd == "validate":
    for k in sys.argv[3:]:
        print(rt.jdump(validate(sys.argv[2], k)))
else:
    sys.exit(64)
