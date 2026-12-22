#!/usr/bin/env python3 -I
"""Tests for bergr/Chat/agent-feed.py. Run: python3 -I scripts/test_agent_feed.py"""
import base64, hashlib, io, json, os, queue, subprocess, sys, tempfile, threading, time, unittest

HERE = os.path.dirname(os.path.abspath(__file__))
SCRIPT = os.path.join(HERE, "..", "bergr", "Chat", "agent-feed.py")
SOURCE = open(SCRIPT, encoding="utf-8").read()


def load(agent, home, pid="0", cwd="/work", hint="-"):
    """Executes the script as the app does (exec of its source), minus main()."""
    os.environ["HOME"] = home
    old = sys.argv
    sys.argv = ["agent-feed", agent, pid, cwd, hint]
    ns = {"__name__": "agent_feed_test"}
    try:
        exec(compile(SOURCE, SCRIPT, "exec"), ns)
    finally:
        sys.argv = old
    return ns


def write_jsonl(path, rows):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as f:
        for r in rows:
            f.write(json.dumps(r) + "\n")


PNG = b"\x89PNG\r\n\x1a\n" + b"\0" * 8
GIF = b"GIF89a" + b"\0" * 10
JPEG = b"\xff\xd8\xff\xe0" + b"\0" * 12


def b64(n):
    return base64.b64encode(b"x" * n).decode()


class Base(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.home = self.tmp.name

    def tearDown(self):
        self.tmp.cleanup()


class ClaudeParse(Base):
    def parse(self, content, kind="assistant"):
        ns = load("claude", self.home)
        return list(ns["Claude"]().parse({"type": kind, "uuid": "u1", "message": {"content": content}}))

    def test_todowrite_is_plan(self):
        todos = [{"content": "A", "status": "completed", "activeForm": "Doing A"},
                 {"content": "B", "status": "in_progress", "activeForm": "Doing B"},
                 {"content": "C", "status": "pending", "activeForm": "Doing C"}]
        evs = self.parse([{"type": "tool_use", "id": "t1", "name": "TodoWrite", "input": {"todos": todos}}])
        self.assertEqual(evs, [{"t": "plan", "id": "plan", "steps": [
            {"text": "A", "status": "completed"}, {"text": "B", "status": "in_progress"},
            {"text": "C", "status": "pending"}]}])

    def test_code_mode_script_output_arrives_by_poll(self):
        ns = load("claude", self.home)
        c = ns["Claude"]()
        def run(kind, content):
            return list(c.parse({"type": kind, "uuid": kind, "message": {"content": content}}))
        evs = run("assistant", [{"type": "tool_use", "id": "r1", "name": "REPL",
                                 "input": {"code": "await $`ls`", "description": "List files"}}])
        self.assertEqual(evs, [{"t": "tool", "id": "r1", "name": "Script", "summary": "List files\nawait $`ls`"}])
        self.assertEqual(run("user", [{"type": "tool_result", "tool_use_id": "r1", "content": "(dispatched #4)"}]), [])
        self.assertEqual(run("assistant", [{"type": "tool_use", "id": "p1", "name": "Poll", "input": {}}]), [])
        poll = ('<system>nonces: X</system>\n<event nonce="X" kind="repl-eval" at="t" eval="4" status="settled">\n'
                '<result>a.txt &amp;\nb.txt</result>\n</event>')
        evs = run("user", [{"type": "tool_result", "tool_use_id": "p1", "content": poll}])
        self.assertEqual([(e["t"], e["id"]) for e in evs], [("toolout", "r1")])
        self.assertIn("a.txt &", evs[0]["text"])
        self.assertNotIn("failed", evs[0])

    def test_code_mode_poll_images_show(self):
        # A screenshot read inside a script comes back as an image block in the Poll's result.
        ns = load("claude", self.home)
        c = ns["Claude"]()
        def run(kind, content):
            return list(c.parse({"type": kind, "uuid": kind, "message": {"content": content}}))
        run("assistant", [{"type": "tool_use", "id": "r1", "name": "REPL", "input": {"code": "await Read()"}}])
        run("user", [{"type": "tool_result", "tool_use_id": "r1", "content": "(dispatched #4)"}])
        run("assistant", [{"type": "tool_use", "id": "p1", "name": "Poll", "input": {}}])
        poll = '<event nonce="X" kind="repl-eval" eval="4" status="settled">\n<result>ok</result>\n</event>'
        evs = run("user", [{"type": "tool_result", "tool_use_id": "p1", "content": [
            {"type": "text", "text": poll},
            {"type": "image", "source": {"type": "base64", "media_type": "image/png", "data": "iVBORw0KGgo="}}]}])
        images = [e for e in evs if e["t"] == "image"]
        self.assertEqual(len(images), 1)
        self.assertEqual((images[0]["role"], images[0].get("fromTool")), ("assistant", True))

    def test_background_shell_end_taken_in_mid_turn(self):
        # Code Mode records the end as Claude Code's own queued-command attachment.
        ns = load("claude", self.home)
        c = ns["Claude"]()
        ns["BG"]["b1"] = {"file": None}
        note = "<task-notification>\n<task-id>b1</task-id>\n<status>completed</status>\n</task-notification>"
        evs = list(c.parse({"type": "attachment", "uuid": "q1", "attachment": {
            "type": "queued_command", "prompt": note, "origin": {"kind": "task-notification"}}}))
        self.assertEqual([(e["id"], e["state"]) for e in evs if e["t"] == "subagent"], [("bg-b1", "done")])
        self.assertNotIn("b1", ns["BG"])
        self.assertEqual([e for e in evs if e["t"] == "msg"], [])

    def test_leftover_shells_notice_ends_every_task(self):
        # Shells left over from a session that ended: one notice names them all, one status.
        ns = load("claude", self.home)
        c = ns["Claude"]()
        ns["BG"].update({"b1": {"file": None}, "b2": {"file": None}})
        note = ("<task-notification>\n<task-id>b1</task-id>\n<task-id>b2</task-id>\n"
                "<task-id>__orphan_summary__:shell</task-id>\n<status>stopped</status>\n"
                "<summary>2 background shell command tasks didn't finish</summary>\n</task-notification>")
        evs = list(c.parse({"type": "user", "uuid": "n1", "message": {"role": "user", "content": note}}))
        self.assertEqual(sorted((e["id"], e["state"]) for e in evs if e["t"] == "subagent"),
                         [("bg-b1", "failed"), ("bg-b2", "failed")])
        self.assertEqual(ns["BG"], {})

    def test_image_block(self):
        block = {"type": "image", "source": {"type": "base64", "media_type": "image/png", "data": b64(100)}}
        evs = self.parse([block], kind="user")
        self.assertEqual(evs, [{"t": "image", "id": "u1.0", "role": "user", "mime": "image/png", "data": b64(100)}])

    def send_files(self, files, **kw):
        ns = load("claude", self.home)
        c = ns["Claude"]()
        d = {"type": "assistant", "uuid": "u1", "message": {"content": [
            {"type": "tool_use", "id": "t1", "name": "SendUserFile", "input": {"files": files}}]}}
        d.update(kw)
        return [e for e in c.parse(d) if e["t"] == "image"]

    def test_send_user_file_images(self):
        a, b, c = (os.path.join(self.home, n) for n in ("a.png", "b.txt", "c.GIF"))
        for p, head in ((a, PNG), (b, b"x"), (c, GIF)):
            open(p, "wb").write(head + b"x" * 10)
        evs = self.send_files([a, b, c, os.path.join(self.home, "missing.png"), a])
        self.assertEqual([(e["id"], e["mime"]) for e in evs], [("u1.0.file1", "image/png"), ("u1.0.file2", "image/gif")])

    def test_linked_images_confined_and_checked(self):
        ns = load("claude", self.home, cwd=self.home)
        work = os.path.join(self.home, "w")
        os.makedirs(work)
        good = os.path.join(work, "ok.png")
        open(good, "wb").write(PNG)
        fake = os.path.join(work, "fake.png")
        open(fake, "wb").write(b"secret text")
        roots = [os.path.realpath(work)]
        self.assertTrue(ns["image_allowed"](good, roots))
        self.assertFalse(ns["image_allowed"]("/etc/passwd.png", roots))
        self.assertFalse(ns["image_allowed"](os.path.join(work, "..", "x.png"), roots))
        link = os.path.join(work, "link.png")
        os.symlink("/etc/hosts", link)
        self.assertFalse(ns["image_allowed"](link, roots))
        self.assertFalse(ns["image_allowed"]("/etc/hosts"))
        evs = list(ns["path_images"]("m", [good, fake, link, "/etc/hosts"]))
        self.assertEqual([(e["id"], e["mime"]) for e in evs], [("m.file1", "image/png")])
        self.assertIsNone(ns["image_magic"](b"secret text"))
        self.assertEqual(ns["image_magic"](b"RIFF\0\0\0\0WEBPVP8 "), "image/webp")

    def test_send_user_file_relative_to_cwd(self):
        open(os.path.join(self.home, "r.jpg"), "wb").write(JPEG)
        self.assertEqual(len(self.send_files(["r.jpg"], cwd=self.home)), 1)
        self.assertEqual(self.send_files(["r.jpg"]), [])

    def test_oversized_image_skipped(self):
        big = {"type": "image", "source": {"type": "base64", "media_type": "image/png", "data": b64(1_500_001)}}
        ok = {"type": "image", "source": {"type": "base64", "media_type": "image/png", "data": b64(1_500_000)}}
        self.assertEqual(self.parse([big]), [])
        self.assertEqual(len(self.parse([ok])), 1)


class CodexParse(Base):
    def parse(self, payload):
        ns = load("codex", self.home)
        return list(ns["Codex"]().parse({"type": "response_item", "payload": payload}))

    def test_update_plan_is_plan(self):
        args = json.dumps({"plan": [{"step": "One", "status": "completed"}, {"step": "Two", "status": "in_progress"}]})
        evs = self.parse({"type": "function_call", "name": "update_plan", "call_id": "c1", "arguments": args})
        self.assertEqual(evs, [{"t": "plan", "id": "plan", "steps": [
            {"text": "One", "status": "completed"}, {"text": "Two", "status": "in_progress"}]}])

    def test_input_image(self):
        url = "data:image/jpeg;base64," + b64(50)
        evs = self.parse({"type": "message", "role": "user", "id": "m1",
                          "content": [{"type": "input_image", "image_url": url}]})
        self.assertEqual(evs, [{"t": "image", "id": "m1.img0", "role": "user", "mime": "image/jpeg", "data": b64(50)}])

    def test_oversized_input_image_skipped(self):
        url = "data:image/png;base64," + b64(2_000_000)
        self.assertEqual(self.parse({"type": "message", "role": "user", "id": "m1",
                                     "content": [{"type": "input_image", "image_url": url}]}), [])


class CodexToolImages(Base):
    def parse(self, output):
        parser = load("codex", self.home)["Codex"]()
        return list(parser.parse({"type": "response_item", "payload": {
            "type": "custom_tool_call_output", "id": "result1", "call_id": "call1", "output": output}}))

    def test_code_mode_mixed_output_images_render_as_assistant(self):
        images = [{"type": "input_image", "image_url": "data:image/png;base64," + b64(100)},
                  {"type": "input_image", "image_url": "data:image/jpeg;base64," + b64(200)}]
        events = self.parse([{"type": "input_text", "text": "Screenshot inspected"}, *images])
        self.assertEqual([e["t"] for e in events], ["toolout", "image", "image"])
        self.assertEqual(events[0]["text"], "Screenshot inspected")
        self.assertEqual([e["role"] for e in events[1:]], ["assistant", "assistant"])
        self.assertEqual([e["id"] for e in events[1:]], ["result1.toolimage0", "result1.toolimage1"])

    def test_serialized_result_and_mcp_image(self):
        image = {"type": "image", "mimeType": "image/png", "data": b64(100)}
        events = self.parse(json.dumps({"content": [image]}))
        self.assertEqual(len(events), 1)
        self.assertEqual(events[0]["mime"], "image/png")
        self.assertEqual(events[0]["data"], b64(100))

    def test_duplicate_large_and_external_images_are_skipped(self):
        image = {"type": "input_image", "image_url": "data:image/png;base64," + b64(100)}
        events = self.parse([image, image,
            {"type": "input_image", "image_url": "data:image/png;base64," + b64(1_500_001)},
            {"type": "input_image", "image_url": "https://example.test/image.png"}])
        self.assertEqual(len(events), 1)
        self.assertEqual(events[0]["data"], b64(100))


class CodexQuestion(Base):
    def test_request_user_input_becomes_question(self):
        m = load("codex", self.home)
        src = m["Codex"]() if "Codex" in m else None
        line = {"type": "response_item", "payload": {"type": "function_call", "id": "fc1", "call_id": "c1",
                "name": "request_user_input_async",
                "arguments": json.dumps({"questions": [{"title": "Which?", "options": ["Keep", "Commit"]}]})}}
        evs = list(src.parse(line)) if src else []
        self.assertEqual(evs, [{"t": "question", "id": "fc1-q0", "title": "Which?", "options": ["Keep", "Commit"],
                               "async": True, "group": "fc1", "index": 0, "count": 1}])

    def test_freeform_async_question_and_targeted_answer(self):
        m = load("codex", self.home)
        src = m["Codex"]()
        question = {"type": "response_item", "payload": {"type": "function_call", "call_id": "call-test",
                    "name": "functions.request_user_input_async",
                    "arguments": json.dumps({"questions": [{"title": "Where is the file?"}]})}}
        evs = list(src.parse(question))
        self.assertTrue(evs[0]["async"])
        self.assertEqual(evs[0]["options"], [])
        body = json.dumps([{"answer": "src/example.swift", "question": "Where is the file?",
                            "questionItemId": json.dumps(["request_user_input_async", "call-test", 0])}])
        reply = {"type": "response_item", "payload": {"type": "message", "role": "user", "id": "reply-test",
                 "content": [{"type": "input_text", "text": "<send_user_message_question_reply>\n" + body
                               + "\n</send_user_message_question_reply>"}]}}
        answered = list(src.parse(reply))
        self.assertEqual(answered[0]["id"], evs[0]["id"])
        self.assertEqual(answered[0]["answer"], "src/example.swift")
        self.assertEqual(answered[1]["text"], "src/example.swift")

    def test_blocking_question_uses_question_text(self):
        src = load("codex", self.home)["Codex"]()
        evs = list(src.parse({"type": "response_item", "payload": {"type": "function_call", "id": "q",
            "name": "request_user_input", "arguments": json.dumps({"questions": [{"header": "Location",
            "question": "Which file should change?", "options": [{"label": "First"}]}]})}}))
        self.assertEqual(evs[0]["title"], "Which file should change?")


class MemoryCitations(Base):
    def test_folds_into_one_line(self):
        m = load("codex", self.home)
        raw = ("Done.\n\n<oai-mem-citation>\n<citation_entries>\nMEMORY.md:54-58|note=[project test conventions\n"
               "and localhost mock]\n</citation_entries>\n<rollout_ids>\nabc\n</rollout_ids>\n</oai-mem-citation>")
        self.assertEqual(m["memory_citations"](raw), ("Done.", "From memory: project test conventions and localhost mock"))
        self.assertEqual(m["memory_citations"]("plain"), ("plain", None))


class QueuedMessages(Base):
    def test_queue_operations_track_the_queue(self):
        ns = load("claude", self.home)
        c = ns["Claude"]()
        def op(**kw):
            return list(c.parse({"type": "queue-operation", **kw}))
        self.assertEqual(op(operation="enqueue", content="a"), [{"t": "queued", "items": ["a"]}])
        self.assertEqual(op(operation="enqueue", content="b"), [{"t": "queued", "items": ["a", "b"]}])
        self.assertEqual(op(operation="remove", content="b", reason="absorbed_mid_turn"), [{"t": "queued", "items": ["a"]}])
        self.assertEqual(op(operation="dequeue"), [{"t": "queued", "items": []}])
        self.assertEqual(op(operation="dequeue"), [])

    def test_queued_notices_are_hidden_but_keep_their_place(self):
        ns = load("claude", self.home)
        c = ns["Claude"]()
        def op(**kw):
            return list(c.parse({"type": "queue-operation", **kw}))
        self.assertEqual(op(operation="enqueue", content="<task-notification>\n<task-id>x</task-id>"),
                         [{"t": "queued", "items": []}])
        self.assertEqual(op(operation="enqueue", content="mine"), [{"t": "queued", "items": ["mine"]}])
        self.assertEqual(op(operation="dequeue"), [{"t": "queued", "items": ["mine"]}])
        self.assertEqual(op(operation="enqueue", content="<b>bold</b> isn't a notice? it is hidden too"),
                         [{"t": "queued", "items": ["mine"]}])

    def test_mid_turn_message_is_a_user_message(self):
        ns = load("claude", self.home)
        evs = list(ns["Claude"]().parse({"type": "attachment", "uuid": "a1", "attachment": {
            "type": "queued_command", "prompt": "Can you give me the list", "commandMode": "prompt",
            "origin": {"kind": "human"}}}))
        self.assertEqual(evs, [{"t": "msg", "id": "a1.0", "role": "user", "text": "Can you give me the list"}])

    def test_other_attachments_are_skipped(self):
        ns = load("claude", self.home)
        evs = list(ns["Claude"]().parse({"type": "attachment", "uuid": "a2", "attachment": {
            "type": "queued_command", "prompt": "/compact", "commandMode": "bash", "origin": {"kind": "human"}}}))
        self.assertEqual(evs, [])
        evs = list(ns["Claude"]().parse({"type": "attachment", "uuid": "a3", "attachment": {"type": "hook_output"}}))
        self.assertEqual(evs, [])


class ToolResultImages(Base):
    def test_image_a_tool_read_shows_inline(self):
        ns = load("claude", self.home)
        evs = list(ns["Claude"]().parse({"type": "user", "uuid": "r1", "message": {"content": [
            {"type": "tool_result", "tool_use_id": "toolu_9", "content": [
                {"type": "image", "source": {"type": "base64", "media_type": "image/png", "data": "iVBORw0KGgo="}}]}]}}))
        images = [e for e in evs if e["t"] == "image"]
        self.assertEqual(images, [{"t": "image", "id": "r1.0.0", "role": "assistant", "mime": "image/png",
                                   "data": "iVBORw0KGgo=", "fromTool": True}])


class Backlog(Base):
    PNG = "iVBORw0KGgoAAAANSUhEUgAAAAMAAAACCAYAAACddGYaAAAAEUlEQVR4nGNgYGD4z8DAwMAAAA0ABftJ5UQAAAAASUVORK5CYII="

    def test_history_sends_placeholders_then_images_newest_first(self):
        ns = load("claude", self.home)
        evs = [{"t": "version", "running": "1", "installed": "3"},
               {"t": "image", "id": "a", "role": "user", "mime": "image/png", "data": self.PNG},
               {"t": "msg", "id": "m"},
               {"t": "image", "id": "b", "role": "assistant", "mime": "image/png", "data": self.PNG, "fromTool": True},
               {"t": "version", "running": "3", "installed": None}]
        head, later = ns["backlog"](evs)
        self.assertEqual([e["t"] for e in head], ["image", "msg", "image", "version"])
        self.assertNotIn("data", head[0])
        self.assertEqual((head[0]["width"], head[0]["height"]), (3, 2))
        self.assertEqual([e["id"] for e in later], ["b", "a"])
        self.assertTrue(all(e["data"] == self.PNG for e in later))

    def test_jpeg_size(self):
        import base64
        ns = load("claude", self.home)
        jpeg = b"\xff\xd8\xff\xe0\x00\x04ab\xff\xc0\x00\x11\x08\x01\x2c\x02\x58\x03"
        self.assertEqual(ns["image_size"](base64.b64encode(jpeg).decode()), (600, 300))


class ClaudeQuestions(Base):
    def test_question_cards_and_their_answers(self):
        ns = load("claude", self.home)
        c = ns["Claude"]()
        q = [{"question": "Pick a color?", "header": "Color", "multiSelect": False,
              "options": [{"label": "Red", "description": "Warm"}, {"label": "Blue", "description": "Cool"}]},
             {"question": "Pick a size?", "header": "Size", "multiSelect": False,
              "options": [{"label": "Small"}, {"label": "Large"}]}]
        evs = list(c.parse({"type": "assistant", "uuid": "a", "message": {"content": [
            {"type": "tool_use", "id": "toolu_q", "name": "AskUserQuestion", "input": {"questions": q}}]}}))
        cards = [e for e in evs if e["t"] == "question"]
        self.assertEqual([(e["id"], e["title"], e["options"], e["index"]) for e in cards],
                         [("toolu_q-q0", "Pick a color?", ["Red", "Blue"], 0), ("toolu_q-q1", "Pick a size?", ["Small", "Large"], 1)])
        self.assertEqual(cards[0]["details"], ["Warm", "Cool"])
        self.assertTrue(all(e["keys"] and "answer" not in e for e in cards))
        evs = list(c.parse({"type": "user", "uuid": "r", "toolUseResult": {"answers": {"Pick a color?": "Blue", "Pick a size?": "Small"}},
                            "message": {"content": [{"type": "tool_result", "tool_use_id": "toolu_q", "content": "answered"}]}}))
        answered = {e["id"]: e["answer"] for e in evs if e["t"] == "question"}
        self.assertEqual(answered, {"toolu_q-q0": "Blue", "toolu_q-q1": "Small"})

    def test_code_mode_question_cards_from_the_script(self):
        # Code Mode asks from inside a REPL script; once answered, Claude Code logs the call again
        # as its own AskUserQuestion (repl_…) with the answers, which must not add a second set.
        ns = load("claude", self.home)
        c = ns["Claude"]()
        code = ("const r = await tools.AskUserQuestion({questions: [\n"
                "  {question: 'Who opens it?', header: 'Audience', multiSelect: true, options: [\n"
                "    {label: 'Makers', description: \"People who'll print it.\"},\n"
                "    {label: `Lookers`, description: 'Just \\'looking\\''},\n  ]},\n"
                "  {question: 'How built?', header: 'Stack', multiSelect: false, options: [\n"
                "    {label: 'Static HTML (Recommended)', description: 'No server'}, // plain\n"
                "    {label: 'A framework', description: 'Astro'},\n  ]},\n]});\nJSON.stringify(r)")
        evs = list(c.parse({"type": "assistant", "uuid": "a", "message": {"content": [
            {"type": "tool_use", "id": "toolu_s", "name": "REPL", "input": {"code": code}}]}}))
        cards = [e for e in evs if e["t"] == "question"]
        self.assertEqual([(e["id"], e["title"], e["options"], e["multi"]) for e in cards],
                         [("toolu_s-a0-q0", "Who opens it?", ["Makers", "Lookers"], True),
                          ("toolu_s-a0-q1", "How built?", ["Static HTML (Recommended)", "A framework"], False)])
        self.assertEqual(cards[0]["details"], ["People who'll print it.", "Just 'looking'"])
        self.assertTrue(any(e["t"] == "tool" and e["id"] == "toolu_s" for e in evs))
        qs = [{"question": "Who opens it?", "multiSelect": True, "options": [{"label": "Makers"}, {"label": "Lookers"}]},
              {"question": "How built?", "multiSelect": False, "options": [{"label": "Static HTML (Recommended)"}, {"label": "A framework"}]}]
        evs = list(c.parse({"type": "assistant", "uuid": "v", "message": {"model": "<synthetic>", "content": [
            {"type": "tool_use", "id": "repl_1", "name": "AskUserQuestion", "input": {"questions": qs}}]}}))
        self.assertEqual([e for e in evs if e["t"] == "question"], [])
        evs = list(c.parse({"type": "user", "uuid": "w", "toolUseResult": {"answers": {
            "Who opens it?": "Makers, Lookers", "How built?": "Static HTML (Recommended)"}},
            "message": {"content": [{"type": "tool_result", "tool_use_id": "repl_1", "content": ""}]}}))
        self.assertEqual({e["id"]: e["answer"] for e in evs if e["t"] == "question"},
                         {"toolu_s-a0-q0": "Makers, Lookers", "toolu_s-a0-q1": "Static HTML (Recommended)"})

    def test_code_mode_question_from_a_variable_is_skipped(self):
        ns = load("claude", self.home)
        self.assertEqual(ns["code_mode_questions"]("await tools.AskUserQuestion({questions: qs})"), [])
        self.assertEqual(ns["code_mode_questions"]("tools.AskUserQuestion({questions: [{question: `a ${x}`}]})"), [])
        code = ("// tools.AskUserQuestion({questions: [{question: 'Go?', options: [{label: 'Old'}]}]})\n"
                "/* tools.AskUserQuestion({questions: [{question: 'Go?'}]}) */\n"
                "const url = 'http://x//y';\n"
                "await tools.AskUserQuestion({questions: [{question: 'Go?', options: [{label: 'New'}]}]})")
        self.assertEqual(ns["code_mode_questions"](code), [[{"question": "Go?", "options": [{"label": "New"}]}]])

    def test_declined_question_closes(self):
        ns = load("claude", self.home)
        c = ns["Claude"]()
        list(c.parse({"type": "assistant", "uuid": "a", "message": {"content": [
            {"type": "tool_use", "id": "toolu_x", "name": "AskUserQuestion",
             "input": {"questions": [{"question": "Go?", "options": [{"label": "Yes"}, {"label": "No"}]}]}}]}}))
        evs = list(c.parse({"type": "user", "uuid": "r", "toolUseResult": "Error: rejected",
                            "message": {"content": [{"type": "tool_result", "tool_use_id": "toolu_x", "content": "rejected", "is_error": True}]}}))
        self.assertEqual([e["answer"] for e in evs if e["t"] == "question"], ["Skipped"])


class AutoModeBlocks(Base):
    DENIED = ("Permission for this action was denied by the Claude Code auto mode classifier. "
              "Reason: [Destructive or Unwanted Actions]. If you have other tasks ...")

    def call(self, c, uid, tid, cmd="rm -rf /tmp/x"):
        return list(c.parse({"type": "assistant", "uuid": uid, "message": {"content": [
            {"type": "tool_use", "id": tid, "name": "Bash", "input": {"command": cmd, "description": "Delete x"}}]}}))

    def result(self, c, uid, tid, text, error=True):
        return list(c.parse({"type": "user", "uuid": uid, "message": {"content": [
            {"type": "tool_result", "tool_use_id": tid, "content": text, "is_error": error}]}}))

    def test_block_then_retry(self):
        c = load("claude", self.home)["Claude"]()
        self.call(c, "a", "t1")
        evs = [e for e in self.result(c, "r", "t1", self.DENIED) if e["t"] == "blocked"]
        self.assertEqual(evs, [{"t": "blocked", "id": "blocked-t1", "reason": "Destructive or Unwanted Actions", "name": "Bash",
                                "description": "Delete x", "summary": "rm -rf /tmp/x", "retried": False}])
        again = [e for e in self.call(c, "b", "t2") if e["t"] == "blocked"]
        self.assertEqual([(e["id"], e["retried"]) for e in again], [("blocked-t1", True)])

    def test_other_calls_and_errors_are_not_blocks(self):
        c = load("claude", self.home)["Claude"]()
        self.call(c, "a", "t1")
        self.assertFalse([e for e in self.result(c, "r", "t1", "Exit code 1\nnope") if e["t"] == "blocked"])
        self.call(c, "b", "t2", cmd="ls")
        self.result(c, "r2", "t2", self.DENIED)
        self.assertFalse([e for e in self.call(c, "c", "t3", cmd="pwd") if e["t"] == "blocked"])


class PastedMessages(Base):
    def test_pasted_reply_is_shown_unwrapped(self):
        ns = load("claude", self.home)
        evs = list(ns["Claude"]().parse({"type": "user", "uuid": "p1", "message": {
            "content": '\n\n<pasted_content id="81b7">\nFirst line\n\n1. Second\n</pasted_content id="81b7">\n'}}))
        self.assertEqual(evs, [{"t": "msg", "id": "p1.0", "role": "user", "text": "First line\n\n1. Second"}])

    def test_text_around_a_paste_is_kept(self):
        ns = load("claude", self.home)
        evs = list(ns["Claude"]().parse({"type": "user", "uuid": "p2", "message": {
            "content": 'Look at this:\n\n<pasted_content id="1">\nerror X\n</pasted_content id="1">\n'}}))
        self.assertEqual(evs[0]["text"], "Look at this:\n\nerror X")

    def test_skill_command_is_the_users_message(self):
        # A skill's slash command starts with <command-message>; dropping it left the reply
        # "queued" in the chat forever, below the answers to it.
        ns = load("claude", self.home)
        evs = list(ns["Claude"]().parse({"type": "user", "uuid": "s1", "message": {"content":
            "<command-message>tools:review</command-message>\n<command-name>/tools:review</command-name>\n"
            "<command-args>do all of these</command-args>"}}))
        self.assertEqual(evs[0]["text"], "/tools:review do all of these")


class ShellCommands(Base):
    def test_bang_command_and_output(self):
        ns = load("claude", self.home)
        c = ns["Claude"]()
        evs = list(c.parse({"type": "user", "uuid": "b1", "message": {"content": "<bash-input>ls -a</bash-input>"}}))
        self.assertEqual(evs, [{"t": "msg", "id": "b1.0", "role": "user", "text": "!ls -a"}])
        evs = list(c.parse({"type": "user", "uuid": "b2", "message": {
            "content": "<bash-stdout>a\nb</bash-stdout><bash-stderr></bash-stderr>"}}))
        self.assertEqual(evs, [{"t": "msg", "id": "b2.0", "role": "assistant", "text": "```\na\nb\n```"}])
        evs = list(c.parse({"type": "user", "uuid": "b3", "message": {
            "content": "<bash-stdout>main -&gt; main &amp; x</bash-stdout>"}}))
        self.assertEqual(evs[0]["text"], "```\nmain -> main & x\n```")


    def test_codex_user_shell_command(self):
        ns = load("codex", self.home)
        text = ("<user_shell_command>\n<command>\necho hi\n</command>\n<result>\nExit code: 0\n"
                "Duration: 0.03 seconds\nOutput:\nhi\n\n</result>\n</user_shell_command>")
        evs = list(ns["Codex"]().parse({"type": "response_item", "payload": {
            "type": "message", "id": "m1", "role": "user", "content": [{"type": "input_text", "text": text}]}}))
        self.assertEqual(evs, [{"t": "msg", "id": "m1", "role": "user", "text": "!echo hi"},
                               {"t": "msg", "id": "m1-out", "role": "assistant", "text": "```\nhi\n```"}])

    def test_codex_failed_command_shows_exit_code(self):
        ns = load("codex", self.home)
        text = ("<user_shell_command><command>false</command><result>\nExit code: 1\nDuration: 0 seconds\n"
                "Output:\n</result></user_shell_command>")
        evs = list(ns["Codex"]().parse({"type": "response_item", "payload": {
            "type": "message", "id": "m2", "role": "user", "content": [{"type": "input_text", "text": text}]}}))
        self.assertEqual(evs[1]["text"], "```\n(exit code 1)\n```")

    def test_antigravity_shell_commands_from_history(self):
        import json as j
        base = os.path.join(self.home, ".gemini", "antigravity-cli")
        os.makedirs(base)
        with open(os.path.join(base, "history.jsonl"), "w") as fh:
            fh.write(j.dumps({"display": "ls", "timestamp": 5000, "workspace": "/work", "type": "shell"}) + "\n")
            fh.write(j.dumps({"display": "hello", "timestamp": 6000, "workspace": "/work"}) + "\n")
            fh.write(j.dumps({"display": "pwd", "timestamp": 7000, "workspace": "/elsewhere", "type": "shell"}) + "\n")
        ns = load("antigravity", self.home)
        evs, offset = ns["Antigravity"]().shell_commands(0)
        self.assertEqual(evs, [{"t": "msg", "id": "h5000", "role": "user", "text": "!ls"}])
        self.assertEqual(ns["Antigravity"]().shell_commands(offset)[0], [])


class ClaudeModels(Base):
    def test_models_from_claude_code_catalog(self):
        import json as j
        d = os.path.join(self.home, ".claude", "cache", "model-catalog")
        os.makedirs(d)
        with open(os.path.join(d, "x-cc.json"), "w") as fh:
            j.dump({"catalog": {"config": {"models": [
                {"id": "claude-fable-5-2", "name": "Fable 5.2", "description": "Toughest", "section": "main",
                 "badge": {"message": "Included until November 16"},
                 "thinking": {"effort_options": [{"id": "low"}, {"id": "high"}]},
                 "runtime": {"default_effort": "high"}},
                {"id": "claude-opus-4-6", "name": "Opus 4.6", "section": "overflow"}]}}}, fh)
        ns = load("claude", self.home)
        self.assertEqual(ns["list_models"](), [{
            "id": "claude-fable-5-2", "name": "Fable 5.2", "description": "Toughest", "efforts": ["low", "high"],
            "note": "Included until November 16", "default_effort": "high"}])

    def test_built_in_list_without_a_catalog(self):
        ns = load("claude", self.home)
        self.assertEqual(ns["list_models"]()[0]["id"], "claude-opus-5-5")


class ClaudeVersion(Base):
    def setUp(self):
        super().setUp()
        import json as j
        for v in ("2.1.300", "2.1.322"):
            os.makedirs(os.path.join(self.home, ".local", "share", "claude", "versions", v))
        d = os.path.join(self.home, ".claude", "cache", "model-catalog")
        os.makedirs(d)
        with open(os.path.join(d, "x-cc.json"), "w") as fh:
            j.dump({"catalog": {"config": {"models": [
                {"id": "claude-fable-5-2", "name": "Fable 5.2", "section": "main", "min_claude_code_version": "2.1.290"},
                {"id": "claude-new", "name": "New", "section": "main", "min_claude_code_version": "2.1.320"}]}}}, fh)

    def version(self, running):
        ns = load("claude", self.home)
        evs = list(ns["Claude"]().parse({"type": "user", "version": running, "uuid": "v", "message": {"content": "hi"}}))
        return evs[0]

    def test_banner_when_a_model_needs_the_installed_version(self):
        self.assertEqual(self.version("2.1.310"),
                         {"t": "version", "running": "2.1.310", "installed": "2.1.322", "needs": ["New"]})

    def test_newer_version_no_model_needs(self):
        self.assertEqual(self.version("2.1.321"),
                         {"t": "version", "running": "2.1.321", "installed": "2.1.322", "needs": []})

    def test_up_to_date(self):
        self.assertEqual(self.version("2.1.322"),
                         {"t": "version", "running": "2.1.322", "installed": None, "needs": []})


class ToolOutput(Base):
    def test_claude_tool_result(self):
        ns = load("claude", self.home)
        rows = "\n".join(f"line {i}" for i in range(30))
        evs = list(ns["Claude"]().parse({"type": "user", "uuid": "u2", "message": {"content": [
            {"type": "tool_result", "tool_use_id": "toolu_1", "content": rows}]}}))
        self.assertEqual(len(evs), 1)
        self.assertEqual(evs[0]["t"], "toolout")
        self.assertEqual(evs[0]["id"], "toolu_1")
        self.assertEqual(evs[0]["text"].split("\n"), [f"line {i}" for i in range(18, 30)])

    def test_claude_block_list_result(self):
        ns = load("claude", self.home)
        evs = list(ns["Claude"]().parse({"type": "user", "uuid": "u2", "message": {"content": [
            {"type": "tool_result", "tool_use_id": "t", "content": [{"type": "text", "text": "ok"}]}]}}))
        self.assertEqual(evs, [{"t": "toolout", "id": "t", "text": "ok"}])

    def test_empty_result_completes_call(self):
        ns = load("claude", self.home)
        self.assertEqual(list(ns["Claude"]().parse({"type": "user", "uuid": "u", "message": {"content": [
            {"type": "tool_result", "tool_use_id": "t", "content": "  \n"}]}})), [{"t": "toolout", "id": "t", "text": ""}])

    def test_compaction_replays_finished_bash_after_notification(self):
        ns = load("claude", self.home)
        c = ns["Claude"]()
        note = "<task-notification><task-id>b1</task-id><status>completed</status></task-notification>"
        list(c.parse({"type": "user", "message": {"content": note}}))
        list(c.parse({"type": "system", "subtype": "compact_boundary"}))
        list(c.parse({"type": "assistant", "message": {"content": [
            {"type": "tool_use", "id": "t", "name": "Bash", "input": {"command": "build"}}]}}))
        events = list(c.parse({"type": "user", "toolUseResult": {"backgroundTaskId": "b1"},
                               "message": {"content": [{"type": "tool_result", "tool_use_id": "t", "content": ""}]}}))
        self.assertEqual((events[0]["state"], events[0]["parent"], events[0]["name"]), ("done", "t", "build"))
        self.assertNotIn("b1", ns["BG"])
        self.assertIn({"t": "toolout", "id": "t", "text": ""}, events)

    def test_resume_settles_shells_from_before_the_cursor(self):
        # A Code Mode shell: its end notice is written first, its launch record later; both lie
        # far before the app's cursor, so the app's cached "running" must be settled on resume.
        ns = load("claude", self.home)
        path = os.path.join(self.home, "s.jsonl")
        note = "<task-notification><task-id>b1</task-id><status>completed</status></task-notification>"
        rows = [{"type": "user", "message": {"content": note}},
                {"type": "assistant", "message": {"content": [
                    {"type": "tool_use", "id": "t1", "name": "Bash", "input": {"command": "build"}}]}},
                {"type": "user", "toolUseResult": {"backgroundTaskId": "b1"},
                 "message": {"content": [{"type": "tool_result", "tool_use_id": "t1", "content": ""}]}},
                {"type": "assistant", "message": {"content": [
                    {"type": "tool_use", "id": "t2", "name": "Bash", "input": {"command": "serve"}}]}},
                {"type": "user", "toolUseResult": {"backgroundTaskId": "b2"},
                 "message": {"content": [{"type": "tool_result", "tool_use_id": "t2", "content": ""}]}}]
        rows += [{"type": "user", "message": {"content": "x" * 1000}}] * 400  # past the 256 KB window
        write_jsonl(path, rows)
        shells = {}
        ns["usage_before"](ns["Claude"](), path, os.path.getsize(path), shells)
        self.assertEqual(shells["bg-b1"]["state"], "done")
        self.assertEqual(shells["bg-b2"]["state"], "running")
        self.assertIn("b2", ns["BG"])  # still watched, so bg_tick can end it
        self.assertNotIn("b1", ns["BG"])

    def test_char_limit(self):
        ns = load("claude", self.home)
        tail = ns["tool_tail"]("x" * 5000)
        self.assertEqual(len(tail), 1200)

    def test_codex_output_matches_call(self):
        ns = load("codex", self.home)
        c = ns["Codex"]()
        call = list(c.parse({"type": "response_item", "payload": {
            "type": "function_call", "id": "fc_1", "call_id": "call_1", "name": "shell", "arguments": "{}"}}))
        self.assertEqual(call[0]["id"], "fc_1")
        out = list(c.parse({"type": "response_item", "payload": {
            "type": "function_call_output", "call_id": "call_1", "output": json.dumps({"output": "a\nb"})}}))
        self.assertEqual(out, [{"t": "toolout", "id": "fc_1", "text": "a\nb"}])

    def test_codex_code_mode_call_shows_the_command(self):
        ns = load("codex", self.home)
        src = 'text(await tools.exec_command({cmd:"python3 - <<\'PY\'\\nprint(1)\\nPY", yield_time_ms:1000}))'
        ev = list(ns["Codex"]().parse({"type": "response_item", "payload": {
            "type": "custom_tool_call", "id": "ct1", "call_id": "c1", "name": "exec", "input": src}}))
        self.assertEqual(ev[0]["name"], "exec_command")
        self.assertTrue(ev[0]["summary"].startswith("python3 - <<'PY'"), ev[0]["summary"])
        self.assertNotIn("tools.", ev[0]["summary"])

    def test_codex_custom_output_plain(self):
        ns = load("codex", self.home)
        out = list(ns["Codex"]().parse({"type": "response_item", "payload": {
            "type": "custom_tool_call_output", "call_id": "c9", "output": "done"}}))
        self.assertEqual(out, [{"t": "toolout", "id": "c9", "text": "done"}])


class CodexBackgroundStatus(Base):
    def test_empty_running_poll_is_not_tool_completion(self):
        ns = load("codex", self.home)
        parser = ns["Codex"]()
        parser.calls = {"poll": "step"}
        parser.call_src = {"poll": "write_stdin({session_id: 123})"}
        def result(output):
            return list(parser.parse({"type": "response_item", "payload": {
                "type": "custom_tool_call_output", "call_id": "poll", "output": output
            }}))
        running = result('{"session_id": 123, "exit_code": null, "output": ""}')
        self.assertEqual([e["state"] for e in running if e["t"] == "subagent"], ["running"])
        self.assertFalse(any(e["t"] == "toolout" for e in running))
        ended = result('{"exit_code": 0, "output": ""}')
        self.assertTrue(any(e["t"] == "toolout" for e in ended))

    def test_stale_poll_becomes_unknown_and_later_exit_still_applies(self):
        ns = load("codex", self.home)
        parser = ns["Codex"]()
        parser.call_src = {"start": 'exec_command({cmd: "sleep 120"})',
                           "poll": 'write_stdin({session_id: 123})'}
        events = []
        ns["emit"] = events.append
        start = list(ns["codex_background"](parser, "start", '{"session_id": 123}', {}))
        self.assertEqual(start[0]["state"], "running")
        heard = ns["BG"]["cx123"]["heard"]
        ns["bg_tick"](heard + 91)
        self.assertEqual(events[-1]["state"], "unknown")
        self.assertNotIn("cx123", ns["BG"])
        resumed = list(ns["codex_background"](parser, "poll", '{"session_id": 123}', {}))
        self.assertEqual(resumed[0]["state"], "running")
        self.assertEqual(resumed[0]["started"], start[0]["started"])
        done = list(ns["codex_background"](parser, "poll", '{"exit_code": 1}', {}))
        self.assertEqual(done[0]["state"], "failed")
        self.assertNotIn("cx123", ns["BG"])


class HintLookup(Base):
    def old(self, path, rows=({"type": "user"},)):
        write_jsonl(path, rows)
        past = time.time() - 3600
        os.utime(path, (past, past))

    def test_claude_hint_older_than_process(self):
        path = os.path.join(self.home, ".claude", "projects", "-work", "abc-123.jsonl")
        self.old(path)
        ns = load("claude", self.home, hint="abc-123")
        ns["STARTED"] = time.time() - 60  # the process started after the file was last written
        self.assertEqual(ns["Claude"]().locate(), path)

    def test_claude_pid_file_wins_over_hint(self):
        other = os.path.join(self.home, ".claude", "projects", "-work", "other.jsonl")
        hinted = os.path.join(self.home, ".claude", "projects", "-work", "hinted.jsonl")
        write_jsonl(other, [{}])
        write_jsonl(hinted, [{}])
        write_jsonl(os.path.join(self.home, ".claude", "sessions", "4242.json"), [])
        with open(os.path.join(self.home, ".claude", "sessions", "4242.json"), "w") as f:
            json.dump({"sessionId": "other", "cwd": "/work"}, f)
        ns = load("claude", self.home, pid="4242", hint="hinted")
        ns["descendants"] = lambda pid: [pid]
        self.assertEqual(ns["Claude"]().locate(), other)

    def test_claude_pid_metadata_can_identify_an_older_transcript(self):
        path = os.path.join(self.home, ".claude", "projects", "-work", "resumed.jsonl")
        self.old(path)
        meta = os.path.join(self.home, ".claude", "sessions", "4242.json")
        write_jsonl(meta, [{"sessionId": "resumed", "cwd": "/work"}])
        ns = load("claude", self.home, pid="4242")
        ns["STARTED"] = time.time() - 60
        ns["descendants"] = lambda pid: [pid]
        self.assertEqual(ns["Claude"]().locate(), path)

    def test_claude_reused_pid_does_not_follow_stale_metadata(self):
        path = os.path.join(self.home, ".claude", "projects", "-elsewhere", "old.jsonl")
        self.old(path)
        meta = os.path.join(self.home, ".claude", "sessions", "4242.json")
        self.old(meta, [{"sessionId": "old", "cwd": "/elsewhere"}])
        ns = load("claude", self.home, pid="4242")
        ns["STARTED"] = time.time() - 60
        ns["descendants"] = lambda pid: [pid]
        self.assertIsNone(ns["Claude"]().locate())

    def test_claude_clear_before_new_transcript_exists(self):
        project = os.path.join(self.home, ".claude", "projects", "-work")
        old = os.path.join(project, "old.jsonl")
        write_jsonl(old, [{}])
        meta = os.path.join(self.home, ".claude", "sessions", "4242.json")
        write_jsonl(meta, [{"sessionId": "old", "cwd": "/work"}])
        ns = load("claude", self.home, pid="4242", hint="old")
        ns["descendants"] = lambda pid: [pid]
        source = ns["Claude"]()
        self.assertEqual(source.locate(), old)
        write_jsonl(meta, [{"sessionId": "new", "cwd": "/work"}])
        new = os.path.join(project, "new.jsonl")
        self.assertFalse(os.path.exists(new))
        self.assertEqual(source.locate(), new)
        # Reconnecting with the old session hint still follows the new empty session.
        self.assertEqual(ns["Claude"]().locate(), new)
        self.assertEqual(ns["Tail"](new).lines(), [])
        events = []
        ns["emit"] = events.append
        ns["refresh_models"] = lambda: None
        class Done(Exception):
            pass
        def stop():
            raise Done()
        ns["flush"] = stop
        with self.assertRaises(Done):
            ns["follow_jsonl"](source)
        self.assertIn({"t": "reset", "agent": "claude", "session": "new.jsonl"}, events)
        self.assertIn({"t": "ping"}, events)
        write_jsonl(new, [{"type": "user", "message": {"content": "hello"}}])
        self.assertEqual(source.locate(), new)

    def test_claude_new_session_before_first_prompt(self):
        meta = os.path.join(self.home, ".claude", "sessions", "4242.json")
        write_jsonl(meta, [{"sessionId": "fresh-1", "cwd": "/home/me.x"}])
        ns = load("claude", self.home, pid="4242", cwd="/home/me.x")
        ns["descendants"] = lambda pid: [pid]
        want = os.path.join(self.home, ".claude", "projects", "-home-me-x", "fresh-1.jsonl")
        self.assertEqual(ns["Claude"]().locate(), want)

    def test_claude_no_hint_stale_file_not_found(self):
        self.old(os.path.join(self.home, ".claude", "projects", "-work", "abc-123.jsonl"))
        ns = load("claude", self.home)
        ns["STARTED"] = time.time() - 60
        self.assertIsNone(ns["Claude"]().locate())

    def test_codex_hint_older_than_process(self):
        path = os.path.join(self.home, ".codex", "sessions", "2026", "01", "02", "rollout-2026-01-02T03-04-05-abc-123.jsonl")
        self.old(path)
        ns = load("codex", self.home, hint="abc-123")
        ns["STARTED"] = time.time() - 60
        ns["open_files"] = lambda pids: []
        self.assertEqual(ns["Codex"]().locate(), path)

    def test_hint_with_glob_chars_ignored(self):
        ns = load("claude", self.home, hint="*")
        self.assertIsNone(ns["HINT"])


def codex_meta_row(**kw):
    payload = {"id": "x", "timestamp": "2026-01-02T03:00:00Z", "cwd": "/work"}
    payload.update(kw)
    return {"type": "session_meta", "payload": payload}


class CodexSubagents(Base):
    def setUp(self):
        super().setUp()
        self.day = os.path.join(self.home, ".codex", "sessions", "2026", "01", "02")
        self.main = os.path.join(self.day, "rollout-2026-01-02T03-00-00-main.jsonl")
        write_jsonl(self.main, [codex_meta_row(id="main", thread_source="user"),
                                {"type": "response_item", "timestamp": "2026-01-02T03:00:05Z", "payload": {
                                    "type": "function_call", "id": "fc_spawn", "call_id": "c1",
                                    "name": "spawn_agent", "arguments": "{}"}}])
        past = time.time() - 600
        os.utime(self.main, (past, past))
        # Newer than the main thread: a forked sub-agent and a guardian review.
        self.child = os.path.join(self.day, "rollout-2026-01-02T03-00-10-child.jsonl")
        write_jsonl(self.child, [
            codex_meta_row(id="child", timestamp="2026-01-02T03:00:10Z", thread_source="subagent",
                           forked_from_id="main", agent_nickname="Hubble",
                           source={"subagent": {"thread_spawn": {"parent_thread_id": "main"}}}),
            {"type": "response_item", "payload": {"type": "function_call", "name": "shell", "call_id": "k1"}},
            {"type": "response_item", "payload": {"type": "message", "role": "assistant",
                                                  "content": [{"type": "output_text", "text": "a\nChecked it"}]}}])
        self.guardian = os.path.join(self.day, "rollout-2026-01-02T03-00-20-guard.jsonl")
        write_jsonl(self.guardian, [codex_meta_row(id="guard", thread_source="guardian_review",
                                                   source={"subagent": "guardian_review"})])

    def test_main_never_switches_to_a_child(self):
        ns = load("codex", self.home)
        ns["STARTED"] = 0
        ns["open_files"] = lambda pids: []
        self.assertEqual(ns["Codex"]().locate(), self.main)
        ns["open_files"] = lambda pids: [self.child, self.guardian]
        self.assertEqual(ns["Codex"]().locate(), self.main)

    def test_is_main_rules(self):
        ns = load("codex", self.home)
        is_main = ns["codex_is_main"]
        self.assertTrue(is_main({}))
        self.assertTrue(is_main({"thread_source": "user"}))
        self.assertFalse(is_main({"thread_source": "user", "parent_thread_id": "p"}))
        self.assertFalse(is_main({"forked_from_id": "p"}))
        self.assertFalse(is_main({"thread_source": "subagent"}))
        self.assertFalse(is_main({"source": {"subagent": {}}}))

    def test_subagent_event_with_nickname_and_anchor(self):
        ns = load("codex", self.home)
        c = ns["Codex"]()
        for d in [json.loads(l) for l in open(self.main)]:
            list(c.parse(d))
        tracks = c.subagents(self.main)
        self.assertEqual([t.id for t in tracks], ["child"])  # the guardian never surfaces
        ev = tracks[0].event()
        self.assertEqual(ev["started"], 1767322810)  # the thread's start, for elapsed time
        self.assertEqual({k: v for k, v in ev.items() if k != "started"}, {"t": "subagent", "id": "child", "parent": "fc_spawn", "name": "Hubble",
                              "kind": "codex", "state": "running", "steps": 1, "summary": "Checked it"})
        self.assertIsNone(tracks[0].event())  # unchanged: nothing to send

    def test_done_after_wait_agent_result(self):
        ns = load("codex", self.home)
        c = ns["Codex"]()
        list(c.parse({"type": "response_item", "payload": {"type": "function_call", "name": "wait_agent",
                                                           "call_id": "w1", "arguments": "{}"}}))
        list(c.parse({"type": "response_item", "payload": {"type": "function_call_output", "call_id": "w1",
                                                           "output": "{\"status\": {\"child\": \"done\"}}"}}))
        tr = c.subagents(self.main)[0]
        self.assertEqual(tr.event()["state"], "done")


class SubagentThread(Base):
    """The "sub" mode: one sub-agent's own conversation, read through the same parser."""

    def setUp(self):
        super().setUp()
        self.proj = os.path.join(self.home, ".claude", "projects", "-work")
        self.main = os.path.join(self.proj, "sess.jsonl")
        write_jsonl(self.main, [{"type": "user", "uuid": "m1", "message": {"content": "parent task"}}])
        self.sub = os.path.join(self.proj, "sess", "subagents", "agent-a1b2.jsonl")
        write_jsonl(self.sub, [
            {"type": "user", "uuid": "s1", "isSidechain": True, "agentId": "a1b2",
             "message": {"role": "user", "content": "Find the config loader"}},
            {"type": "assistant", "uuid": "s2", "isSidechain": True, "agentId": "a1b2",
             "message": {"content": [{"type": "text", "text": "Looking now."},
                                     {"type": "tool_use", "id": "tu1", "name": "Grep", "input": {"pattern": "load"}}]}}])

    def source(self, sub):
        ns = load("claude", self.home, hint="sess")
        ns["SUB"] = sub
        return ns, ns["SubSource"](ns["Claude"]())

    def test_finds_the_sessions_subagent_file(self):
        _, src = self.source("a1b2")
        self.assertEqual(src.locate(), self.sub)

    def test_sidechain_records_become_chat_events(self):
        _, src = self.source("a1b2")
        evs = [ev for l in open(self.sub) for ev in src.parse(json.loads(l))]
        self.assertEqual([(e["t"], e.get("role")) for e in evs], [("msg", "user"), ("msg", "assistant"), ("tool", None)])
        self.assertEqual(evs[0]["text"], "Find the config loader")

    def test_parent_still_skips_sidechain(self):
        ns = load("claude", self.home, hint="sess")
        evs = list(ns["Claude"]().parse(json.loads(open(self.sub).readline())))
        self.assertEqual(evs, [])

    def test_bad_or_unknown_ids_read_nothing(self):
        for sub in ("", "x", "../sess", "a1b2/../../x"):
            _, src = self.source(sub)
            self.assertIsNone(src.locate(), sub)

    def test_invalid_id_from_argv_is_emptied(self):
        os.environ["HOME"] = self.home
        old = sys.argv
        sys.argv = ["agent-feed", "claude", "0", "/work", "sess", "0", "-", "0", "sub", "../etc"]
        ns = {"__name__": "agent_feed_test"}
        try:
            exec(compile(SOURCE, SCRIPT, "exec"), ns)
        finally:
            sys.argv = old
        self.assertEqual(ns["SUB"], "")

    def test_symlink_out_of_the_folder_is_refused(self):
        outside = os.path.join(self.home, "secret.jsonl")
        write_jsonl(outside, [])
        os.symlink(outside, os.path.join(self.proj, "sess", "subagents", "agent-ln.jsonl"))
        _, src = self.source("ln")
        self.assertIsNone(src.locate())

    def test_symlinked_subagents_folder_is_refused(self):
        folder = os.path.join(self.proj, "sess", "subagents")
        moved = os.path.join(self.home, "elsewhere")
        os.rename(folder, moved)
        os.symlink(moved, folder)
        _, src = self.source("a1b2")
        self.assertIsNone(src.locate())

    def test_file_swapped_for_symlink_is_not_read(self):
        ns, src = self.source("a1b2")
        path = src.locate()
        tail = ns["Tail"](path, src.root)
        self.assertEqual(len(tail.lines()), 2)
        outside = os.path.join(self.home, "secret.jsonl")
        write_jsonl(outside, [{"type": "user"}] * 5)
        os.remove(path)
        os.symlink(outside, path)
        self.assertEqual(tail.lines(), [])
        with self.assertRaises(OSError):
            tail.start_backlog(10)

    def test_codex_style_root_refuses_symlinked_rollout(self):
        ns = load("codex", self.home)
        root = os.path.join(self.home, ".codex", "sessions")
        real = os.path.join(root, "2026", "01", "01", "rollout-a.jsonl")
        write_jsonl(real, [{"x": 1}])
        self.assertTrue(ns["contained"](real, root))
        outside = os.path.join(self.home, "secret.jsonl")
        write_jsonl(outside, [{"x": 2}])
        link = os.path.join(root, "2026", "01", "01", "rollout-b.jsonl")
        os.symlink(outside, link)
        self.assertFalse(ns["contained"](link, root))
        self.assertEqual(ns["Tail"](link, root).lines(), [])

    def test_hc_sender_of_only_spaces_is_unknown(self):
        ns = load("claude", self.home)
        ev = ns["hc_messages"]("e1", '<hc from="   ">hello</hc>')
        self.assertEqual([e["hc"] for e in ev], [{"kind": "message"}])

    def test_has_no_subagents_of_its_own(self):
        _, src = self.source("a1b2")
        self.assertFalse(hasattr(src, "subagents"))


class ClaudeSubagents(Base):
    def setUp(self):
        super().setUp()
        self.proj = os.path.join(self.home, ".claude", "projects", "-work")
        self.main = os.path.join(self.proj, "sess.jsonl")
        write_jsonl(self.main, [{"type": "user"}])
        self.dir = os.path.join(self.proj, "sess", "subagents")

    def child(self, aid, tool_use, rows, quiet=0):
        path = os.path.join(self.dir, f"agent-{aid}.jsonl")
        write_jsonl(path, rows)
        with open(path[:-6] + ".meta.json", "w") as f:
            json.dump({"agentType": "Explore", "description": "Find things", "toolUseId": tool_use}, f)
        if quiet:
            os.utime(path, (time.time() - quiet, time.time() - quiet))
        return path

    ROWS = [{"type": "user", "isSidechain": True, "message": {"content": "go"}},
            {"type": "assistant", "isSidechain": True, "message": {"content": [
                {"type": "tool_use", "id": "x", "name": "Read", "input": {}},
                {"type": "text", "text": "first\nSecond line"}]}}]

    def parent_result(self, c, tool_use, is_async):
        list(c.parse({"type": "user", "uuid": "r", "toolUseResult": {"isAsync": is_async, "status": "completed"},
                      "message": {"content": [{"type": "tool_result", "tool_use_id": tool_use, "content": "ok"}]}}))

    def test_running(self):
        self.child("a1", "toolu_1", self.ROWS)
        c = load("claude", self.home)["Claude"]()
        ev = c.subagents(self.main)[0].event()
        self.assertAlmostEqual(ev["started"], time.time(), delta=60)  # its meta file's time
        self.assertEqual({k: v for k, v in ev.items() if k != "started"}, {"t": "subagent", "id": "a1", "parent": "toolu_1", "name": "Find things",
                              "kind": "Explore", "state": "running", "steps": 1, "summary": "Second line"})

    def test_sync_done_with_parent_result(self):
        self.child("a1", "toolu_1", self.ROWS)
        c = load("claude", self.home)["Claude"]()
        self.parent_result(c, "toolu_1", False)
        self.assertEqual(c.subagents(self.main)[0].event()["state"], "done")

    def test_async_running_until_quiet(self):
        self.child("a1", "toolu_1", self.ROWS)
        c = load("claude", self.home)["Claude"]()
        self.parent_result(c, "toolu_1", True)
        self.assertEqual(c.subagents(self.main)[0].event()["state"], "running")
        self.child("a2", "toolu_2", self.ROWS, quiet=120)
        self.parent_result(c, "toolu_2", True)
        states = {t.id: (t.event() or t.last)["state"] for t in c.subagents(self.main)}
        self.assertEqual(states, {"a1": "running", "a2": "done"})

    def test_sidechain_never_in_main_feed(self):
        c = load("claude", self.home)["Claude"]()
        self.assertEqual(list(c.parse(self.ROWS[1])), [])

    def test_old_subagents_ignored(self):
        self.child("a1", "toolu_1", self.ROWS, quiet=7 * 3600)
        c = load("claude", self.home)["Claude"]()
        self.assertEqual(c.subagents(self.main), [])


class AsTheAppRunsIt(Base):
    def test_exec_with_argv(self):
        os.makedirs(os.path.join(self.home, ".claude", "projects", "-work"))
        path = os.path.join(self.home, ".claude", "projects", "-work", "sess-1.jsonl")
        write_jsonl(path, [{"type": "user", "uuid": "u", "message": {"content": "hello"}}])
        cmd = [sys.executable, "-I", "-c", "import sys;exec(open(sys.argv.pop(1),encoding='utf-8').read())",
               source_file(), "claude", "0", "/work", "sess-1"]
        p = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                             env={"HOME": self.home, "PATH": os.environ.get("PATH", "")})
        time.sleep(2)
        p.kill()
        out, err = p.communicate()
        lines = [json.loads(l) for l in out.splitlines() if l.strip()]
        self.assertTrue(any(l.get("t") == "reset" and l.get("session") == "sess-1.jsonl" for l in lines), (out, err))
        self.assertTrue(any(l.get("t") == "msg" and l.get("text") == "hello" for l in lines), (out, err))



_source_file = None


def source_file():
    """The helper as a file to exec: as one base64 argument it would pass Linux's 128 KB per-argument limit."""
    global _source_file
    if _source_file is None:
        import atexit, tempfile
        fd, _source_file = tempfile.mkstemp(suffix=".py")
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fh.write(SOURCE)
        atexit.register(os.unlink, _source_file)
    return _source_file


STAGE2 = open(os.path.join(HERE, "..", "bergr", "Chat", "agent-stage2.py"), encoding="utf-8").read()
STAGE1 = "S=__import__('sys');exec(S.stdin.buffer.readline())"
SHA = hashlib.sha256(SOURCE.encode()).hexdigest()


def stage2_line(argv, sha=SHA):
    """The first stdin line, built as ChatHelperLaunch.make does."""
    payload = base64.b64encode(json.dumps({"sha": sha, "argv": argv}).encode()).decode()
    code = base64.b64encode(STAGE2.encode()).decode()
    return (f"import base64,json;D=json.loads(base64.b64decode('{payload}'));"
            f"exec(base64.b64decode('{code}'))\n")


class Helper:
    """The helper started the way the app starts it: tiny stage 1, stage 2 on stdin."""

    def __init__(self, home, argv, source=SOURCE, sha=SHA):
        self.argv = ["agent-feed.py"] + argv
        self.source = source
        env = {"HOME": home, "PATH": os.environ.get("PATH", "")}
        self.p = subprocess.Popen([sys.executable, "-I", "-u", "-c", STAGE1], stdin=subprocess.PIPE,
                                  stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env)
        self.lines = queue.Queue()
        threading.Thread(target=self._pump, daemon=True).start()
        self.send(stage2_line(self.argv, sha).encode())

    def _pump(self):
        for raw in self.p.stdout:
            self.lines.put(json.loads(raw))
        self.lines.put(None)

    def send(self, data):
        self.p.stdin.write(data)
        self.p.stdin.flush()

    def answer_source(self):
        self.send(base64.b64encode(self.source.encode()) + b"\n")

    def get(self, timeout=5):
        return self.lines.get(timeout=timeout)

    def until(self, kind, timeout=8):
        end = time.time() + timeout
        seen = []
        while time.time() < end:
            try:
                ev = self.get(timeout=max(0.1, end - time.time()))
            except queue.Empty:
                break
            if ev is None:
                break
            seen.append(ev)
            if ev.get("t") == kind:
                return ev, seen
        raise AssertionError(f"no {kind!r} event, saw {seen}")

    def drain(self, seconds):
        out, end = [], time.time() + seconds
        while time.time() < end:
            try:
                ev = self.get(timeout=max(0.05, end - time.time()))
            except queue.Empty:
                break
            if ev is None:
                break
            out.append(ev)
        return out

    def close(self):
        self.p.kill()
        self.p.wait()
        for f in (self.p.stdin, self.p.stdout, self.p.stderr):
            f.close()


class Stage2Support(Base):
    def helper(self, *args, **kw):
        h = Helper(self.home, *args, **kw)
        self.addCleanup(h.close)
        return h

    def conversation(self, rows=None):
        path = os.path.join(self.home, ".claude", "projects", "-work", "sess-1.jsonl")
        write_jsonl(path, rows or [{"type": "user", "uuid": "u1", "message": {"content": "hello"}}])
        return path

    def cache(self):
        return os.path.join(self.home, ".cache", "bergr", f"agent-feed-{SHA}.py")

    def warm_cache(self):
        os.makedirs(os.path.dirname(self.cache()), exist_ok=True)
        with open(self.cache(), "w", encoding="utf-8") as f:
            f.write(SOURCE)


class Stage2(Stage2Support):
    def test_cache_miss_asks_for_source_then_hit_does_not(self):
        self.conversation()
        h = self.helper(["claude", "0", "/work", "sess-1"])
        self.assertEqual(h.get(), {"t": "need-source"})
        h.answer_source()
        h.until("ping")
        with open(self.cache(), encoding="utf-8") as f:
            self.assertEqual(f.read(), SOURCE)
        h.close()
        h2 = self.helper(["claude", "0", "/work", "sess-1"])
        self.assertEqual(h2.get()["t"], "reset")  # no need-source
        h2.until("ping")

    def test_cache_dir_is_private(self):
        self.conversation()
        h = self.helper(["claude", "0", "/work", "sess-1"])
        h.get()
        h.answer_source()
        h.until("ping")
        self.assertEqual(os.stat(os.path.dirname(self.cache())).st_mode & 0o777, 0o700)
        self.assertEqual(sorted(os.listdir(os.path.dirname(self.cache()))), [f"agent-feed-{SHA}.py"])

    def test_symlinked_cache_dir_is_not_used(self):
        self.conversation()
        elsewhere = os.path.join(self.home, "elsewhere")
        os.makedirs(elsewhere)
        os.makedirs(os.path.join(self.home, ".cache"))
        os.symlink(elsewhere, os.path.join(self.home, ".cache", "bergr"))
        with open(os.path.join(elsewhere, f"agent-feed-{SHA}.py"), "w", encoding="utf-8") as f:
            f.write(SOURCE)
        h = self.helper(["claude", "0", "/work", "sess-1"])
        self.assertEqual(h.get(), {"t": "need-source"})  # the planted copy isn't trusted
        h.answer_source()
        h.until("ping")  # still runs, from memory
        self.assertEqual(os.listdir(elsewhere), [f"agent-feed-{SHA}.py"])

    def test_bad_cache_content_is_a_miss(self):
        self.conversation()
        os.makedirs(os.path.dirname(self.cache()))
        with open(self.cache(), "w") as f:
            f.write("print('tampered')")
        h = self.helper(["claude", "0", "/work", "sess-1"])
        self.assertEqual(h.get(), {"t": "need-source"})

    def test_wrong_source_is_refused_and_not_cached(self):
        self.conversation()
        h = self.helper(["claude", "0", "/work", "sess-1"], source=SOURCE + "# changed")
        self.assertEqual(h.get(), {"t": "need-source"})
        h.answer_source()
        self.assertEqual(h.get()["t"], "error")
        h.p.wait(timeout=5)
        self.assertEqual(h.p.returncode, 1)
        self.assertFalse(os.path.exists(self.cache()))

    def test_only_the_newest_few_are_kept(self):
        self.conversation()
        d = os.path.join(self.home, ".cache", "bergr")
        os.makedirs(d)
        for i in range(5):
            p = os.path.join(d, f"agent-feed-old{i}.py")
            with open(p, "w") as f:
                f.write("x")
            os.utime(p, (1000 + i, 1000 + i))
        h = self.helper(["claude", "0", "/work", "sess-1"])
        h.get()
        h.answer_source()
        h.until("ping")
        names = sorted(os.listdir(d))
        self.assertEqual(len(names), 3, names)
        self.assertIn(f"agent-feed-{SHA}.py", names)


class Resume(Stage2Support):
    ARGV = ["claude", "0", "/work", "sess-1", "0"]

    def first_run(self):
        self.conversation()
        self.warm_cache()
        h = self.helper(self.ARGV)
        cursor, _ = h.until("cursor")
        h.close()
        return cursor

    def test_cursor_after_backlog_and_resume_sends_only_the_new_part(self):
        cursor = self.first_run()
        self.assertEqual(cursor["session"], "sess-1.jsonl")
        path = os.path.join(self.home, ".claude", "projects", "-work", "sess-1.jsonl")
        self.assertEqual(cursor["offset"], os.path.getsize(path))
        with open(path, "a") as f:
            f.write(json.dumps({"type": "user", "uuid": "u2", "message": {"content": "again"}}) + "\n")
        h = self.helper(self.ARGV + ["sess-1.jsonl", str(cursor["offset"])])
        self.assertEqual(h.get(), {"t": "resume"})
        msg, seen = h.until("msg")
        self.assertEqual(msg["id"], "u2.0")
        self.assertFalse(any(e["t"] in ("reset", "ping") for e in seen))
        # The app shows what was missed on the ping right after it.
        _, between = h.until("ping")
        self.assertFalse(any(e["t"] in ("reset", "msg") for e in between))

    def test_images_missed_follow_the_ping(self):
        cursor = self.first_run()
        path = os.path.join(self.home, ".claude", "projects", "-work", "sess-1.jsonl")
        image = {"type": "image", "source": {"type": "base64", "media_type": "image/png", "data": base64.b64encode(PNG).decode()}}
        with open(path, "a") as f:
            f.write(json.dumps({"type": "user", "uuid": "u2", "message": {"content": [{"type": "text", "text": "look"}, image]}}) + "\n")
        h = self.helper(self.ARGV + ["sess-1.jsonl", str(cursor["offset"])])
        _, before = h.until("ping")
        self.assertEqual([("data" in e) for e in before if e["t"] == "image"], [False])
        full, _ = h.until("image")
        self.assertIn("data", full)

    def test_marked_lines_are_whole_lines_in_order(self):
        ns = load("claude", self.home)
        data = b'plain\n{"a":"task-notification backgroundTaskId"}\nx\n{"backgroundTaskId":1}\nlast Successfully stopped'
        self.assertEqual(ns["marked_lines"](data), [raw for raw in data.split(b"\n") if any(m in raw for m in ns["SHELL_MARKS"])])
        self.assertEqual(ns["marked_lines"](b"nothing here\n"), [])

    def reset_with(self, session, offset):
        h = self.helper(self.ARGV + [session, str(offset)])
        self.assertEqual(h.get()["t"], "reset")
        msg, _ = h.until("msg")
        self.assertEqual(msg["id"], "u1.0")

    def test_shorter_file_resets(self):
        cursor = self.first_run()
        self.reset_with("sess-1.jsonl", cursor["offset"] + 500)

    def test_other_file_resets(self):
        cursor = self.first_run()
        self.reset_with("other.jsonl", cursor["offset"])

    def test_replaced_file_that_is_shorter_resets(self):
        cursor = self.first_run()
        self.conversation([{"type": "user", "uuid": "u1", "message": {"content": "x"}}])
        self.reset_with("sess-1.jsonl", cursor["offset"] + 1)


class KeepAlive(Stage2Support):
    def test_ping_only_after_15s_of_nothing_sent(self):
        ns = load("claude", self.home)
        out = io.StringIO()
        ns["sys"].stdout = out
        state = ns["STATE"]
        state["need_ping"] = False
        state["last"] = time.time() - 14
        ns["keepalive"]()
        self.assertEqual(out.getvalue(), "")
        state["last"] = time.time() - 16
        ns["keepalive"]()
        self.assertEqual(json.loads(out.getvalue()), {"t": "ping"})
        ns["keepalive"]()  # sending reset the clock
        self.assertEqual(len(out.getvalue().splitlines()), 1)

    def test_running_helper_pings_after_backlog_then_stays_quiet(self):
        self.conversation()
        self.warm_cache()
        h = self.helper(["claude", "0", "/work", "sess-1"])
        h.until("ping")
        later = h.drain(3.5)
        self.assertFalse([e for e in later if e["t"] == "ping"], later)

    def test_no_conversation_says_none_at_once_and_does_not_ping(self):
        self.warm_cache()
        h = self.helper(["claude", "0", "/work", "-"])
        ev, seen = h.until("none", timeout=2)
        self.assertFalse(any(e["t"] == "ping" for e in seen))


class LazyImages(Stage2Support):
    PNG = Backlog.PNG

    def setUp(self):
        super().setUp()
        block = {"type": "image", "source": {"type": "base64", "media_type": "image/png", "data": self.PNG}}
        self.conversation([{"type": "user", "uuid": "u1", "message": {"content": [block]}}])
        self.warm_cache()

    def test_placeholders_then_fetch_on_request(self):
        h = self.helper(["claude", "0", "/work", "sess-1", "1"])
        image, _ = h.until("image")
        self.assertNotIn("data", image)
        self.assertTrue(image["lazy"])
        self.assertEqual((image["size"], image["width"], image["height"]),
                         (len(base64.b64decode(self.PNG)), 3, 2))
        h.until("ping")
        h.send(json.dumps({"t": "image", "id": image["id"]}).encode() + b"\n")
        full, _ = h.until("image")
        self.assertEqual(full["data"], self.PNG)
        h.send(b'{"t":"image","id":"nope"}\n')
        self.assertEqual(h.until("imagegone")[0]["id"], "nope")

    def test_cheap_network_sends_images_inline(self):
        h = self.helper(["claude", "0", "/work", "sess-1", "0"])
        h.until("ping")
        full, _ = h.until("image")
        self.assertEqual(full["data"], self.PNG)


class PluginCommandsTests(unittest.TestCase):
    def test_layouts_enabled_and_newest(self):
        with tempfile.TemporaryDirectory() as home:
            def skill(path, desc="d"):
                os.makedirs(os.path.dirname(path), exist_ok=True)
                with open(path, "w") as fh:
                    fh.write(f"---\nname: x\ndescription: {desc}\n---\n")
            cache = os.path.join(home, ".claude", "plugins", "cache")
            skill(os.path.join(cache, "m1", "flat", "v1", "delegating", "SKILL.md"))
            skill(os.path.join(cache, "m2", "nested", "1.0", "skills", "group", "wait-what", "SKILL.md"))
            skill(os.path.join(cache, "m2", "nested", "0.9", "skills", "group", "old-only", "SKILL.md"))
            skill(os.path.join(cache, "m3", "off", "v1", "skills", "hidden", "SKILL.md"))
            old = os.path.join(cache, "m2", "nested", "0.9")
            os.utime(old, (1, 1))
            with open(os.path.join(home, ".claude", "settings.json"), "w") as fh:
                json.dump({"enabledPlugins": {"flat@m1": True, "nested@m2": True, "off@m3": False}}, fh)
            ns = load("claude", home)
            names = [n for n, _ in ns["plugin_commands"]()]
            self.assertEqual(sorted(names), ["/flat:delegating", "/nested:wait-what"])

class CodexRateLimits(Base):
    def parse_usage(self, limits, timestamp="2026-01-01T00:00:00.125Z"):
        ns = load("codex", self.home)
        events = list(ns["Codex"]().parse({"type": "event_msg", "timestamp": timestamp,
            "payload": {"type": "token_count", "info": {"last_token_usage": {"total_tokens": 1234}},
                        "rate_limits": limits}}))
        return next(e for e in events if e["t"] == "usage")

    def window(self, minutes=300, percent=85, reset=1800000000):
        return {"used_percent": percent, "window_minutes": minutes, "resets_at": reset}

    def test_source_time_is_not_replay_time(self):
        event = self.parse_usage({"primary": self.window()})
        self.assertEqual(event["observed_at"], 1767225600.125)
        for timestamp in (None, "bad", "2026-01-01T00:00:00", True, float("nan")):
            self.assertIsNone(self.parse_usage({}, timestamp)["observed_at"])

    def test_duration_identifies_weekly_even_in_primary_slot(self):
        event = self.parse_usage({"limit_id": "codex", "primary": self.window(10080, 91), "secondary": self.window(300, 20)})
        self.assertEqual(event["weekly"]["percent"], 91)
        self.assertEqual(event["session"]["percent"], 20)

    def test_other_buckets_do_not_masquerade_as_account_limits(self):
        event = self.parse_usage({"limit_id": "codex_other", "primary": self.window()})
        self.assertIsNone(event["session"])
        self.assertIsNone(event["weekly"])
        self.assertEqual(event["used"], 1234)

    def test_legacy_missing_duration_is_supported(self):
        event = self.parse_usage({"primary": {"used_percent": 85, "resets_at": 1800000000}})
        self.assertEqual(event["session"]["percent"], 85)

    def test_invalid_or_unknown_windows_are_not_guessed(self):
        for minutes in (0, -1, 43200, "300", True):
            event = self.parse_usage({"primary": self.window(minutes)})
            self.assertIsNone(event["session"])
            self.assertIsNone(event["weekly"])
        for percent in (-1, 101, True, "95", float("nan"), float("inf")):
            self.assertIsNone(self.parse_usage({"primary": self.window(percent=percent)})["session"])
        self.assertIsNone(self.parse_usage({"primary": self.window(reset=float("nan"))})["session"]["resets_at"])
        self.assertIsNone(self.parse_usage("invalid")["session"])


class LocalFeedStartup(Base):
    def test_models_and_usage_arrive_through_local_process(self):
        # The native Mac launches exactly this -I/-c bridge, without an SSH shell.
        catalog = os.path.join(self.home, ".codex", "models_cache.json")
        os.makedirs(os.path.dirname(catalog), exist_ok=True)
        with open(catalog, "w") as fh:
            json.dump({"models": [{"slug": "test-model", "display_name": "Test Model",
                                   "visibility": "list"}]}, fh)
        rollout = os.path.join(self.home, ".codex", "sessions", "2026", "11", "11", "rollout-test.jsonl")
        write_jsonl(rollout, [
            {"type": "session_meta", "payload": {"id": "test", "cwd": "/work", "source": "cli"}},
            {"type": "turn_context", "payload": {"model": "test-model", "effort": "high"}},
            {"type": "event_msg", "payload": {"type": "token_count", "info": {
                "last_token_usage": {"total_tokens": 1234}, "model_context_window": 100000}}},
        ])
        command = "import sys;exec(open(sys.argv.pop(1),encoding='utf-8').read())"
        environment = dict(os.environ, HOME=self.home)
        process = subprocess.Popen([sys.executable, "-I", "-c", command, source_file(), "codex", "0", "/work", "test"],
                                   env=environment, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        try:
            stdout, stderr = process.communicate(timeout=2)
        except subprocess.TimeoutExpired:
            process.terminate()
            stdout, stderr = process.communicate(timeout=3)
        events = [json.loads(line) for line in stdout.splitlines()]
        self.assertTrue(any(ev.get("t") == "models" and ev.get("items", [{}])[0].get("id") == "test-model"
                            for ev in events), stderr)
        self.assertTrue(any(ev.get("t") == "usage" and ev.get("used") == 1234
                            and ev.get("model") == "test-model" for ev in events), stderr)


class OneShotUsage(Base):
    """argv "once": print the newest usage event of the transcript and exit."""

    def run_once(self, agent, hint):
        command = "import sys;exec(open(sys.argv.pop(1),encoding='utf-8').read())"
        out = subprocess.run([sys.executable, "-I", "-c", command, source_file(), agent, "0", "/work", hint, "0", "-", "0", "once"],
                             env=dict(os.environ, HOME=self.home), capture_output=True, text=True, timeout=20, stdin=subprocess.DEVNULL)
        return [json.loads(line) for line in out.stdout.splitlines()], out.stderr

    def test_claude_prints_the_latest_usage_and_exits(self):
        def turn(n, used):
            return {"type": "assistant", "uuid": f"a{n}", "sessionId": "sess1", "message": {
                "model": "claude-opus-5-5", "content": [{"type": "text", "text": "hi"}],
                "usage": {"input_tokens": used, "output_tokens": 10}}}
        write_jsonl(os.path.join(self.home, ".claude", "projects", "-work", "sess1.jsonl"),
                    [turn(1, 100), {"type": "user", "uuid": "u1", "message": {"content": "q"}}, turn(2, 5000)])
        limits = os.path.join(self.home, ".cache", "herdr-chat", "claude-limits.json")
        os.makedirs(os.path.dirname(limits))
        json.dump({"limits": [{"minutes": 300, "used": 83.0, "resets": time.time() + 3600}]}, open(limits, "w"))
        events, err = self.run_once("claude", "sess1")
        self.assertEqual(len(events), 1, err)
        self.assertEqual(events[0]["t"], "usage")
        self.assertEqual(events[0]["used"], 5010)
        self.assertEqual(events[0]["session"]["percent"], 83.0)

    def test_codex_prints_usage_with_observed_time(self):
        rollout = os.path.join(self.home, ".codex", "sessions", "2026", "11", "11", "rollout-test.jsonl")
        write_jsonl(rollout, [
            {"type": "session_meta", "payload": {"id": "test", "cwd": "/work", "source": "cli"}},
            {"type": "turn_context", "payload": {"model": "gpt-x", "effort": "high"}},
            {"type": "event_msg", "timestamp": "2026-11-11T10:00:00Z", "payload": {"type": "token_count", "info": {
                "last_token_usage": {"total_tokens": 42}, "model_context_window": 1000},
                "rate_limits": {"primary": {"used_percent": 91, "window_minutes": 300, "resets_at": 1900000000}}}},
        ])
        events, err = self.run_once("codex", "test")
        self.assertEqual(len(events), 1, err)
        self.assertEqual(events[0]["used"], 42)
        self.assertEqual(events[0]["session"]["percent"], 91)
        self.assertIsNotNone(events[0]["observed_at"])

    def test_no_conversation_prints_none(self):
        events, _ = self.run_once("claude", "missing")
        self.assertEqual(events, [{"t": "none"}])



class RunningVersion(Base):
    def test_restart_into_newest_shows_no_update(self):
        """After a restart the conversation's last line is still the old version: the process wins."""
        for v in ("2.1.333", "2.1.337"):
            os.makedirs(os.path.join(self.home, ".local", "share", "claude", "versions", v))
        ns = load("claude", self.home)
        ns["CLAUDE_VERSION"][0] = "2.1.333"
        ns["RUNNING"].append("2.1.337")
        ev = list(ns["claude_version_event"]())[0]
        self.assertEqual((ev["running"], ev["installed"]), ("2.1.337", None))

    def test_unknown_process_falls_back_to_conversation(self):
        for v in ("2.1.333", "2.1.337"):
            os.makedirs(os.path.join(self.home, ".local", "share", "claude", "versions", v))
        ns = load("claude", self.home)
        ns["CLAUDE_VERSION"][0] = "2.1.333"
        ns["RUNNING"].append(None)
        ev = list(ns["claude_version_event"]())[0]
        self.assertEqual(ev["installed"], "2.1.337")

    def test_newer_conversation_version_wins_over_process(self):
        for v in ("2.1.333", "2.1.337"):
            os.makedirs(os.path.join(self.home, ".local", "share", "claude", "versions", v))
        ns = load("claude", self.home)
        ns["CLAUDE_VERSION"][0] = "2.1.337"
        ns["RUNNING"].append("2.1.333")
        ev = list(ns["claude_version_event"]())[0]
        self.assertEqual((ev["running"], ev["installed"]), ("2.1.337", None))

TASK = '<hc from="t1p" reach="hc send t1p when done or stuck">Check the widget tests.\nReport back.</hc>'
NOTE_EXIT = "<hc>t1v exited (exit 0). Last lines: all good\nok Read: hc read t1v</hc>"
NOTE_BLOCK = "<hc>t22 helper-job is blocked (permission). See: hc read t22</hc>"


class HcMessages(Base):
    def claude(self, text, kind="user"):
        ns = load("claude", self.home)
        return [e for e in ns["Claude"]().parse({"type": kind, "uuid": "u1", "message": {"content": text}})
                if e.get("hc")]

    def test_claude_task(self):
        self.assertEqual(self.claude(TASK), [{"t": "msg", "id": "u1.0", "role": "user",
                                              "text": "Check the widget tests.\nReport back.",
                                              "hc": {"kind": "task", "from": "t1p", "name": ""}}])

    def test_claude_report_with_name(self):
        hc = self.claude('<hc from="t7 review">All done.</hc>')[0]["hc"]
        self.assertEqual((hc["kind"], hc["from"], hc["name"]), ("report", "t7", "review"))

    def test_claude_notes(self):
        hc = self.claude(NOTE_EXIT)[0]["hc"]
        self.assertEqual((hc["kind"], hc["from"], hc["state"], hc["detail"], hc["last"]),
                         ("note", "t1v", "exited", "exit 0", "all good\nok"))
        hc = self.claude(NOTE_BLOCK)[0]["hc"]
        self.assertEqual((hc["from"], hc["name"], hc["state"], hc["detail"]), ("t22", "helper-job", "blocked", "permission"))

    def test_unsure_is_plain_message(self):
        self.assertEqual(self.claude("<hc>something else happened</hc>")[0]["hc"], {"kind": "message"})

    def test_malformed_or_not_user_stays(self):
        for text in ['<hc from="t1p">unfinished', 'see <hc>x</hc>', '<hc>a</hc> trailing words',
                     '<hc from="t1">done</hc>\nmy own reply\n<hc from="t2">ok</hc>']:
            self.assertFalse(self.claude(text), text)
            # Not recognised, but never hidden: the person can still read it.
            ns = load("claude", self.home)
            shown = list(ns["Claude"]().parse({"type": "user", "uuid": "u1", "message": {"content": text}}))
            self.assertEqual([e["text"] for e in shown if e["t"] == "msg"], [text])
        self.assertFalse(self.claude(TASK, kind="assistant"))

    def test_wrapped_paste_is_still_a_task(self):
        # How Claude Code records a paste of several lines.
        evs = self.claude('\n\n<pasted_content id="8b68">\n' + TASK + '\n</pasted_content id="8b68">')
        self.assertEqual([(e["hc"]["kind"], e["hc"]["from"], e["text"]) for e in evs],
                         [("task", "t1p", "Check the widget tests.\nReport back.")])

    def test_several_envelopes_in_one_record(self):
        evs = self.claude(NOTE_EXIT + "\n" + NOTE_BLOCK + '<hc from="t7 review">Done.</hc>')
        self.assertEqual([e["hc"]["from"] for e in evs], ["t1v", "t22", "t7"])
        self.assertEqual(len({e["id"] for e in evs}), 3)

    def test_code_and_quoted_tags_inside_a_report(self):
        for body in ["Fix:\n```\nx = 1\n```", "The <hc> tag is parsed twice."]:
            evs = self.claude('<hc from="t7 review">' + body + "</hc>")
            self.assertEqual([(e["hc"]["kind"], e["text"]) for e in evs], [("report", body)])

    def test_prose_is_not_a_status_note(self):
        self.assertEqual(self.claude("<hc>I am done</hc>")[0]["hc"], {"kind": "message"})

    def test_codex_task(self):
        ns = load("codex", self.home)
        evs = list(ns["Codex"]().parse({"type": "response_item", "payload": {
            "type": "message", "role": "user", "id": "m1", "content": [{"type": "input_text", "text": TASK}]}}))
        self.assertEqual([(e["t"], e["hc"]["kind"], e["hc"]["from"]) for e in evs], [("msg", "task", "t1p")])

    def test_agy_note(self):
        ns = load("agy", self.home)
        evs = list(ns["Antigravity"].parse_json(None, 3, {"type": "USER_INPUT",
                                                           "content": "<USER_REQUEST>\n" + NOTE_BLOCK + "\n</USER_REQUEST>"}))
        self.assertEqual([(e["id"], e["hc"]["state"]) for e in evs], [("s3", "blocked")])


if __name__ == "__main__":
    unittest.main()
