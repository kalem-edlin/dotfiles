#!/usr/bin/python3
"""Test driver for test_threads_client.sh: mutate an authority thread record
in process, the way the P3 control verbs and P2 mirror code will.

  threads_client_driver.py set <thread_id> <field> <json-value>
      Set one thread field under the authority lock and save it
      (Store.save_thread bumps the control revision).
Run it with the authority's HOME and RW_THREADS_HOST.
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

os.umask(0o077)
env = rt.Env()
if len(sys.argv) == 5 and sys.argv[1] == "set":
    st = rt.Store(env)
    with st.lock():
        t = st.load_thread(sys.argv[2])
        t[sys.argv[3]] = json.loads(sys.argv[4])
        st.save_thread(t)
    print("ok")
else:
    sys.exit(64)
