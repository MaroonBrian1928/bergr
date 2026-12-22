# Bergr's chat feed: runs on the herdr-core host (over SSH, python3 -I), finds the conversation of
# the coding agent in one terminal and streams it as normalized JSON lines on stdout:
#   {"t":"reset","agent":..,"session":..}   a (new) conversation starts; drop what you have
#   {"t":"statusline","on":..}              Antigravity's status line was turned on or off
#   {"t":"transcript","path":..}            the conversation's own file on the machine (Hand Off)
#   {"t":"msg","id":..,"role":"user"|"assistant","text":..}   upsert by id
#   {"t":"tool","id":..,"name":..,"summary":..}               upsert by id
#   {"t":"toolout","id":<tool event id>,"text":<last <=12 lines, <=1200 chars of the tool's result>}
#                                                             upsert; arrives after the tool event
#   {"t":"plan","id":"plan","steps":[{"text":..,"status":"pending|in_progress|completed"}]}
#                                                             the agent's task list; replaces the last
#   {"t":"image","id":..,"role":"user"|"assistant","mime":..,"data":<base64>}   (only up to 1.5 MB)
#       On an expensive network (argv "1"): {"t":"image","id":..,"role":..,"mime":..,"lazy":true,
#       "size":<bytes>,"width":..,"height":..} without data; the app asks for one on stdin with
#       {"t":"image","id":..} and gets the full event back (or {"t":"imagegone","id":..}).
#   {"t":"subagent","id":<agentId|threadId>,"parent":<tool event id>|null,"name":..,"kind":..,
#    "state":"running|done|failed","steps":<tool calls seen>,"summary":<last assistant line>}
#                                                             upsert; a sub-agent's progress, every ~2 s
#                                                             when changed. Its own messages are never
#                                                             sent as msg/tool events.
#   {"t":"question","id":..,"title":..,"options":[..]}   the agent asks the user to pick one
#   {"t":"blocked","id":"blocked-"+<tool event id>,"reason":..,"summary":..,"retried":bool}
#                                                             upsert; Claude's auto mode blocked this
#                                                             call ("retried" once the same call ran again)
#       A user msg may carry "hc":{"kind":"task"|"report"|"note"|"message","from","name",..}: a
#       message herdr-core's hc pasted in as an <hc …>…</hc> envelope (text is its inside; display only)
#   {"t":"ping"}                                              right after the backlog (caught up),
#                                                             then after 15 s of nothing else sent
#   {"t":"none"}                                              no conversation found (yet)
#   {"t":"cwd","path":..}                                     the folder the agent works in now (Claude)
#   {"t":"cursor","session":<file name>,"offset":<byte offset>}   where reading stands (after the
#                                                             backlog, then when it advances, at most
#                                                             every 3 s). Passed back in argv to resume:
#   {"t":"resume"}                                            instead of reset: the same file is at least
#                                                             that long; only what follows the offset is sent
#   {"t":"usage","model":..,"effort":..,"used":<tokens>,"limit":<tokens>|null,
#    "session":{"percent":..,"resets_at":<epoch s>}|null,"weekly":{..}|null,
#    "observed_at":<original snapshot epoch s>|null}             context and plan usage
# Usage: agent-feed.py <claude|codex|antigravity> <pid> <cwd> [session-id|-] [expensive 0|1] [cursor-session|-] [cursor-offset] [once]
# With "sub" <id> as the 8th and 9th arguments it streams one sub-agent's own conversation instead
# (Claude: <session>/subagents/agent-<id>.jsonl beside the session it finds; Codex: the child rollout
# whose thread id is <id>), as ordinary msg/tool events. The id must be [A-Za-z0-9_-]; nothing else
# is read. See SubSource.
# With "once" as the 8th argument the helper follows nothing: it prints the newest usage event of the
# agent's transcript (or {"t":"none"}) and exits. The Usage screen and the 80% alerts read agents
# whose chat isn't open this way.
# Bergr starts it through agent-stage2.py (cached by hash on the machine), including on Windows.
# The session id comes from the agent's launch command (claude --resume <id>, codex resume <id>).
# Read-only: it never writes to the agents' files.
import html
import base64, datetime, glob, json, math, os, re, shutil, sqlite3, subprocess, sys, threading, time

AGENT, PID, CWD = sys.argv[1], int(sys.argv[2] or 0), sys.argv[3]
HINT = sys.argv[4] if len(sys.argv) > 4 and sys.argv[4] not in ("", "-") else None
if HINT and not all(c.isalnum() or c in "-_" for c in HINT):
    HINT = None  # it goes into a glob pattern


def _arg(i, default="-"):
    return sys.argv[i] if len(sys.argv) > i and sys.argv[i] != "" else default


LAZY = _arg(5, "0") == "1"  # expensive network: images wait until asked for
CURSOR = None  # (session file name, byte offset) to resume from
try:
    if _arg(6) != "-":
        CURSOR = (_arg(6), int(_arg(7, "0")))
except ValueError:
    CURSOR = None
ONCE = _arg(8) == "once"
SUB = _arg(9, "") if _arg(8) == "sub" else None  # a sub-agent's id: follow its thread
if SUB is not None and not re.fullmatch(r"[A-Za-z0-9_-]{1,100}", SUB):
    SUB = ""  # not a valid id: nothing is found
PING_EVERY = 15 # seconds of silence before a keep-alive ping
CURSOR_EVERY = 3
MAX_IMAGE = 1_500_000  # decoded bytes
HOME = os.path.expanduser("~")
BACKLOG = 400  # messages sent when a conversation is first opened


OUT = threading.Lock()  # the stdin thread answers image requests while the main loop emits
STATE = {"last": time.time(), "need_ping": False}
STASH = {}  # id -> full image event, for lazy images the app may ask for
STASH_BYTES = [0]
STASH_LIMIT = 48_000_000


def image_bytes(data):
    return len(data) * 3 // 4 - data[-2:].count("=")


def lazify(ev):
    """An image event without its data, when the network is expensive; the data is kept to be asked for."""
    if not LAZY or ev.get("t") != "image" or not ev.get("data"):
        return ev
    data = ev["data"]
    old = STASH.pop(ev["id"], None)
    if old:
        STASH_BYTES[0] -= len(old["data"])
    STASH[ev["id"]] = ev
    STASH_BYTES[0] += len(data)
    while STASH_BYTES[0] > STASH_LIMIT and len(STASH) > 1:
        first = next(iter(STASH))
        STASH_BYTES[0] -= len(STASH.pop(first)["data"])
    out = {k: v for k, v in ev.items() if k not in ("data", "fromTool")}
    out["lazy"] = True
    out["size"] = image_bytes(data)
    size = image_size(data)
    if size:
        out["width"], out["height"] = size
    return out


def record_time(d):
    """A transcript record's time as epoch seconds (ISO strings, seconds or milliseconds), or None."""
    stamp = d.get("timestamp") if isinstance(d, dict) else None
    if isinstance(stamp, (int, float)) and not isinstance(stamp, bool) and math.isfinite(stamp):
        return stamp / 1000 if stamp > 1e11 else stamp
    if isinstance(stamp, str):
        try:
            parsed = datetime.datetime.fromisoformat(stamp.replace("Z", "+00:00"))
            return parsed.timestamp() if parsed.tzinfo is not None else None
        except (ValueError, OverflowError, OSError):
            pass
    return None


def timed(d, events):
    """Adds the record's time (`at`) to the messages it produced: the chat shows it on a sideways drag."""
    at = None
    for ev in events or ():
        if ev.get("t") == "msg" and "at" not in ev:
            if at is None:
                at = record_time(d) or False
            if at:
                ev["at"] = round(at)
        yield ev


def emit(obj):
    obj = lazify(obj)
    line = json.dumps(obj, ensure_ascii=False) + "\n"
    with OUT:
        sys.stdout.write(line)
        STATE["last"] = time.time()


def flush():
    with OUT:
        sys.stdout.flush()


def keepalive():
    """The caught-up ping right after a backlog, else one after PING_EVERY s of nothing sent."""
    if STATE["need_ping"] or time.time() - STATE["last"] >= PING_EVERY:
        STATE["need_ping"] = False
        emit({"t": "ping"})


def serve_requests():
    """Answers the app's lines on stdin: {"t":"image","id":..} sends that image in full."""
    try:
        for raw in sys.stdin.buffer:
            try:
                req = json.loads(raw)
            except Exception:
                continue
            if isinstance(req, dict) and req.get("t") == "image" and isinstance(req.get("id"), str):
                ev = STASH.get(req["id"])
                if ev:
                    line = json.dumps({k: v for k, v in ev.items() if k != "fromTool"}, ensure_ascii=False) + "\n"
                else:
                    line = json.dumps({"t": "imagegone", "id": req["id"]}) + "\n"
                with OUT:
                    sys.stdout.write(line)
                    STATE["last"] = time.time()
                    sys.stdout.flush()
    except Exception:
        pass


def descendants(pid):
    """pid and its children (an agent is often a shim that starts the real binary)."""
    pids = [pid] if pid else []
    try:
        rows = subprocess.run(["ps", "-A", "-o", "pid=,ppid="], capture_output=True, text=True).stdout.split("\n")
        kids = {}
        for row in rows:
            parts = row.split()
            if len(parts) == 2:
                kids.setdefault(int(parts[1]), []).append(int(parts[0]))
        i = 0
        while i < len(pids) and len(pids) < 64:
            pids += kids.get(pids[i], [])
            i += 1
    except Exception:
        pass
    return pids


def started_at(pid):
    """When the agent process started (epoch seconds), or 0 if unknown. A conversation from
    before that belongs to an earlier run, not to this terminal."""
    if not pid:
        return 0
    try:
        out = subprocess.run(["ps", "-o", "etime=", "-p", str(pid)], capture_output=True, text=True).stdout.strip()
        days, _, clock = out.rpartition("-")
        parts = [int(x) for x in clock.split(":")]
        while len(parts) < 3:
            parts.insert(0, 0)
        secs = (int(days or 0) * 24 + parts[0]) * 3600 + parts[1] * 60 + parts[2]
        return time.time() - secs - 5
    except Exception:
        return 0


STARTED = started_at(PID)


def fresh(path):
    """Written since this agent started (a conversation it can't be is older)."""
    try:
        return os.path.getmtime(path) >= STARTED
    except OSError:
        return False


def open_files(pids):
    files = []
    for p in pids:
        fd = f"/proc/{p}/fd"
        try:
            names = os.listdir(fd)
        except OSError:
            continue  # gone, or another user's
        if names:
            for f in names:
                try:
                    files.append(os.readlink(os.path.join(fd, f)))
                except OSError:
                    pass
    if not files and pids and not os.path.isdir("/proc"):
        try:
            out = subprocess.run(["lsof", "-Fn", "-p", ",".join(map(str, pids))],
                                 capture_output=True, text=True, timeout=5).stdout
            files = [l[1:] for l in out.split("\n") if l.startswith("n")]
        except Exception:
            pass
    return files


def tool_tail(text, lines=12, chars=1200):
    """The end of a tool's output: the last lines, the last characters; None when empty."""
    if not isinstance(text, str):
        return None
    text = text.replace("\r\n", "\n").rstrip()
    if not text.strip():
        return None
    out = text.split("\n")[-lines:]
    text = "\n".join(out)
    return text[-chars:] if len(text) > chars else text


BLOCKED = "Permission for this action was denied by the Claude Code auto mode classifier."
BLOCKED_REASON = re.compile(r"Reason: \[([^\]]+)\]")


def call_key(block):
    """A tool call's name and input, to spot the same call made again."""
    try:
        return (block.get("name") or "") + json.dumps(block.get("input"), sort_keys=True)
    except (TypeError, ValueError):
        return None


def blocked_event(tid, text, calls):
    """A "blocked" event when this result is Claude's auto mode blocking the call, else None."""
    if not tid or not isinstance(text, str) or not text.startswith(BLOCKED):
        return None
    key, block = calls.get(tid, (None, {}))
    inp = block.get("input") if isinstance(block.get("input"), dict) else {}
    summary = inp.get("command") or tool_summary(inp) or block.get("name") or "a tool call"
    m = BLOCKED_REASON.search(text)
    return {"t": "blocked", "id": "blocked-" + tid, "key": key or tid, "reason": m.group(1) if m else "",
            "name": block.get("name") or "", "description": str(inp.get("description") or "")[:200],
            "summary": str(summary)[:600], "retried": False}


def toolout(tid, text, failed=False):
    """The tail of a tool's output; `failed` when the tool reported an error or a non-zero exit."""
    tail = tool_tail(text)
    if not tid or not (tail or failed):
        return []
    ev = {"t": "toolout", "id": tid, "text": tail or ""}
    if failed:
        ev["failed"] = True
    return [ev]


EXIT_LINE = re.compile(r"(?mi)^(?:exit code|process exited with code)[: ]+(-?\d+)")


def exit_failed(out):
    """Codex's output: a non-zero exit code in its metadata or in an "Exit code: N" line."""
    if isinstance(out, dict):
        code = (out.get("metadata") or {}).get("exit_code") if isinstance(out.get("metadata"), dict) else None
        if isinstance(code, int) and not isinstance(code, bool):
            return code != 0
    if isinstance(out, str):
        m = EXIT_LINE.search(out[:400])
        return bool(m) and m.group(1) != "0"
    return False


def result_text(content):
    """A tool result's text: a string, or a list of {type:text,text} blocks."""
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        return "\n".join(c.get("text") or "" for c in content if isinstance(c, dict)
                         and c.get("type") in ("text", "input_text", "output_text"))
    return ""


def short(s, n=160):
    s = " ".join(str(s).split())
    return s if len(s) <= n else s[: n - 1] + "…"


LOCAL_IMAGE = re.compile(r"\]\((/[^)\s]+\.(?:png|jpe?g|gif|webp|heic))\)", re.IGNORECASE)
IMAGE_TYPES = {"png": "image/png", "jpg": "image/jpeg", "jpeg": "image/jpeg", "gif": "image/gif",
               "webp": "image/webp", "heic": "image/heic"}


def linked_images(eid, text):
    """Images a reply links to by a path on this machine (`![..](/tmp/x.png)`, `[..](/tmp/x.png)`),
    which the phone can't open: their contents, as image events after the message."""
    yield from path_images(eid, LOCAL_IMAGE.findall(text or ""))


def sent_file_images(eid, files, cwd=None):
    """Images among the files of a SendUserFile call (absolute paths, or relative to the session's folder)."""
    paths = []
    for f in files if isinstance(files, list) else []:
        if not isinstance(f, str) or "." not in f.rsplit("/", 1)[-1] \
                or f.rsplit(".", 1)[1].lower() not in IMAGE_TYPES:
            continue
        paths.append(f if f.startswith("/") else os.path.join(cwd, f) if cwd else None)
    yield from path_images(eid, [p for p in paths if p])


def image_roots():
    """Folders a linked or sent image may come from: the conversation's folder and the agents' own
    image and attachment folders, and the temp dir. Transcript text names the paths, so anything
    else (an absolute path elsewhere, '..', a symlink out) is refused."""
    import tempfile
    roots = [getattr(sys.modules.get(__name__), "CWD", None) or globals().get("CWD"),
             os.path.join(HOME, ".claude"), os.path.join(HOME, ".codex"),
             os.path.join(HOME, ".gemini", "antigravity-cli"), tempfile.gettempdir(), "/tmp"]
    return [os.path.realpath(r) for r in roots if isinstance(r, str) and r and r != "-"]


def image_allowed(path, roots=None):
    real = os.path.realpath(path)
    return any(real == r or real.startswith(r.rstrip("/") + "/") for r in (roots or image_roots()))


def image_magic(head):
    """The image's MIME type from its first bytes, or None when it isn't a PNG/JPEG/GIF/WebP/HEIC."""
    if head.startswith(b"\x89PNG\r\n\x1a\n"):
        return "image/png"
    if head.startswith(b"\xff\xd8\xff"):
        return "image/jpeg"
    if head[:6] in (b"GIF87a", b"GIF89a"):
        return "image/gif"
    if head[:4] == b"RIFF" and head[8:12] == b"WEBP":
        return "image/webp"
    if head[4:8] == b"ftyp" and head[8:12] in (b"heic", b"heix", b"mif1", b"msf1", b"heim", b"heis", b"hevc"):
        return "image/heic"
    return None


def path_images(eid, paths):
    seen = []
    roots = image_roots()
    for path in paths:
        if path in seen:
            continue
        seen.append(path)
        try:
            if not image_allowed(path, roots):
                continue
            real = os.path.realpath(path)
            if not os.path.isfile(real) or os.path.getsize(real) > MAX_IMAGE:
                continue
            with open(real, "rb") as fh:
                raw = fh.read(MAX_IMAGE + 1)
        except OSError:
            continue
        mime = image_magic(raw[:16])
        if not mime or len(raw) > MAX_IMAGE:
            continue
        data = base64.b64encode(raw).decode()
        ev = image_event(f"{eid}.file{len(seen)}", "assistant", mime, data)
        if ev:
            yield ev


def claude_long_context():
    """Whether Claude Code is set to the 1M-token context (`"model": "opus[1m]"` in its settings)."""
    try:
        return "[1m]" in str(json.load(open(os.path.join(HOME, ".claude", "settings.json"))).get("model", ""))
    except Exception:
        return False


CLAUDE_1M = claude_long_context()
# Written by the herdr chat status line for Claude Code (~/.claude/statusline-herdr.py), when a
# machine has it: the plan limits, and each session's real context window.
HERDR_CHAT = os.path.join(HOME, ".cache", "herdr-chat")


def claude_status(session_id):
    """(context window, session window, weekly window) from the status line's files, when present."""
    window = None
    try:
        window = int(json.load(open(os.path.join(HERDR_CHAT, "ctx", f"{session_id}.json"))).get("window") or 0) or None
    except Exception:
        pass
    session = weekly = None
    try:
        now = time.time()
        for w in json.load(open(os.path.join(HERDR_CHAT, "claude-limits.json"))).get("limits") or []:
            if w.get("resets") and w["resets"] < now:
                continue  # a window that has reset since: its number is stale
            entry = {"percent": w.get("used"), "resets_at": w.get("resets")}
            if w.get("minutes") == 300:
                session = entry
            elif w.get("minutes") == 10080:
                weekly = entry
    except Exception:
        pass
    return window, session, weekly


def claude_tool_images(bid, content):
    """Images a tool brought back (Read of a screenshot, a browser capture): shown inline after its
    tool row, on the agent's side, like an image it sent."""
    for j, part in enumerate(content if isinstance(content, list) else []):
        src = part.get("source") if isinstance(part, dict) and part.get("type") == "image" else None
        if isinstance(src, dict) and src.get("type") == "base64":
            ev = image_event(f"{bid}.{j}", "assistant", src.get("media_type"), src.get("data"))
            if ev:
                ev["fromTool"] = True
                yield ev

def image_event(eid, role, mime, data):
    """An image event, or None when it is too big (or not base64 text) to send."""
    if not isinstance(data, str) or not data or not isinstance(mime, str):
        return None
    if len(data) * 3 // 4 - data[-2:].count("=") > MAX_IMAGE:
        return None
    return {"t": "image", "id": eid, "role": role, "mime": mime, "data": data}


def tool_images(eid, output):
    """Codex/code-mode tool results can mix text and images. Display the images as assistant
    messages, preserving their order and the existing size limit; never fetch external URLs."""
    seen = set()
    def blocks(value):
        if isinstance(value, str):
            try:
                value = json.loads(value)
            except (ValueError, TypeError):
                return
        if isinstance(value, list):
            for item in value:
                yield from blocks(item)
        elif isinstance(value, dict):
            if value.get("type") in ("input_image", "output_image", "image", "image_url"):
                yield value
            else:
                for key in ("content", "output"):
                    if key in value:
                        yield from blocks(value[key])
                        break
    for block in blocks(output):
        url = block.get("image_url")
        if isinstance(url, dict):
            url = url.get("url")
        mime, data = None, None
        if isinstance(url, str) and url.startswith("data:image/") and ";base64," in url:
            head, _, data = url.partition(";base64,")
            mime = head[5:]
        elif block.get("type") == "image":
            source = block.get("source") or block
            if isinstance(source, dict):
                mime = source.get("media_type") or source.get("mimeType")
                data = source.get("data")
        if not isinstance(mime, str) or not mime.startswith("image/") or not isinstance(data, str):
            continue
        identity = (mime, data)
        if identity in seen:
            continue
        event = image_event(f"{eid}.toolimage{len(seen)}", "assistant", mime, data)
        if event:
            seen.add(identity)
            yield event


def plan_event(steps):
    out = []
    for text, status in steps:
        if isinstance(text, str) and text.strip():
            out.append({"text": text, "status": status if status in ("pending", "in_progress", "completed")
                        else "pending"})
    return {"t": "plan", "id": "plan", "steps": out}


CODE_CALL = re.compile(r"tools\.(\w+)\(\s*\{")
CODE_ARG = re.compile(r'(\w+)\s*:\s*"((?:\\.|[^"\\])*)"')


def code_mode_call(src):
    """Codex's code mode runs a script (`text(await tools.exec_command({cmd:"ls"}))`) through one
    "exec" tool: the first tool it calls and that call's string arguments, or None."""
    if not isinstance(src, str):
        return None
    m = CODE_CALL.search(src)
    if not m:
        return None
    args = {}
    for k, v in CODE_ARG.findall(src[m.end():m.end() + 20000]):
        if k in args:
            break
        try:
            args[k] = json.loads('"' + v + '"')
        except Exception:
            args[k] = v
    return m.group(1), args


CM_DISPATCHED = re.compile(r"\(dispatched #(\d+)\)$")
CM_ASK = re.compile(r"\bAskUserQuestion\s*\(\s*\{")


def js_literal(src, at):
    """The JavaScript object/array literal at src[at] (Code Mode scripts write
    tools.AskUserQuestion({questions: [...]})) as Python values, and where it ends. Strings in
    any quotes, bare keys, trailing commas; anything else (a variable, ${} in a template, a call)
    raises ValueError."""
    n = len(src)

    def ws(i):
        while i < n:
            if src[i].isspace():
                i += 1
            elif src.startswith("//", i):
                j = src.find("\n", i)
                i = n if j < 0 else j + 1
            elif src.startswith("/*", i):
                j = src.find("*/", i + 2)
                if j < 0:
                    raise ValueError("comment")
                i = j + 2
            else:
                break
        return i

    def string(i):
        q = src[i]
        out, i = [], i + 1
        esc = {"n": "\n", "t": "\t", "r": "\r", "b": "\b", "f": "\f", "v": "\v", "0": "\0"}
        while i < n:
            c = src[i]
            if c == q:
                return "".join(out), i + 1
            if q == "`" and c == "$" and src.startswith("${", i):
                raise ValueError("template")
            if c == "\\":
                d = src[i + 1] if i + 1 < n else ""
                if d == "u" and src.startswith("{", i + 2):
                    j = src.index("}", i + 3)
                    out.append(chr(int(src[i + 3:j], 16)))
                    i = j + 1
                    continue
                if d == "u":
                    out.append(chr(int(src[i + 2:i + 6], 16)))
                    i += 6
                    continue
                if d == "x":
                    out.append(chr(int(src[i + 2:i + 4], 16)))
                    i += 4
                    continue
                if d == "\n":
                    i += 2
                    continue
                out.append(esc.get(d, d))
                i += 2
                continue
            out.append(c)
            i += 1
        raise ValueError("string")

    def value(i):
        i = ws(i)
        if i >= n:
            raise ValueError("end")
        c = src[i]
        if c == "{":
            obj, i = {}, ws(i + 1)
            while src[i] != "}":
                if src[i] in "'\"`":
                    k, i = string(i)
                else:
                    m = re.compile(r"[A-Za-z_$][\w$]*").match(src, i)
                    if not m:
                        raise ValueError("key")
                    k, i = m.group(0), m.end()
                i = ws(i)
                if src[i] != ":":
                    raise ValueError("shorthand")
                obj[k], i = value(i + 1)
                i = ws(i)
                if src[i] == ",":
                    i = ws(i + 1)
                elif src[i] != "}":
                    raise ValueError("object")
            return obj, i + 1
        if c == "[":
            arr, i = [], ws(i + 1)
            while src[i] != "]":
                v, i = value(i)
                arr.append(v)
                i = ws(i)
                if src[i] == ",":
                    i = ws(i + 1)
                elif src[i] != "]":
                    raise ValueError("array")
            return arr, i + 1
        if c in "'\"`":
            return string(i)
        for word, v in (("true", True), ("false", False), ("null", None)):
            if src.startswith(word, i) and not re.match(r"[\w$]", src[i + len(word):i + len(word) + 1]):
                return v, i + len(word)
        m = re.compile(r"-?\d+(\.\d+)?").match(src, i)
        if m:
            return float(m.group(0)) if m.group(1) else int(m.group(0)), m.end()
        raise ValueError("value")

    try:
        return value(at)
    except IndexError:
        raise ValueError("end")


def js_uncommented(src):
    """The script with its // and /* */ comments blanked out (same length, strings kept), so a
    commented-out call isn't read as one the script makes."""
    out, i, n = list(src), 0, len(src)
    while i < n:
        c = src[i]
        if c in "'\"`":
            i += 1
            while i < n and src[i] != c:
                i += 2 if src[i] == "\\" else 1
            i += 1
        elif src.startswith("//", i):
            j = src.find("\n", i)
            j = n if j < 0 else j
            out[i:j] = " " * (j - i)
            i = j
        elif src.startswith("/*", i):
            j = src.find("*/", i + 2)
            j = n if j < 0 else j + 2
            out[i:j] = [ch if ch == "\n" else " " for ch in src[i:j]]
            i = j
        else:
            i += 1
    return "".join(out)


def code_mode_questions(code):
    """The question lists of the AskUserQuestion calls a Code Mode script makes, in order."""
    out = []
    code = js_uncommented(code or "")
    for m in CM_ASK.finditer(code):
        try:
            arg, _ = js_literal(code, m.end() - 1)
        except (ValueError, OverflowError):
            continue
        if isinstance(arg, dict) and isinstance(arg.get("questions"), list):
            out.append(arg["questions"])
    return out
CM_EVENT = re.compile(r"<event\b([^>]*)>(.*?)</event>", re.S)
CM_ATTR = re.compile(r'(\w[\w-]*)="([^"]*)"')
CM_PART = re.compile(r"<(?:log|result|error)>(.*?)</(?:log|result|error)>", re.S)
QUEUED_NOTICE = re.compile(r"\s*<[a-z][a-z0-9-]*[ >]")


def tool_summary(args):
    if isinstance(args, str):
        try:
            args = json.loads(args)
        except Exception:
            return short(args)
    if not isinstance(args, dict):
        return ""
    def first(keys):
        for key in keys:
            v = args.get(key)
            if isinstance(v, list):
                v = " ".join(map(str, v))
            if isinstance(v, str) and v.strip():
                return v
        return None
    # The agent's own description, then what actually runs: "List workspace files" / "ls -la ~/x".
    # Both go, one per line: the chat shows the first and opens to the second.
    what = first(("toolSummary", "description"))
    does = first(("command", "cmd", "CommandLine", "file_path", "path", "Path", "AbsolutePath", "DirectoryPath",
                  "pattern", "query", "url", "prompt", "code"))
    if what and does and short(does) != short(what):
        return short(what) + "\n" + short(does, 400)
    return short(what or does or "")


def contained(path, root):
    """True when path lies below root and no component from root down (path included) is a
    symlink or missing; the file itself must be a regular file."""
    import stat
    root = os.path.abspath(root)
    rel = os.path.relpath(os.path.abspath(path), root)
    if rel == "." or rel.startswith("..") or os.path.isabs(rel):
        return False
    cur = root
    parts = rel.split(os.sep)
    for i, part in enumerate(parts):
        cur = os.path.join(cur, part)
        try:
            st = os.lstat(cur)
        except OSError:
            return False
        if stat.S_ISLNK(st.st_mode):
            return False
        if i == len(parts) - 1:
            return stat.S_ISREG(st.st_mode)
        if not stat.S_ISDIR(st.st_mode):
            return False
    return False


def open_contained(path, root):
    """Opens path for reading only when it stays inside root (see contained): O_NOFOLLOW, and the
    opened file must be the one the checked path names (no swap between check and open)."""
    if not contained(path, root):
        raise OSError("outside its folder: " + path)
    # O_BINARY: without it Windows translates line ends, and the byte offsets go wrong.
    fd = os.open(path, os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_BINARY", 0))
    try:
        st, want = os.fstat(fd), os.lstat(path)
        if (st.st_dev, st.st_ino) != (want.st_dev, want.st_ino) or not contained(path, root):
            raise OSError("changed while opening: " + path)
    except BaseException:
        os.close(fd)
        raise
    return os.fdopen(fd, "rb")


class Tail:
    """Reads complete new lines from a growing file. With a root, every (re)open checks the file
    is still inside it, without symlinks (see open_contained)."""

    def __init__(self, path, root=None):
        self.path, self.offset, self.rest, self.root = path, 0, b"", root

    def open(self):
        return open_contained(self.path, self.root) if self.root else open(self.path, "rb")

    def start_backlog(self, lines):
        # Start near the end of a big file: about `lines` lines back.
        with self.open() as f:
            size = os.fstat(f.fileno()).st_size
            pos = size
            count = 0
            while pos > 0 and count <= lines:
                step = min(1 << 20, pos)
                pos -= step
                f.seek(pos)
                count += f.read(step).count(b"\n")
            self.offset = pos
        if pos > 0:
            self.rest = None  # skip the partial first line

    def lines(self):
        try:
            with self.open() as f:
                f.seek(self.offset)
                data = f.read()
        except OSError:
            return []
        self.offset += len(data)
        if self.rest is None:
            cut = data.find(b"\n")
            if cut < 0:
                return []
            data, self.rest = data[cut + 1 :], b""
        data = self.rest + data
        *done, self.rest = data.split(b"\n")
        out = []
        for raw in done:
            try:
                out.append(json.loads(raw))
            except Exception:
                pass
        return out


# MARK: Sub-agents: their own transcripts, summarised as status events (never as chat messages)

SUB_WINDOW = 6 * 3600  # only sub-agents written within this many seconds
SUB_QUIET = 60  # a sub-agent silent this long is done
SUB_READ = 64 * 1024  # a child's transcript is read from its last 64 KB
SUBS = {}

# Claude Code's background shells (a Bash call run in the background, or moved there after its
# timeout), by task id: {"id": the chat's event id, "file": its output file, "sent": last tail}.
# Sent as "subagent" events of kind "shell", so the chat shows them like its sub-agents.
BG = {}
BG_OUTPUT = re.compile(r"Output is being written to: (\S+)")
# One notice can name several tasks with one status (shells left over from a session that ended:
# "<task-id>b1</task-id> <task-id>b2</task-id> <task-id>__orphan_summary__:shell</task-id>").
TASK_NOTE = re.compile(r"((?:<task-id>[^<]+</task-id>\s*)+).*?<status>([^<]+)</status>", re.S)
TASK_ID = re.compile(r"<task-id>([^<]+)</task-id>")


def bg_event(task, **fields):
    ev = {"t": "subagent", "id": "bg-" + task, "kind": "shell"}
    ev.update(fields)
    return ev


def bg_tick(now=None):
    """Every few seconds: each running background shell's latest output; and one whose end was
    never recorded (Claude quit, or the record was lost) stops showing as running once Claude is
    gone or nothing has its output file open any more."""
    now = time.time() if now is None else now
    claude_gone = PID > 0 and not pid_alive(PID)
    for task, job in list(BG.items()):
        path = job.get("file")
        if path and now - job.get("read", 0) >= 3:
            job["read"] = now
            try:
                with open(path, "rb") as fh:
                    fh.seek(0, 2)
                    size = fh.tell()
                    fh.seek(max(0, size - 4096))
                    text = fh.read().decode("utf-8", "replace")
                tail = tool_tail(text)
                if tail and tail != job.get("sent"):
                    job["sent"] = tail
                    emit(bg_event(task, output=tail))
            except OSError:
                pass
    # One lsof for all of them, every 30 s: a shell whose output file nothing holds open is over.
    paths = [job["file"] for job in BG.values() if job.get("file")]
    open_now = None
    if not claude_gone and paths and now - STATE.get("bg_checked", 0) >= 30:
        STATE["bg_checked"] = now
        open_now = files_in_use(paths)
    for task, job in list(BG.items()):
        over = claude_gone or (open_now is not None and job.get("file") and job["file"] not in open_now
                               and os.path.realpath(job["file"]) not in open_now)
        # Codex has no output file to check. An old poll confirms neither that
        # the process is still running nor that it finished.
        if task.startswith("cx") and (claude_gone or now - job.get("heard", now) >= 90):
            BG.pop(task, None)
            emit(bg_event(task, state="unknown", summary="No recent status", ended=round(job["heard"])))
        elif over:
            BG.pop(task, None)
            emit(bg_event(task, state="done", summary="ended", ended=round(now)))


def pid_alive(pid):
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False
    except OSError:
        return True


def files_in_use(paths):
    """Which of these files some process has open (one lsof call); None when lsof can't say."""
    try:
        r = subprocess.run(["lsof", "-Fn", "--"] + paths, capture_output=True, timeout=10)
    except (OSError, subprocess.SubprocessError):
        return None
    if r.returncode not in (0, 1):
        return None
    return {line[1:] for line in r.stdout.decode("utf-8", "replace").splitlines() if line.startswith("n")}


def recent(path):
    try:
        return time.time() - os.path.getmtime(path) < SUB_WINDOW
    except OSError:
        return False


def last_line(text):
    lines = [l.strip() for l in str(text).split("\n") if l.strip()]
    return short(lines[-1]) if lines else ""


class SubTrack:
    """One sub-agent: reads its transcript incrementally and says when its state changed."""

    def __init__(self, sid, path, parent, name, kind, parse):
        self.id, self.path, self.parent, self.name, self.kind, self.parse = sid, path, parent, name, kind, parse
        self.steps, self.summary, self.force, self.last, self.born = 0, "", None, None, ""
        self.started = None  # epoch seconds, when known (Claude: its meta file was written at spawn)
        self.tail = Tail(path)
        try:
            self.tail.offset = max(0, os.path.getsize(path) - SUB_READ)
        except OSError:
            pass
        if self.tail.offset:
            self.tail.rest = None

    def event(self):
        for d in self.tail.lines():
            self.parse(d, self)
        try:
            quiet = time.time() - os.path.getmtime(self.path) > SUB_QUIET
        except OSError:
            quiet = True
        state = self.force or ("done" if quiet else "running")
        ev = {"t": "subagent", "id": self.id, "parent": self.parent, "name": self.name, "kind": self.kind,
              "state": state, "steps": self.steps, "summary": self.summary}
        if self.started:
            ev["started"] = self.started
        if ev == self.last:
            return None
        self.last = ev
        return ev


# MARK: Claude Code: ~/.claude/sessions/<pid>.json names the session; the transcript is
# ~/.claude/projects/<project>/<sessionId>.jsonl


def load_meta(path):
    """A session file's JSON, ignoring trailing junk (a full disk once left an extra "}")."""
    with open(path, encoding="utf-8") as fh:
        return json.JSONDecoder().raw_decode(fh.read().strip())[0]


class Claude:
    project = None


    def shell_end(self, task, status, at):
        if not hasattr(self, "shell_ends"):
            self.shell_ends = {}
        self.shell_ends[task] = bg_event(task, state="done" if status in ("completed", "stopped manually") else "failed",
                                         summary="" if status == "completed" else status, ended=round(at))
        return self.shell_ends[task].copy()

    def bg_ended(self, text, d):
        """Background shells a <task-notification> says have ended."""
        for ids, status in TASK_NOTE.findall(text):
            status = status.strip()
            for task in TASK_ID.findall(ids):
                task = task.strip()
                # "a…" is a sub-agent's, followed on its own; "__…" is the notice's own summary.
                if task.startswith("a") or task.startswith("__"):
                    continue
                BG.pop(task, None)
                yield self.shell_end(task, status, record_time(d) or time.time())

    def unqueue(self, text):
        """A queued message the agent took in (as a user message or a queued-command attachment):
        out of the queue. A dequeue record names no text and its own notices are often taken without
        one, so a plain pop could drop the wrong entry and leave a sent message "queued" for good."""
        q = self.__dict__.get("queue")
        if not q or not isinstance(text, str):
            return
        t = text.strip()
        hit = next((x for x in q if x.strip() == t or (t and x.strip().endswith(t)) or (x.strip() and t.endswith(x.strip()))), None)
        if hit is None:
            return
        q.remove(hit)
        yield {"t": "queued", "items": [x for x in q if not QUEUED_NOTICE.match(x)]}

    def locate(self):
        base = os.path.join(HOME, ".claude")
        meta = None
        for p in descendants(PID):
            f = os.path.join(base, "sessions", f"{p}.json")
            if fresh(f):
                meta = f
                break
        matched_pid = meta is not None
        if HINT:
            # A resumed session: its file can predate this process, so no fresh() here.
            found = glob.glob(os.path.join(base, "projects", "*", f"{HINT}.jsonl"))
            if found:
                self.project = os.path.dirname(found[0])
                if meta is None:
                    return found[0]
        if meta is None:
            same = []
            for f in glob.glob(os.path.join(base, "sessions", "*.json")):
                try:
                    if load_meta(f).get("cwd") == CWD:
                        same.append(f)
                except Exception:
                    pass
            same = [f for f in same if fresh(f)]
            if same:
                meta = max(same, key=os.path.getmtime)
        if meta is None:
            return None
        try:
            sid = load_meta(meta).get("sessionId")
        except Exception:
            return None
        found = [f for f in glob.glob(os.path.join(base, "projects", "*", f"{sid}.jsonl")) if matched_pid or fresh(f)]
        if found:
            self.project = os.path.dirname(found[0])
            return found[0]
        # /clear updates the process metadata before the new transcript exists. Follow
        # that session immediately, so the app drops the previous conversation even
        # if no message has been sent in the new one yet.
        if sid and self.project:
            return os.path.join(self.project, f"{sid}.jsonl")
        # A new session (Bergr's New Session) has its metadata at once but writes no transcript
        # until the first prompt: follow the file it will write, in the project folder Claude names
        # after the working directory (every character but letters and digits becomes "-").
        if sid and matched_pid:
            try:
                cwd = load_meta(meta).get("cwd") or CWD
            except Exception:
                cwd = CWD
            if isinstance(cwd, str) and cwd:
                self.project = os.path.join(base, "projects", re.sub(r"[^A-Za-z0-9]", "-", cwd))
                return os.path.join(self.project, f"{sid}.jsonl")
        return None

    results = None  # tool_use id -> {"error", "async"} of the parent's finished tool calls

    def parse(self, d):
        kind = d.get("type")
        # The folder Claude is working in now (each line records it; `cd` moves it), for Changes.
        if isinstance(d.get("cwd"), str) and d["cwd"] != getattr(self, "cwd", None):
            self.cwd = d["cwd"]
            yield {"t": "cwd", "path": d["cwd"]}
        # The Claude Code version this conversation runs (each line records it).
        if isinstance(d.get("version"), str) and d["version"] != CLAUDE_VERSION[0]:
            CLAUDE_VERSION[0] = d["version"]
            yield from claude_version_event()
        # Compaction: the divider becomes a tool row, and the summary that follows is its output.
        if kind == "system" and d.get("subtype") == "compact_boundary":
            m = d.get("compactMetadata") or {}
            k = lambda n: f"{round(int(n) / 1000)}k" if n else "?"
            bits = [f"{k(m.get('preTokens'))} → {k(m.get('postTokens'))} tokens"] if m.get("preTokens") else []
            if m.get("durationMs"):
                bits.append(f"{round(m['durationMs'] / 1000)}s")
            yield {"t": "tool", "id": d.get("uuid") or str(id(d)),
                   "name": "Auto Compaction ran" if m.get("trigger") == "auto" else "Compacted",
                   "summary": " · ".join(bits), "compact": True}
            return
        if d.get("isCompactSummary"):
            c = (d.get("message") or {}).get("content")
            c = c if isinstance(c, str) else result_text(c)
            if c and d.get("parentUuid"):
                yield {"t": "toolout", "id": d["parentUuid"], "text": c}
            return
        # Its input queue: messages typed while it works, from this terminal or anywhere else.
        # The whole queue goes out on each change, so a replay ends with the queue as it is now.
        if kind == "queue-operation" and not d.get("isSidechain"):
            q = self.__dict__.setdefault("queue", [])
            op, text = d.get("operation"), d.get("content")
            if op == "enqueue" and isinstance(text, str) and text.strip():
                q.append(text)
            elif op == "dequeue" and q:
                q.pop(0)
            elif op == "remove" and q:
                if isinstance(text, str) and text in q:
                    q.remove(text)
                else:
                    q.pop(0)
            elif op == "clear":
                q.clear()
            else:
                return
            # Claude Code queues its own notices too (<task-notification>, <system-reminder>…): they
            # stay in the queue so the order holds, but only what a person typed is shown.
            yield {"t": "queued", "items": [x for x in q if not QUEUED_NOTICE.match(x)]}
            return
        # A message typed while Claude was working: Claude Code records it as a queued-command
        # attachment, not a user message, once it takes it in mid-turn.
        att = d.get("attachment") if kind == "attachment" else None
        # A background shell's end taken in mid-turn (Code Mode does this) is a queued-command
        # attachment of Claude Code's own, not a user message.
        if isinstance(att, dict) and att.get("type") == "queued_command" and isinstance(att.get("prompt"), str):
            yield from self.bg_ended(att["prompt"], d)
        if isinstance(att, dict) and att.get("type") == "queued_command" and not d.get("isSidechain") \
                and att.get("commandMode", "prompt") == "prompt" \
                and (att.get("origin") or {}).get("kind", "human") == "human":
            text = att.get("prompt")
            yield from self.unqueue(text)
            hc = hc_messages((d.get("uuid") or str(id(d))) + ".0", text)
            if hc:
                yield from hc
                return
            text = user_text(text) if isinstance(text, str) else None
            if text and text.strip():
                yield {"t": "msg", "id": (d.get("uuid") or str(id(d))) + ".0", "role": "user", "text": text}
            return
        # A sub-agent's own transcript is all sidechain records: shown when following that thread.
        if kind not in ("user", "assistant") or d.get("isMeta") or (d.get("isSidechain") and SUB is None):
            return
        if kind == "user" and isinstance((d.get("message") or {}).get("content"), str):
            yield from self.unqueue(d["message"]["content"])
            yield from self.bg_ended(d["message"]["content"], d)
        if kind == "user" and isinstance((d.get("message") or {}).get("content"), list):
            tur = d.get("toolUseResult") if isinstance(d.get("toolUseResult"), dict) else {}
            if self.results is None:
                self.results = {}
            at = record_time(d) or time.time()
            if tur.get("backgroundTaskId"):
                task = str(tur["backgroundTaskId"])
                tid = next((b.get("tool_use_id") for b in d["message"]["content"]
                            if isinstance(b, dict) and b.get("type") == "tool_result"), None)
                text = next((result_text(b.get("content")) for b in d["message"]["content"]
                             if isinstance(b, dict) and b.get("type") == "tool_result"), "") or ""
                m = BG_OUTPUT.search(text)
                # Compaction can replay the launch *after* its completion notice. Keep
                # the parent/name for the row without resurrecting the finished shell.
                end = getattr(self, "shell_ends", {}).get(task)
                if not end:
                    path = tur.get("backgroundOutputPath")
                    if not isinstance(path, str) or not path.endswith("/tasks/" + task + ".output"):
                        path = None
                    BG[task] = {"file": m.group(1) if m else path}
                event = bg_event(task, parent=tid, state="running", started=round(at),
                                 name=getattr(self, "bash", {}).get(tid) or "Background command")
                if end:
                    event.update(end)
                    event.pop("started")  # replay time can be later than the end
                yield event
            if tur.get("task_id") and str(tur.get("message", "")).startswith("Successfully stopped"):
                task = str(tur["task_id"])
                BG.pop(task, None)
                yield self.shell_end(task, "stopped manually", at)
            for b in d["message"]["content"]:
                if isinstance(b, dict) and b.get("type") == "tool_result" and b.get("tool_use_id"):
                    self.results[b["tool_use_id"]] = {
                        "error": bool(b.get("is_error")) or tur.get("status") in ("failed", "error"),
                        "async": bool(tur.get("isAsync"))}
                    # The answers to a question it asked (AskUserQuestion), keyed by question text:
                    # the cards show what was picked. Declined, they close without one.
                    asked = getattr(self, "asked", {}).get(b["tool_use_id"])
                    if asked:
                        answers = tur.get("answers") if isinstance(tur.get("answers"), dict) else {}
                        for ev in asked:
                            yield dict(ev, answer=str(answers.get(ev["title"]) or "Skipped"))
        msg = d.get("message") or {}
        usage = msg.get("usage") if kind == "assistant" else None
        if isinstance(usage, dict) and msg.get("model") and msg.get("model") != "<synthetic>":
            used = sum(int(usage.get(k) or 0) for k in
                       ("input_tokens", "cache_creation_input_tokens", "cache_read_input_tokens", "output_tokens"))
            window, session, weekly = claude_status(d.get("sessionId") or "")
            yield {"t": "usage", "model": msg["model"], "effort": None, "used": used,
                   "limit": window or (1_000_000 if CLAUDE_1M or used > 200_000 else 200_000),
                   "session": session, "weekly": weekly}
        content = msg.get("content")
        uid = d.get("uuid") or str(id(d))
        if isinstance(content, str):
            content = [{"type": "text", "text": content}]
        for i, block in enumerate(content or []):
            t = block.get("type")
            bid = f"{uid}.{i}"
            if t == "text":
                text = block.get("text") or ""
                if kind == "user":
                    hc = hc_messages(bid, text)
                    if hc:
                        yield from hc
                        continue
                    shell = shell_text(text)
                    if shell and shell[0] != "shell":
                        yield {"t": "msg", "id": bid, "role": shell[0], "text": shell[1]}
                        continue
                    text = user_text(text)
                    if text is None:
                        continue
                if text.strip():
                    yield {"t": "msg", "id": bid, "role": kind, "text": text}
                    if kind == "assistant":
                        yield from linked_images(bid, text)
            elif t == "thinking" and kind == "assistant" and d.get("thinkingDisplay") == "updates":
                # Visible thinking: the terminal shows these short updates between steps as the
                # agent's own text ("· summary"), so the chat does too. Hidden thinking is empty.
                text = (block.get("thinking") or "").strip()
                if text:
                    yield {"t": "msg", "id": bid, "role": "assistant", "text": text}
            elif t == "image":
                src = block.get("source") or {}
                ev = image_event(bid, kind, src.get("media_type"), src.get("data")) \
                    if src.get("type") == "base64" else None
                if ev:
                    yield ev
            elif t == "tool_result" and block.get("tool_use_id") in getattr(self, "code_mode", {}):
                # Code Mode (CLAUDE_CODE_EXPERIMENTAL_CODE_MODE): a REPL script that outlives its
                # call answers "(dispatched #N)", and its output arrives later in a Poll's events.
                yield from self.code_mode_result(block.get("tool_use_id"), result_text(block.get("content")) or "",
                                                 bool(block.get("is_error")))
                # Images a script read (Read of a screenshot) come back in the Poll's or REPL's result.
                yield from claude_tool_images(bid, block.get("content"))
            elif t == "tool_result":
                ev = blocked_event(block.get("tool_use_id"), result_text(block.get("content")),
                                   getattr(self, "calls", {}))
                if ev:
                    if not hasattr(self, "blocked"):
                        self.blocked = {}
                    self.blocked[ev["key"]] = ev
                    yield {k: v for k, v in ev.items() if k != "key"}
                # Even a silent result finishes the foreground call. Background work
                # has its own lifetime, tracked above by task id.
                tid = block.get("tool_use_id")
                if tid:
                    yield from toolout(tid, result_text(block.get("content")), failed=bool(block.get("is_error"))) or [
                        {"t": "toolout", "id": tid, "text": ""}]
                yield from claude_tool_images(bid, block.get("content"))
            elif t == "tool_use" and block.get("name") == "AskUserQuestion" \
                    and isinstance((block.get("input") or {}).get("questions"), list):
                yield from self.ask(block.get("id") or bid, block["input"]["questions"])
            elif t == "tool_use" and block.get("name") == "TodoWrite" \
                    and isinstance((block.get("input") or {}).get("todos"), list):
                yield plan_event([(x.get("content"), x.get("status")) for x in block["input"]["todos"]
                                  if isinstance(x, dict)])
            elif t == "tool_use":
                yield from self.tool_use(block, bid)

    def ask(self, gid, questions, script=False):
        """AskUserQuestion's questions as cards: each option is picked in the terminal by its
        number, and the cards come in order (the terminal asks them one after another).

        Code Mode asks from inside a script, so the cards come from the script's code
        (`code_mode` asks under the script's id); once answered, Claude Code logs the call again
        as its own AskUserQuestion (id `repl_…`) with the answers. That one takes over the cards
        already shown for the same questions instead of adding a second set."""
        if not hasattr(self, "asked"):
            self.asked = {}
        pending = self.__dict__.setdefault("script_asked", {})
        sig = json.dumps([q.get("question") for q in questions if isinstance(q, dict)])
        if str(gid).startswith("repl_") and pending.get(sig):
            self.asked[gid] = pending[sig].pop(0)
            return
        asked = []
        for qi, q in enumerate(questions):
            if not isinstance(q, dict) or not q.get("question"):
                continue
            opts = [o for o in q.get("options") or [] if isinstance(o, dict) and o.get("label")]
            asked.append({"t": "question", "id": f"{gid}-q{qi}", "title": q["question"],
                          "options": [o["label"] for o in opts],
                          "details": [o.get("description") or "" for o in opts],
                          "header": q.get("header") if isinstance(q.get("header"), str) else "",
                          "keys": True, "multi": bool(q.get("multiSelect")),
                          "group": gid, "index": qi, "count": len(questions)})
        self.asked[gid] = asked
        if script:
            pending.setdefault(sig, []).append(asked)
        yield from asked
        return asked

    def tool_use(self, block, bid):
        key = call_key(block)
        if not hasattr(self, "calls"):
            self.calls = {}
        self.calls[block.get("id") or bid] = (key, block)
        # The same call again after a block: approved (in /permissions, or as a new rule).
        done = getattr(self, "blocked", {}).pop(key, None)
        if done:
            yield {k: v for k, v in done.items() if k != "key"} | {"retried": True}
        if block.get("name") == "Bash" and isinstance(block.get("input"), dict):
            inp = block["input"]
            if not hasattr(self, "bash"):
                self.bash = {}
            self.bash[block.get("id") or bid] = (inp.get("description") or inp.get("command") or "")[:160]
        if block.get("name") in ("REPL", "Poll"):
            if not hasattr(self, "code_mode"):
                self.code_mode = {}
            self.code_mode[block.get("id") or bid] = block["name"]
            # A Poll only waits: what it brings back goes to the scripts it reports on.
            if block["name"] == "Poll":
                return
        yield {"t": "tool", "id": block.get("id") or bid,
               "name": "Script" if block.get("name") == "REPL" else block.get("name") or "tool",
               "summary": tool_summary(block.get("input"))}
        if block.get("name") == "REPL" and isinstance(block.get("input"), dict):
            for n, questions in enumerate(code_mode_questions(block["input"].get("code"))):
                yield from self.ask(f"{block.get('id') or bid}-a{n}", questions, script=True)
        if block.get("name") == "SendUserFile" and isinstance(block.get("input"), dict):
            yield from sent_file_images(bid, block["input"].get("files"), getattr(self, "cwd", None))

    def code_mode_result(self, tid, text, is_error):
        evals = self.__dict__.setdefault("evals", {})
        if self.code_mode.get(tid) == "REPL":
            m = CM_DISPATCHED.match(text.strip())
            if m:
                evals[m.group(1)] = tid
                return
            yield from toolout(tid, text, failed=is_error)
            return
        for m in CM_EVENT.finditer(text):
            attrs, body = dict(CM_ATTR.findall(m.group(1))), m.group(2)
            target = evals.get(attrs.get("eval", ""))
            if attrs.get("kind") != "repl-eval" or not target:
                continue
            parts = [html.unescape(x.strip()) for x in CM_PART.findall(body)]
            out = "\n".join(p for p in parts if p) or html.unescape(body.strip())
            events = toolout(target, out, failed="<error>" in body)
            yield from events or [{"t": "toolout", "id": target, "text": ""}]


    def subagents(self, path):
        """Sub-agents of this conversation: <session>/subagents/agent-<id>.jsonl + .meta.json."""
        out = []
        for meta_path in glob.glob(os.path.join(path[: -len(".jsonl")], "subagents", "agent-*.meta.json")):
            tx = meta_path[: -len(".meta.json")] + ".jsonl"
            if not recent(tx):
                continue
            aid = os.path.basename(tx)[len("agent-"):-len(".jsonl")]
            tr = SUBS.get(aid)
            if tr is None:
                try:
                    with open(meta_path) as fh:
                        meta = json.load(fh)
                except Exception:
                    continue
                tr = SUBS[aid] = SubTrack(aid, tx, meta.get("toolUseId"),
                                          short(meta.get("description") or meta.get("agentType") or "Sub-agent", 80),
                                          meta.get("agentType") or "claude", self.parse_child)
                try:
                    tr.started = round(os.path.getmtime(meta_path))
                except OSError:
                    pass
            res = (self.results or {}).get(tr.parent)
            if res and res["error"]:
                tr.force = "failed"
            elif res and not res["async"]:
                tr.force = "done"
            out.append(tr)
        return out

    def parse_child(self, d, tr):
        if d.get("type") != "assistant":
            return
        content = (d.get("message") or {}).get("content")
        if isinstance(content, str):
            content = [{"type": "text", "text": content}]
        for b in content or []:
            if not isinstance(b, dict):
                continue
            if b.get("type") == "tool_use":
                tr.steps += 1
                # Its latest step ("Edit plans/watch-app.md"), until it says something itself.
                tr.summary = short(((b.get("name") or "") + " " + tool_summary(b.get("input"))).strip())
            elif b.get("type") == "text" and (b.get("text") or "").strip():
                tr.summary = last_line(b["text"])


def tag(s, name):
    """The text inside <name>…</name>, or None."""
    m = re.search(rf"<{name}>(.*?)</{name}>", s, re.S)
    # Claude Code escapes &, < and > inside these tags.
    return html.unescape(m.group(1)) if m else None


def shell_text(text):
    """A `!` shell command typed in Claude Code (recorded as <bash-input>) as the person typed it,
    and its output (<bash-stdout>/<bash-stderr>) as a code block from the agent's side; else None."""
    s = text.strip()
    if s.startswith("<bash-input>"):
        command = tag(s, "bash-input")
        return ("user", "!" + command.strip()) if command and command.strip() else None
    if s.startswith("<user_shell_command>"):
        # Codex: <command>…</command><result>Exit code: N\nDuration: … seconds\nOutput:\n…</result>
        command = (tag(s, "command") or "").strip()
        if not command:
            return None
        lines = (tag(s, "result") or "").strip("\n").split("\n")
        code, body = None, []
        for line in lines:
            if line.startswith("Exit code:") and code is None and not body:
                code = line.split(":", 1)[1].strip()
            elif (line.startswith("Duration:") or line.startswith("Wall time")) and not body:
                continue
            elif line.strip() == "Output:" and not body:
                continue
            else:
                body.append(line)
        out = "\n".join(body).strip("\n").replace("```", "`\u200b``")
        if code and code != "0":
            out = (out + "\n" if out else "") + f"(exit code {code})"
        return ("shell", ("!" + command, "```\n" + (out or "(no output)") + "\n```"))
    if s.startswith("<bash-stdout>") or s.startswith("<bash-stderr>"):
        out = "\n".join(x for x in ((tag(s, "bash-stdout") or "").rstrip(), (tag(s, "bash-stderr") or "").rstrip()) if x)
        out = out.replace("```", "`\u200b``")
        return ("assistant", "```\n" + (out or "(no output)") + "\n```")
    return None


PASTED = re.compile(r'</?pasted_content(?:\s+id="[^"]*")?>\n?')


HC_OPEN = r'<hc(?:\s+(?:from|reach)="[^"<>]*")*\s*>'
HC_ENVELOPE = re.compile(r'\A<hc((?:\s+(?:from|reach)="[^"<>]*")*)\s*>(.*)</hc>\Z', re.S)
HC_BETWEEN = re.compile(r'(?<=</hc>)\s*(?=' + HC_OPEN + ')')
HC_ATTR = re.compile(r'(from|reach)="([^"<>]*)"')
HC_NOTE = re.compile(r"\A((?:[\w.-]+/)?t\d[0-9a-z]*)(?: (\S+))? (?:is )?(blocked|exited|finished|done|stuck|waiting|failed|idle)"
                     r"(?: \(([^)]*)\))?\.?(?:\s+(.*))?\Z", re.S)
HC_TRAILER = re.compile(r"\s*(?:Read|See): hc read \S+\s*\Z")


def hc_messages(eid, text):
    """herdr-core's hc pastes agent-to-agent messages into an agent's input as
    <hc from="id name" reach="..">…</hc> envelopes, one or several after each other. Only an incoming
    user-message record made of nothing but complete envelopes counts; for anything else the list is
    empty. Claude Code wraps a paste of several lines in <pasted_content> tags: those go first.
    Each is a user msg event with the envelope's inner text and an "hc" field (older apps show it as
    plain text). kind: task (has reach), report (from, no reach), note (a status line about a child)
    or message (unsure). The sender is as claimed; reach/Read hints are never acted on."""
    if not isinstance(text, str) or "<hc" not in text:
        return []
    if "<pasted_content" in text:
        text = PASTED.sub("", text)
    s = text.strip()
    if not HC_ENVELOPE.match(s):
        return []
    events = []
    for part in HC_BETWEEN.split(s):
        m = HC_ENVELOPE.match(part.strip())
        if not m:
            return []
        body = m.group(2).strip()
        if "</hc>" in body:
            return []  # text between two envelopes: not one message from the first sender
        if not body:
            continue
        attrs = dict(HC_ATTR.findall(m.group(1)))
        who = (attrs.get("from") or "").split(None, 1)
        hc = {"kind": "message"}
        if who:
            hc.update(kind="task" if "reach" in attrs else "report", **{"from": who[0]},
                      name=who[1] if len(who) > 1 else "")
        elif "from" not in attrs:
            n = HC_NOTE.match(body)
            if n:
                rest = HC_TRAILER.sub("", " " + (n.group(5) or "")).strip()
                if rest.startswith("Last lines:"):
                    rest = rest[len("Last lines:"):].strip()
                hc.update(kind="note", **{"from": n.group(1)}, name=n.group(2) or "", state=n.group(3),
                          detail=n.group(4) or "", last=rest)
        events.append({"t": "msg", "id": eid if not events else f"{eid}-hc{len(events)}", "role": "user",
                       "text": body, "hc": hc})
    return events


def user_text(text):
    """What the person typed, or None for what the agent injected."""
    # Pasted text (a multi-line reply from Bergr is pasted): Claude Code wraps it in
    # <pasted_content> tags; the message is what's inside them, with anything typed around it.
    if "<pasted_content" in text:
        text = PASTED.sub("", text).strip("\n")
    s = text.strip()
    # A slash command; a skill's is stored as <command-message>…</command-message> first.
    if (s.startswith("<command-name>") or s.startswith("<command-message>")) and "<command-name>" in s:
        name = s.split("<command-name>", 1)[1].split("</command-name>", 1)[0]
        args = ""
        if "<command-args>" in s:
            args = s.split("<command-args>", 1)[1].split("</command-args>", 1)[0]
        return (name + " " + args).strip()
    # An hc message that isn't whole envelopes (cut short, or typed around) shows as it is: hiding it
    # made the agent seem to speak first.
    if re.match(HC_OPEN, s):
        return text
    if s.startswith("<") or s.startswith("[Request interrupted") or s.startswith("# AGENTS.md") \
            or s.startswith("Caveat:"):
        return None
    return text


# MARK: Codex: ~/.codex/sessions/YYYY/MM/DD/rollout-*.jsonl (zstd-compressed once finished)


MEM_CITE = re.compile(r"\s*<oai-mem-citation>(.*?)(?:</oai-mem-citation>|$)", re.S)


def memory_citations(text):
    """Codex's memory citations (<oai-mem-citation> blocks) become one quiet line naming what it
    remembered, instead of raw tags."""
    notes = []

    def repl(m):
        for entry in re.findall(r"note=\[(.*?)\]", m.group(1), re.S):
            entry = " ".join(entry.split())
            if entry and entry not in notes:
                notes.append(entry)
        return ""

    out = MEM_CITE.sub(repl, text).rstrip()
    if out == text.rstrip():
        return text, None
    return out, ("From memory: " + "; ".join(notes)) if notes else None


def codex_meta(path):
    try:
        with open(path, "rb") as fh:
            return json.loads(fh.readline()).get("payload") or {}
    except Exception:
        return {}


def codex_is_main(meta):
    """The user's own thread, not a sub-agent or the approval reviewer ("guardian") that Codex runs
    beside it in files of their own, in the same folder."""
    return meta.get("thread_source") in (None, "user") and not meta.get("parent_thread_id") \
        and not meta.get("forked_from_id") and "subagent" not in str(meta.get("source") or "")


def codex_child_of(meta, parent_id):
    """The thread_spawn info when this is a sub-agent thread of `parent_id` (never the guardian
    reviewer), else None."""
    src = meta.get("source")
    if meta.get("thread_source") != "subagent" or not isinstance(src, dict) or "guardian" in str(src):
        return None
    sub = src.get("subagent") if isinstance(src.get("subagent"), dict) else {}
    spawn = sub.get("thread_spawn") or {}
    return spawn if spawn.get("parent_thread_id") == parent_id else None


class Codex:
    found = None  # the rollout seen open by the process: trusted over any guess

    def locate(self):
        # The first look retries briefly: Codex has its rollout open most, not all, of the time,
        # and the fallback below can pick another session in the same folder (a wrong first
        # conversation that's replaced seconds later).
        hinted = None
        if HINT and not self.found:
            hinted = [f for f in glob.glob(os.path.join(HOME, ".codex", "sessions", "*", "*", "*", f"rollout-*{HINT}.jsonl"))]
        for attempt in range(1 if self.found or hinted else 4):
            for f in open_files(descendants(PID)):
                if "/.codex/sessions/" in f and os.path.basename(f).startswith("rollout-") and f.endswith(".jsonl") \
                        and codex_is_main(codex_meta(f)):
                    type(self).found = f
                    return f
            if attempt < 3 and not self.found:
                time.sleep(0.15)
        if self.found and os.path.exists(self.found):
            return self.found
        files = glob.glob(os.path.join(HOME, ".codex", "sessions", "*", "*", "*", "rollout-*.jsonl"))
        if HINT:
            # A resumed session: its file can predate this process, so no fresh() here.
            hinted = [f for f in files if f.endswith(f"{HINT}.jsonl")]
            if hinted:
                return max(hinted, key=os.path.getmtime)
        files.sort(key=os.path.getmtime, reverse=True)
        for f in files[:40]:
            if not fresh(f):
                break  # sorted newest first: the rest are older still
            meta = codex_meta(f)
            if meta.get("cwd") == CWD and codex_is_main(meta):
                return f
        return None

    model, effort = None, None
    spawns = ()  # [timestamp, tool event id, output text] of the parent's spawn_agent calls
    waited = ""  # output of wait_agent calls: names the agents they finished
    pending = None  # call_id -> ("spawn", entry) | ("wait", None)

    def subagents(self, path):
        """Sub-agent threads: rollouts in the same sessions tree whose parent_thread_id is this thread."""
        parent_id = codex_meta(path).get("id")
        if not parent_id:
            return []
        root = os.path.join(HOME, ".codex", "sessions")
        dirs = {os.path.dirname(path)}
        for back in (0, 86400):
            t = time.localtime(time.time() - back)
            dirs.add(os.path.join(root, "%04d" % t.tm_year, "%02d" % t.tm_mon, "%02d" % t.tm_mday))
        out = []
        for d in dirs:
            for f in glob.glob(os.path.join(d, "rollout-*.jsonl")):
                if f == path or not recent(f):
                    continue
                tr = SUBS.get(f)
                if tr is None:
                    meta = codex_meta(f)
                    spawn = codex_child_of(meta, parent_id)
                    if spawn is None:
                        SUBS[f] = False
                        continue
                    name = meta.get("agent_nickname") or spawn.get("agent_nickname") or spawn.get("agent_role")
                    tr = SUBS[f] = SubTrack(meta.get("id") or os.path.basename(f), f, None,
                                            short(name or "Sub-agent", 80), "codex", self.parse_child)
                    tr.born = str(meta.get("timestamp") or "")
                    tr.started = record_time(meta)
                    tr.started = round(tr.started) if tr.started else None
                if tr is False:
                    continue
                if tr.parent is None:
                    tr.parent = self.anchor(tr)
                if tr.id in self.waited:
                    tr.force = "done"
                out.append(tr)
        return out

    def anchor(self, tr):
        """The parent's spawn_agent call that started this thread: the one whose output names it,
        else the latest one before the thread began."""
        best = None
        for ts, tid, out in self.spawns:
            if tr.id in out:
                return tid
            if ts <= tr.born:
                best = tid
        return best

    def parse_child(self, d, tr):
        p = d.get("payload") or {}
        if d.get("type") == "event_msg" and p.get("type") == "task_complete":
            tr.force = "done"
        elif d.get("type") == "response_item":
            if p.get("type") in ("function_call", "custom_tool_call", "local_shell_call"):
                tr.steps += 1
                name, args = p.get("name") or "shell", p.get("arguments") or p.get("input") or p.get("action") or ""
                if name == "exec" and (inner := code_mode_call(args)):
                    name, args = inner
                tr.summary = short((name + " " + tool_summary(args)).strip())
            elif p.get("type") == "message" and p.get("role") == "assistant":
                text = "".join(c.get("text") or "" for c in p.get("content") or [] if isinstance(c, dict))
                if text.strip():
                    tr.summary = last_line(text)

    def parse(self, d):
        p = d.get("payload") or {}
        if d.get("type") == "response_item":
            t = p.get("type")
            if t in ("function_call", "custom_tool_call") and p.get("name") in ("spawn_agent", "wait_agent"):
                if self.pending is None:
                    self.pending, self.spawns = {}, []
                if p["name"] == "spawn_agent":
                    entry = [str(d.get("timestamp") or ""), p.get("id") or p.get("call_id") or str(id(d)), ""]
                    self.spawns.append(entry)
                    self.pending[p.get("call_id")] = entry
                else:
                    self.pending[p.get("call_id")] = None
            elif t in ("function_call_output", "custom_tool_call_output") and self.pending \
                    and p.get("call_id") in self.pending:
                out = p.get("output")
                out = out if isinstance(out, str) else json.dumps(out)
                entry = self.pending.pop(p["call_id"])
                if entry is not None:
                    entry[2] = out
                else:
                    self.waited += out
        yield from self.parse_main(d)

    def parse_main(self, d):
        p = d.get("payload") or {}
        if d.get("type") == "turn_context":
            self.model, self.effort = p.get("model") or self.model, p.get("effort") or self.effort
            return
        if d.get("type") == "event_msg" and p.get("type") == "token_count":
            info = p.get("info") or {}
            last = info.get("last_token_usage") or {}
            limits = p.get("rate_limits")
            if not isinstance(limits, dict):
                limits = {}

            def observed_at():
                stamp = d.get("timestamp")
                if isinstance(stamp, (int, float)) and not isinstance(stamp, bool):
                    return stamp if math.isfinite(stamp) else None
                if isinstance(stamp, str):
                    try:
                        parsed = datetime.datetime.fromisoformat(stamp.replace("Z", "+00:00"))
                        return parsed.timestamp() if parsed.tzinfo is not None else None
                    except (ValueError, OverflowError, OSError):
                        pass
                return None

            windows = {"session": None, "weekly": None}
            # Only the standard Codex account quota belongs in these plan meters. Other
            # metered buckets are not the user's session/weekly allowance.
            if limits.get("limit_id") in (None, "", "codex"):
                for slot, fallback in (("primary", "session"), ("secondary", "weekly")):
                    w = limits.get(slot)
                    if not isinstance(w, dict):
                        continue
                    percent = w.get("used_percent")
                    if isinstance(percent, bool) or not isinstance(percent, (int, float)) \
                            or not math.isfinite(percent) or not 0 <= percent <= 100:
                        continue
                    minutes = w.get("window_minutes")
                    if minutes is None:
                        kind = fallback  # older Codex rollouts omit the duration
                    elif isinstance(minutes, bool) or not isinstance(minutes, (int, float)):
                        continue
                    elif minutes == 10080:
                        kind = "weekly"
                    elif 0 < minutes <= 1440:
                        kind = "session"
                    else:
                        continue  # do not label an unknown/monthly quota as weekly
                    reset = w.get("resets_at")
                    if isinstance(reset, bool) or not isinstance(reset, (int, float)) or not math.isfinite(reset):
                        reset = None
                    if windows[kind] is None:
                        windows[kind] = {"percent": percent, "resets_at": reset}
            yield {"t": "usage", "model": self.model, "effort": self.effort,
                   "used": int(last.get("total_tokens") or last.get("input_tokens") or 0),
                   "limit": info.get("model_context_window"), "observed_at": observed_at(),
                   **windows}
            return
        if d.get("type") != "response_item":
            return
        p = d.get("payload") or {}
        t = p.get("type")
        pid = p.get("id") or p.get("call_id") or str(d.get("ordinal") or id(d))
        if t == "message" and p.get("role") in ("user", "assistant"):
            text = "".join(c.get("text") or "" for c in p.get("content") or []
                           if c.get("type") in ("input_text", "output_text", "text"))
            if p["role"] == "user":
                if text.strip().startswith("<send_user_message_question_reply>"):
                    try:
                        replies = json.loads(text.split(">", 1)[1].rsplit("</", 1)[0])
                    except (ValueError, IndexError):
                        replies = []
                    for i, reply in enumerate(replies if isinstance(replies, list) else []):
                        if not isinstance(reply, dict) or not isinstance(reply.get("answer"), str):
                            continue
                        original = None
                        try:
                            identity = reply.get("questionItemId")
                            identity = json.loads(identity) if isinstance(identity, str) else identity
                            original = self.__dict__.get("questions", {}).get((identity[1], identity[2]))
                        except (ValueError, TypeError, IndexError):
                            pass
                        if original:
                            yield dict(original, answer=reply["answer"])
                        yield {"t": "msg", "id": f"{pid}-answer{i}", "role": "user", "text": reply["answer"]}
                    return
                hc = hc_messages(pid, text)
                if hc:
                    yield from hc
                    return
                shell = shell_text(text)
                if shell and shell[0] == "shell":
                    yield {"t": "msg", "id": pid, "role": "user", "text": shell[1][0]}
                    yield {"t": "msg", "id": f"{pid}-out", "role": "assistant", "text": shell[1][1]}
                    return
                text = user_text(text)
                if text is None:
                    return
            note = None
            if p["role"] == "assistant":
                text, note = memory_citations(text)
            if text.strip():
                yield {"t": "msg", "id": pid, "role": p["role"], "text": text}
                if p["role"] == "assistant":
                    yield from linked_images(pid, text)
            if note:
                yield {"t": "msg", "id": f"{pid}-mem", "role": "note", "text": note}
            for i, c in enumerate(p.get("content") or []):
                url = c.get("image_url")
                if c.get("type") == "input_image" and isinstance(url, str) and url.startswith("data:") \
                        and ";base64," in url:
                    head, _, data = url.partition(";base64,")
                    ev = image_event(f"{pid}.img{i}", p["role"], head[5:], data)
                    if ev:
                        yield ev
        elif t == "function_call" and p.get("name") == "update_plan":
            try:
                plan = json.loads(p.get("arguments") or "{}").get("plan")
            except Exception:
                plan = None
            if isinstance(plan, list):
                yield plan_event([(x.get("step"), x.get("status")) for x in plan if isinstance(x, dict)])
            else:
                yield {"t": "tool", "id": pid, "name": "update_plan", "summary": ""}
        elif t in ("function_call", "custom_tool_call", "local_shell_call"):
            args = p.get("arguments") or p.get("input") or p.get("action") or ""
            if p.get("call_id"):
                self.__dict__.setdefault("calls", {})[p["call_id"]] = pid
                # What it ran, to name a command that keeps running in the background.
                self.__dict__.setdefault("call_src", {})[p["call_id"]] = \
                    ((p.get("name") or "") + " " + (args if isinstance(args, str) else json.dumps(args)))[-20000:]
            question_tool = (p.get("name") or "").rsplit(".", 1)[-1]
            if question_tool.startswith("request_user_input"):
                # Codex asking the user (A/B/C): a question card, not a tool step.
                try:
                    qs = json.loads(args).get("questions") if isinstance(args, str) else args.get("questions")
                except Exception:
                    qs = None
                for i, q in enumerate(qs or []):
                    if isinstance(q, dict) and (q.get("question") or q.get("title")):
                        opts = [o if isinstance(o, str) else (o.get("label") or o.get("title") or "")
                                for o in q.get("options") or []]
                        details = [("" if isinstance(o, str) else (o.get("description") or ""))
                                   for o in q.get("options") or []
                                   if (o if isinstance(o, str) else (o.get("label") or o.get("title")))]
                        event = {"t": "question", "id": f"{pid}-q{i}",
                                 "title": q.get("question") or q["title"], "options": [o for o in opts if o]}
                        if any(details):
                            event["details"] = details
                        if isinstance(q.get("header"), str) and q["header"]:
                            event["header"] = q["header"]
                        if question_tool.endswith("_async"):
                            event.update({"async": True, "group": pid, "index": i, "count": len(qs)})
                            self.__dict__.setdefault("questions", {})[(p.get("call_id") or pid, i)] = event
                        yield event
                if qs:
                    return
            name = p.get("name") or "shell"
            if name == "exec" and (inner := code_mode_call(args)):
                name, args = inner
            yield {"t": "tool", "id": pid, "name": name, "summary": tool_summary(args)}
        elif t in ("function_call_output", "custom_tool_call_output"):
            out = p.get("output")
            if isinstance(out, str) and out.lstrip().startswith(("{", "[")):
                try:
                    out = json.loads(out)
                except Exception:
                    pass
            failed = exit_failed(out)
            if isinstance(out, dict) and ("content" in out or "output" in out):
                out = out.get("content") if "content" in out else out.get("output")
            failed = failed or exit_failed(out)
            cid = p.get("call_id")
            yield from codex_background(self, cid, p.get("output"), d)
            tid = self.__dict__.get("calls", {}).get(cid, cid)
            if not codex_output_still_running(p.get("output")):
                events = toolout(tid, result_text(out), failed=failed)
                if not events and cid in self.__dict__.get("calls", {}):
                    events = [{"t": "toolout", "id": tid, "text": ""}]
                yield from events
            yield from tool_images(pid, out)


CX_SESSION = re.compile(r'"session_id"\s*:\s*(\d+)')
CX_EXIT = re.compile(r'"exit_code"\s*:\s*(-?\d+)')
CX_POLL = re.compile(r'write_stdin\W*\{[^}]*?session_id\W*:\W*(\d+)')
CX_CMD = re.compile(r'exec_command\W*\{\W*cmd\W*:\s*\\?"((?:[^"\\]|\\.)*)')


def codex_output_still_running(raw):
    text = raw if isinstance(raw, str) else (result_text(raw) or "")
    return any(o.get("session_id") is not None and o.get("exit_code") is None
               for o in codex_command_results(text))


def codex_command_results(text):
    results = []
    for match in CX_OUTPUT.finditer(text):
        try:
            results.append(json.loads(match.group(0)))
        except ValueError:
            continue
    if not results:
        # A brace in stdout can defeat the JSON fragment pattern.
        sid, code = CX_SESSION.search(text), CX_EXIT.search(text)
        if sid or code:
            results.append({"session_id": int(sid.group(1)) if sid else None,
                            "exit_code": int(code.group(1)) if code else None})
    return results


def codex_background(src, cid, raw, d):
    """Codex's background commands: one still running when exec_command returns hands back a
    `session_id`; Codex polls it with write_stdin({session_id}) until a poll returns an exit
    code. Sent like Claude's background shells (kind "shell"), each poll's output as its output."""
    text = raw if isinstance(raw, str) else (result_text(raw) or "")
    call = src.__dict__.get("call_src", {}).get(cid, "")
    at = round(record_time(d) or time.time())
    running = src.__dict__.setdefault("cx_running", {})
    polled = [int(n) for n in CX_POLL.findall(call)]
    objs = codex_command_results(text)
    exit_at = [i for i, o in enumerate(objs) if o.get("exit_code") is not None and o.get("session_id") is None]
    for i, obj in enumerate(objs):
        sid, code = obj.get("session_id"), obj.get("exit_code")
        tail = tool_tail(obj.get("output") or "") if isinstance(obj.get("output"), str) else ""
        if isinstance(sid, int) and code is None:
            task = f"cx{sid}"
            if sid not in running:
                cmd = CX_CMD.search(call)
                name = cmd.group(1).encode().decode("unicode_escape", "replace") if cmd else ""
                name = (name.strip().splitlines() or ["Background command"])[0][:160]
                parent = src.__dict__.get("calls", {}).get(cid, cid)
                running[sid] = (name, at, parent)
            if task not in BG:
                name, started, parent = running[sid]
                yield bg_event(task, parent=parent, state="running", started=started, name=name, summary="")
            BG[task] = {"file": None, "heard": at}
            if tail:
                yield bg_event(task, output=tail)
        elif code is not None:
            # Which poll this exit belongs to: certain only with one poll in the call, or one
            # result per poll in order. Otherwise the status becomes unknown after the last poll goes stale.
            if len(polled) == 1:
                mine = polled
            elif len(polled) == len(exit_at) and i in exit_at:
                mine = [polled[exit_at.index(i)]]
            else:
                mine = []
            for sid in mine:
                if sid in running:
                    running.pop(sid, None)
                    BG.pop(f"cx{sid}", None)
                    ev = bg_event(f"cx{sid}", state="done" if code == 0 else "failed", ended=at,
                                  summary="" if code == 0 else f"exit {code}")
                    if tail:
                        ev["output"] = tail
                    yield ev


# The JSON objects exec_command / write_stdin return, as they appear in the output text.
CX_OUTPUT = re.compile(r'\{[^{}]*"(?:session_id|exit_code)"[^{}]*\}')


# MARK: Antigravity: ~/.gemini/antigravity-cli/conversations/<id>.db (SQLite, protobuf steps)


def pb_fields(b):
    out, i = [], 0
    while i < len(b):
        key, i = pb_varint(b, i)
        field, wire = key >> 3, key & 7
        if wire == 0:
            v, i = pb_varint(b, i)
        elif wire == 1:
            v, i = b[i : i + 8], i + 8
        elif wire == 5:
            v, i = b[i : i + 4], i + 4
        elif wire == 2:
            n, i = pb_varint(b, i)
            v, i = b[i : i + n], i + n
        else:
            raise ValueError("wire type")
        out.append((field, v))
    return out


def pb_varint(b, i):
    r = s = 0
    while True:
        x = b[i]
        i += 1
        r |= (x & 0x7F) << s
        s += 7
        if x < 0x80:
            return r, i


def pb_get(b, *path):
    """Every value at a field path (repeated fields give several)."""
    vals = [b]
    for f in path:
        nxt = []
        for v in vals:
            try:
                nxt += [x for k, x in pb_fields(v) if k == f and isinstance(x, bytes)]
            except Exception:
                pass
        vals = nxt
    return vals


def pb_str(b, *path):
    vals = pb_get(b, *path)
    try:
        return vals[0].decode() if vals else ""
    except UnicodeDecodeError:
        return ""


class Antigravity:
    base = os.path.join(HOME, ".gemini", "antigravity-cli")

    def locate(self):
        try:
            last = json.load(open(os.path.join(self.base, "cache", "last_conversations.json")))
        except Exception:
            last = {}
        conv = None
        if isinstance(last, dict):
            # The folder as agy wrote it, else the same folder by another path (a symlink).
            conv = last.get(CWD)
            if conv is None:
                real = os.path.realpath(CWD)
                conv = next((v for k, v in last.items() if os.path.realpath(k) == real), None)
        # A resumed conversation (`agy --conversation <id>`): its file predates this process.
        if HINT:
            f = os.path.join(self.base, "conversations", f"{HINT}.db")
            if os.path.exists(f):
                return f
        if not hasattr(self, "first_entry"):
            self.first_entry = conv
            try:
                with open(f"/proc/{PID}/cmdline", "rb") as fh:
                    args = fh.read().split(b"\0")
            except OSError:
                # No /proc (macOS): ps prints the arguments, split on spaces (enough for flags).
                try:
                    args = subprocess.run(["ps", "-o", "args=", "-p", str(PID)], capture_output=True,
                                          timeout=2).stdout.split()
                except Exception:
                    args = []
            self.continued = b"-c" in args or b"--continue" in args
        if conv:
            f = os.path.join(self.base, "conversations", f"{conv}.db")
            # Written since the agent started; or `agy -c`, which continues the folder's entry; or
            # an entry that changed since (its /resume picker), whose file may not be written yet.
            # The -wal too: agy keeps SQLite in WAL mode, and the .db's own time lags behind it.
            if os.path.exists(f) and (fresh(f) or fresh(f + "-wal") or self.continued or conv != self.first_entry):
                return f
        # Only this folder's conversation, by its entry above: Antigravity writes none until the
        # first prompt, and meanwhile another agy elsewhere may be writing its own (CLI 1.6.1
        # updates the entry as it creates the file), so until then there is none.
        return None

    @staticmethod
    def transcript(path):
        """agy's own JSON Lines transcript of a conversation (CLI 1.6.1:
        brain/<id>/.system_generated/logs/transcript.jsonl), written as steps complete."""
        conv = os.path.basename(path)[:-3] if path.endswith(".db") else ""
        f = os.path.join(Antigravity.base, "brain", conv, ".system_generated", "logs", "transcript.jsonl")
        return f if conv and os.path.isfile(f) else None

    def json_rows(self, f, since):
        """(step_index, "json", record) from the transcript, read on from where it stopped last."""
        cache = getattr(self, "_jl", None)
        if not cache or cache[0] != f:
            cache = self._jl = [f, 0, b"", []]
        try:
            with open(f, "rb") as fh:
                fh.seek(0, 2)
                if fh.tell() < cache[1]:  # rewritten (compacted): read it again
                    cache[1:] = [0, b"", []]
                fh.seek(cache[1])
                data = fh.read()
        except OSError:
            return None
        cache[1] += len(data)
        data = cache[2] + data
        end = data.rfind(b"\n") + 1
        cache[2] = data[end:]
        for line in data[:end].splitlines():
            try:
                d = json.loads(line)
            except ValueError:
                continue
            if isinstance(d, dict) and isinstance(d.get("step_index"), int):
                cache[3].append((d["step_index"], "json", d))
        return [r for r in cache[3] if r[0] >= since]

    def rows(self, path, since):
        # The JSON Lines transcript when agy wrote one: no SQLite (whose read-only opens failed
        # now and then on a Mac), the same reader as Claude's and Codex's.
        f = self.transcript(path)
        if f:
            got = self.json_rows(f, since)
            if got is not None:
                return got
        query = "select idx, step_type, step_payload from steps where idx >= ? order by idx"
        try:
            db = sqlite3.connect(f"file:{path}?mode=ro", uri=True, timeout=2)
            try:
                return db.execute(query, (since,)).fetchall()
            finally:
                db.close()
        except sqlite3.Error:
            pass
        # Read-only failed once for about a minute on a Mac (agy CLI 1.6.1 between writes, its
        # -wal and -shm gone): a connection that may recreate them, on the existing file only
        # (mode=rw never creates one), and that can't write (query_only).
        db = sqlite3.connect(f"file:{path}?mode=rw", uri=True, timeout=2)
        try:
            db.execute("PRAGMA query_only=ON")
            return db.execute(query, (since,)).fetchall()
        finally:
            db.close()

    def shell_commands(self, offset):
        """`!` commands typed in this folder since the agent started: Antigravity keeps them only in
        its input history (history.jsonl, "type": "shell"), not in the conversation, and keeps no
        output. Returns the user messages and the offset to read on from."""
        out = []
        try:
            with open(os.path.join(self.base, "history.jsonl"), "rb") as fh:
                fh.seek(0, 2)
                if fh.tell() < offset:
                    offset = 0
                fh.seek(offset)
                data = fh.read()
        except OSError:
            return out, offset
        end = data.rfind(b"\n") + 1
        for line in data[:end].splitlines():
            try:
                d = json.loads(line)
            except ValueError:
                continue
            if d.get("type") == "shell" and os.path.realpath(d.get("workspace") or "") == os.path.realpath(CWD) and (d.get("display") or "").strip() \
                    and (d.get("timestamp") or 0) / 1000 >= STARTED:
                out.append({"t": "msg", "id": f"h{d['timestamp']}", "role": "user",
                            "text": "!" + d["display"].strip()})
        return out, offset + end

    def parse_row(self, idx, kind, payload):
        if kind == "json":
            yield from self.parse_json(idx, payload)
            return
        payload = payload or b""
        if kind == 14:
            text = pb_str(payload, 19, 2)
            hc = hc_messages(f"s{idx}", agy_request(text))
            if hc:
                yield from hc
            elif text.strip():
                yield {"t": "msg", "id": f"s{idx}", "role": "user", "text": text}
        elif kind == 15:
            text = pb_str(payload, 20, 1)
            if text.strip():
                yield {"t": "msg", "id": f"s{idx}", "role": "assistant", "text": text}
                yield from linked_images(f"s{idx}", text)
            for n, call in enumerate(pb_get(payload, 20, 7)):
                name = pb_str(call, 2) or "tool"
                yield {"t": "tool", "id": f"s{idx}.{n}", "name": name, "summary": tool_summary(pb_str(call, 3))}

    def parse_json(self, idx, d):
        """The same events from a transcript record as parse_row gives from the database."""
        kind, text = d.get("type"), d.get("content")
        if kind == "USER_INPUT":
            text = agy_request(text or "")
            hc = hc_messages(f"s{idx}", text)
            if hc:
                yield from hc
            elif text.strip():
                yield {"t": "msg", "id": f"s{idx}", "role": "user", "text": text}
        elif kind == "PLANNER_RESPONSE":
            if isinstance(text, str) and text.strip():
                yield {"t": "msg", "id": f"s{idx}", "role": "assistant", "text": text}
                yield from linked_images(f"s{idx}", text)
            for n, call in enumerate(d.get("tool_calls") or []):
                if isinstance(call, dict):
                    yield {"t": "tool", "id": f"s{idx}.{n}", "name": call.get("name") or "tool",
                           "summary": tool_summary(agy_args(call.get("args")))}


def agy_request(text):
    """What the user typed: agy wraps it as <USER_REQUEST>…</USER_REQUEST> plus metadata."""
    m = re.search(r"<USER_REQUEST>\n?(.*?)\n?</USER_REQUEST>", text, re.S)
    return m.group(1) if m else text


def agy_args(args):
    """A transcript's tool arguments are JSON-encoded strings ("\"git log\""): decoded."""
    out = {}
    for k, v in (args or {}).items():
        if isinstance(v, str):
            try:
                v = json.loads(v)
            except ValueError:
                pass
        out[k] = v
    return out


CLAUDE_BUILTINS = [
    ("/clear", "Start a new conversation"), ("/compact", "Summarize the conversation to free context"),
    ("/context", "Show what fills the context"), ("/cost", "Show this session's cost"),
    ("/model", "Switch the model"), ("/usage", "Show plan usage"), ("/resume", "Resume a conversation"),
    ("/review", "Review a pull request"), ("/init", "Write a CLAUDE.md for this project"),
    ("/memory", "Edit memory files"), ("/agents", "Manage subagents"), ("/mcp", "Manage MCP servers"),
    ("/permissions", "Manage permissions"), ("/status", "Show status"), ("/help", "Show help"),
]
CODEX_BUILTINS = [
    ("/new", "Start a new conversation"), ("/compact", "Summarize the conversation to free context"),
    ("/model", "Choose the model and effort"), ("/status", "Show session and usage"),
    ("/diff", "Show the git diff"), ("/review", "Review the current changes"), ("/init", "Write an AGENTS.md"),
    ("/mention", "Mention a file"), ("/approvals", "Choose what needs approval"), ("/quit", "Exit Codex"),
]


def skill_description(path):
    """The `description:` line of a skill's or command's front matter, shortened."""
    try:
        with open(path, encoding="utf-8", errors="replace") as fh:
            head = fh.read(4000)
    except OSError:
        return ""
    if head.startswith("---"):
        for line in head.split("\n")[1:]:
            if line.strip() == "---":
                break
            if line.startswith("description:"):
                text = line.split(":", 1)[1].strip().strip('"\'')
                return text if len(text) <= 110 else text[:109] + "…"
    return ""


def plugin_commands():
    """Claude Code plugins' skills and commands, as `/<plugin>:<name>`: only enabled plugins
    (settings.json "enabledPlugins", "<plugin>@<marketplace>": true), from the newest cached
    version of each (cache/<marketplace>/<plugin>/<version>/). A skill is any folder holding a
    SKILL.md, at any depth: plugins lay them out as skills/<name>, skills/<group>/<name> or <name>."""
    cache = os.path.join(HOME, ".claude", "plugins", "cache")
    enabled = None
    try:
        with open(os.path.join(HOME, ".claude", "settings.json")) as fh:
            plugins = json.load(fh).get("enabledPlugins")
        if isinstance(plugins, dict):
            enabled = {k for k, v in plugins.items() if v}
    except Exception:
        pass
    out = []
    for plugin_dir in sorted(glob.glob(os.path.join(cache, "*", "*"))):
        marketplace, plugin = plugin_dir.split(os.sep)[-2:]
        if enabled is not None and f"{plugin}@{marketplace}" not in enabled:
            continue
        versions = [d for d in glob.glob(os.path.join(plugin_dir, "*")) if os.path.isdir(d)]
        if not versions:
            continue
        newest = max(versions, key=os.path.getmtime)
        for f in sorted(glob.glob(os.path.join(newest, "**", "SKILL.md"), recursive=True)):
            if os.sep + "node_modules" + os.sep in f:
                continue
            out.append((f"/{plugin}:{os.path.basename(os.path.dirname(f))}", skill_description(f)))
        commands = os.path.join(newest, "commands")
        for f in sorted(glob.glob(os.path.join(commands, "**", "*.md"), recursive=True)):
            rel = os.path.relpath(f, commands)[:-3].replace(os.sep, ":")
            out.append((f"/{plugin}:{rel}", skill_description(f)))
    return out


def list_commands():
    """What can follow `/` (and `$` for Codex skills) in this agent: built-ins, then skills and
    commands installed on this machine and in the project."""
    out, seen = [], set()

    def add(name, desc):
        if name not in seen:
            seen.add(name)
            out.append({"name": name, "description": desc})

    if AGENT == "claude":
        for name, desc in CLAUDE_BUILTINS:
            add(name, desc)
        for root in (os.path.join(HOME, ".claude"), os.path.join(CWD, ".claude")):
            for f in sorted(glob.glob(os.path.join(root, "skills", "*", "SKILL.md"))):
                add("/" + os.path.basename(os.path.dirname(f)), skill_description(f))
            for f in sorted(glob.glob(os.path.join(root, "commands", "**", "*.md"), recursive=True)):
                rel = os.path.relpath(f, os.path.join(root, "commands"))[:-3].replace(os.sep, ":")
                add("/" + rel, skill_description(f))
        for name, desc in plugin_commands():
            add(name, desc)
    elif AGENT == "codex":
        for name, desc in CODEX_BUILTINS:
            add(name, desc)
        for f in sorted(glob.glob(os.path.join(HOME, ".codex", "prompts", "*.md"))):
            add("/prompts:" + os.path.basename(f)[:-3], skill_description(f))
        for root in (os.path.join(HOME, ".codex"), os.path.join(HOME, ".agents"), os.path.join(CWD, ".codex")):
            for f in sorted(glob.glob(os.path.join(root, "skills", "**", "SKILL.md"), recursive=True)):
                add("$" + os.path.basename(os.path.dirname(f)), skill_description(f))
    elif AGENT == "antigravity":
        for name, desc in AGY_BUILTINS:
            add(name, desc)
        for root in (os.path.join(HOME, ".agents"), os.path.join(CWD, ".agents"), os.path.join(CWD, ".agent")):
            for f in sorted(glob.glob(os.path.join(root, "skills", "*", "SKILL.md"))):
                add("/" + (skill_name(f) or os.path.basename(os.path.dirname(f))), skill_description(f))
    return out[:400]


def skill_name(path):
    """The `name:` line of a skill's front matter (Antigravity lists skills by it)."""
    try:
        with open(path, encoding="utf-8", errors="replace") as fh:
            head = fh.read(2000)
    except OSError:
        return ""
    if head.startswith("---"):
        for line in head.split("\n")[1:]:
            if line.strip() == "---":
                break
            if line.startswith("name:"):
                return line.split(":", 1)[1].strip().strip('"\'')
    return ""


# Antigravity CLI 1.6.1's own slash commands, as its `/` menu lists them.
AGY_BUILTINS = [
    ("/add-dir", "Add a directory to the workspace"), ("/agents", "Inspect subagents and list custom agents"),
    ("/artifact", "View and review artifacts"), ("/btw", "Ask a side question without interrupting the current task"),
    ("/changelog", "Show release notes and changes"),
    ("/compact", "Compact the conversation now"), ("/context", "Visualize current context usage"),
    ("/copy", "Copy the last response to the clipboard"), ("/credits", "Show remaining credits"),
    ("/diff", "View uncommitted changes and per-turn diffs"), ("/effort", "Set the reasoning effort"),
    ("/feedback", "Submit feedback"), ("/goal", "Run until the specified goal is completely finished"),
    ("/help", "Show available commands and keybindings"), ("/hooks", "Manage hook configurations for tool events"),
    ("/mcp", "Manage MCP servers"), ("/model", "Set a model, or run a single prompt on another model"),
    ("/open", "Open a file or view opened/edited files"), ("/permissions", "Manage tool permissions"),
    ("/plan", "Plan carefully before executing a task"), ("/plugin", "Manage plugins"),
    ("/projects", "Create and edit projects"), ("/rename", "Rename the current conversation"),
    ("/schedule", "Run an instruction on a schedule or as a timer"), ("/skills", "List available skills"),
    ("/tasks", "View background tasks"), ("/thinking", "Toggle streaming the model's full thinking"),
    ("/browser", "Invoke a browser agent for web tasks"), ("/grill-me", "Interview me to align on a plan"),
    ("/teamwork", "Invoke a team of agents for large projects"), ("/learn", "Capture reusable skills or rules"),
    ("/boost", "Invoke the Boost multi-agent orchestrator"), ("/swarm", "Run several agents in parallel on one task"),
    ("/agy-customizations", "Guide to Antigravity customizations"), ("/antigravity-guide", "Antigravity docs and help"),
]


CLAUDE_MODELS = [
    {"id": "claude-opus-5-5", "name": "Opus 5.5", "description": "For complex work and everyday tasks"},
    {"id": "claude-sonnet-5-5", "name": "Sonnet 5.5", "description": "Most efficient for simpler tasks"},
    {"id": "claude-fable-5-2", "name": "Fable 5.2", "description": "For your toughest challenges",
     "note": "Requires usage credits"},
    {"id": "claude-haiku-5-5", "name": "Haiku 5.5", "description": "Fastest for quick answers"},
]
CLAUDE_EFFORTS = ["low", "medium", "high", "xhigh", "max"]


def claude_catalog_file():
    """Claude Code's own model list, as its /model picker shows it: the newest catalog it cached
    (~/.claude/cache/model-catalog), the CLI's ("cc") before the desktop app's ("ccd")."""
    files = glob.glob(os.path.join(HOME, ".claude", "cache", "model-catalog", "*-cc.json")) \
        or glob.glob(os.path.join(HOME, ".claude", "cache", "model-catalog", "*-ccd.json"))
    return max(files, key=os.path.getmtime) if files else None


def claude_catalog():
    """The main models from Claude Code's cached catalog, with their effort levels and badges
    ("Requires usage credits"), or [] to fall back on the built-in list."""
    f = claude_catalog_file()
    try:
        with open(f) as fh:
            models = json.load(fh)["catalog"]["config"]["models"]
    except Exception:
        return []
    out = []
    for m in models:
        if not isinstance(m, dict) or not m.get("id") or m.get("section", "main") != "main":
            continue
        efforts = [e.get("id") for e in (m.get("thinking") or {}).get("effort_options") or []
                   if isinstance(e, dict) and e.get("id")]
        item = {"id": m["id"], "name": m.get("name") or m["id"], "description": m.get("description") or "",
                "efforts": efforts or CLAUDE_EFFORTS}
        badge = m.get("badge")
        if isinstance(badge, dict) and badge.get("message"):
            item["note"] = badge["message"]
        default = (m.get("runtime") or {}).get("default_effort")
        if default:
            item["default_effort"] = default
        out.append(item)
    return out


def models_source():
    """The file the model list comes from, so it's sent again when that file changes."""
    if AGENT == "claude":
        return claude_catalog_file()
    if AGENT == "codex":
        return os.path.join(HOME, ".codex", "models_cache.json")
    return None


CLAUDE_VERSION = [None, None]  # running (from the conversation), installed (newest on disk)


def version_key(v):
    return tuple(int(x) if x.isdigit() else 0 for x in re.split(r"[.\-]", v or ""))


def claude_installed():
    """The newest Claude Code installed here (the native installer keeps each under
    ~/.local/share/claude/versions/<version>), or None."""
    names = [os.path.basename(f) for f in glob.glob(os.path.join(HOME, ".local", "share", "claude", "versions", "*"))
             if re.fullmatch(r"\d+\.\d+\.\d+", os.path.basename(f))]
    return max(names, key=version_key) if names else None


RUNNING = []  # the version the agent's process runs, read once: [version or None]


def process_claude_version(pid):
    """The Claude Code version this process runs, from its executable
    (~/.local/share/claude/versions/<version>), or None. A conversation's lines say only which
    version wrote them: right after a restart into a newer one, the last line is still the old one."""
    if not pid:
        return None
    path = None
    try:
        path = os.readlink(f"/proc/{pid}/exe")
    except OSError:
        try:
            out = subprocess.run(["lsof", "-a", "-p", str(pid), "-d", "txt", "-Fn"], capture_output=True,
                                 text=True, timeout=1).stdout
            path = next((l[1:] for l in out.splitlines() if l.startswith("n") and "/versions/" in l), None)
        except Exception:
            path = None
    m = re.search(r"/versions/(\d+\.\d+\.\d+)$", path or "")
    return m.group(1) if m else None


def claude_version_event():
    """Says when a newer Claude Code is installed than this conversation runs (restarting moves it
    there), and which models in its picker need that (the catalog names each model's minimum)."""
    CLAUDE_VERSION[1] = claude_installed()
    # Read until known: None means the process couldn't be read (gone, e.g. restarted).
    if not RUNNING or not RUNNING[0]:
        RUNNING[:] = [process_claude_version(PID)]
    # The newer of the two: the process after a restart, the conversation if it moved on since.
    seen = [v for v in (RUNNING[0], CLAUDE_VERSION[0]) if v]
    running, installed = max(seen, key=version_key) if seen else None, CLAUDE_VERSION[1]
    needs = []
    if running and installed:
        try:
            with open(claude_catalog_file()) as fh:
                models = json.load(fh)["catalog"]["config"]["models"]
        except Exception:
            models = []
        for m in models:
            least = m.get("min_claude_code_version") if isinstance(m, dict) else None
            if m.get("section", "main") == "main" and least \
                    and version_key(running) < version_key(least) <= version_key(installed):
                needs.append(m.get("name") or m.get("id"))
    # A restart is seen through the process, re-read above until known; where it can't be read
    # (no /proc), the conversation's version stands in.
    newer = bool(running and installed and version_key(installed) > version_key(running))
    yield {"t": "version", "running": running, "installed": installed if newer else None, "needs": needs}


MODELS_SEEN = [None, 0, 0]
MODELS_BUSY = threading.Lock()  # file, its mtime, ticks since the last check


def refresh_models(force=False):
    """Sends the model list when its file is new or changed (the agent refreshed its catalog,
    e.g. a new model came out): when a conversation starts, else every five minutes (the loops
    tick once a second; a check only reads the file's date)."""
    MODELS_SEEN[2] += 1
    if not force and MODELS_SEEN[2] < 300:
        return
    MODELS_SEEN[2] = 0
    f = models_source()
    try:
        mtime = os.path.getmtime(f) if f else 0
    except OSError:
        mtime = 0
    if AGENT == "claude" and CLAUDE_VERSION[0] and claude_installed() != CLAUDE_VERSION[1]:
        for ev in claude_version_event():
            emit(ev)
    if force or (f, mtime) != tuple(MODELS_SEEN[:2]):
        MODELS_SEEN[0], MODELS_SEEN[1] = f, mtime
        if AGENT == "antigravity" and threading.current_thread() is threading.main_thread():
            # `agy models` asks the network (up to 20 s): off the loop that reads the
            # conversation, one at a time.
            if not MODELS_BUSY.locked():
                def run():
                    with MODELS_BUSY:
                        emit({"t": "models", "items": list_models()})
                        flush()
                threading.Thread(target=run, daemon=True).start()
            return
        emit({"t": "models", "items": list_models()})
        if AGENT == "claude" and CLAUDE_VERSION[0] and not force:
            for ev in claude_version_event():
                emit(ev)


def list_models():
    """The models (and their effort levels) the agent can switch to in a running session."""
    if AGENT == "claude":
        return claude_catalog() or [dict(m, efforts=CLAUDE_EFFORTS) for m in CLAUDE_MODELS]
    if AGENT == "antigravity":
        return antigravity_models()
    if AGENT == "codex":
        try:
            cache = json.load(open(os.path.join(HOME, ".codex", "models_cache.json")))
        except Exception:
            return []
        out = []
        for m in cache.get("models") or []:
            if m.get("visibility") != "list" or not m.get("slug"):
                continue
            # Its picker offers these directly; max and ultra sit behind "More reasoning…".
            efforts = [e.get("effort") for e in m.get("supported_reasoning_levels") or []
                       if isinstance(e, dict) and e.get("effort") in ("low", "medium", "high", "xhigh")]
            out.append({"id": m["slug"], "name": m.get("display_name") or m["slug"],
                        "description": m.get("description") or "", "efforts": efforts,
                        "default_effort": m.get("default_reasoning_level")})
        return out
    return []


def image_size(data):
    """Width and height of a base64 PNG, JPEG, GIF or WebP from its header, or None."""
    try:
        head = base64.b64decode(data[:65536] + "=" * (-len(data[:65536]) % 4), validate=False)
    except Exception:
        return None
    if head[:8] == b"\x89PNG\r\n\x1a\n" and len(head) >= 24:
        return int.from_bytes(head[16:20], "big"), int.from_bytes(head[20:24], "big")
    if head[:6] in (b"GIF87a", b"GIF89a"):
        return int.from_bytes(head[6:8], "little"), int.from_bytes(head[8:10], "little")
    if head[:4] == b"RIFF" and head[8:12] == b"WEBP" and head[12:16] == b"VP8X":
        return 1 + int.from_bytes(head[24:27], "little"), 1 + int.from_bytes(head[27:30], "little")
    if head[:2] == b"\xff\xd8":
        i = 2
        while i + 9 < len(head):
            if head[i] != 0xFF:
                i += 1
                continue
            marker, length = head[i + 1], int.from_bytes(head[i + 2:i + 4], "big")
            if 0xC0 <= marker <= 0xCF and marker not in (0xC4, 0xC8, 0xCC):
                return int.from_bytes(head[i + 7:i + 9], "big"), int.from_bytes(head[i + 5:i + 7], "big")
            i += 2 + length
    return None


def backlog(events):
    """A conversation's history as it opens: the text first, every image as a sized placeholder
    in its place, and the images themselves after (the newest first), so the chat shows at once
    and fills in. One version event, the last: the earlier ones would flash the update prompt."""
    versions = [i for i, ev in enumerate(events) if ev.get("t") == "version"]
    head, images = [], []
    for i, ev in enumerate(events):
        if ev.get("t") == "version" and i != versions[-1]:
            continue
        if ev.get("t") == "image" and ev.get("data"):
            size = image_size(ev["data"])
            placeholder = {k: v for k, v in ev.items() if k != "data"}
            if size:
                placeholder["width"], placeholder["height"] = size
            head.append(placeholder)
            images.append(ev)
            continue
        head.append(ev)
    return head, images[::-1]


def cursor_of(tail):
    """Where a complete line ends: the offset without a half-written last line."""
    return tail.offset - len(tail.rest or b"")


SHELL_MARKS = (b"backgroundTaskId", b"task-notification", b"Successfully stopped")


def marked_lines(data):
    """The lines with one of SHELL_MARKS, in order, without splitting the rest (it can be 100s of MB)."""
    starts = set()
    for mark in SHELL_MARKS:
        at = data.find(mark)
        while at >= 0:
            starts.add(data.rfind(b"\n", 0, at) + 1)
            end = data.find(b"\n", at)
            at = data.find(mark, end) if end >= 0 else -1
    out = []
    for start in sorted(starts):
        end = data.find(b"\n", start)
        out.append(data[start:] if end < 0 else data[start:end])
    return out


def usage_before(source, path, offset, shells=None):
    """Reads what precedes a resume point, so the parser knows its tool calls, and returns the last usage.
    Background shells are followed through the whole of it: the app's cached chat can hold a shell
    as running whose end came before the cursor (or, with Code Mode, whose launch record was written
    after its end), and nothing after the cursor would ever settle it. Their latest states go into
    `shells` (by event id), and the ones still running into BG, where bg_tick watches them."""
    usage = None
    try:
        start = max(0, offset - 256 * 1024)
        with open(path, "rb") as f:
            if shells is not None:
                head = f.read(start)
            else:
                head = b""
                f.seek(start)
            data = f.read(offset - start)
        lines = data.split(b"\n")
        if start:
            lines = lines[1:]
        early = marked_lines(head)
        for n, raw in enumerate(early + lines):
            try:
                d = json.loads(raw)
            except Exception:
                continue
            for ev in timed(d, source.parse(d)):
                if ev.get("t") == "usage" and n >= len(early):
                    usage = ev
                elif shells is not None and ev.get("t") == "subagent" and ev.get("kind") == "shell":
                    shells.setdefault(ev["id"], {}).update(ev)
    except Exception:
        pass
    return usage


def follow_jsonl(source):
    global CURSOR
    path, tail, tick, sub_at, opening = None, None, 0, 0, False
    sent_cursor, sent_at, said_none = None, 0, False
    while True:
        # Looking for the session costs a process scan; new sessions are rare.
        now = source.locate() if tick % 5 == 0 else path
        tick += 1
        if now and now != path:
            path, tail, said_none = now, Tail(now, getattr(source, "root", None)), False
            SUBS.clear()
            name = os.path.basename(now)
            try:
                size = os.path.getsize(now)
            except OSError:
                size = -1
            if CURSOR and CURSOR[0] == name and 0 <= CURSOR[1] <= size:
                # Same conversation as the app has: send only what follows its cursor.
                tail.offset, tail.rest = CURSOR[1], b""
                emit({"t": "resume"})
                # The app holds back what was missed until the ping after it, and shows it at once;
                # images follow the ping, as when a chat first opens.
                STATE["need_ping"] = True
                opening = True
                shells = {}
                usage = usage_before(source, now, CURSOR[1], shells)
                if usage:
                    emit(usage)
                for ev in shells.values():
                    emit(ev)
                sent_cursor, sent_at = (name, CURSOR[1]), time.time()
                INTRO[0] = True  # the app still has its commands and models
            else:
                if size >= 0:
                    tail.start_backlog(BACKLOG * 3)
                emit({"t": "reset", "agent": AGENT, "session": name})
                STATE["need_ping"] = True
                MODELS_SEEN[2] = 300  # A new conversation: look at the model list again.
                opening = True
            CURSOR = None
            # After reset/resume: the app pairs it with the conversation it now shows.
            emit({"t": "transcript", "path": now})
        if tail:
            events = [ev for d in tail.lines() for ev in timed(d, source.parse(d))]
            later = []
            if opening:
                if LAZY:
                    events = [lazify(ev) for ev in events]
                (events, later), opening = backlog(events), False
            for ev in events:
                ev.pop("fromTool", None)
                emit(ev)
            if later:
                # The chat shows on the first ping; the images fill their places after it.
                STATE["need_ping"] = False
                emit({"t": "ping"})
                flush()
                for ev in later:
                    ev.pop("fromTool", None)
                    emit(ev)
                    flush()
            here = (os.path.basename(path), cursor_of(tail))
            if here != sent_cursor and (sent_cursor is None or time.time() - sent_at >= CURSOR_EVERY
                                        or STATE["need_ping"] or later):
                sent_cursor, sent_at = here, time.time()
                emit({"t": "cursor", "session": here[0], "offset": here[1]})
            if STATE["need_ping"]:
                # The chat shows on this ping: before sub-agents, background jobs and the model
                # list below (lsof alone can take seconds), which follow it.
                STATE["need_ping"] = False
                emit({"t": "ping"})
                flush()
        if path and hasattr(source, "subagents") and time.time() - sub_at >= 2:
            sub_at = time.time()
            try:
                for tr in source.subagents(path):
                    ev = tr.event()
                    if ev:
                        emit(ev)
            except Exception:
                pass  # sub-agent status is best effort
        if not path and not said_none:
            said_none = True
            emit({"t": "none"})
        if BG:
            bg_tick()
        refresh_models()
        keepalive()
        flush()
        intro()
        time.sleep(1)


AGY_LEVELS = ("none", "low", "medium", "high", "xhigh", "max")
AGY_MODELS = []


def antigravity_models():
    """The account's models from `agy models` (CLI 1.6.1: "<id>\t<Name> (<Variant>)" lines). A
    variant that is an effort level is that model's effort; Orchestrator's variants are its
    planner ("Orchestrator (Neon)"), a planner and an executor with a fixed reasoning budget,
    so no effort. Asked once (it goes over the network); the 1.6.1 list if that fails."""
    if AGY_MODELS:
        return AGY_MODELS
    exe = None
    try:
        with open(f"/proc/{PID}/cmdline", "rb") as fh:
            exe = fh.read().split(b"\0")[0].decode() or None
    except OSError:
        pass
    if not exe or os.path.basename(exe) not in ("agy", "antigravity"):
        exe = shutil.which("agy") or os.path.join(HOME, ".local", "bin", "agy")
    order, efforts = [], {}
    try:
        out = subprocess.run([exe, "models"], capture_output=True, text=True, timeout=20).stdout
    except Exception:
        out = ""
    for line in out.splitlines():
        if "\t" not in line:
            continue
        label = line.split("\t", 1)[1].strip()
        m = re.match(r"^(.*) \(([^()]*)\)$", label)
        name, variant = (m.group(1), m.group(2)) if m else (label, "")
        if variant.lower() in AGY_LEVELS:
            if name not in efforts:
                order.append(name)
                efforts[name] = []
            efforts[name].append(variant.lower())
        elif label not in efforts:
            order.append(label)
            efforts[label] = []
    if not order:
        order = ["Gemini Neon", "Gemini Carbon", "Gemini Helium", "Gemini Hydrogen",
                 "Orchestrator (Neon)", "Orchestrator (Carbon)", "Claude Opus 5.5", "Claude Sonnet 5.5"]
        efforts = {n: ([] if n.startswith("Orchestrator") else
                       ["low", "medium", "high"] + ([] if n.startswith(("Claude", "Gemini Carbon")) else ["xhigh"]))
                   for n in order}
    AGY_MODELS[:] = [{"id": n, "name": n,
                      "description": "Planner with a fast executor" if n.startswith("Orchestrator") else "",
                      "efforts": sorted(efforts[n], key=AGY_LEVELS.index)} for n in order]
    return AGY_MODELS


def antigravity_model():
    """Antigravity's model and effort from its settings ("Gemini 4 Argon (Medium)"), which it
    updates when /model changes them; its conversation files don't say."""
    try:
        name = json.load(open(os.path.join(HOME, ".gemini", "antigravity-cli", "settings.json"))).get("model") or ""
    except Exception:
        return None
    if not name:
        return None
    effort = None
    if name.endswith(")") and " (" in name:
        base, variant = name[:-1].rsplit(" (", 1)
        # "Orchestrator (Neon)": the planner, not an effort; it has none.
        if variant.lower() in AGY_LEVELS:
            name, effort = base, variant.lower()
    try:
        mode = json.load(open(os.path.join(HOME, ".gemini", "antigravity-cli", "settings.json"))).get("agentMode")
    except Exception:
        mode = None
    return {"t": "usage", "model": name, "effort": effort, "mode": mode, "used": 0, "limit": None,
            "session": None, "weekly": None}


def antigravity_statusline():
    """Whether Antigravity's status line is on (settings.json "statusLine": {"enabled": …}, set by
    its /statusline toggle). Bergr reads the model and permission mode from that line."""
    try:
        line = json.load(open(os.path.join(HOME, ".gemini", "antigravity-cli", "settings.json"))).get("statusLine")
    except Exception:
        return True
    return not (isinstance(line, dict) and line.get("enabled") is False)


def follow_antigravity(source):
    path, since, tick, history, said_none = None, 0, 0, 0, False
    statusline = None
    # The last few steps are read again every second while they fill in: only what changed is
    # sent, as the JSONL agents do.
    sent = {}
    read_ok = False
    told = None
    while True:
        now = source.locate() if tick % 5 == 0 else path
        if tick % 5 == 0:
            on = antigravity_statusline()
            if on != statusline:
                statusline = on
                emit({"t": "statusline", "on": on})
            status = antigravity_model()
            if status and status != getattr(source, "status", None):
                source.status = status
                emit(status)
        tick += 1
        if now and now != path:
            path, since, history, said_none = now, 0, 0, False
            sent = {}
            read_ok = False
            emit({"t": "reset", "agent": AGENT, "session": os.path.basename(now)})
            told = source.transcript(now) or now
            emit({"t": "transcript", "path": told})
            STATE["need_ping"] = True
            MODELS_SEEN[2] = 300  # A new conversation: look at the model list again.
            # A reset clears what the app knows: send the model and mode again.
            source.status = antigravity_model()
            if source.status:
                emit(source.status)
        if path:
            try:
                rows = source.rows(path, since)
                read_ok = True
            except Exception:
                rows = []
            # A new conversation's transcript.jsonl appears with its first step: point at it then.
            tpath = source.transcript(path)
            if tpath and tpath != told:
                told = tpath
                emit({"t": "transcript", "path": tpath})
            seen = {}
            for idx, kind, payload in rows:
                for ev in source.parse_row(idx, kind, payload):
                    key = (ev.get("t"), ev.get("id"))
                    if key[1] is not None:
                        body = json.dumps(ev, sort_keys=True)
                        seen[key] = body
                        if sent.get(key) == body:
                            continue
                    emit(ev)
            # Only the steps read again next time are kept to compare with.
            if rows:
                sent = seen
            # Steps fill in while they run: read the last few again next time (the app upserts).
            if rows:
                since = max(since, rows[-1][0] - 2)
            shells, history = source.shell_commands(history)
            for ev in shells:
                emit(ev)
        if not path and not said_none:
            said_none = True
            emit({"t": "none"})
        refresh_models()
        # No ping (it tells the app it has the whole conversation) until it could be read once:
        # a failed read pinged an empty chat that stayed blank. Past the app's 45 s it reconnects
        # and the new helper tries again.
        if read_ok or not path:
            keepalive()
        flush()
        if read_ok or not path:
            intro()
        time.sleep(1)


INTRO = [False]


def intro():
    """The slash commands and model list: once, after the first ping, so the conversation shows
    first (listing commands walks the skill and plugin folders)."""
    if not INTRO[0]:
        INTRO[0] = True
        emit({"t": "commands", "items": list_commands()})
        refresh_models(force=True)  # Antigravity's runs in the background (see there)


def read_usage_once(source):
    """The newest usage event in the tail of the agent's transcript, or None."""
    if AGENT == "antigravity":
        return antigravity_model()
    path = source.locate()
    if not path:
        return None
    for lines in (300, 4000):
        tail = Tail(path, getattr(source, "root", None))
        try:
            tail.start_backlog(lines)
        except OSError:
            return None
        usage = None
        for d in tail.lines():
            try:
                for ev in timed(d, source.parse(d)):
                    if ev.get("t") == "usage":
                        usage = ev
            except Exception:
                continue
        if usage:
            return usage
    return None


def once():
    try:
        kinds = {"claude": Claude, "codex": Codex, "antigravity": Antigravity}
        usage = read_usage_once(kinds[AGENT]()) if AGENT in kinds else None
    except Exception:
        usage = None
    emit(usage or {"t": "none"})
    flush()


def sweep_handoffs(max_age=86400):
    """Hand Off's copies and summaries (~/.bergr/handoffs) older than a day go. Run whenever a chat
    opens, so they don't wait for another hand-off to be cleared."""
    d = os.path.expanduser("~/.bergr/handoffs")
    try:
        names = os.listdir(d)
    except OSError:
        return
    cutoff = time.time() - max_age
    for name in names:
        if not name.endswith(".md"):
            continue
        p = os.path.join(d, name)
        try:
            if os.path.isfile(p) and os.path.getmtime(p) < cutoff:
                os.remove(p)
        except OSError:
            pass


class SubSource:
    """One sub-agent's thread, followed like a conversation: the parent session is found as usual,
    and only that session's sub-agent file with this id is read (no subagents of its own)."""

    def __init__(self, source):
        self.source, self.root = source, None

    def locate(self):
        """The thread's file, only when no component below its folder is a symlink; `root` is that
        folder, so every read reopens it with the same check (see Tail)."""
        if not SUB:
            return None
        parent = self.source.locate()
        if not parent:
            return None
        if AGENT == "claude":
            root = parent[: -len(".jsonl")]
            path = os.path.join(root, "subagents", f"agent-{SUB}.jsonl")
        else:
            root = os.path.join(HOME, ".codex", "sessions")
            path = next((tr.path for tr in self.source.subagents(parent) if tr.id == SUB), None)
        if path and contained(path, root):
            self.root = root
            return path
        return None

    def parse(self, d):
        return self.source.parse(d)


def main():
    sweep_handoffs()
    if ONCE:
        once()
        return
    threading.Thread(target=serve_requests, daemon=True).start()
    try:
        if SUB is not None and AGENT in ("claude", "codex"):
            follow_jsonl(SubSource(Claude() if AGENT == "claude" else Codex()))
        elif AGENT == "claude":
            follow_jsonl(Claude())
        elif AGENT == "codex":
            follow_jsonl(Codex())
        elif AGENT == "antigravity":
            follow_antigravity(Antigravity())
        else:
            emit({"t": "error", "text": f"unknown agent {AGENT}"})
    except (BrokenPipeError, KeyboardInterrupt):
        pass


if __name__ == "__main__":
    main()
