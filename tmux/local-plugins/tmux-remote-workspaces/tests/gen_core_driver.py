#!/usr/bin/python3
"""Test driver for mirror_store/mirror_transport (test_threads_generation_core.sh).

  gen_core_driver.py push <thread_id> <epoch> <session_id> <text>
      Build a one-file conversation generation on this host and promote it
      (authority) or push it to the authority (any other host).
  gen_core_driver.py pull <thread_id>
      Pull the authority's current conversation generation.
Prints one JSON line {result, detail}.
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
ms, mt = rt.mirror_store, rt.mirror_transport

os.umask(0o077)
env = rt.Env()
cmd = sys.argv[1]
if cmd == "push":
    tid, epoch, sid, text = sys.argv[2], int(sys.argv[3]), sys.argv[4], sys.argv[5]
    staging = ms.new_staging(env, "conversation", tid)
    with open(os.path.join(staging, "session.jsonl"), "w") as f:
        f.write(json.dumps({"text": text}) + "\n")
    # The conversation validator (mirror_conv, W5) requires consistent neutral metadata.
    rt.write_private_json(os.path.join(staging, "meta.json"), {
        "provider": "claude", "session_id": sid, "source_host": env.host(), "source_home": env.home,
        "source_project_path": "/tmp/core-driver", "root": None,
        "provider_path": "/tmp/core-driver/%s.jsonl" % sid, "captured_at": rt.iso(rt.now_ts())})
    payload = ms.hash_payload(staging)
    ts = rt.now_ts()
    rec = rt.conversation_generation_record(
        generation_id=rt.new_generation_id(ts), thread_id=tid, provider="claude",
        binding={"host": env.host(), "provider": "claude", "session_id": sid, "transcript_path": None},
        source_host=env.host(), control_epoch=epoch, created_at=ts,
        content_fingerprint=payload["session.jsonl"], payload=payload, complete_hosts=[])
    if env.is_authority():
        res = ms.promote_on_authority(env, "conversation", rec, staging)
    else:
        res = mt.push_generation(env, "conversation", rec, staging)
        ms.discard(staging)
    print(json.dumps({"result": res[0], "detail": res[1], "generation_id": rec["generation_id"]}))
elif cmd == "pull":
    res = mt.pull_generation(env, "conversation", sys.argv[2])
    print(json.dumps({"result": res[0], "detail": res[1]}))
else:
    sys.exit(64)
