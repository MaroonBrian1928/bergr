#!/usr/bin/env python3 -I
"""Tests for bergr/Chat/wrapped.py. Run: python3 -I scripts/test_wrapped.py"""
import datetime, json, os, sqlite3, subprocess, sys, tempfile, unittest

HERE = os.path.dirname(os.path.abspath(__file__))
SCRIPT = os.path.join(HERE, "..", "bergr", "Chat", "wrapped.py")
D = datetime.datetime


def ms(dt):
    return int(dt.timestamp() * 1000)


def utc_iso(dt):
    return dt.astimezone(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.000Z")


def write_jsonl(path, rows, raw=()):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as f:
        for r in rows:
            f.write(json.dumps(r) + "\n")
        for r in raw:
            f.write(r + "\n")


def varint(n):
    out = b""
    while True:
        b = n & 0x7F
        n >>= 7
        out += bytes([b | (0x80 if n else 0)])
        if not n:
            return out


def pb_len(field, data):
    return varint(field << 3 | 2) + varint(len(data)) + data


def pb_var(field, n):
    return varint(field << 3) + varint(n)


class Wrapped(unittest.TestCase):
    def setUp(self):
        self._t = tempfile.TemporaryDirectory()
        self.home = self._t.name

    def tearDown(self):
        self._t.cleanup()

    def run_script(self, *args):
        env = {"HOME": self.home, "PATH": os.environ.get("PATH", "")}
        out = subprocess.run([sys.executable, "-I", SCRIPT, *args], env=env, stdout=subprocess.PIPE,
                             check=True).stdout
        return json.loads(out)

    def history(self, rows, raw=()):
        write_jsonl(os.path.join(self.home, ".claude", "history.jsonl"), rows, raw)

    def h(self, dt, text, project="/p/a", **kw):
        return dict({"display": text, "pastedContents": {}, "timestamp": ms(dt), "project": project,
                     "sessionId": "s1"}, **kw)

    def test_empty_home(self):
        r = self.run_script("2026")
        self.assertEqual(r["version"], 1)
        self.assertEqual(r["prompts"]["total"], 0)
        self.assertEqual(r["prompts"]["by_agent"], {"claude": 0, "codex": 0, "agy": 0})
        self.assertEqual(len(r["prompts"]["by_month"]), 12)
        self.assertEqual(r["prompts"]["by_weekday"], [0] * 7)
        self.assertEqual(r["prompts"]["by_hour"], [0] * 24)
        self.assertIsNone(r["prompts"]["busiest_day"])
        self.assertIsNone(r["prompts"]["longest_streak"])
        self.assertIsNone(r["prompts"]["first"])
        self.assertEqual(r["projects"], [])
        self.assertEqual(r["sessions"], {"total": 0, "longest": None})
        self.assertEqual(r["tokens"], {"by_model": {}})
        self.assertEqual(r["samples"], {})
        for s in r["sources"].values():
            self.assertEqual(s, {"count": 0, "first": None, "last": None})

    def test_history_bins_year_streak_slash(self):
        rows = [
            self.h(D(2026, 3, 2, 9, 0), "hello"),            # Monday
            self.h(D(2026, 3, 3, 23, 30), "/clear"),
            self.h(D(2026, 3, 4, 2, 0), "night", pastedContents={"1": {"type": "image"}, "2": {"type": "text"}}),
            self.h(D(2026, 3, 8, 10, 0), "/clear"),          # Sunday, after a gap
            self.h(D(2026, 3, 8, 11, 0), "/model x"),
            self.h(D(2025, 12, 31, 12, 0), "old"),
            self.h(D(2027, 1, 1, 12, 0), "new"),
            self.h(D(2026, 4, 1, 12, 0), "excluded", project="/home/u/.bergr-wrapped/run"),
        ]
        self.history(rows, raw=["{not json", ""])
        r = self.run_script("2026")
        p = r["prompts"]
        self.assertEqual(p["total"], 5)
        self.assertEqual(p["by_agent"]["claude"], 5)
        self.assertEqual(p["by_month"]["03"], 5)
        self.assertEqual(p["by_month"]["04"], 0)
        self.assertEqual(p["by_weekday"], [1, 1, 1, 0, 0, 0, 2])
        self.assertEqual(p["by_hour"][9], 1)
        self.assertEqual(p["by_hour"][23], 1)
        self.assertEqual(p["by_hour"][2], 1)
        self.assertEqual(p["images"], 1)
        self.assertEqual(p["longest_streak"], {"days": 3, "start": "2026-03-02", "end": "2026-03-04"})
        self.assertEqual(p["busiest_day"], {"date": "2026-03-08", "count": 2})
        self.assertEqual(p["night_owl_pct"], 20.0)
        self.assertEqual(p["weekend_pct"], 40.0)
        self.assertEqual(p["first"], {"date": "2026-03-02", "time": "09:00", "text": "hello"})
        self.assertEqual(r["slash_commands"], {"/clear": 2, "/model": 1})
        self.assertEqual(r["sources"]["claude_history"]["first"], "2026-03-02")
        self.assertEqual(r["sources"]["claude_history"]["count"], 5)
        self.assertEqual(r["projects"][0]["path"], "/p/a")
        self.assertEqual(r["projects"][0]["prompts"], 5)
        self.assertEqual(r["sessions"]["total"], 1)
        self.assertEqual(r["sessions"]["longest"]["prompts"], 5)
        self.assertEqual(self.run_script("2025")["prompts"]["total"], 1)

    def test_samples_cap_and_truncation(self):
        rows = [self.h(D(2026, 5, 1, 8, 0) + datetime.timedelta(minutes=i), "x" * 300 + str(i))
                for i in range(50)]
        rows.append(self.h(D(2026, 5, 2, 8, 0), "/clear"))
        self.history(rows)
        self.assertEqual(self.run_script("2026")["samples"], {})
        s = self.run_script("2026", "--samples")["samples"]["/p/a"]
        self.assertEqual(len(s), 20)
        self.assertTrue(all(len(x) == 120 for x in s))
        self.assertFalse(any(x.startswith("/") for x in s))

    def test_transcripts_tokens_tools_dedupe(self):
        t = utc_iso(D(2026, 6, 1, 12, 0))
        u1 = {"input_tokens": 10, "output_tokens": 5, "cache_read_input_tokens": 100,
              "cache_creation_input_tokens": 7}
        u2 = dict(u1, output_tokens=50)
        def a(mid, usage, blocks, ts=t, cwd="/p/a"):
            return {"type": "assistant", "timestamp": ts, "cwd": cwd,
                    "message": {"id": mid, "model": "claude-x", "usage": usage, "content": blocks}}
        tool = lambda i, n: {"type": "tool_use", "id": i, "name": n, "input": {}}
        base = os.path.join(self.home, ".claude", "projects", "-p-a")
        write_jsonl(os.path.join(base, "s1.jsonl"), [
            a("m1", u1, [tool("t1", "Bash")]),
            a("m1", u2, [tool("t1", "Bash")]),          # streamed duplicate
            a("m2", u1, [tool("t2", "Task"), tool("t3", "Read")]),
            a("m3", u1, [tool("t4", "Bash")], ts=utc_iso(D(2025, 6, 1, 12, 0))),
            a("m4", u1, [tool("t5", "Bash")], cwd="/x/.bergr-wrapped/r"),
        ], raw=["garbage"])
        write_jsonl(os.path.join(base, "s1", "subagents", "agent-1.jsonl"),
                    [a("m5", u1, [tool("t6", "Agent")])])
        r = self.run_script("2026")
        self.assertEqual(r["tokens"]["by_model"]["claude-x"],
                         {"input": 30, "output": 60, "cache_read": 300, "cache_write": 21})
        self.assertEqual(r["tools"], {"Bash": 1, "Agent": 1, "Read": 1, "Task": 1})
        self.assertEqual(r["subagents"], 2)
        self.assertEqual(r["sources"]["claude_transcripts"]["count"], 2)
        self.assertEqual(r["prompts"]["total"], 0)

    def test_codex(self):
        d = D(2026, 7, 4, 14, 0)
        def msg(dt, role, text):
            return {"timestamp": utc_iso(dt), "type": "response_item",
                    "payload": {"type": "message", "role": role,
                                "content": [{"type": "input_text", "text": text}]}}
        def rollout(name, cwd, extra_meta=None, rows=()):
            meta = dict({"id": name, "cwd": cwd}, **(extra_meta or {}))
            write_jsonl(os.path.join(self.home, ".codex", "sessions", "2026", "07", "04", "rollout-%s.jsonl" % name),
                        [{"timestamp": utc_iso(d), "type": "session_meta", "payload": meta}] + list(rows),
                        raw=["oops"])
        tc = {"timestamp": utc_iso(d), "type": "event_msg", "payload": {"type": "token_count", "info": {
            "total_token_usage": {"input_tokens": 1000, "cached_input_tokens": 400, "output_tokens": 50}}}}
        ctx = {"timestamp": utc_iso(d), "type": "turn_context", "payload": {"model": "gpt-x"}}
        rollout("a", "/p/c", rows=[ctx, msg(d, "user", "# AGENTS.md instructions\n..."),
                                   msg(d, "user", "fix the bug"), msg(d, "assistant", "ok"), tc])
        rollout("b", "/p/c", {"thread_source": "subagent"}, rows=[msg(d, "user", "child")])
        rollout("c", "/x/.bergr-wrapped/r", rows=[msg(d, "user", "hidden")])
        r = self.run_script("2026")
        self.assertEqual(r["prompts"]["by_agent"]["codex"], 1)
        self.assertEqual(r["prompts"]["total"], 1)
        self.assertEqual(r["projects"][0]["path"], "/p/c")
        self.assertEqual(r["tokens"]["by_model"]["gpt-x"],
                         {"input": 600, "output": 50, "cache_read": 400, "cache_write": 0})
        self.assertEqual(r["sources"]["codex"]["count"], 1)

    def test_turns_failed_edits_and_return_file(self):
        base = os.path.join(self.home, ".claude", "projects", "-p-a")
        def at(m):
            return utc_iso(D(2026, 6, 1, 12, m))
        def user(m, text):
            return {"type": "user", "timestamp": at(m), "sessionId": "s1", "message": {"content": text}}
        def result(m, tid, err):
            return {"type": "user", "timestamp": at(m), "sessionId": "s1", "message": {"content": [
                {"type": "tool_result", "tool_use_id": tid, "is_error": err, "content": "x"}]}}
        def a(m, mid, blocks):
            return {"type": "assistant", "timestamp": at(m), "cwd": "/p/a", "sessionId": "s1",
                    "message": {"id": mid, "model": "claude-x", "content": blocks}}
        edit = lambda i, path: {"type": "tool_use", "id": i, "name": "Edit",
                                "input": {"file_path": path, "old_string": "a", "new_string": "1\n2\n3"}}
        commit = lambda i: {"type": "tool_use", "id": i, "name": "Bash", "input": {"command": "git commit -m x"}}
        diff = {"type": "tool_use", "id": "d1", "name": "Bash", "input": {"command": "git diff -- src/commit.py"}}
        write_jsonl(os.path.join(base, "s1.jsonl"), [
            user(0, "fix it"),
            a(1, "m1", [edit("e1", "/p/a/f.py"), edit("e2", "/p/a/g.py"), commit("c1")]),
            result(2, "e1", False), result(2, "e2", True), result(2, "c1", True),
            a(9, "m2", [{"type": "text", "text": "done"}]),
            user(10, "again"),
            a(11, "m3", [commit("c2"), diff]), result(12, "c2", False),
        ])
        r = self.run_script("2026")
        self.assertEqual(r["fun"]["lines_written"], 3)       # the failed edit doesn't count
        self.assertEqual(r["fun"]["commits"], 1)             # nor the failed commit
        self.assertEqual(r["turns"]["most_calls"]["calls"], 3)   # both turns: 3 and 2 calls
        self.assertEqual(r["turns"]["longest"]["minutes"], 9.0)
        self.assertEqual(r["return_file"]["path"], "/p/a/f.py")  # g.py's only edit failed
        self.assertEqual(r["fun"]["files_edited"], 1)

    def test_codex_patches_and_turns(self):
        d = D(2026, 7, 4, 14, 0)
        patch = "tools.apply_patch(`*** Begin Patch\n*** Update File: src/x.py\n+a\n+b\n-c\n*** End Patch`); tools.exec_command({cmd: 'git commit -m y'})"
        rows = [
            {"timestamp": utc_iso(d), "type": "session_meta", "payload": {"id": "a", "cwd": "/p/c"}},
            {"timestamp": utc_iso(d), "type": "event_msg", "payload": {"type": "task_started"}},
            {"timestamp": utc_iso(d), "type": "response_item",
             "payload": {"type": "custom_tool_call", "name": "exec", "call_id": "k1", "input": patch}},
            {"timestamp": utc_iso(d), "type": "response_item",
             "payload": {"type": "custom_tool_call_output", "call_id": "k1", "output": "Script completed"}},
            {"timestamp": utc_iso(d), "type": "event_msg", "payload": {"type": "task_complete", "duration_ms": "300000"}},
        ]
        write_jsonl(os.path.join(self.home, ".codex", "sessions", "2026", "07", "04", "rollout-a.jsonl"), rows)
        r = self.run_script("2026")
        self.assertEqual(r["fun"]["lines_written"], 2)
        self.assertEqual(r["fun"]["commits"], 1)
        self.assertEqual(r["turns"]["most_calls"], {"calls": 2, "date": "2026-07-04", "agent": "codex"})
        self.assertEqual(r["turns"]["longest"]["minutes"], 5.0)
        self.assertEqual(r["tools"], {"apply_patch": 1, "exec_command": 1})
        self.assertEqual(r["fun"]["programs"], {"git": 1})

    def test_codex_nested_calls(self):
        d = D(2026, 7, 4, 14, 0)
        script = ('tools.apply_patch(`*** Begin Patch\n*** Add File: a.py\n+x\n*** End Patch`);'
                  ' tools.exec_command({"cmd":"git commit -m y"}); tools.exec_command({"cmd":"printf \\"hi\\""})')
        rows = [
            {"timestamp": utc_iso(d), "type": "session_meta", "payload": {"id": "a", "cwd": "/p/c"}},
            {"timestamp": utc_iso(d), "type": "response_item",
             "payload": {"type": "custom_tool_call", "name": "exec", "call_id": "k1", "input": script}},
            {"timestamp": utc_iso(d), "type": "response_item",
             "payload": {"type": "custom_tool_call_output", "call_id": "k1", "output": "nothing to commit, working tree clean"}},
            {"timestamp": utc_iso(d), "type": "response_item",
             "payload": {"type": "function_call", "name": "collaboration.spawn_agent", "call_id": "k2", "arguments": "{}"}},
            {"timestamp": utc_iso(d), "type": "response_item",
             "payload": {"type": "function_call", "name": "functions.exec_command", "call_id": "k3",
                         "arguments": "{\"cmd\": \"rg foo\"}"}},
        ]
        write_jsonl(os.path.join(self.home, ".codex", "sessions", "2026", "07", "04", "rollout-a.jsonl"), rows)
        r = self.run_script("2026")
        self.assertEqual(r["fun"]["lines_written"], 1)   # the patch stays; only the commit failed
        self.assertEqual(r["fun"]["commits"], 0)
        self.assertEqual(r["fun"]["programs"], {"git": 1, "printf": 1, "rg": 1})
        self.assertEqual(r["subagents"], 1)

    def test_codex_tokens_by_year_and_model(self):
        def tc(dt, total):
            return {"timestamp": utc_iso(dt), "type": "event_msg", "payload": {"type": "token_count", "info": {
                "total_token_usage": {"input_tokens": total, "output_tokens": total // 10}}}}
        def ctx(dt, model):
            return {"timestamp": utc_iso(dt), "type": "turn_context", "payload": {"model": model}}
        rows = [{"timestamp": utc_iso(D(2025, 12, 31, 20)), "type": "session_meta", "payload": {"id": "a", "cwd": "/p/c"}},
                ctx(D(2025, 12, 31, 20), "m1"), tc(D(2025, 12, 31, 21), 100),
                tc(D(2026, 1, 1, 9), 150), ctx(D(2026, 1, 1, 10), "m2"), tc(D(2026, 1, 1, 11), 250)]
        write_jsonl(os.path.join(self.home, ".codex", "sessions", "2026", "01", "01", "rollout-a.jsonl"), rows)
        r = self.run_script("2026")
        self.assertEqual(r["tokens"]["by_model"]["m1"]["input"], 50)   # December's 100 stays in 2025
        self.assertEqual(r["tokens"]["by_model"]["m2"]["input"], 100)

    def test_comeback_and_agent_months(self):
        days = [D(2026, 1, 5, 10), D(2026, 1, 6, 10), D(2026, 3, 1, 10), D(2026, 3, 2, 10)]
        self.history([self.h(dt, "work on it", project="/p/a") for dt in days])
        r = self.run_script("2026")
        self.assertEqual(r["prompts"]["by_agent_month"]["claude"][:3], [2, 0, 2])
        self.assertEqual(r["prompts"]["in_projects"], 4)
        self.assertEqual(r["comeback"], {"project": "/p/a", "days": 54, "back": "2026-03-01"})

    def test_agy(self):
        base = os.path.join(self.home, ".gemini", "antigravity-cli")
        os.makedirs(os.path.join(base, "conversations"))
        write_jsonl(os.path.join(base, "history.jsonl"),
                    [{"display": "hi", "timestamp": 1, "workspace": "/p/g", "conversationId": "conv1"}])
        db = sqlite3.connect(os.path.join(base, "conversations", "conv1.db"))
        db.execute("create table steps (idx integer primary key, step_type integer, status integer default 0, "
                   "metadata blob, step_payload blob)")
        def row(idx, kind, dt, text):
            meta = pb_len(1, pb_var(1, int(dt.timestamp())))
            payload = pb_var(1, kind) + pb_len(19, pb_len(2, text.encode()))
            db.execute("insert into steps (idx, step_type, metadata, step_payload) values (?,?,?,?)",
                       (idx, kind, meta, payload))
        row(0, 14, D(2026, 8, 1, 10, 0), "first agy prompt")
        row(1, 15, D(2026, 8, 1, 10, 1), "assistant")
        row(2, 14, D(2025, 8, 1, 10, 0), "last year")
        db.commit()
        db.close()
        r = self.run_script("2026")
        self.assertEqual(r["prompts"]["by_agent"]["agy"], 1)
        self.assertEqual(r["projects"][0]["path"], "/p/g")
        self.assertEqual(r["prompts"]["first"]["text"], "first agy prompt")
        self.assertEqual(r["sources"]["agy"]["first"], "2026-08-01")


if __name__ == "__main__":
    unittest.main()
