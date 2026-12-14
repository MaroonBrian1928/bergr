#!/usr/bin/env python3 -I
"""Bergr "Wrapped": deterministic year-in-review stats from the local history of the terminal agents
(Claude Code, Codex, Antigravity). Prints one JSON object. Read-only, stdlib only, no network.

  python3 -I wrapped.py [YEAR] [--samples]
"""
import collections, datetime, glob, json, os, re, socket, sqlite3, subprocess, sys

HOME = os.path.expanduser("~")
EXCLUDE = "/.bergr-wrapped"
MARKER = "[bergr-wrapped]"
SAMPLE_CAP, SAMPLE_LEN = 20, 120


def jlines(fh):
    for line in fh:
        try:
            d = json.loads(line)
        except Exception:
            continue
        if isinstance(d, dict):
            yield d


def excluded(*paths):
    return any(p and (EXCLUDE in p or "--bergr-wrapped" in p) for p in paths if isinstance(p, str))


def iso_local(s):
    """ISO-8601 string (usually ...Z) -> naive local datetime, or None."""
    try:
        dt = datetime.datetime.fromisoformat(str(s).replace("Z", "+00:00"))
        if dt.tzinfo is None:
            return dt
        return dt.astimezone().replace(tzinfo=None)
    except Exception:
        return None


def epoch_local(sec):
    try:
        return datetime.datetime.fromtimestamp(float(sec))
    except Exception:
        return None


def to_int(v):
    return v if isinstance(v, int) and not isinstance(v, bool) else 0


def user_text(text):
    """Agent-injected user turns -> None (same rules as agent-feed.py)."""
    s = text.strip()
    if s.startswith("<") or s.startswith("[Request interrupted") or s.startswith("# AGENTS.md") \
            or s.startswith("Caveat:"):
        return None
    return text


# MARK: protobuf (Antigravity)

def pb_varint(b, i):
    r = s = 0
    while True:
        x = b[i]
        i += 1
        r |= (x & 0x7F) << s
        s += 7
        if x < 0x80:
            return r, i


def pb_fields(b):
    out, i = [], 0
    while i < len(b):
        key, i = pb_varint(b, i)
        field, wire = key >> 3, key & 7
        if wire == 0:
            v, i = pb_varint(b, i)
        elif wire == 1:
            v, i = b[i:i + 8], i + 8
        elif wire == 5:
            v, i = b[i:i + 4], i + 4
        elif wire == 2:
            n, i = pb_varint(b, i)
            v, i = b[i:i + n], i + n
        else:
            raise ValueError("wire type")
        out.append((field, v))
    return out


def pb_get(b, *path):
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


def pb_int(b, *path):
    """First varint at the path (last element is the varint field)."""
    for v in pb_get(b, *path[:-1]):
        try:
            for k, x in pb_fields(v):
                if k == path[-1] and isinstance(x, int):
                    return x
        except Exception:
            pass
    return 0


_roots = {}


def repo_root(folder):
    """The git repository a folder is in (its top), else the folder itself."""
    if folder in _roots:
        return _roots[folder]
    d, root = folder, folder
    for _ in range(12):
        if os.path.exists(os.path.join(d, ".git")):
            root = d
            break
        up = os.path.dirname(d)
        if up == d:
            break
        d = up
    _roots[folder] = root
    return root


def known_repos():
    """Repository folders under home, two levels down, by lower-case name (for prompts that name one)."""
    found = {}
    for pat in ("*/.git", "*/*/.git", "*/*/*/.git"):
        for g in glob.glob(os.path.join(HOME, pat)):
            top_dir = os.path.dirname(g)
            name = os.path.basename(top_dir).lower()
            if len(name) >= 4 and "/." not in top_dir[len(HOME):] and name not in found:
                found[name] = top_dir
    return found


_SKIP_PROGRAMS = {"cd", "export", "source", ".", "env", "sudo", "time", "timeout", "set", "true", "echo", "sleep",
                  "for", "if", "while", "do", "then", "done", "fi", "else", "until", "case", "[", "test"}


# `git commit`, `git -C dir commit`, `git -c k=v commit`: commit as git's subcommand (not `git diff
# -- src/commit.py`), at the start of a command or after `&&`, `;`, `|`.
GIT_COMMIT = re.compile(r"(?:^|[;&|(]\s*|\n\s*)git(?:\s+(?:-[Cc]\s+\S+|--?[\w-]+(?:=\S+)?))*\s+commit\b")


def first_program(cmd):
    """The first real program of a shell command ("cd x && git status" -> git)."""
    for part in re.split(r"&&|\|\||;|\|", cmd):
        words = [w for w in part.strip().split() if "=" not in w.split("/")[0] or w.startswith("/")]
        while words and words[0] in _SKIP_PROGRAMS:
            # these take an argument that isn't a program
            words = [] if words[0] in ("cd", "source", ".", "export", "set", "for", "case", "[", "test") else words[1:]
        if words:
            prog = os.path.basename(words[0].strip("'\"("))
            if re.fullmatch(r"[A-Za-z0-9_.+-]{1,30}", prog):
                return prog
    return None


PLEASE = re.compile(r"\b(please|plz|pls)\b", re.I)
THANKS = re.compile(r"\b(thanks|thank you|thx|ty)\b", re.I)
SWEAR = re.compile(r"\b(fuck\w*|shit\w*|damn\w*|wtf|bullshit|crap)\b", re.I)
AFFIRM = {"yes", "y", "yep", "yeah", "ok", "okay", "do it", "go", "go ahead", "sure", "yes please", "continue"}


# MARK: collection

# Stock phrases the agents lean on, counted in their own replies ("slop"). Case-insensitive.
SLOP = {
    "footgun": r"\bfoot-?guns?\b",
    "belt and suspenders": r"\bbelt[- ]and[- ]suspenders\b",
    "it's not X, it's Y": r"\b(?:(?:it|this|that)(?:'s| is)\s+not|(?:isn't|aren't|wasn't))\s+(?:just\s+|only\s+|about\s+)?[^.;:?!\n]{1,50}?[,;\u2014\u2013]\s*(?:it(?:'s| is)|they're|it was|that's|but)\b",
    "you're absolutely right": r"\byou'?re absolutely right\b",
    "load-bearing": r"\bload[- ]bearing\b",
    "smoking gun": r"\bsmoking gun\b",
    "the real culprit": r"\bthe (?:real |actual )?culprit\b",
    "root cause": r"\broot cause\b",
    "robust": r"\brobust(?:ly|ness)?\b",
    "seamless": r"\bseamless(?:ly)?\b",
    "delve": r"\bdelv(?:e|es|ing)\b",
    "blast radius": r"\bblast radius\b",
    "surgical": r"\bsurgical(?:ly)?\b",
    "sharp edges": r"\bsharp edges?\b",
    "good catch": r"\bgood catch\b",
    "honestly": r"\b(?:honest(?:ly)?|to be honest)\b",
    "perfect!": r"\bperfect!",
    "if you want, I can": r"\bif you(?:'d)? (?:want|like),? I can\b",
    "short answer": r"\bshort answer\b",
    "em dash": "\u2014",
}
SLOP_RE = {k: re.compile(v, re.I) for k, v in SLOP.items()}


class Stats:
    def __init__(self, year, samples):
        self.year, self.want_samples = year, samples
        self.prompts = []  # (datetime, agent, project, session, text, images)
        self.src = {k: {"count": 0, "first": None, "last": None}
                    for k in ("claude_history", "claude_transcripts", "codex", "agy")}
        self.tokens = collections.defaultdict(lambda: {"input": 0, "output": 0, "cache_read": 0, "cache_write": 0})
        self.tools = collections.Counter()
        self.subagents = 0
        # session id -> Counter of folders it worked in (cwd lines, edited files' repos)
        self.session_dirs = collections.defaultdict(collections.Counter)
        self.programs = collections.Counter()   # first program of each shell command
        self.edited = collections.Counter()     # files edited or written
        self.lines_written = 0
        self.commits = 0
        self.interrupts = 0
        self.busy_secs = 0.0
        self.slop = collections.defaultdict(collections.Counter)  # agent -> phrase -> count
        self.replies = collections.Counter()                      # agent -> replies read
        self.undo = {}  # tool call id -> (lines, commits) it added, taken back if the call failed
        self.file_days = collections.defaultdict(set)             # file -> days it was edited
        self.day_edits = collections.Counter()                    # (file, day) -> edits that day
        self.edit_days = {}                                       # tool call id -> [(file, day)]
        self.most_calls = None    # the turn that set off the most tool calls
        self.longest_turn = None  # the longest wait for one answer

    def turn_done(self, agent, start, last, calls):
        """One prompt's turn, from the prompt to the agent's last message."""
        if start is None or start.year != self.year:
            return
        day = start.strftime("%Y-%m-%d")
        if calls and (self.most_calls is None or calls > self.most_calls["calls"]):
            self.most_calls = {"calls": calls, "date": day, "agent": agent}
        if last is not None and last > start:
            minutes = (last - start).total_seconds() / 60
            # Past 4 hours it was waiting on a person (an approval, a question), not working.
            if minutes <= 240 and (self.longest_turn is None or minutes > self.longest_turn["minutes"]):
                self.longest_turn = {"minutes": round(minutes, 1), "date": day, "agent": agent}

    def failed(self, call_id):
        """A tool call that failed: what it added doesn't count."""
        lines, commits = self.undo.pop(call_id, (0, 0))
        self.lines_written -= lines
        self.commits -= commits
        for path, day in self.edit_days.pop(call_id, ()):
            self.edited[path] -= 1
            if self.edited[path] <= 0:
                del self.edited[path]
            self.day_edits[(path, day)] -= 1
            if self.day_edits[(path, day)] <= 0:
                self.file_days[path].discard(day)

    def edit_day(self, path, dt, call_id):
        """One edit of a file on a day, taken back if its call fails."""
        self.edited[path] += 1
        if dt is None:
            return
        day = dt.strftime("%Y-%m-%d")
        self.file_days[path].add(day)
        self.day_edits[(path, day)] += 1
        if call_id is not None:
            self.edit_days.setdefault(call_id, []).append((path, day))

    def patch_text(self, text, dt, call_id):
        """Codex edits files with patches (`*** Begin Patch`), often inside a script's string."""
        if not isinstance(text, str) or "*** Begin Patch" not in text or dt is None or dt.year != self.year:
            return
        body = text.replace("\\n", "\n")
        lines = 0
        for block in re.findall(r"\*\*\* Begin Patch(.*?)\*\*\* End Patch", body, re.S):
            lines += sum(1 for l in block.split("\n") if l.startswith("+") and not l.startswith("+++"))
            for path in re.findall(r"\*\*\* (?:Add|Update) File: ([^\s\"'`]+)", block):
                self.edit_day(path, dt, (call_id, "patch"))
        self.lines_written += lines
        # Kept apart from the same script's commits: one failing doesn't take back the other.
        key = (call_id, "patch")
        prev = self.undo.get(key, (0, 0))
        self.undo[key] = (prev[0] + lines, prev[1])

    def codex_tools(self, name, text):
        """Codex's tool calls in the tool totals. A script ("exec") runs the real tools inside it
        (`tools.exec_command({cmd: "..."})`): those count, each command's program too."""
        if not isinstance(name, str):
            return
        name = name.rsplit(".", 1)[-1]  # "functions.exec", "collaboration.spawn_agent"
        inner = re.findall(r"\btools\.(\w+)\s*\(", text) if name == "exec" and isinstance(text, str) else []
        for tool in inner or [name]:
            self.tools[tool] += 1
            if tool == "spawn_agent":
                self.subagents += 1
        cmds = []
        if isinstance(text, str):
            if name == "exec":
                found = re.findall(r"""(?:\bcmd|["']cmd["'])\s*:\s*("(?:[^"\\]|\\.)*"|'(?:[^'\\]|\\.)*'|`[^`]*`)""", text)
                for c in found:
                    try:
                        cmds.append(json.loads(c) if c[0] == '"' else c[1:-1])
                    except ValueError:
                        cmds.append(c[1:-1])
            elif name in ("exec_command", "shell", "local_shell"):
                try:
                    args = json.loads(text)
                except ValueError:
                    args = {}
                c = args.get("cmd") or args.get("command") if isinstance(args, dict) else None
                cmds = [" ".join(c) if isinstance(c, list) else c] if c else []
        for c in cmds:
            prog = first_program(c) if isinstance(c, str) else None
            if prog:
                self.programs[prog] += 1
        return [c for c in cmds if isinstance(c, str)]

    def commit_text(self, cmds, call_id):
        """Commits among a call's shell commands (never text in a patch or a file)."""
        n = sum(len(GIT_COMMIT.findall(c.strip())) for c in cmds)
        if n:
            self.commits += n
            key = (call_id, "commit")
            prev = self.undo.get(key, (0, 0))
            self.undo[key] = (prev[0], prev[1] + n)

    def slop_text(self, agent, text):
        if not isinstance(text, str) or not text.strip():
            return
        self.replies[agent] += 1
        for k, rx in SLOP_RE.items():
            n = len(rx.findall(text))
            if n:
                self.slop[agent][k] += n

    def mark(self, source, dt, n=1):
        s = self.src[source]
        s["count"] += n
        day = dt.strftime("%Y-%m-%d")
        if s["first"] is None or day < s["first"]:
            s["first"] = day
        if s["last"] is None or day > s["last"]:
            s["last"] = day

    def add(self, source, dt, agent, project, session, text, images=0):
        # MARKER: Wrapped's own theme prompts (agy keeps them even when run from .bergr-wrapped).
        if dt is None or dt.year != self.year or excluded(project) or MARKER in (text or ""):
            return
        self.prompts.append((dt, agent, project or "", session or "", text, images))
        self.mark(source, dt)

    # Claude history
    def claude_history(self):
        try:
            fh = open(os.path.join(HOME, ".claude", "history.jsonl"), encoding="utf-8", errors="replace")
        except OSError:
            return
        with fh:
            for d in jlines(fh):
                ts = d.get("timestamp")
                if not isinstance(ts, (int, float)) or isinstance(ts, bool):
                    continue
                text = d.get("display")
                text = text if isinstance(text, str) else ""
                pc = d.get("pastedContents")
                images = sum(1 for v in pc.values() if isinstance(v, dict) and v.get("type") == "image") \
                    if isinstance(pc, dict) else 0
                self.add("claude_history", epoch_local(ts / 1000), "claude", d.get("project"),
                         "c:" + str(d.get("sessionId") or ""), text, images)

    # Claude transcripts: tokens, tools, subagents
    def claude_transcripts(self):
        base = os.path.join(HOME, ".claude", "projects")
        start = datetime.datetime(self.year, 1, 1).timestamp()
        seen = {}
        for path in sorted(glob.glob(os.path.join(base, "**", "*.jsonl"), recursive=True)):
            try:
                if os.path.getmtime(path) < start:
                    continue
                fh = open(path, encoding="utf-8", errors="replace")
            except OSError:
                continue
            hit = False
            last_at = None
            # Turns only in the main conversation (a subagent's "prompts" come from the agent).
            main = "/subagents/" not in path and not os.path.basename(path).startswith("agent-")
            turn = [None, None, 0]  # prompt time, last reply time, tool calls
            with fh:
                for d in jlines(fh):
                    sid = d.get("sessionId")
                    cwd = d.get("cwd")
                    if isinstance(sid, str) and isinstance(cwd, str) and cwd:
                        self.session_dirs["c:" + sid][repo_root(cwd)] += 1
                    if d.get("type") == "user":
                        c = (d.get("message") or {}).get("content")
                        blocks = c if isinstance(c, list) else []
                        for b in blocks:
                            if isinstance(b, dict) and b.get("type") == "tool_result" and b.get("is_error") is True:
                                self.failed(b.get("tool_use_id"))
                        said = [b.get("text") for b in blocks if isinstance(b, dict) and b.get("type") == "text"] \
                            if blocks else [c] if isinstance(c, str) else []
                        typed = main and not d.get("isMeta") and not d.get("isSidechain") \
                            and not any(isinstance(b, dict) and b.get("type") == "tool_result" for b in blocks) \
                            and any(isinstance(t, str) and t.strip() and user_text(t) is not None for t in said)
                        if typed:
                            self.turn_done("claude", *turn)
                            turn = [iso_local(d.get("timestamp")), None, 0]
                        texts = [c] if isinstance(c, str) else [b.get("text") for b in c if isinstance(b, dict)] \
                            if isinstance(c, list) else []
                        if any(isinstance(t, str) and t.startswith("[Request interrupted by user") for t in texts):
                            at = iso_local(d.get("timestamp"))
                            if at is not None and at.year == self.year:
                                self.interrupts += 1
                    if d.get("type") != "assistant":
                        continue
                    dt = iso_local(d.get("timestamp"))
                    if dt is None or dt.year != self.year or excluded(d.get("cwd"), path):
                        continue
                    m = d.get("message")
                    if not isinstance(m, dict):
                        continue
                    hit = True
                    self.mark_transcript(dt)
                    turn[1] = dt
                    # Time the agent was busy: gaps between its own messages under 5 minutes.
                    if last_at is not None and 0 < (dt - last_at).total_seconds() < 300:
                        self.busy_secs += (dt - last_at).total_seconds()
                    last_at = dt
                    u = m.get("usage")
                    model = m.get("model")
                    mid = m.get("id") or d.get("requestId")
                    if isinstance(u, dict) and isinstance(model, str) and model and not model.startswith("<"):
                        rec = {"input": to_int(u.get("input_tokens")), "output": to_int(u.get("output_tokens")),
                               "cache_read": to_int(u.get("cache_read_input_tokens")),
                               "cache_write": to_int(u.get("cache_creation_input_tokens"))}
                        key = mid or id(d)
                        old = seen.get(key)
                        if old is None:
                            seen[key] = (model, rec)
                        else:  # streamed duplicates: keep the largest counts
                            for k in rec:
                                old[1][k] = max(old[1][k], rec[k])
                    content = m.get("content")
                    if isinstance(content, list):
                        for bi, b in enumerate(content):
                            if isinstance(b, dict) and b.get("type") == "text":
                                key = ("text", mid, bi, len(b.get("text") or ""))
                                if key not in seen:
                                    seen[key] = 1
                                    self.slop_text("claude", b.get("text"))
                            if isinstance(b, dict) and b.get("type") == "tool_use" and isinstance(b.get("name"), str):
                                bid = b.get("id")
                                if bid is not None:
                                    if ("tool", bid) in seen:
                                        continue
                                    seen[("tool", bid)] = 1
                                self.tools[b["name"]] += 1
                                turn[2] += 1
                                if b["name"] in ("Task", "Agent"):
                                    self.subagents += 1
                                self.tool_detail(b["name"], b.get("input"), "c:" + str(d.get("sessionId") or ""), bid, dt)
            self.turn_done("claude", *turn)
            if hit:
                self.src["claude_transcripts"]["count"] += 1
        for model, rec in (v for k, v in seen.items() if not (isinstance(k, tuple))):
            t = self.tokens[model]
            for k in rec:
                t[k] += rec[k]

    def tool_detail(self, name, inp, sid, call_id=None, dt=None):
        if not isinstance(inp, dict):
            return
        commits = lines = 0
        if name in ("Bash", "shell", "exec_command") and isinstance(inp.get("command"), str):
            cmd = inp["command"]
            prog = first_program(cmd)
            if prog:
                self.programs[prog] += 1
            if GIT_COMMIT.search(cmd.strip()):
                commits = 1
        path = inp.get("file_path")
        if name in ("Edit", "Write", "MultiEdit") and isinstance(path, str) and path:
            self.edit_day(path, dt, call_id)
            self.session_dirs[sid][repo_root(os.path.dirname(path))] += 3
            new = inp.get("content") if name == "Write" else inp.get("new_string")
            if isinstance(new, str):
                lines += new.count("\n") + 1
            for e in inp.get("edits") or [] if name == "MultiEdit" else []:
                if isinstance(e, dict) and isinstance(e.get("new_string"), str):
                    lines += e["new_string"].count("\n") + 1
        self.lines_written += lines
        self.commits += commits
        if call_id is not None and (lines or commits):
            self.undo[call_id] = (lines, commits)

    def mark_transcript(self, dt):
        s = self.src["claude_transcripts"]
        day = dt.strftime("%Y-%m-%d")
        if s["first"] is None or day < s["first"]:
            s["first"] = day
        if s["last"] is None or day > s["last"]:
            s["last"] = day

    # Codex
    def read_rollout(self, path):
        try:
            if path.endswith(".zst"):
                try:
                    from compression import zstd  # Python 3.14+
                    with open(path, "rb") as fh:
                        data = zstd.decompress(fh.read())
                except ImportError:
                    data = subprocess.run(["zstd", "-dc", path], stdout=subprocess.PIPE,
                                          stderr=subprocess.DEVNULL, timeout=30).stdout
            else:
                with open(path, "rb") as fh:
                    data = fh.read()
        except Exception:
            return []
        return data.decode("utf-8", "replace").splitlines()

    def codex(self):
        files = glob.glob(os.path.join(HOME, ".codex", "sessions", "**", "rollout-*.jsonl*"), recursive=True)
        for path in sorted(files):
            if not (path.endswith(".jsonl") or path.endswith(".jsonl.zst")):
                continue
            rows = []
            for line in self.read_rollout(path):
                try:
                    d = json.loads(line)
                except Exception:
                    continue
                if isinstance(d, dict):
                    rows.append(d)
            if not rows:
                continue
            meta = rows[0].get("payload") if rows[0].get("type") == "session_meta" else {}
            meta = meta if isinstance(meta, dict) else {}
            if meta.get("thread_source") not in (None, "user") or meta.get("parent_thread_id") \
                    or meta.get("forked_from_id") or "subagent" in str(meta.get("source") or ""):
                continue
            cwd = meta.get("cwd") or ""
            if excluded(cwd):
                continue
            sid = "x:" + str(meta.get("id") or path)
            model, counted = "codex", False
            prev = {}  # the session's running token totals, to count each step's growth
            turn = None  # [start, calls]
            for d in rows:
                p = d.get("payload")
                if not isinstance(p, dict):
                    continue
                dt = iso_local(d.get("timestamp"))
                kind = p.get("type")
                if d.get("type") == "event_msg" and kind == "task_started":
                    turn = [dt, 0]
                elif d.get("type") == "event_msg" and kind == "task_complete" and turn:
                    try:
                        ms = float(p.get("duration_ms"))
                    except (TypeError, ValueError):
                        ms = 0
                    end = turn[0] + datetime.timedelta(milliseconds=ms) if turn[0] and ms > 0 else None
                    self.turn_done("codex", turn[0], end, turn[1])
                    turn = None
                elif d.get("type") == "response_item" and kind in ("custom_tool_call", "function_call"):
                    text = p.get("input") if kind == "custom_tool_call" else p.get("arguments")
                    call_id = p.get("call_id")
                    if turn is not None:
                        # One script ("exec") can run many tools (`tools.exec_command(...)`).
                        short = str(p.get("name") or "").rsplit(".", 1)[-1]
                        inner = text.count("tools.") if isinstance(text, str) and short == "exec" else 0
                        turn[1] += max(1, inner)
                    if dt is not None and dt.year == self.year:
                        cmds = self.codex_tools(p.get("name"), text) or []
                        self.patch_text(text, dt, call_id)
                        self.commit_text(cmds, call_id)
                elif d.get("type") == "response_item" and kind in ("custom_tool_call_output", "function_call_output"):
                    out = p.get("output")
                    out = out if isinstance(out, str) else json.dumps(out)
                    cid = p.get("call_id")
                    if (cid, "patch") in self.undo and re.search(r"patch rejected|Failed to apply|apply_patch[^\n]{0,40}(?:error|failed)", out, re.I):
                        self.failed((cid, "patch"))
                    if (cid, "commit") in self.undo and re.search(r"nothing to commit|fatal:|error: (?:pathspec|gpg|commit)", out):
                        self.failed((cid, "commit"))
                if d.get("type") == "turn_context" and isinstance(p.get("model"), str):
                    model = p["model"]
                elif d.get("type") == "event_msg" and p.get("type") == "token_count":
                    info = p.get("info")
                    tot = info.get("total_token_usage") if isinstance(info, dict) else None
                    if isinstance(tot, dict):
                        # Totals only grow; what grew now goes to this model and this moment's year.
                        grew = {k: max(0, to_int(tot.get(k)) - prev.get(k, 0)) for k in
                                ("input_tokens", "cached_input_tokens", "cache_write_input_tokens", "output_tokens")}
                        prev = {k: max(prev.get(k, 0), to_int(tot.get(k))) for k in grew}
                        if dt is not None and dt.year == self.year:
                            t = self.tokens[model]
                            t["input"] += max(0, grew["input_tokens"] - grew["cached_input_tokens"])
                            t["cache_read"] += grew["cached_input_tokens"]
                            t["cache_write"] += grew["cache_write_input_tokens"]
                            t["output"] += grew["output_tokens"]
                elif d.get("type") == "response_item" and p.get("type") == "message" and p.get("role") == "assistant" \
                        and dt is not None and dt.year == self.year:
                    c = p.get("content")
                    if isinstance(c, list):
                        self.slop_text("codex", "".join(x.get("text") or "" for x in c if isinstance(x, dict)))
                elif d.get("type") == "response_item" and p.get("type") == "message" and p.get("role") == "user":
                    c = p.get("content")
                    text = "".join(x.get("text") or "" for x in c if isinstance(x, dict)
                                   and x.get("type") in ("input_text", "text")) if isinstance(c, list) else ""
                    text = user_text(text) if text.strip() else None
                    if text is not None:
                        before = len(self.prompts)
                        self.add("codex", dt, "codex", cwd, sid, text)
                        counted = counted or len(self.prompts) > before

    # Antigravity
    def agy(self):
        base = os.path.join(HOME, ".gemini", "antigravity-cli")
        dbs = glob.glob(os.path.join(base, "conversations", "*.db"))
        if not dbs:
            return
        proj = {}
        try:
            with open(os.path.join(base, "history.jsonl"), encoding="utf-8", errors="replace") as fh:
                for d in jlines(fh):
                    if d.get("type") != "shell" and d.get("conversationId") and d.get("workspace"):
                        proj[d["conversationId"]] = d["workspace"]
        except OSError:
            pass
        try:
            with open(os.path.join(base, "cache", "last_conversations.json")) as fh:
                for cwd, conv in (json.load(fh) or {}).items():
                    proj.setdefault(conv, cwd)
        except Exception:
            pass
        for path in sorted(dbs):
            conv = os.path.basename(path)[:-3]
            try:
                db = sqlite3.connect("file:%s?mode=ro" % path, uri=True, timeout=2)
                try:
                    rows = db.execute("select idx, metadata, step_payload from steps "
                                      "where step_type = 14 order by idx").fetchall()
                finally:
                    db.close()
            except Exception:
                continue
            for idx, meta, payload in rows:
                try:
                    secs = pb_int(meta or b"", 1, 1)
                    text = pb_str(payload or b"", 19, 2)
                except Exception:
                    continue
                if secs and text.strip():
                    self.add("agy", epoch_local(secs), "agy", proj.get(conv, ""), "a:" + conv, text)


def resolve_projects(P, session_dirs):
    """Where each prompt's work really happened. Agents are often started in the home folder, so
    the launch folder says little: use the repository the session worked in (its transcript), else
    the repository its prompts name most, else the launch folder unless it's home (then none)."""
    repos = known_repos()
    named = re.compile(r"\b(" + "|".join(re.escape(n) for n in sorted(repos, key=len, reverse=True)) + r")\b", re.I) \
        if repos else None
    mentions = collections.defaultdict(collections.Counter)
    if named:
        for _dt, _a, _p, sid, text, _i in P:
            for m in named.findall(text or ""):
                mentions[sid][repos[m.lower()]] += 1
    home = HOME.rstrip("/")
    out = []
    for dt, agent, project, sid, text, imgs in P:
        real = project
        # Launched at home or in a folder of projects (not a repository): look further.
        loose = not project or project.rstrip("/") == home or \
            not os.path.exists(os.path.join(repo_root(project), ".git"))
        if loose:
            dirs = {d: n for d, n in session_dirs.get(sid, {}).items() if d.rstrip("/") != home}
            if dirs and not sid.endswith(":"):
                real = max(dirs.items(), key=lambda kv: kv[1])[0]
            elif mentions.get(sid) and not sid.endswith(":"):
                real = mentions[sid].most_common(1)[0][0]
            elif named and named.search(text or ""):
                real = repos[named.search(text).group(1).lower()]
            else:
                # Home, or a folder of repositories (~/Git): not a project. Any other folder is.
                holder = not project or project.rstrip("/") == home or bool(glob.glob(os.path.join(project, "*", ".git")))
                real = "" if holder else project
        out.append((dt, agent, real, sid, text, imgs))
    return out


def clean_quote(t):
    """One line, without the image placeholders Claude Code puts in pasted screenshots."""
    return " ".join(re.sub(r"<image>\s*</image>|\[Image #\d+\]", " ", t or "").split())


def quotable(t):
    """A prompt the user typed, not a paste: no heading or tag first, not a wall of text."""
    t = (t or "").strip()
    return bool(t) and len(t) <= 400 and not t.startswith(("/", "!", "#", "<", "```", "{", "[")) \
        and "\n\n" not in t


def quotes(P, by_day):
    """A few real prompts to quote: the busiest days' (up to 6 each, spread over the day), the
    one sent latest into the night, the last one of the year."""
    def q(dt, text):
        return {"date": dt.strftime("%Y-%m-%d"), "time": dt.strftime("%H:%M"), "text": clean_quote(text)[:160]}
    real = [(dt, t) for dt, _a, _p, _s, t, _i in P if quotable(t)]
    days = {}
    for d, _n in sorted(by_day.items(), key=lambda kv: -kv[1])[:3]:
        items = [x for x in real if x[0].strftime("%Y-%m-%d") == d]
        if len(items) > 6:
            items = [items[i * len(items) // 6] for i in range(6)]
        days[d] = [q(*x) for x in items]
    night = [x for x in real if x[0].hour < 5]
    late = max(night, key=lambda x: x[0].hour * 60 + x[0].minute) if night else None
    return {"days": days, "late": q(*late) if late else None, "last": q(*real[-1]) if real else None}


def fun_stats(P, st):
    please = thanks = swears = questions = chars = 0
    affirm = collections.Counter()
    repeats = collections.Counter()
    shortest_yes = 0
    for _dt, _a, _p, _s, text, _i in P:
        t = (text or "").strip()
        if not t or t.startswith(("/", "!")):
            continue
        chars += len(t)
        please += len(PLEASE.findall(t))
        thanks += len(THANKS.findall(t))
        swears += len(SWEAR.findall(t))
        questions += t.endswith("?")
        low = t.lower().rstrip(".! ")
        if low in AFFIRM:
            affirm[low] += 1
        if 3 <= len(t) <= 80 and not low.startswith(("[image", "[pasted")) and low not in ("exit", "quit"):
            repeats[low] += 1
    rep = [(k, n) for k, n in repeats.most_common(8) if n >= 3 and k not in AFFIRM][:3]
    words = sum(1 for _ in re.finditer(r"\S+", " ".join((p[4] or "") for p in P)))
    top_file = st.edited.most_common(1)
    return {
        "chars": chars, "words": words, "please": please, "thanks": thanks, "swears": swears,
        "questions": questions, "affirmations": sum(affirm.values()),
        "top_affirmation": affirm.most_common(1)[0][0] if affirm else None,
        "repeated": [{"text": k[:80], "count": n} for k, n in rep],
        "programs": top(st.programs, 10), "files_edited": len(st.edited),
        "top_file": {"path": top_file[0][0], "edits": top_file[0][1]} if top_file else None,
        "lines_written": st.lines_written, "commits": st.commits, "interrupts": st.interrupts,
        "agent_hours": round(st.busy_secs / 3600, 1),
    }


def pct(n, d):
    return round(100.0 * n / d, 1) if d else 0.0


def top(counter, n=20):
    return dict(sorted(counter.items(), key=lambda kv: (-kv[1], kv[0]))[:n])


def build(year, want_samples):
    st = Stats(year, want_samples)
    for step in (st.claude_history, st.claude_transcripts, st.codex, st.agy):
        try:
            step()
        except Exception:
            pass
    P = sorted(st.prompts, key=lambda p: p[0])
    P = resolve_projects(P, st.session_dirs)
    by_agent = {"claude": 0, "codex": 0, "agy": 0}
    by_month = {"%02d" % m: 0 for m in range(1, 13)}
    by_weekday, by_hour = [0] * 7, [0] * 24
    by_day = collections.Counter()
    by_agent_month = collections.defaultdict(lambda: [0] * 12)
    proj_days = collections.defaultdict(set)
    in_projects = 0
    slash = collections.Counter()
    longest, images = 0, 0
    projects, sessions = {}, {}
    for dt, agent, project, sid, text, imgs in P:
        by_agent[agent] += 1
        by_agent_month[agent][dt.month - 1] += 1
        by_month["%02d" % dt.month] += 1
        by_weekday[dt.weekday()] += 1
        by_hour[dt.hour] += 1
        by_day[dt.strftime("%Y-%m-%d")] += 1
        s = text.strip()
        if s.startswith("/") and len(s) > 1:
            slash[s.split()[0]] += 1
        longest = max(longest, len(text))
        images += imgs
        day = dt.strftime("%Y-%m-%d")
        if project:
            in_projects += 1
            proj_days[project].add(day)
            pr = projects.setdefault(project, {"path": project, "prompts": 0, "sess": set(), "first": day, "last": day,
                                               "months": [0] * 12})
            pr["prompts"] += 1
            pr["months"][dt.month - 1] += 1
            if not sid.endswith(":"):  # old history lines have no session id
                pr["sess"].add(sid)
            pr["first"], pr["last"] = min(pr["first"], day), max(pr["last"], day)
        if sid.endswith(":"):
            continue
        se = sessions.setdefault(sid, {"project": project, "n": 0, "a": dt, "b": dt})
        se["n"] += 1
        se["b"] = max(se["b"], dt)
    total = len(P)
    busiest = None
    if by_day:
        d, c = max(by_day.items(), key=lambda kv: (kv[1], -int(kv[0].replace("-", ""))))
        busiest = {"date": d, "count": c}
    streak, run = None, None
    for d in sorted(by_day):
        dd = datetime.date.fromisoformat(d)
        if run and (dd - run[1]).days == 1:
            run = (run[0], dd, run[2] + 1)
        else:
            run = (dd, dd, 1)
        if streak is None or run[2] > streak["days"]:
            streak = {"days": run[2], "start": run[0].isoformat(), "end": run[1].isoformat()}
    # The project picked back up after the longest break (worked on at least twice before it).
    comeback = None
    for project, days in proj_days.items():
        ds = sorted(datetime.date.fromisoformat(x) for x in days)
        for k in range(2, len(ds)):
            gap = (ds[k] - ds[k - 1]).days
            if gap >= 21 and (comeback is None or gap > comeback["days"]):
                comeback = {"project": project, "days": gap, "back": ds[k].isoformat()}
    return_file = None
    if st.file_days:
        path, days = max(st.file_days.items(), key=lambda kv: (len(kv[1]), kv[0]))
        return_file = {"path": path, "days": len(days)}
    first = None
    if P:
        for dt, _a, _p, _s, text, _i in P:
            t = text.strip()
            if quotable(t):
                first = {"date": dt.strftime("%Y-%m-%d"), "time": dt.strftime("%H:%M"), "text": clean_quote(t)[:200]}
                break
    night = sum(by_hour[0:6])
    weekend = by_weekday[5] + by_weekday[6]
    plist = sorted(projects.values(), key=lambda p: (-p["prompts"], p["path"]))[:20]
    plist = [{"path": p["path"], "prompts": p["prompts"], "sessions": len(p["sess"]),
              "first": p["first"], "last": p["last"], "months": p["months"]} for p in plist]
    longest_s = None
    if sessions:
        k = max(sessions.values(), key=lambda s: (s["n"], (s["b"] - s["a"]).total_seconds()))
        longest_s = {"project": k["project"], "prompts": k["n"],
                     "minutes": int((k["b"] - k["a"]).total_seconds() // 60)}
    samples = {}
    if want_samples:
        per = collections.defaultdict(list)
        for dt, _a, project, _s, text, _i in P:
            t = text.strip()
            if project and t and not t.startswith("/"):
                per[project].append(t[:SAMPLE_LEN])
        for project, items in per.items():
            if len(items) > SAMPLE_CAP:
                items = [items[i * len(items) // SAMPLE_CAP] for i in range(SAMPLE_CAP)]
            samples[project] = items
    return {
        "version": 1, "year": year, "host": socket.gethostname(),
        "generated": datetime.datetime.now().replace(microsecond=0).isoformat(),
        "sources": st.src,
        "prompts": {"total": total, "by_agent": by_agent, "by_month": by_month, "by_weekday": by_weekday,
                    "by_hour": by_hour, "by_day": dict(sorted(by_day.items())), "busiest_day": busiest,
                    "longest_streak": streak, "night_owl_pct": pct(night, total),
                    "weekend_pct": pct(weekend, total), "first": first, "longest_chars": longest,
                    "images": images, "in_projects": in_projects,
                    "by_agent_month": {a: m for a, m in sorted(by_agent_month.items())}},
        "projects": plist,
        "slash_commands": top(slash),
        "sessions": {"total": len(sessions), "longest": longest_s},
        "tokens": {"by_model": {m: dict(v) for m, v in sorted(st.tokens.items())}},
        "tools": dict(st.tools),  # all of them: the app sums the total
        "subagents": st.subagents,
        "fun": fun_stats(P, st),
        "slop": {a: dict(c.most_common()) for a, c in st.slop.items()},
        "replies": dict(st.replies),
        "quotes": quotes(P, by_day),
        "turns": {"most_calls": st.most_calls, "longest": st.longest_turn},
        "comeback": comeback,
        "return_file": return_file,
        "samples": samples,
    }


def main(argv):
    year, samples = datetime.date.today().year, False
    for a in argv:
        if a == "--samples":
            samples = True
        elif re.fullmatch(r"\d{4}", a):
            year = int(a)
    print(json.dumps(build(year, samples), ensure_ascii=False))


if __name__ == "__main__":
    main(sys.argv[1:])
