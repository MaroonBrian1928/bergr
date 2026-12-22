#!/usr/bin/env python3
"""bergr-notify: push an alert to Bergr when a herdr agent needs the user.

Runs next to herdr-core as a long-lived user service. It follows `hc events --json` (one JSON
object per line, each with the full current "terminals" list) and sends a push when a terminal's
status changes to blocked, error or done and the user has not looked at it yet (turn > herdr.seen).

Config: ~/.config/bergr/push.json (on Windows also %LOCALAPPDATA%\\bergr\\push.json), re-read when its mtime changes. Modes: "apns" (curl to APNs,
ES256 JWT signed with the openssl CLI;
separate sandbox and production keys under apns.sandbox / apns.production) and "ntfy" (POST to a topic).

Usage: bergr-notify.py [--test | --version]   (--test sends one test alert to every device and exits)
"""
import atexit
import base64
import datetime
import glob
import hashlib
import hmac
import json
import os
import re
import shutil
import socket
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request

# Bumped when the script changes; the app compares it with the installed copy to offer updates.
VERSION = 35
CONFIG_PATH = os.path.expanduser("~/.config/bergr/push.json")
# Windows: child processes (hc, curl, git) get no console window; the helper runs under pythonw.exe,
# where each console child would otherwise flash a window.
NO_WINDOW = {"creationflags": 0x08000000} if os.name == "nt" else {}


def windows_setup(environ=None, stderr=None):
    """On Windows: puts herdr-core's folder on PATH (the Scheduled Task may start with a PATH that
    lacks it) and, under pythonw.exe (no stderr), logs to %LOCALAPPDATA%\\bergr\\bergr-notify.log.
    Returns the log file it opened, or None."""
    environ = os.environ if environ is None else environ
    local = environ.get("LOCALAPPDATA")
    if os.name != "nt" or not local:
        return None
    herdr = os.path.join(local, "Programs", "herdr-core")
    parts = environ.get("PATH", "").split(os.pathsep)
    if os.path.isdir(herdr) and herdr.lower() not in (p.lower() for p in parts):
        environ["PATH"] = os.pathsep.join([herdr] + [p for p in parts if p])
    if (stderr if stderr is not None else sys.stderr) is not None:
        return None
    try:
        d = os.path.join(local, "bergr")
        os.makedirs(d, exist_ok=True)
        path = os.path.join(d, "bergr-notify.log")
        if os.path.exists(path) and os.path.getsize(path) > 1 << 20:
            os.replace(path, path + ".1")
        sys.stderr = open(path, "a", encoding="utf-8", buffering=1)
        return sys.stderr
    except OSError:
        return None


def default_config_path():
    """~/.config/bergr/push.json, where the app writes it; on Windows, %LOCALAPPDATA%\\bergr\\push.json
    when that exists and the first doesn't."""
    local = os.environ.get("LOCALAPPDATA")
    if os.name == "nt" and local:
        alt = os.path.join(local, "bergr", "push.json")
        if not os.path.exists(CONFIG_PATH) and os.path.exists(alt):
            return alt
    return CONFIG_PATH


ALERT_STATES = ("blocked", "error", "done")
# Passive for a finished agent, ordinary alerts when someone has to act.
URGENCY = {"blocked": "active", "error": "active", "done": "passive"}
KINDS = ("permission", "question", "auth")
APP_NAMES = {"claude-code": "Claude", "codex": "Codex", "antigravity": "Antigravity"}
BODY_MAX = 180

# Commands that are hard to undo. Keep in step with Shared/DangerousCommand.swift (same patterns).
DANGEROUS_RULES = [
    ("recursive force delete (rm -rf)",
     r"\brm\b(?=[^;&|\n]*\s(?:-[a-z]*r|--recursive))(?=[^;&|\n]*\s(?:-[a-z]*f|--force))"),
    ("force push (git push --force)",
     r"\bgit\s+push\b[^;&|\n]*\s(?:--force(?:-with-lease)?\b|-[a-z]*f[a-z]*\b|\+[^\s+])"),
    ("hard reset (git reset --hard)", r"\bgit\s+reset\b[^;&|\n]*--hard\b"),
    ("git clean -f deletes untracked files", r"\bgit\s+clean\b[^;&|\n]*\s(?:-[a-z]*f|--force\b)"),
    ("discards uncommitted changes (git checkout .)", r"\bgit\s+checkout\b[^;&|\n]*\s(?:--\s+)?\.(?=[\s;&|)]|$)"),
    ("discards uncommitted changes (git restore)",
     r"\bgit\s+restore\b(?:(?![^;&|\n]*\s--staged\b)|(?=[^;&|\n]*\s--worktree\b))"),
    ("deletes a branch (git branch -D)", r"\bgit\s+branch\b[^;&|\n]*(?-i:\s-[a-zA-Z]*D)"),
    ("deletes files (find -delete)", r"\bfind\b[^;&|\n]*\s(?:-delete\b|-exec(?:dir)?\s+rm\b)"),
    ("runs as root (sudo)", r"\bsudo\s"),
    ("formats a disk (mkfs)", r"\bmkfs(?:\.\w+)?\b"),
    ("raw disk write (dd if=)", r"\bdd\s+(?:\S+\s+)*?if="),
    ("raw disk write (dd of=/dev/)", r"\bdd\b[^;&|\n]*\bof=/dev/(?!null\b|stdout\b|stderr\b)"),
    ("drops or empties a database (DROP / TRUNCATE)", r"\bdrop\s+(?:table|database)\b|\btruncate\b"),
    ("deletes database rows (DELETE FROM)", r"\bdelete\s+from\b"),
    ("opens permissions to everyone (chmod -R 777)",
     r"\bchmod\b(?=[^;&|\n]*\s(?:-[a-z]*r|--recursive))[^;&|\n]*\b777\b"),
    ("changes owners recursively (chown -R)", r"\bchown\b[^;&|\n]*\s(?:-[a-z]*r[a-z]*|--recursive)\b"),
    ("writes straight to a disk (> /dev/sd)", r">\s*/dev/(?:sd|nvme|disk|hd|mmcblk)"),
    ("destructive migration (reset / rollback / drop)",
     r"\bmigrate\b[^;&|\n]*\b(?:reset|rollback|drop)\b"),
    ("destroys infrastructure (terraform destroy)", r"\b(?:terraform|tofu)\b[^;&|\n]*\s-?destroy\b"),
    ("deletes cluster resources (kubectl delete)", r"\bkubectl\b[^;&|\n]*\sdelete\b"),
    ("deletes containers or data (docker prune / rm -f)",
     r"\bdocker\s+(?:system\s+prune|volume\s+(?:rm|prune)\b|(?:container\s+)?rm\b[^;&|\n]*\s(?:-[a-z]*f[a-z]*|--force)\b)"),
    ("runs a script from the internet (curl | sh)",
     r"\b(?:curl|wget)\b[^;&\n]*\|\s*(?:sudo\s+)?(?:sh|bash|zsh|python[0-9.]*)\b|\b(?:sh|bash|zsh)\s+<\(\s*(?:curl|wget)\b"),
    ("shuts down the machine (shutdown / reboot)",
     r"(?:^|[;&|(\n:]|\bsudo|\bsystemctl|\bdoas)\s*(?:shutdown|reboot|halt|poweroff)\b"),
]
_DANGEROUS = [(reason, re.compile(pattern, re.I)) for reason, pattern in DANGEROUS_RULES]


# Notification settings a phone registers (device["prefs"], v13 on): kinds, muted agents, quiet
# hours in the phone's time zone. Missing or malformed prefs allow everything, as before.
PREF_KIND = {"blocked": "needs_you", "error": "error", "done": "finished"}


def _local_minute(quiet_tz, tz_offset, now):
    """Minutes after midnight on the phone: its zone name when this Python knows it (follows
    daylight saving), else the offset it registered with."""
    if quiet_tz:
        try:
            import zoneinfo
            t = datetime.datetime.fromtimestamp(now, zoneinfo.ZoneInfo(quiet_tz))
            return t.hour * 60 + t.minute
        except Exception:
            pass
    offset = tz_offset if isinstance(tz_offset, (int, float)) and not isinstance(tz_offset, bool) else 0
    t = datetime.datetime.fromtimestamp(now + offset * 60, datetime.timezone.utc)
    return t.hour * 60 + t.minute


def _in_quiet(prefs, now=None):
    """Whether the phone's quiet hours are on and cover `now`."""
    quiet = prefs.get("quiet") if isinstance(prefs, dict) else None
    if not isinstance(quiet, dict):
        return False
    start, end = quiet.get("start"), quiet.get("end")
    ints = all(isinstance(v, int) and not isinstance(v, bool) for v in (start, end))
    if not ints or start == end:
        return False
    minute = _local_minute(prefs.get("tz"), prefs.get("tz_offset"), time.time() if now is None else now)
    return (start <= minute < end) if start < end else (minute >= start or minute < end)


def _kind_on(prefs, state):
    kinds = prefs.get("kinds") if isinstance(prefs, dict) else None
    return not (isinstance(kinds, dict) and kinds.get(PREF_KIND[state], True) is False)


def prefs_verdict(prefs, state, address, now=None):
    """"send", "drop" (switch off or muted) or "quiet" (dropped only because of quiet hours, so
    it is worth a catch-up summary)."""
    if not isinstance(prefs, dict) or state not in PREF_KIND:
        return "send"
    if not _kind_on(prefs, state):
        return "drop"
    muted = prefs.get("muted")
    if isinstance(muted, list) and address in muted:
        return "drop"
    if state != "blocked" and _in_quiet(prefs, now):
        return "quiet"
    return "send"


def prefs_allow(prefs, state, address, now=None):
    """Whether a phone with these prefs wants an alert in `state` for `address`. Kind switch off,
    agent muted, or quiet hours (only blocked gets through) drop it. A state outside ALERT_STATES
    (a test alert) always passes."""
    return prefs_verdict(prefs, state, address, now) == "send"


def dangerous_reason(text):
    """Why `text` (a permission prompt's command) is dangerous, or None."""
    for reason, regex in _DANGEROUS:
        if regex.search(text or ""):
            return reason
    return None


# "Always allow" rules (v15): a phone registers device["rules"], each {machine, cwd, agent, command,
# prefix}. Mirrors bergr/Approvals/ApprovalRule.swift; both follow bergrTests/approval-rule-cases.json.
METACHARACTERS = set(";&|$`><\n\r")
_BORDERS = set("│┃║╭╮╰╯┌┐└┘─━═┆┊╎|")
_MARKERS = set("❯›>▶►→➤▸")


def command_eligible(command):
    """A plain command a rule may cover: no shell metacharacters, not dangerous."""
    return (isinstance(command, str) and command != "" and not (set(command) & METACHARACTERS)
            and dangerous_reason(command) is None)


def rule_matches(rule, machine, cwd, agent, command, now=None):
    """Exact command, or the rule's prefix followed by the end or a space; same machine, folder, agent.
    A rule with "expires" (seconds since 1970, v18 on) stops matching at that moment."""
    if not isinstance(rule, dict):
        return False
    expires = rule.get("expires")
    if expires is not None:
        if not isinstance(expires, (int, float)) or isinstance(expires, bool):
            return False
        if (time.time() if now is None else now) >= expires:
            return False
    r_cmd, r_machine, r_cwd, r_agent = (rule.get(k) for k in ("command", "machine", "cwd", "agent"))
    if not all(isinstance(v, str) for v in (r_machine, r_cwd, r_agent)) or not r_machine or not r_cwd:
        return False
    if r_machine != machine or r_cwd != cwd or r_agent != agent:
        return False
    if not command_eligible(r_cmd) or not command_eligible(command):
        return False
    if command == r_cmd:
        return True
    return rule.get("prefix") is True and command.startswith(r_cmd + " ")


def _clean(line):
    i, j = 0, len(line)
    while i < j and (line[i].isspace() or line[i] in _BORDERS):
        i += 1
    while j > i and (line[j - 1].isspace() or line[j - 1] in _BORDERS):
        j -= 1
    return line[i:j]


def _option(text):
    selected = False
    if text[:1] in _MARKERS and text:
        selected = True
        text = text[1:].lstrip(" ")
    m = re.match(r"([0-9]{1,2})\. (.*)$", text, re.S)
    if not m:
        return None
    label = m.group(2).strip(" \t")
    return (int(m.group(1)), label, selected) if label else None


def _prompt_content(lines, cols, agent):
    """The command lines of Claude Code's Bash permission prompt (the command, maybe a description), or None."""
    """The command of Claude Code's Bash permission prompt at the bottom of the screen, when the screen
    is exactly that prompt with the cursor on "1. Yes"; None whenever unsure."""
    if agent != "claude-code" or not isinstance(cols, int):
        return None
    lines = [_clean(l) for l in lines]
    while lines and (lines[-1] == "" or lines[-1].startswith("Esc to cancel")):
        lines.pop()
    menu = []
    while lines and _option(lines[-1]):
        menu.insert(0, _option(lines.pop()))
    if (len(menu) < 2 or any(o[0] != i + 1 for i, o in enumerate(menu)) or menu[0][1] != "Yes"
            or not menu[0][2] or any(o[2] for o in menu[1:])):
        return None
    if not lines or lines.pop() != "Do you want to proceed?":
        return None
    while lines and lines[-1] == "":
        lines.pop()
    content = []
    while lines and lines[-1] != "" and lines[-1] != "Bash command":
        content.insert(0, lines.pop())
    while lines and lines[-1] == "":
        lines.pop()
    # Exactly one line: a second one may be a description, but it may as well be a hidden second
    # command (or the wrapped rest of this one), so never guess.
    if not lines or lines[-1] != "Bash command" or not content:
        return None
    return content


def prompt_command(lines, cols, agent):
    """The prompt's command when it is exactly one screen line that can't have wrapped; else None."""
    content = _prompt_content(lines, cols, agent) if isinstance(cols, int) else None
    if not content or len(content) != 1:
        return None
    command = content[0]
    # A line this long may have wrapped.
    if len(command) + 8 > cols or not command_eligible(command):
        return None
    return command


def device_rules(cfg):
    """(machine id, rule) for every rule a device registered for this machine."""
    out = []
    for d in cfg.get("devices") or []:
        if isinstance(d, dict) and isinstance(d.get("machine"), str) and isinstance(d.get("rules"), list):
            out += [(d["machine"], r) for r in d["rules"] if isinstance(r, dict)]
    return out


def _glob_regex(pattern):
    return re.compile("".join(".*" if c == "*" else "." if c == "?" else re.escape(c) for c in pattern), re.I)


def ask_match(text, patterns):
    """Whether `text` contains one of the user's "always ask" patterns (v18 on): plain text or a simple
    glob (* any run, ? one character), case-insensitive, anywhere in the text. Mirrors AskPatterns.swift."""
    if not isinstance(text, str) or not isinstance(patterns, list):
        return False
    for p in patterns:
        if isinstance(p, str) and p.strip() and _glob_regex(p.strip()).search(text):
            return True
    return False


def device_ask_patterns(cfg):
    """Every "always ask" pattern any device registered: one phone's caution holds for the machine."""
    out = []
    for d in cfg.get("devices") or []:
        if isinstance(d, dict) and isinstance(d.get("askPatterns"), list):
            out += [p for p in d["askPatterns"] if isinstance(p, str)]
    return out


def _hc_json(args, runner):
    out = runner(["hc"] + args + ["--json"])
    value = json.loads(out) if out else None
    return value if isinstance(value, dict) else None


def _hc_run(args):
    res = subprocess.run(args, capture_output=True, text=True, encoding="utf-8", errors="replace", timeout=10,
                         **NO_WINDOW)
    if res.returncode != 0:
        raise RuntimeError(f"{' '.join(args[:2])} exited with {res.returncode}")
    return res.stdout


def _screen_command(address, runner):
    """(command, record) of a local terminal blocked on a Bash prompt, or (None, record)."""
    term = _hc_json(["get", address], runner)
    if not term:
        return None, None
    status = term.get("status") if isinstance(term.get("status"), dict) else {}
    if status.get("state") != "blocked" or status.get("kind") not in (None, "permission"):
        return None, term
    screen = _hc_json(["read", address], runner)
    if not screen or not isinstance(screen.get("text"), str):
        return None, term
    lines, cols, agent = screen["text"].split("\n"), term.get("cols"), status.get("app")
    fg = term.get("foreground") if isinstance(term.get("foreground"), dict) else {}
    content = _prompt_content(lines, cols, agent) if isinstance(cols, int) else None
    if content and fg.get("pid"):
        # Claude's transcript holds the exact pending command; the screen only shows it wrapped
        # and maybe with a description, which can't be told apart from a second command line.
        full = claude_pending_bash(fg.get("pid"))
        if full is not None:
            ok = "\n" not in full and "\r" not in full and full.startswith(content[0]) and command_eligible(full)
            return (full if ok else None), term
    return prompt_command(lines, cols, agent), term


def claude_pending_bash(pid, home=None):
    """input.command of the latest Bash tool_use in Claude's transcript without a tool_result yet, or None."""
    pending = {}
    for line in claude_tail(pid, home) or []:
        if '"tool_use"' not in line and '"tool_result"' not in line:
            continue
        try:
            d = json.loads(line)
        except ValueError:
            continue
        content = (d.get("message") or {}).get("content") if isinstance(d, dict) else None
        for b in content if isinstance(content, list) else []:
            if not isinstance(b, dict):
                continue
            if b.get("type") == "tool_use":
                inp = b.get("input") if isinstance(b.get("input"), dict) else {}
                pending[b.get("id")] = inp.get("command") if b.get("name") == "Bash" else None
            elif b.get("type") == "tool_result":
                pending.pop(b.get("tool_use_id"), None)
    last = list(pending.values())[-1] if pending else None
    return last if isinstance(last, str) else None


def auto_answer(cfg, address, runner=_hc_run):
    """Answers Yes for a blocked local terminal when a registered rule covers its command exactly as on
    screen. Returns (command, rule, record) when it pressed Enter, else None. Never for another machine's
    terminal (an address with "/"), a dangerous command, or a prompt it can't read with certainty."""
    rules = device_rules(cfg)
    if not rules or not isinstance(address, str) or not address or "/" in address:
        return None
    try:
        command, term = _screen_command(address, runner)
        if not command:
            return None
        status = term.get("status") or {}
        fg = term.get("foreground") if isinstance(term.get("foreground"), dict) else {}
        cwd = _text(fg.get("cwd")) or _text(term.get("cwd"))
        agent = _text(status.get("app"))
        if ask_match(command, device_ask_patterns(cfg)):
            return None
        rule = next((r for machine, r in rules if rule_matches(r, machine, cwd, agent, command)), None)
        if rule is None:
            return None
        # Read once more just before pressing: still the same command, still the same folder.
        again, term2 = _screen_command(address, runner)
        fg2 = (term2 or {}).get("foreground") if isinstance((term2 or {}).get("foreground"), dict) else {}
        if again != command or (_text(fg2.get("cwd")) or _text((term2 or {}).get("cwd"))) != cwd:
            return None
        runner(["hc", "keys", address, "enter"])
        return command, rule, term
    except Exception as e:
        log(f"auto-answer check failed for {address}: {e}")
        return None


AUTO_LOG_LIMIT = 200


def record_auto_answer(path, command, rule, term, now=None):
    """Appends to auto-approvals.json (next to push.json), which the app reads into its approvals log."""
    import uuid
    try:
        with open(path) as f:
            entries = json.load(f)
        if not isinstance(entries, list):
            entries = []
    except (OSError, ValueError):
        entries = []
    entries.append({"id": str(uuid.uuid4()).upper(), "at": time.time() if now is None else now, "command": command,
                    "machine": rule.get("machine"), "cwd": rule.get("cwd"), "agent": rule.get("agent"),
                    "address": term.get("address") if isinstance(term, dict) else None})
    entries = entries[-AUTO_LOG_LIMIT:]
    try:
        tmp = path + ".tmp"
        with open(tmp, "w") as f:
            json.dump(entries, f)
        os.replace(tmp, path)
    except OSError as e:
        log(f"could not save auto-approvals: {e}")
    return entries


def auto_log_path(config_path=None):
    return os.path.join(os.path.dirname(config_path or default_config_path()), "auto-approvals.json")


# ---- Answering from a notification without opening the app (needs next version after 19).
#
# An alert with answer buttons carries an answerID ("a", random 128 bits). The helper keeps what it
# may answer (address, turn, question hash) in remote-answers.json for 10 minutes. The phone posts
# {machine, id, e} to the relay's mailbox; e is sealed with the device's alert key (see seal_answer)
# and binds the machine id and the answerID as associated data. The helper fetches, opens, checks
# that the same question is still on screen and only then presses keys, once.
REMOTE_TTL = 600
ANSWER_POLL = 3
ANSWER_ID_RE = re.compile(r"^[0-9a-f]{32}$")
REMOTE_SOURCE = "notification-remote"


def remote_answers_path(config_path=None):
    return os.path.join(os.path.dirname(config_path or default_config_path()), "remote-answers.json")


def question_hash(title):
    return hashlib.sha256(_text(title).encode("utf-8")).hexdigest()


def _load_pending(path):
    try:
        with open(path) as f:
            data = json.load(f)
        return data if isinstance(data, dict) else {}
    except (OSError, ValueError):
        return {}


def _save_pending(path, data):
    tmp = path + ".tmp"
    with open(tmp, "w") as f:
        json.dump(data, f)
    try:
        os.chmod(tmp, 0o600)
    except OSError:
        pass
    os.replace(tmp, path)


def record_pending_answer(path, address, turn, title, now=None, answer_id=None):
    """Remembers a new answerID for (address, turn, question); returns it. Expired ones are dropped."""
    now = time.time() if now is None else now
    aid = answer_id or os.urandom(16).hex()
    data = {k: v for k, v in _load_pending(path).items()
            if isinstance(v, dict) and isinstance(v.get("expires"), (int, float)) and v["expires"] > now}
    data[aid] = {"address": address, "turn": turn, "qhash": question_hash(title), "title": _text(title)[:200],
                 "expires": now + REMOTE_TTL, "used": False}
    _save_pending(path, data)
    return aid


def has_pending(path, now=None):
    now = time.time() if now is None else now
    return any(isinstance(v, dict) and not v.get("used") and (v.get("expires") or 0) > now
               for v in _load_pending(path).values())


def seal_answer(key_bytes, machine, answer_id, choice, nonce=None):
    """The phone's answer envelope (ver 0x05), see docs/push-v3.md. Here for tests and the shared vector."""
    return seal(key_bytes, ENV_ANSWER, answer_ad(machine, answer_id),
                {"choice": choice, "id": answer_id, "m": machine}, nonce)


def open_answer(key_bytes, machine, answer_id, e):
    """The choice ("yes", "no" or an option index) in an answer envelope sealed for this machine and
    answerID; raises ValueError when it was changed, made with another key, or bound to anything else."""
    plain = open_envelope(key_bytes, ENV_ANSWER, answer_ad(machine, answer_id), e)
    if plain.get("id") != answer_id or plain.get("m") != machine:
        raise ValueError("bound to something else")
    choice = plain.get("choice")
    if choice in ("yes", "no") or (isinstance(choice, int) and not isinstance(choice, bool) and 0 <= choice < 9):
        return choice
    raise ValueError("bad choice")


def prompt_menu(lines):
    """The numbered menu at the bottom of the screen: [(number, label, selected)], numbered from 1 with
    exactly one selected; None when it isn't exactly that."""
    lines = [_clean(l) for l in lines]
    while lines and (lines[-1] == "" or lines[-1].startswith("Esc to cancel")):
        lines.pop()
    menu = []
    while lines and _option(lines[-1]):
        menu.insert(0, _option(lines.pop()))
    if len(menu) < 2 or any(o[0] != i + 1 for i, o in enumerate(menu)) or sum(1 for o in menu if o[2]) != 1:
        return None
    return menu


_YN = re.compile(r"[\(\[]\s*y\s*/\s*n\s*[\)\]]", re.I)


def answer_keys(lines, choice):
    """(keys to press, label) for `choice` on this screen, or None when the prompt isn't one it knows."""
    menu = prompt_menu(lines)
    if menu:
        if choice in ("yes", "no"):
            target = next((i for i, o in enumerate(menu) if o[1].lower().startswith(choice)), None)
        else:
            target = choice if choice < len(menu) else None
        if target is None:
            return None
        at = next(i for i, o in enumerate(menu) if o[2])
        steps = ["down"] * (target - at) if target >= at else ["up"] * (at - target)
        return steps + ["enter"], menu[target][1]
    last = next((_clean(l) for l in reversed(lines) if _clean(l)), "")
    if choice in ("yes", "no") and _YN.search(last):
        return [choice[0]], choice.capitalize()
    return None


def _check_screen(cfg, address, rec, choice, runner):
    """(keys, label, term, screen text) when the same question is still asked; else (None, reason, ...)."""
    term = _hc_json(["get", address], runner)
    if not term:
        return None, "the terminal is gone", None, None
    status = term.get("status") if isinstance(term.get("status"), dict) else {}
    if status.get("state") != "blocked":
        return None, "the agent isn't waiting any more", term, None
    if term.get("turn") != rec.get("turn"):
        return None, "the agent moved on", term, None
    title = _text(status.get("msg")) or _text(status.get("title"))
    if dangerous_reason(_text(status.get("msg")) + "\n" + _text(status.get("title"))):
        return None, "it's a dangerous command", term, None
    q = alert_question(term, "blocked")
    if not q or question_hash(q["title"]) != rec.get("qhash"):
        return None, "the question changed", term, None
    screen = _hc_json(["read", address], runner)
    text = screen.get("text") if isinstance(screen, dict) else None
    if not isinstance(text, str):
        return None, "couldn't read the screen", term, None
    if dangerous_reason(text):
        return None, "it's a dangerous command", term, text
    if ask_match(title + "\n" + text, device_ask_patterns(cfg)):
        return None, "it matches an always-ask pattern", term, text
    found = answer_keys(text.split("\n"), choice)
    if not found:
        return None, "couldn't read the prompt", term, text
    return found[0], found[1], term, text


def remote_answer(cfg, machine, key_bytes, item, path, runner=_hc_run, now=None):
    """Handles one answer from the relay. Returns ("answered", label, rec, term), ("refused", reason, rec,
    term) or ("ignored", reason, None, None): ignored ones (forged, unknown, replayed) get no push."""
    now = time.time() if now is None else now
    aid = item.get("id") if isinstance(item, dict) else None
    if not isinstance(aid, str) or not ANSWER_ID_RE.match(aid):
        return "ignored", "bad id", None, None
    try:
        choice = open_answer(key_bytes, machine, aid, item.get("e"))
    except (ValueError, TypeError) as e:
        return "ignored", f"envelope rejected ({e})", None, None
    data = _load_pending(path)
    rec = data.get(aid)
    if not isinstance(rec, dict):
        return "ignored", "unknown answer id", None, None
    if rec.get("used"):
        return "ignored", "already used", None, None
    rec["used"] = True  # single use, whatever happens next
    data[aid] = rec
    _save_pending(path, data)
    if not isinstance(rec.get("expires"), (int, float)) or rec["expires"] <= now:
        return "refused", "the answer came too late", rec, None
    address = rec.get("address")
    if not isinstance(address, str) or not address or "/" in address:
        return "refused", "not a local terminal", rec, None
    try:
        keys, label, term, text = _check_screen(cfg, address, rec, choice, runner)
        if keys is None:
            return "refused", label, rec, term
        # Once more just before pressing: still exactly the same screen.
        keys2, _, _, text2 = _check_screen(cfg, address, rec, choice, runner)
        if keys2 != keys or text2 != text:
            return "refused", "the screen changed", rec, term
        runner(["hc", "keys", address] + keys)
        return "answered", label, rec, term
    except Exception as e:
        log(f"remote answer failed for {address}: {e}")
        return "refused", "couldn't check the terminal", rec, None


def record_remote_answer(path, question, answer, machine, term, now=None):
    """Logs a remote answer in auto-approvals.json (the app's approvals log), source notification-remote."""
    import uuid
    try:
        with open(path) as f:
            entries = json.load(f)
        if not isinstance(entries, list):
            entries = []
    except (OSError, ValueError):
        entries = []
    term = term if isinstance(term, dict) else {}
    status = term.get("status") if isinstance(term.get("status"), dict) else {}
    fg = term.get("foreground") if isinstance(term.get("foreground"), dict) else {}
    entries.append({"id": str(uuid.uuid4()).upper(), "at": time.time() if now is None else now, "command": question,
                    "answer": answer, "source": REMOTE_SOURCE, "machine": machine,
                    "cwd": _text(fg.get("cwd")) or _text(term.get("cwd")) or None,
                    "agent": _text(status.get("app")), "address": term.get("address")})
    entries = entries[-AUTO_LOG_LIMIT:]
    try:
        tmp = path + ".tmp"
        with open(tmp, "w") as f:
            json.dump(entries, f)
        os.replace(tmp, path)
    except OSError as e:
        log(f"could not save the approvals log: {e}")
    return entries


def fetch_answers(device, machine):
    """Takes this machine's waiting answers from the relay mailbox (it deletes them as it hands them out)."""
    url = device["relay"].rstrip("/") + "/v1/answers"
    req = urllib.request.Request(url, method="GET", headers={
        "authorization": "Bearer " + device["credential"], "user-agent": "bergr-notify"})
    with urllib.request.urlopen(req, timeout=10) as resp:
        answers = parse_reply(resp.read()).get("answers")
    return [a for a in answers if isinstance(a, dict)] if isinstance(answers, list) else []


def poll_answers(cfg, path, host, sender, fetch=fetch_answers, runner=_hc_run, log_path=None, now=None):
    """Fetches and handles every device's answers once. sender(title, body, address, state) pushes."""
    for device in cfg.get("devices") or []:
        if not (isinstance(device, dict) and device.get("relay") and device.get("credential") and device.get("key")
                and isinstance(device.get("machine"), str)):
            continue
        machine = device["machine"]
        try:
            key = base64.b64decode(device["key"], validate=True)
            items = fetch(device, machine)
        except Exception as e:
            log(f"could not fetch answers: {e}")
            continue
        for item in items:
            outcome, detail, rec, term = remote_answer(cfg, machine, key, item, path, runner, now)
            if outcome == "ignored":
                log(f"ignored a remote answer: {detail}")
                continue
            address = rec.get("address") or ""
            if outcome == "answered":
                log(f"answered from a notification for {address}")
                record_remote_answer(log_path or auto_log_path(), rec.get("title") or "", detail, machine, term)
                sender(f"Answered {detail} on {host}", rec.get("title") or "", address, "done")
            else:
                log(f"refused a remote answer for {address}: {detail}")
                sender("Couldn't answer — open Bergr", detail[:1].upper() + detail[1:] + ".", address, "blocked")


class AnswerPoller(threading.Thread):
    """Asks the relay for answers every few seconds, only while an answerID is waiting."""

    def __init__(self, watcher, path, host, jwt_cache):
        super().__init__(daemon=True)
        self.watcher, self.path, self.host, self.jwt_cache = watcher, path, host, jwt_cache

    def run(self):
        while True:
            time.sleep(ANSWER_POLL)
            try:
                if not has_pending(self.path):
                    continue
                cfg = ConfigWatcher(self.watcher.path).get()
                if cfg is None:
                    continue
                poll_answers(cfg, self.path, self.host, lambda t, b, a, s: send_alert(
                    cfg, t, b, a, self.host, self.jwt_cache, state=s))
            except Exception as e:
                log(f"answer poll failed: {e}")


def last_sentences(text, count=2):
    """The last `count` sentences of `text`."""
    parts = [p.strip() for p in re.split(r"(?<=[.!?])\s+|\n+", text.strip()) if p.strip()]
    return " ".join(parts[-count:])
JWT_TTL = 50 * 60
RETRY_DELAY = 5


# Low-disk and low-battery alerts (v14): checked at most once a minute from the events loop (no extra
# daemon), pushed as an "error" alert once per crossing. The state file sits next to push.json.
GIB = 1 << 30
LOW_DISK_BYTES, LOW_DISK_PERCENT = 5 * GIB, 5.0
DISK_RECOVER_BYTES, DISK_RECOVER_PERCENT = 6 * GIB, 6.0
LOW_BATTERY, BATTERY_RECOVER = 15, 20
HEALTH_INTERVAL = 60


def disk_reading(path=None):
    """(free bytes, total bytes) of the home volume (the drive of the profile on Windows), or None."""
    try:
        usage = shutil.disk_usage(path or os.path.expanduser("~"))
    except OSError:
        return None
    return (usage.free, usage.total) if usage.total > 0 else None


def battery_reading():
    """(percent, discharging) on macOS and Linux machines with a battery, else None. Windows is
    skipped: disk alerts only."""
    try:
        if sys.platform == "darwin":
            out = subprocess.run(["pmset", "-g", "batt"], capture_output=True, text=True, timeout=5).stdout
            return parse_pmset(out)
        if sys.platform.startswith("linux"):
            import glob
            for cap in sorted(glob.glob("/sys/class/power_supply/*/capacity")):
                with open(cap) as f:
                    percent = int(f.read().strip())
                try:
                    with open(os.path.join(os.path.dirname(cap), "status")) as f:
                        status = f.read().strip().lower()
                except OSError:
                    status = ""
                return min(100, percent), status == "discharging"
    except (OSError, ValueError, subprocess.SubprocessError):
        pass
    return None


def parse_pmset(out):
    """"...87%; discharging; 5:00 remaining" -> (87, True); None without a percentage."""
    m = re.search(r"(\d{1,3})%;?\s*([A-Za-z ]*)", out or "")
    if not m:
        return None
    return min(100, int(m.group(1))), m.group(2).strip().lower().startswith("discharging")


def health_alerts(prev, disk=None, battery=None):
    """(alerts, new flags). prev: {"disk": bool, "battery": bool}, whether each is already alerted.
    An alert is (key, title, body). A flag clears only past the recovery margin, so a value hovering at
    the threshold doesn't alert again."""
    flags = {"disk": bool(prev.get("disk")), "battery": bool(prev.get("battery"))}
    alerts = []
    if disk:
        free, total = disk
        percent = free / total * 100
        low = free < LOW_DISK_BYTES or percent < LOW_DISK_PERCENT
        ok = free >= DISK_RECOVER_BYTES and percent >= DISK_RECOVER_PERCENT
        if low and not flags["disk"]:
            flags["disk"] = True
            alerts.append(("disk", "Disk almost full", f"{free / GIB:.1f} GB free ({percent:.0f}%)"))
        elif ok:
            flags["disk"] = False
    if battery:
        percent, discharging = battery
        if percent < LOW_BATTERY and discharging and not flags["battery"]:
            flags["battery"] = True
            alerts.append(("battery", "Battery low", f"{percent}% and not charging"))
        elif percent >= BATTERY_RECOVER or not discharging:
            flags["battery"] = False
    return alerts, flags


def health_state_path(config_path=None):
    return os.path.join(os.path.dirname(config_path or default_config_path()), "health-state.json")


def check_health(cfg, host, jwt_cache, state_path, disk=None, battery=None, sender=None):
    """Reads disk and battery, pushes each new crossing, saves the flags. Returns the alerts sent."""
    try:
        with open(state_path) as f:
            prev = json.load(f)
        if not isinstance(prev, dict):
            prev = {}
    except (OSError, ValueError):
        prev = {}
    alerts, flags = health_alerts(prev, disk, battery)
    if flags != {"disk": bool(prev.get("disk")), "battery": bool(prev.get("battery"))}:
        try:
            with open(state_path, "w") as f:
                json.dump(flags, f)
        except OSError as e:
            log(f"could not save health state: {e}")
    for key, title, body in alerts:
        log(f"health alert: {title}")
        (sender or send_alert)(cfg, f"{host}: {title}", body, "health", host, jwt_cache, state="error")
    return alerts


# Quiet-hours catch-up (v17): alerts dropped only because of quiet hours are counted per device in
# quiet-drops.json (beside push.json); once that device's quiet hours are over, ONE summary push
# goes out and its counts are cleared. Checked at most once a minute from the events loop.
QUIET_INTERVAL = 60
_drop_path = None  # set by run(); None records nothing


def quiet_drops_path(config_path=None):
    return os.path.join(os.path.dirname(config_path or default_config_path()), "quiet-drops.json")


def device_key(device):
    return str(device.get("id") or device.get("token") or device.get("name") or "device")


def _drop_category(state, address, title):
    if state == "done":
        return "finished"
    if address == "health":
        low = (title or "").lower()
        if "battery" in low:
            return "battery"
        if "disk" in low:
            return "disk"
    return "error"


def _load_drops(path):
    try:
        with open(path) as f:
            data = json.load(f)
        return data if isinstance(data, dict) else {}
    except (OSError, ValueError):
        return {}


def _save_drops(path, data):
    try:
        if data:
            with open(path, "w") as f:
                json.dump(data, f)
        elif os.path.exists(path):
            os.remove(path)
    except OSError as e:
        log(f"could not save quiet-hours state: {e}")


def record_quiet_drop(path, device, state, address, title):
    cat = _drop_category(state, address, title)
    data = _load_drops(path)
    entry = data.get(device_key(device))
    entry = entry if isinstance(entry, dict) else {}
    entry[cat] = int(entry.get(cat, 0)) + 1
    data[device_key(device)] = entry
    _save_drops(path, data)


def quiet_summary(counts, host, prefs=None):
    """"While you were away: 3 finished, 1 error on pop-os, low battery", or None when nothing counts.
    Kinds the device has since switched off are left out."""
    parts = []
    n = counts.get("finished", 0)
    if n and (prefs is None or _kind_on(prefs, "done")):
        parts.append(f"{n} finished")
    n = counts.get("error", 0)
    if n and (prefs is None or _kind_on(prefs, "error")):
        parts.append(f"{n} error" + ("" if n == 1 else "s"))
    text = ", ".join(parts)
    if parts:
        text += f" on {host}"
    extra = [label for key, label in (("battery", "low battery"), ("disk", "low disk"))
             if counts.get(key, 0) and (prefs is None or _kind_on(prefs, "error"))]
    if extra:
        if text:
            text += ", " + ", ".join(extra)
        else:
            text = ", ".join(extra) + f" on {host}"
    return f"While you were away: {text}" if text else None


def flush_quiet_drops(cfg, host, jwt_cache, path, now=None, sender=None):
    """Sends the summary to each device whose quiet hours have ended, then forgets its counts.
    A device that is gone, or whose counts are all for kinds now off, is just cleared. Returns the
    (device key, summary) pairs sent."""
    data = _load_drops(path)
    if not data:
        return []
    devices = {device_key(d): d for d in cfg.get("devices") or [] if isinstance(d, dict)}
    sent, changed = [], False
    for key in list(data):
        device = devices.get(key)
        if device is not None and _in_quiet(device.get("prefs"), now):
            continue  # still inside the window: keep counting
        changed = True
        counts = data.pop(key)
        text = quiet_summary(counts if isinstance(counts, dict) else {}, host,
                             device.get("prefs") if device else None)
        if device is None or not text:
            continue
        log(f"quiet hours over for {device.get('name', 'device')}: {text}")
        one = dict(cfg, devices=[device])
        (sender or send_alert)(one, text, "Quiet hours ended", "summary", host, jwt_cache)
        sent.append((key, text))
    if changed:
        _save_drops(path, data)
    return sent


# Keep the machine awake while agents work (v17): a child process holds an idle-sleep inhibitor
# while any terminal is "working", and is released 2 minutes after the last one stops. Windows: skipped.
KEEP_AWAKE_GRACE = 120


def keep_awake_command(pid, platform=None):
    platform = platform or sys.platform
    if platform == "darwin":
        # -s as well as -i: -i only stops idle sleep, and a Mac with its lid closed (on AC power)
        # still slept under working agents (v29).
        return ["caffeinate", "-s", "-i", "-w", str(pid)]
    if platform.startswith("linux"):
        return ["systemd-inhibit", "--what=idle:sleep", "--why=Bergr agents working", "sleep", "infinity"]
    return None


def lid_closed(runner=subprocess.run):
    """A Mac with its lid shut (ioreg's AppleClamshellState)."""
    try:
        out = runner(["ioreg", "-r", "-k", "AppleClamshellState", "-d", "1"], capture_output=True,
                     text=True, timeout=5).stdout
    except (OSError, subprocess.SubprocessError):
        return False
    return '"AppleClamshellState" = Yes' in out


def keep_awake_wanted(cfg):
    """The keepAwake pref (default true): off only when every registered phone turned it off."""
    devices = [d for d in (cfg or {}).get("devices") or [] if isinstance(d, dict)]
    prefs = [d.get("prefs") for d in devices]
    return not devices or any(not (isinstance(p, dict) and p.get("keepAwake") is False) for p in prefs)


def working_count(terms, background=None):
    """Terminals at work: herdr's "working", plus (v28) a Claude Code that finished its turn but
    still runs background shells or subagents. Its turn is over while it waits for them, so herdr
    says done or idle, and the machine slept under a subagent that ran for an hour."""
    background = background or claude_background
    n = 0
    for t in terms.values():
        status = t.get("status") if isinstance(t.get("status"), dict) else {}
        if status.get("state") == "working":
            n += 1
            continue
        fg = t.get("foreground") if isinstance(t.get("foreground"), dict) else {}
        named = " ".join(str(x or "") for x in (t.get("agent"), status.get("app"), fg.get("name"))).lower()
        # "machine/t1" is another machine's terminal: its pid means nothing here.
        if fg.get("pid") and "claude" in named and "/" not in str(t.get("address", "")):
            try:
                n += 1 if background(fg["pid"]) else 0
            except Exception:
                pass
    return n


# A background task older than this no longer keeps the machine awake: a shell that never ends
# (a dev server, a forgotten `tail -f`) must not keep it up for good.
BACKGROUND_CAP = 3 * 3600
_TASK_NOTE = re.compile(r"((?:<task-id>[^<]+</task-id>\s*)+).*?<status>([^<]+)</status>", re.S)
_TASK_ID = re.compile(r"<task-id>([^<]+)</task-id>")
_BG_MARKS = (b"backgroundTaskId", b"agentId", b"task-id", b"Successfully stopped")
_bg_cache = {}
_bg_lock = threading.Lock()


def background_tasks(lines, running=None):
    """Background shells and subagents a Claude conversation started and hasn't seen end:
    {task id: start time}. Ended by a <task-notification> or a TaskStop. `running` continues an
    earlier read."""
    running = {} if running is None else running
    for line in lines:
        if "backgroundTaskId" not in line and "agentId" not in line and "task-id" not in line \
                and "Successfully stopped" not in line:
            continue
        try:
            d = json.loads(line)
        except ValueError:
            continue
        if not isinstance(d, dict):
            continue
        at = d.get("timestamp")
        try:
            at = datetime.datetime.fromisoformat(str(at).replace("Z", "+00:00")).timestamp()
        except ValueError:
            at = time.time()
        tur = d.get("toolUseResult") if isinstance(d.get("toolUseResult"), dict) else {}
        if tur.get("backgroundTaskId"):
            running[str(tur["backgroundTaskId"])] = at
        if tur.get("isAsync") and tur.get("agentId"):
            running[str(tur["agentId"])] = at
        if tur.get("task_id") and str(tur.get("message", "")).startswith("Successfully stopped"):
            running.pop(str(tur["task_id"]), None)
        content = (d.get("message") or {}).get("content")
        texts = [content] if isinstance(content, str) else \
            [b.get("text") or "" for b in content if isinstance(b, dict)] if isinstance(content, list) else []
        if isinstance(d.get("attachment"), dict):
            # The attachment's own strings, not its JSON: json.dumps turns the newlines between
            # several <task-id>s into "\\n", and then only the first was matched.
            def strings(v):
                if isinstance(v, str):
                    yield v
                elif isinstance(v, dict):
                    for x in v.values():
                        yield from strings(x)
                elif isinstance(v, list):
                    for x in v:
                        yield from strings(x)
            texts.extend(strings(d["attachment"]))
        for text in texts:
            for ids, _status in _TASK_NOTE.findall(text if isinstance(text, str) else ""):
                for task in _TASK_ID.findall(ids):
                    running.pop(task.strip(), None)
    return running


def claude_background(pid, home=None, now=None):
    """Whether this Claude Code still runs a background task started within BACKGROUND_CAP."""
    now = time.time() if now is None else now
    with _bg_lock:
        running = claude_tasks(pid, home)
        return any(now - at < BACKGROUND_CAP for at in (running or {}).values())


def claude_open_tasks(pid, home=None):
    """claude_tasks for another thread: its own copy."""
    with _bg_lock:
        running = claude_tasks(pid, home)
        return None if running is None else dict(running)


def forget_background(pids):
    """Drops what was kept for processes that are gone."""
    with _bg_lock:
        for key in [k for k in _bg_cache if k[0] not in pids]:
            del _bg_cache[key]


def claude_tasks(pid, home=None):
    """The background tasks this Claude Code started and hasn't seen end ({task id: start time});
    None when its conversation can't be read. The whole conversation is read once (a task can start
    long before the turn ends), then only what was added to it. Line by line (v34): conversations
    pass 100 MB, and one read whole took several times its size."""
    base = os.path.join(home or os.path.expanduser("~"), ".claude")
    key = (pid, home)
    try:
        with open(os.path.join(base, "sessions", f"{int(pid)}.json")) as f:
            sid = json.JSONDecoder().raw_decode(f.read().strip())[0].get("sessionId")
        if not isinstance(sid, str) or not re.fullmatch(r"[A-Za-z0-9_-]+", sid):
            return None
        path = glob.glob(os.path.join(base, "projects", "*", sid + ".jsonl"))[0]
        size = os.path.getsize(path)
    except (OSError, ValueError, TypeError, AttributeError, IndexError):
        return None
    cached = _bg_cache.get(key)
    if not cached or cached["path"] != path or size < cached["offset"]:
        cached = {"path": path, "offset": 0, "running": {}}
        _bg_cache[key] = cached
    if size > cached["offset"]:
        try:
            with open(path, "rb") as f:
                f.seek(cached["offset"])
                for raw in f:
                    if not raw.endswith(b"\n"):
                        break  # only whole lines; the rest is read next time
                    if any(mark in raw for mark in _BG_MARKS):
                        background_tasks([raw.decode("utf-8", "replace")], cached["running"])
                    cached["offset"] += len(raw)
        except OSError:
            return None
    return cached["running"]


class KeepAwake:
    def __init__(self, spawn=None, clock=time.time, pid=None, platform=None, lid=None):
        self.spawn = spawn or (lambda cmd: subprocess.Popen(cmd, stdin=subprocess.DEVNULL,
                                                            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                                                            **NO_WINDOW))
        self.clock = clock
        self.pid = os.getpid() if pid is None else pid
        self.platform = platform
        self.lid = lid or lid_closed
        self.child = None
        self.idle_since = None

    def held(self):
        return self.child is not None and self.child.poll() is None

    def update(self, working, enabled=True):
        now = self.clock()
        if not enabled:
            self.release()
        elif working:
            self.idle_since = None
            if not self.held():
                self.child = None
                cmd = keep_awake_command(self.pid, self.platform)
                if cmd:
                    try:
                        # Lid shut, the Mac only wakes briefly ("dark wake"), where no assertion keeps it
                        # up: declaring user activity makes it a full wake that -s then holds (v29).
                        if (self.platform or sys.platform) == "darwin" and self.lid():
                            self.spawn(["caffeinate", "-u", "-t", "2"])
                        self.child = self.spawn(cmd)
                    except OSError as e:
                        log(f"cannot keep the machine awake: {e}")
        elif self.held():
            if self.idle_since is None:
                self.idle_since = now
            elif now - self.idle_since >= KEEP_AWAKE_GRACE:
                self.release()
        else:
            self.child = None

    def release(self):
        child, self.child, self.idle_since = self.child, None, None
        if child is not None and child.poll() is None:
            try:
                child.kill()
                child.wait(timeout=5)
            except Exception:
                pass


# Watchdog (v23): the two silent failures. A terminal "working" whose screen has not changed for
# `stuckMinutes` (pref, default 20, 0 off) gets one "no output" alert (kind error, so prefs, quiet
# hours and mute apply); a terminal still blocked on the same turn `renudgeMinutes` (default 30,
# 0 off) after its alert gets one "Still waiting" reminder with the same answer buttons. The screen
# is read with `hc read --json` at most once a minute per working terminal, only while one works.
STUCK_DEFAULT = 20
RENUDGE_DEFAULT = 30
WATCH_SAMPLE = 60
WATCH_TICK = 15


def pref_minutes(cfg, key, default):
    """The smallest positive `key` pref among the registered phones (a phone without it means the
    default); 0 when every phone turned it off or none is registered."""
    values = []
    for d in (cfg or {}).get("devices") or []:
        if not isinstance(d, dict):
            continue
        prefs = d.get("prefs")
        v = prefs.get(key) if isinstance(prefs, dict) else None
        if not isinstance(v, int) or isinstance(v, bool) or v < 0:
            v = default
        values.append(v)
    positive = [v for v in values if v > 0]
    return min(positive) if positive else 0


def screen_digest(address, runner=_hc_run):
    """A cheap hash of the terminal's screen text, or None when it can't be read."""
    try:
        screen = _hc_json(["read", address], runner)
    except Exception:
        return None
    if not screen or not isinstance(screen.get("text"), str):
        return None
    return hashlib.sha1(screen["text"].encode("utf-8", "replace")).hexdigest()


def stuck_alert(term, minutes, machine=""):
    status = term.get("status") if isinstance(term.get("status"), dict) else {}
    labels = term.get("labels") if isinstance(term.get("labels"), dict) else {}
    app = APP_NAMES.get(_text(status.get("app")), _text(status.get("app")) or "Agent")
    where = f" on {machine}" if machine else ""
    body = _text(labels.get("where")) or _text(term.get("title"))
    return {"address": term.get("address"), "turn": term.get("turn"), "state": "error",
            "title": f"{app}{where} has shown no output for {minutes} min", "body": body}


class Watchdog:
    def __init__(self, reader=screen_digest, clock=time.time, host=""):
        self.reader = reader
        self.clock = clock
        self.host = host
        self.lock = threading.Lock()
        self.screens = {}  # address -> {"hash", "changed", "sampled", "alerted"}
        self.blocked = {}  # address -> {"turn", "at", "alert", "q", "nudged"}

    def note_alert(self, alert, q=None, now=None):
        """Remembers a blocked alert that was sent, for the reminder."""
        if alert.get("state") != "blocked":
            return
        with self.lock:
            self.blocked[alert["address"]] = {"turn": alert.get("turn"), "at": self.clock() if now is None else now,
                                              "alert": alert, "q": q, "nudged": False}

    def stuck(self, terms, minutes, now=None):
        now = self.clock() if now is None else now
        working = {a: t for a, t in terms.items() if isinstance(t, dict) and isinstance(t.get("status"), dict)
                   and t["status"].get("state") == "working" and t.get("notify") is not False}
        alerts = []
        with self.lock:
            # Leaving working (or the pref going off) re-arms.
            self.screens = {a: v for a, v in self.screens.items() if a in working} if minutes > 0 else {}
            if minutes <= 0:
                return alerts
            for address, t in working.items():
                rec = self.screens.get(address)
                if rec and now - rec["sampled"] < WATCH_SAMPLE:
                    continue
                digest = self.reader(address)
                if digest is None:
                    continue
                if rec is None or rec["hash"] != digest:
                    self.screens[address] = {"hash": digest, "changed": now, "sampled": now, "alerted": False}
                    continue
                rec["sampled"] = now
                if not rec["alerted"] and now - rec["changed"] >= minutes * 60:
                    rec["alerted"] = True
                    alerts.append(stuck_alert(t, minutes, self.host))
        return alerts

    def renudge(self, terms, minutes, now=None):
        now = self.clock() if now is None else now
        alerts = []
        with self.lock:
            for address, rec in list(self.blocked.items()):
                t = terms.get(address)
                status = t.get("status") if isinstance(t, dict) and isinstance(t.get("status"), dict) else {}
                if status.get("state") != "blocked" or t.get("turn") != rec["turn"]:
                    del self.blocked[address]
                    continue
                if minutes <= 0 or rec["nudged"] or now - rec["at"] < minutes * 60:
                    continue
                rec["nudged"] = True
                orig, q = rec["alert"], rec["q"]
                question = _text(q.get("title") if q else None) or _text(status.get("msg")) or _text(orig.get("body"))
                alerts.append({"address": address, "turn": orig["turn"], "state": "blocked",
                               "title": ("Still waiting: " + question)[:120], "body": _text(orig.get("title")), "q": q})
        return alerts

    def tick(self, cfg, terms, now=None):
        """Alerts due now (stuck ones first); a reminder carries its q."""
        return (self.stuck(terms, pref_minutes(cfg, "stuckMinutes", STUCK_DEFAULT), now)
                + self.renudge(terms, pref_minutes(cfg, "renudgeMinutes", RENUDGE_DEFAULT), now))


def send_with_answer(cfg, a, q, host, jwt_cache, answers_path):
    """Sends alert `a`; answer buttons answer through the relay, so a key question gets a fresh answerID
    the helper remembers (this address, turn and question) for 10 minutes."""
    answer_id = None
    if q and q.get("keys") is True:
        try:
            answer_id = record_pending_answer(answers_path, a["address"], a["turn"], q["title"])
        except Exception as e:
            log(f"could not save the answer id: {e}")
    send_alert(cfg, a["title"], a["body"], a["address"], host, jwt_cache,
               state=a["state"], q=q, a=answer_id)


# Scheduled sends (v24): the app writes {id, address, at, text} entries to scheduled.json beside
# push.json (e.g. "continue" when a plan limit resets). When one is due the helper types it into the
# terminal with `hc send` and alerts that it did, so it happens with the phone asleep.
def scheduled_path(config_path=None):
    return os.path.join(os.path.dirname(config_path or default_config_path()), "scheduled.json")


def run_scheduled(path, host, runner=_hc_run, now=None):
    """Sends the due entries, drops them (and any older than a day) and returns their alerts."""
    now = time.time() if now is None else now
    try:
        with open(path, encoding="utf-8") as f:
            items = json.load(f)
    except (OSError, ValueError):
        return []
    if not isinstance(items, list):
        return []
    keep, alerts = [], []
    for item in items:
        if not isinstance(item, dict) or not isinstance(item.get("at"), (int, float)):
            continue
        address, text = _text(item.get("address")), _text(item.get("text"))
        if not address or not text or now - item["at"] > 86400:
            continue
        if item["at"] > now:
            keep.append(item)
            continue
        where = f" on {host}" if host else ""
        try:
            runner(["hc", "send", address, text])
            log(f"scheduled send to {address}")
            alerts.append({"address": address, "turn": None, "state": "done",
                           "title": f"Sent \u201c{text[:60]}\u201d{where}", "body": "Your scheduled message went out."})
        except Exception as e:
            log(f"scheduled send to {address} failed: {e}")
            alerts.append({"address": address, "turn": None, "state": "error",
                           "title": f"Couldn't send your scheduled message{where}", "body": str(e)[:120]})
    if len(keep) != len(items):
        tmp = path + ".tmp"
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump(keep, f)
        os.replace(tmp, path)
    return alerts


# Delegated agents (v33): with the `endDelegated` pref on (off by default), an agent that another
# terminal started and that has been finished for an hour is ended. Its conversation stays on disk.
DELEGATE_IDLE = 3600


def end_delegated_wanted(cfg):
    """Off unless a registered phone turned it on."""
    prefs = [d.get("prefs") for d in (cfg or {}).get("devices") or [] if isinstance(d, dict)]
    return any(isinstance(p, dict) and p.get("endDelegated") is True for p in prefs)


def idle_delegate(term, terms, now, background=None):
    """Whether `term` is a delegated agent with nothing left to do for DELEGATE_IDLE seconds: not
    working, blocked or in error, no live helpers of its own, no background work, and not one that
    was asked to stay (`--keep`, `--outlive-parent`)."""
    address = str(term.get("address") or "")
    if not address or "/" in address or term.get("state") != "live" or not reports_to_parent(term, terms):
        return False
    if term.get("keep") is True or term.get("die_with_parent") is False \
            or (term.get("labels") or {}).get(TIDY_KEEP) == "1":
        return False
    status, since = term["status"], term.get("status_ms")
    if status.get("state") not in ("done", "idle") or not isinstance(since, (int, float)) or since <= 0:
        return False
    if now * 1000 - since < DELEGATE_IDLE * 1000:
        return False
    if any(isinstance(t, dict) and t.get("parent") == address and t.get("state") == "live" for t in terms.values()):
        return False
    pid = (term.get("foreground") or {}).get("pid") if isinstance(term.get("foreground"), dict) else None
    if pid and _text(status.get("app")).lower().startswith("claude") and (background or claude_background)(pid):
        return False
    return True


def scheduled_addresses(path):
    """Terminals a message is still to be sent to."""
    try:
        with open(path, encoding="utf-8") as f:
            items = json.load(f)
    except (OSError, ValueError):
        return set()
    return {i.get("address") for i in items if isinstance(i, dict)} if isinstance(items, list) else set()


def quiet_kill(address, parent):
    """Ends it as its parent would: herdr-core (0.1.18) types a note about a child that exits into
    the parent, which starts a turn there, unless the parent itself ended it."""
    subprocess.run(["hc", "kill", address], env=dict(os.environ, HC_TERMINAL_ID=parent), capture_output=True,
                   timeout=30, check=True, **NO_WINDOW)


def end_idle_delegates(cfg, terms, scheduled=(), now=None, get=_hc_run, kill=quiet_kill, blocked=None, background=None):
    """Ends the delegated agents that are due; returns their addresses."""
    ended = []
    if not end_delegated_wanted(cfg):
        return ended
    now = time.time() if now is None else now
    for address, term in list(terms.items()):
        if address in scheduled or not idle_delegate(term, terms, now, background):
            continue
        try:
            # Asked again right before: a message may just have started it on something new.
            fresh = _hc_json(["get", address], get)
            if not fresh or not idle_delegate(fresh, {**terms, address: fresh}, now, background):
                continue
            # Its finished turn has a call auto mode blocked: that one still waits for the user.
            if (blocked or blocked_command)(address):
                continue
            kill(address, fresh["parent"])
            ended.append(address)
        except Exception as e:
            log(f"could not end idle {address}: {e}")
    return ended


class WatchdogThread(threading.Thread):
    def __init__(self, watcher, shared, watchdog, host, jwt_cache, answers_path):
        super().__init__(daemon=True)
        self.args = (watcher, shared, watchdog, host, jwt_cache, answers_path)

    def run(self):
        watcher, shared, watchdog, host, jwt_cache, answers_path = self.args
        while True:
            time.sleep(WATCH_TICK)
            try:
                cfg = watcher.get()
                if cfg is None:
                    continue
                for a in watchdog.tick(cfg, shared.get("terms") or {}):
                    log(f"watchdog alert for {a['address']}: {a['title']}")
                    send_with_answer(cfg, a, a.get("q"), host, jwt_cache, answers_path)
                for a in run_scheduled(scheduled_path(), host):
                    send_with_answer(cfg, a, None, host, jwt_cache, answers_path)
                for address in end_idle_delegates(cfg, shared.get("terms") or {}, scheduled_addresses(scheduled_path())):
                    log(f"ended {address}: delegated, idle for an hour")
            except Exception as e:
                log(f"watchdog failed: {e}")


# Turn baselines (v18): when a terminal starts working, its cwd's tree is snapshotted with
# `git stash create` (a commit of the tracked changes; the worktree, index and branches are not
# touched) and kept under refs/bergr/turns/<name>, latest only. The list of untracked files at that
# moment goes into a blob under refs/bergr/turns-untracked/<name> (the app reads both over git) and
# into turns/<name>.json beside push.json. The finished alert says what the turn changed.
GIT_TIMEOUT = 1.0
TURN_REF = "refs/bergr/turns/"
TURN_UNTRACKED_REF = "refs/bergr/turns-untracked/"


def ref_name(address):
    """The address as a ref component; the app (ChangesModel.turnRefName) does the same."""
    name = re.sub(r"[^A-Za-z0-9_-]", "_", address)
    return name or "_"


def _git(cwd, args, timeout=GIT_TIMEOUT, stdin=None):
    """Stdout of `git -C cwd args`, or None on any failure or timeout."""
    try:
        out = subprocess.run(["git", "-C", cwd] + args, input=stdin, capture_output=True, text=True,
                             timeout=timeout, env=dict(os.environ, GIT_OPTIONAL_LOCKS="0"), **NO_WINDOW)
    except (OSError, subprocess.SubprocessError, ValueError):
        return None
    return out.stdout if out.returncode == 0 else None


def untracked_files(cwd, timeout=GIT_TIMEOUT):
    out = _git(cwd, ["ls-files", "--others", "--exclude-standard"], timeout)
    return None if out is None else [l for l in out.split("\n") if l]


def turns_dir(config_path=None):
    return os.path.join(os.path.dirname(config_path or default_config_path()), "turns")


def record_turn_baseline(address, cwd, config_path=None, timeout=GIT_TIMEOUT):
    """Snapshots `cwd` as the baseline for `address`'s new turn. Returns the sha, or None (not a
    repo, no commits, git failed or timed out)."""
    if not cwd or not os.path.isdir(cwd):
        return None
    head = _git(cwd, ["rev-parse", "--verify", "-q", "HEAD"], timeout)
    if head is None:
        return None
    snap = _git(cwd, ["stash", "create"], timeout)
    if snap is None:
        return None
    sha = snap.strip() or head.strip()  # empty output: a clean tree
    name = ref_name(address)
    if _git(cwd, ["update-ref", TURN_REF + name, sha], timeout) is None:
        return None
    untracked = untracked_files(cwd, timeout) or []
    blob = _git(cwd, ["hash-object", "-w", "--stdin"], timeout, stdin="\n".join(untracked) + "\n" if untracked else "")
    if blob:
        _git(cwd, ["update-ref", TURN_UNTRACKED_REF + name, blob.strip()], timeout)
    try:
        d = turns_dir(config_path)
        os.makedirs(d, exist_ok=True)
        with open(os.path.join(d, name + ".json"), "w") as f:
            json.dump({"sha": sha, "cwd": cwd, "untracked": untracked}, f)
    except OSError as e:
        log(f"could not save turn baseline: {e}")
    return sha


def turn_stat(address, cwd, config_path=None, timeout=GIT_TIMEOUT):
    """'4 files, +120 \u221218' for what changed since the turn's baseline, or None (no repo, no
    baseline, nothing changed, timeout)."""
    name = ref_name(address)
    try:
        with open(os.path.join(turns_dir(config_path), name + ".json")) as f:
            saved = json.load(f)
        before = set(saved.get("untracked") or [])
        # The baseline's own folder: an agent's work folder can differ from the terminal's.
        if isinstance(saved.get("cwd"), str) and os.path.isdir(saved["cwd"]):
            cwd = saved["cwd"]
    except (OSError, ValueError, AttributeError):
        before = set()
    if not cwd or not os.path.isdir(cwd):
        return None
    start = time.monotonic()
    short = _git(cwd, ["diff", "--shortstat", TURN_REF + name], timeout)
    if short is None:
        return None
    left = max(timeout - (time.monotonic() - start), 0.2)
    now = untracked_files(cwd, left)
    new = len(set(now or []) - before)
    m = re.search(r"(\d+) files? changed", short)
    files = (int(m.group(1)) if m else 0) + new
    plus = re.search(r"(\d+) insertions?", short)
    minus = re.search(r"(\d+) deletions?", short)
    if not files:
        return None
    return f"{files} file{'s' if files != 1 else ''}, +{plus.group(1) if plus else 0} \u2212{minus.group(1) if minus else 0}"


def _hc_terminal(address, timeout=2.0):
    """herdr-core's record of one terminal (`hc get`), or None."""
    try:
        out = subprocess.run(["hc", "get", address], capture_output=True, text=True, timeout=timeout, **NO_WINDOW)
        return json.loads(out.stdout) if out.returncode == 0 else None
    except (OSError, subprocess.SubprocessError, ValueError):
        return None


def claude_tail(pid, home=None):
    """The last ~256 KB of a Claude Code process's conversation, as lines; None when not found."""
    base = os.path.join(home or os.path.expanduser("~"), ".claude")
    try:
        with open(os.path.join(base, "sessions", f"{int(pid)}.json")) as f:
            sid = json.JSONDecoder().raw_decode(f.read().strip())[0].get("sessionId")
    except (OSError, ValueError, TypeError, AttributeError):
        return None
    if not isinstance(sid, str) or not re.fullmatch(r"[A-Za-z0-9_-]+", sid):
        return None
    files = glob.glob(os.path.join(base, "projects", "*", sid + ".jsonl"))
    if not files:
        return None
    try:
        with open(files[0], "rb") as f:
            f.seek(0, os.SEEK_END)
            f.seek(max(f.tell() - 262144, 0))
            lines = f.read().decode("utf-8", "replace").split("\n")
    except OSError:
        return None
    return lines


BLOCKED = "Permission for this action was denied by the Claude Code auto mode classifier."


def claude_blocked(pid, home=None):
    """The command of the last call Claude's auto mode blocked in its latest turn and that hasn't
    run since (approved in /permissions it runs again with the same input); None otherwise."""
    calls, blocked = {}, None
    for line in claude_tail(pid, home) or []:
        if '"tool_use"' not in line and '"tool_result"' not in line and '"user"' not in line:
            continue
        try:
            d = json.loads(line)
        except ValueError:
            continue
        content = (d.get("message") or {}).get("content") if isinstance(d, dict) else None
        if d.get("type") == "user" and isinstance(content, str) and not content.startswith("<"):
            blocked = None  # a new turn
        for b in content if isinstance(content, list) else []:
            if not isinstance(b, dict):
                continue
            if b.get("type") == "tool_use":
                key = (b.get("name") or "") + json.dumps(b.get("input"), sort_keys=True)
                if blocked and blocked[0] == key:
                    blocked = None
                calls[b.get("id")] = (key, b.get("input") if isinstance(b.get("input"), dict) else {})
            elif b.get("type") == "tool_result":
                text = b.get("content")
                if isinstance(text, list):
                    text = " ".join(x.get("text", "") for x in text if isinstance(x, dict))
                if isinstance(text, str) and text.startswith(BLOCKED) and b.get("tool_use_id") in calls:
                    key, inp = calls[b["tool_use_id"]]
                    blocked = (key, str(inp.get("command") or inp.get("description") or inp.get("file_path") or "a tool call"))
    return blocked[1] if blocked else None


def claude_folder(pid, home=None):
    """The folder a Claude Code process is working in now: its conversation records the current
    folder on every line (a `cd` in its shell moves it), while the process and the terminal stay
    where they started (often the home folder). None when it can't be told."""
    lines = claude_tail(pid, home)
    if lines is None:
        return None
    for line in reversed(lines):
        if '"cwd"' not in line:
            continue
        try:
            cwd = json.loads(line).get("cwd")
        except (ValueError, AttributeError):
            continue
        if isinstance(cwd, str) and os.path.isdir(cwd):
            return cwd
    return None


def blocked_command(address):
    """claude_blocked for the Claude Code running in this terminal, else None."""
    term = _hc_terminal(address) or {}
    fg = term.get("foreground") if isinstance(term.get("foreground"), dict) else {}
    program = " ".join(str(x) for x in (fg.get("argv") or [])[:1]).lower()
    status = term.get("status") if isinstance(term.get("status"), dict) else {}
    named = " ".join(str(x or "") for x in (term.get("agent"), status.get("app"), fg.get("name"))).lower()
    if not fg.get("pid") or ("claude" not in program and "claude" not in named):
        return None
    try:
        return claude_blocked(fg["pid"])
    except Exception:
        return None


def turn_folder(address, fallback):
    """Where a turn's changes happen: a Claude agent's current folder, else the program's or
    terminal's folder."""
    term = _hc_terminal(address) or {}
    fg = term.get("foreground") if isinstance(term.get("foreground"), dict) else {}
    pid = fg.get("pid")
    program = " ".join(str(x) for x in (fg.get("argv") or [])[:1]).lower()
    status = term.get("status") if isinstance(term.get("status"), dict) else {}
    named = " ".join(str(x or "") for x in (term.get("agent"), status.get("app"), fg.get("name"))).lower()
    if pid and ("claude" in program or "claude" in named):
        found = claude_folder(pid)
        if found:
            return found
    return _text(fg.get("cwd")) or _text(term.get("cwd")) or fallback


def baseline_turn(address, cwd):
    record_turn_baseline(address, turn_folder(address, cwd))


def started_working(prev_state, state):
    """Addresses that went from another known state to working between two states."""
    out = []
    for address, (st, _) in state["last"].items():
        before = prev_state["last"].get(address)
        if st == "working" and before is not None and before[0] != "working":
            out.append(address)
    return out


def log(msg):
    print(f"{time.strftime('%H:%M:%S')} bergr-notify: {msg}", file=sys.stderr, flush=True)


def initial_state():
    """last: address -> last status state seen; sent: (address, turn, state) already pushed."""
    return {"last": {}, "sent": set(), "terms": {}}


def _text(value):
    return value if isinstance(value, str) else ""


# ---- pure functions

def _read_len(buf, i):
    first = buf[i]
    i += 1
    if first < 0x80:
        return first, i
    n = first & 0x7F
    if n == 0 or n > 4:
        raise ValueError("unsupported DER length")
    return int.from_bytes(buf[i:i + n], "big"), i + n


def der_to_raw(der, size=32):
    """DER ECDSA signature (SEQUENCE of two INTEGERs) to raw r || s, each `size` bytes."""
    try:
        if der[:1] != b"\x30":
            raise ValueError("not a DER SEQUENCE")
        _, i = _read_len(der, 1)
        parts = []
        for _ in range(2):
            if der[i:i + 1] != b"\x02":
                raise ValueError("expected INTEGER")
            n, i = _read_len(der, i + 1)
            value = der[i:i + n]
            if len(value) != n:
                raise ValueError("truncated INTEGER")
            i += n
            value = value.lstrip(b"\x00")  # DER pads with 0x00 when the high bit is set
            if len(value) > size:
                raise ValueError("INTEGER too large")
            parts.append(value.rjust(size, b"\x00"))
    except IndexError:
        raise ValueError("truncated signature")
    return b"".join(parts)


def b64url(data):
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode("ascii")


def signing_input(key_id, team_id, now):
    header = b64url(json.dumps({"alg": "ES256", "kid": key_id}, separators=(",", ":")).encode())
    claims = b64url(json.dumps({"iss": team_id, "iat": int(now)}, separators=(",", ":")).encode())
    return f"{header}.{claims}"


def make_jwt(team_id, key_id, key_path, now):
    unsigned = signing_input(key_id, team_id, now)
    out = subprocess.run(
        ["openssl", "dgst", "-sha256", "-sign", os.path.expanduser(key_path)],
        input=unsigned.encode("ascii"), capture_output=True, timeout=30, **NO_WINDOW)
    if out.returncode != 0:
        raise RuntimeError("openssl sign failed: " + out.stderr.decode("utf-8", errors="replace").strip())
    return unsigned + "." + b64url(der_to_raw(out.stdout))


def format_alert(term, state, machine="", stat=None):
    """(title, body) for a terminal that just became `state` (blocked, error or done)."""
    status = term.get("status") if isinstance(term.get("status"), dict) else {}
    labels = term.get("labels") if isinstance(term.get("labels"), dict) else {}
    app = APP_NAMES.get(_text(status.get("app")), _text(status.get("app")) or "Agent")
    title = {"blocked": f"{app} needs you", "error": f"{app} hit an error"}.get(state, f"{app} finished")
    if machine:
        title += f" on {machine}"
    body = _text(labels.get("where")) or _text(term.get("title"))
    msg = _text(status.get("msg"))
    if state == "done" and msg:
        msg = last_sentences(msg)
        room = BODY_MAX - len(body) - 3 if body else BODY_MAX
        if len(msg) > room:  # keep the end of what the agent said
            msg = "…" + msg[-max(room - 1, 20):]
    if msg:
        body = f"{body} — {msg}" if body else msg
    kind = status.get("kind")
    if state == "blocked" and kind in KINDS:
        body = f"{body} ({kind})" if body else f"({kind})"
    suffix = f" · {stat}" if stat and state == "done" else ""
    if len(body) > BODY_MAX - len(suffix):
        body = body[:BODY_MAX - len(suffix) - 1] + "…"
    return title, body + suffix


def alert_question(term, state):
    """The question a blocked agent asks, for the alert's answer buttons: {"title", "options",
    "keys"} or None. The helper only sees `hc events`, not the screen, so only a permission prompt
    (status kind "permission") is reliable: Yes / No, answered by key. Other questions (kind
    "question") have their options only on the screen, so they get no buttons."""
    if state != "blocked":
        return None
    status = term.get("status") if isinstance(term.get("status"), dict) else {}
    if status.get("kind") != "permission":
        return None
    title = _text(status.get("msg")) or _text(status.get("title")) or "Needs approval"
    # A dangerous command gets no approve buttons: it has to be answered in the app.
    if dangerous_reason(_text(status.get("msg")) + "\n" + _text(status.get("title"))):
        return None
    return {"title": title[:200], "options": ["Yes", "No"], "keys": True}


def alert_answers(cfg, alert):
    """The alert's answer buttons, unless its question matches an "always ask" pattern."""
    q = alert.get("q")
    if q and ask_match(_text(q.get("title")) + "\n" + _text(alert.get("title")) + "\n" + _text(alert.get("body")),
                       device_ask_patterns(cfg)):
        return None
    return q


def apns_payload(title, body, address, host, state=None):
    payload = {
        "aps": {
            "alert": {"title": title, "body": body},
            "sound": "default",
            "thread-id": address,
        },
        "address": address,
        "host": host,
    }
    if state in URGENCY:
        payload["aps"]["interruption-level"] = URGENCY[state]
    return payload


def apply_event(terms, line):
    """Folds one `hc events` line into `terms` (address -> terminal record). The stream starts
    with a snapshot ({"terminals": [...]}), then sends one JSON-RPC notification per change
    ({"method": "event", "params": {"type", "terminal", "data"}}), a heartbeat every 15 s, and
    "missed" with a fresh snapshot after falling behind. Returns the new map, or None when the
    line changes nothing (heartbeats, unknown methods)."""
    msg = json.loads(line)
    if not isinstance(msg, dict):
        raise ValueError("not an object")
    if "terminals" in msg or msg.get("method") == "missed":
        terminals = msg["terminals"] if "terminals" in msg else (msg.get("params") or {}).get("terminals")
        if not isinstance(terminals, list):
            raise ValueError("terminals is not a list")
        return {t["address"]: t for t in terminals if isinstance(t, dict) and isinstance(t.get("address"), str)}
    if msg.get("method") != "event":
        return None
    p = msg.get("params") or {}
    kind, address, data = p.get("type"), p.get("terminal"), p.get("data")
    if not isinstance(address, str):
        return None
    terms = dict(terms)
    data = data if isinstance(data, dict) else {}
    if kind in ("created", "restarted"):
        terms[address] = data
        return terms
    if kind == "removed":
        terms.pop(address, None)
        return terms
    term = dict(terms.get(address) or {"address": address})
    if kind == "status":
        term["status"] = data.get("status")
        # When it last changed, as herdr-core's own records keep it (status_ms): the change
        # events don't carry a time, so it's the time the change arrived.
        term["status_ms"] = int(time.time() * 1000)
    elif kind == "turn":
        term["turn"] = data.get("turn")
    elif kind == "labels":
        record = data.get("record")
        if isinstance(record, dict):
            term = dict(record)
        else:
            term["labels"] = data.get("labels") or {}
    elif kind == "title":
        term["title"] = data.get("title")
    else:
        return None
    terms[address] = term
    return terms


# Terminals already logged for a non-integer turn (logged once each).
_BAD_TURN_LOGGED = set()


QUIET_CHILD_APPS = ("claude", "codex", "agy", "antigravity")


def reports_to_parent(term, terms):
    """A recognised agent (by status.app) started by a terminal that is still live: its parent
    gets its report, so its "finished" alert is left out (blocked and error still alert). The
    same rule as AgentNotifier.reportsToParent in the app."""
    parent = term.get("parent")
    if not isinstance(parent, str) or not parent or parent == term.get("address"):
        return False
    status = term.get("status") if isinstance(term.get("status"), dict) else {}
    app = _text(status.get("app")).lower()
    if not app.startswith(QUIET_CHILD_APPS):
        return False
    p = terms.get(parent)
    return isinstance(p, dict) and p.get("state") == "live"


def alerts_for(prev_state, line, machine=""):
    """Processes one `hc events` line. Returns (new_state, alerts); alerts are dicts with
    address, turn, state, title, body. A malformed line leaves the state unchanged."""
    prev = prev_state if prev_state is not None else initial_state()
    try:
        terms = apply_event(prev.get("terms", {}), line)
        if terms is None:
            return prev, []
        terminals = list(terms.values())
        if not isinstance(terminals, list):
            raise ValueError("terminals is not a list")
    except (ValueError, KeyError, TypeError) as e:
        log(f"ignoring malformed event line: {e}")
        return prev, []

    last = dict(prev["last"])
    sent = set(prev["sent"])
    present = set()
    alerts = []
    for term in terminals:
        if not isinstance(term, dict):
            continue
        address = term.get("address")
        if not isinstance(address, str) or not address:
            continue
        present.add(address)
        status = term.get("status") if isinstance(term.get("status"), dict) else {}
        state = status.get("state")
        turn_now = term.get("turn")
        known = address in last
        # herdr-core can report "done" before the turn number moves on, so a new turn while
        # still blocked/done counts as a change too.
        changed = known and (state != last[address][0] or (turn_now != last[address][1] and state in ALERT_STATES))
        last[address] = (state, turn_now)
        if not changed or state not in ALERT_STATES or term.get("notify") is False:
            continue
        # Another machine's terminal ("box/t2"): this core follows it too, but that machine's own
        # helper alerts for it. Alerting here as well sent every alert twice.
        if "/" in address:
            continue
        # A sub-agent's finish goes to its parent, not the phone. The auto-mode blocked-command
        # alert below still fires: that one needs the user.
        if state == "done" and reports_to_parent(term, terms) and not blocked_command(address):
            continue
        turn = term.get("turn")
        if not isinstance(turn, int) or isinstance(turn, bool):
            if address not in _BAD_TURN_LOGGED:
                _BAD_TURN_LOGGED.add(address)
                log(f"skipping {address}: turn is not an integer ({turn!r})")
            continue
        labels = term.get("labels") if isinstance(term.get("labels"), dict) else {}
        try:
            seen = int(labels.get("herdr.seen") or -1)
        except (TypeError, ValueError):
            seen = -1
        if turn <= seen:
            continue
        key = (address, turn, state)
        if key in sent:
            continue
        sent.add(key)
        stat = turn_stat(address, term.get("cwd")) if state == "done" else None
        title, body = format_alert(term, state, machine, stat)
        # Finished with a call auto mode blocked: say so, so it can be allowed from the chat.
        command = blocked_command(address) if state == "done" else None
        if command:
            title = "Claude: auto mode blocked a command" + (f" on {machine}" if machine else "")
            body = (command if len(command) <= BODY_MAX - 25 else command[:BODY_MAX - 26] + "…") + " · Tap to allow and retry"
        alert = {"address": address, "turn": turn, "state": state, "title": title, "body": body}
        question = alert_question(term, state)
        if question:
            alert["q"] = question
        alerts.append(alert)

    last = {a: s for a, s in last.items() if a in present}
    # A turn from long ago doesn't come back: only the latest ones are remembered.
    sent = {k for k in sent if k[0] in present and k[1] > (last[k[0]][1] if isinstance(last[k[0]][1], int) else 0) - 50}
    return {"last": last, "sent": sent, "terms": terms}, alerts


def parse_reply(raw):
    """The relay's JSON reply as a dict; {} when there is none or it isn't JSON."""
    try:
        answer = json.loads(raw or b"{}")
    except ValueError:
        return {}
    return answer if isinstance(answer, dict) else {}


class Heartbeat:
    """Every 5 minutes tells each relay "this machine is alive" (/v1/heartbeat). While agents work (and
    the phone wants error alerts) the beat carries a sealed "went quiet" alert the relay sends only if
    the beats stop. Nothing else about this machine reaches the relay."""
    INTERVAL, RETRY_DELAY = 300, 30

    def __init__(self):
        self.devices = {}  # device id -> {"at", "retry"}

    def request(self, device, terms, host, now):
        """(url, headers, body bytes) for the next beat."""
        body = {}
        if device.get("errors") is not False:
            working = working_count(terms)
            if working > 0:
                try:
                    plural = "agent was" if working == 1 else "agents were"
                    body["quiet"] = encrypt_alert(
                        device_key_bytes(device), device["machine"], "Bergr",
                        f"{host[:100]} went quiet while {working} {plural} working", "", "quiet", now=now)
                except Exception as e:
                    log(f"quiet alert sealing failed ({type(e).__name__}); beating without it")
        headers = {"authorization": "Bearer " + device["credential"], "content-type": "application/json",
                   "user-agent": "bergr-notify"}
        return device["relay"].rstrip("/") + "/v1/heartbeat", headers, json.dumps(body).encode("utf-8")

    def beat(self, device, terms, host, now):
        """Returns True when a beat was sent. A failed one is tried again after RETRY_DELAY."""
        d = self.devices.setdefault(str(device.get("id") or device.get("machine")), {"at": 0, "retry": 0})
        if now < d["at"] + self.INTERVAL or now < d["retry"]:
            return False
        url, headers, data = self.request(device, terms, host, now)
        req = urllib.request.Request(url, data=data, method="POST", headers=headers)
        try:
            with urllib.request.urlopen(req, timeout=10) as resp:
                if resp.status != 200:
                    raise RuntimeError(f"HTTP {resp.status}")
                resp.read()
        except Exception as e:
            log(f"heartbeat failed: {e}")
            d["retry"] = now + self.RETRY_DELAY
            return False
        d["at"], d["retry"] = now, 0
        return True


# ---- I/O

class ConfigWatcher:
    def __init__(self, path):
        self.path = path
        self.mtime = None
        self.config = None
        self.warned = False

    def get(self):
        try:
            mtime = os.stat(self.path).st_mtime_ns
        except OSError:
            if not self.warned:
                log(f"no {self.path}; not sending pushes")
                self.warned = True
            self.mtime = self.config = None
            return None
        if mtime != self.mtime:
            self.mtime = mtime
            try:
                with open(self.path, encoding="utf-8") as f:
                    self.config = json.load(f)
                if not isinstance(self.config, dict):
                    raise ValueError("not a JSON object")
                log(f"loaded {self.path}")
            except (OSError, ValueError) as e:
                log(f"cannot read {self.path}: {e}")
                self.config = None
        return self.config


def apns_key(apns, sandbox):
    """The key for one environment. Apple recommends separate keys: "sandbox" and "production"
    entries ({key_id, key_path}) under apns; a top-level key_id/key_path serves both."""
    env = apns.get("sandbox" if sandbox else "production")
    key = env if isinstance(env, dict) else apns
    return {"team_id": apns["team_id"], "key_id": key["key_id"], "key_path": key["key_path"]}


class JwtCache:
    """One token per key, reused for 50 minutes as Apple asks."""
    def __init__(self):
        self.tokens = {}

    def get(self, apns, now):
        key = (apns["team_id"], apns["key_id"], apns["key_path"])
        token, issued = self.tokens.get(key, (None, 0))
        if token is None or now - issued >= JWT_TTL:
            token = make_jwt(apns["team_id"], apns["key_id"], apns["key_path"], now)
            self.tokens[key] = (token, now)
        return token


def send_apns(cfg, device, title, body, address, host, jwt_cache, now, state=None):
    token = jwt_cache.get(apns_key(cfg["apns"], bool(device.get("sandbox"))), now)
    server = "api.sandbox.push.apple.com" if device.get("sandbox") else "api.push.apple.com"
    url = f"https://{server}/3/device/{device['token']}"
    payload = json.dumps(apns_payload(title, body, address, host, state)).encode("utf-8")
    cmd = ["curl", "--http2", "-sS", "-o", "NUL" if os.name == "nt" else "/dev/stderr", "-w", "%{http_code}", url,
           "-H", f"authorization: bearer {token}",
           "-H", f"apns-topic: {device['bundle_id']}",
           "-H", "apns-push-type: alert",
           "-H", f"apns-collapse-id: {address}",
           "-H", "content-type: application/json",
           "--data-binary", "@-"]
    res = subprocess.run(cmd, input=payload, capture_output=True, timeout=30, **NO_WINDOW)
    code = res.stdout.decode("ascii", errors="replace").strip()
    if res.returncode != 0 or code != "200":
        detail = res.stderr.decode("utf-8", errors="replace").strip()[:300]
        raise RuntimeError(f"APNs HTTP {code or '?'} (curl exit {res.returncode}) {detail}")


def send_ntfy(cfg, title, body, address):
    def header(value):
        return value.encode("latin-1", "replace").decode("latin-1")  # urllib sends headers as latin-1
    req = urllib.request.Request(
        cfg["ntfy"]["url"], data=body.encode("utf-8"), method="POST",
        headers={"Title": header(title), "User-Agent": f"bergr-notify/{VERSION}",
                 "Click": "bergr://terminal/" + urllib.parse.quote(address, safe="")})
    with urllib.request.urlopen(req, timeout=15) as resp:
        resp.read()


def _hmac(key, data):
    return hmac.new(key, data, hashlib.sha256).digest()


def _keystream(enc, nonce, length):
    return b"".join(_hmac(enc, nonce + i.to_bytes(4, "big")) for i in range((length + 31) // 32))


ENV_ALERT, ENV_ANSWER, PAD = 4, 5, 256
MAX_ENVELOPE = 3000


def _machine_keys(key_bytes):
    """(enc, mac) from the 64-byte machine key: enc = key[0:32], mac = key[32:64]."""
    if len(key_bytes) != 64:
        raise ValueError("machine key must be 64 bytes")
    return key_bytes[:32], key_bytes[32:]


def _tag(mac, ver, nonce, ad, cipher):
    return _hmac(mac, bytes([ver]) + nonce + len(ad).to_bytes(4, "big") + ad + cipher)


def alert_ad(machine):
    return b"bergr-v3-alert\x00" + machine.encode("utf-8")


def answer_ad(machine, answer_id):
    return b"bergr-v3-answer\x00" + machine.encode("utf-8") + b"\x00" + answer_id.encode("utf-8")


def seal(key_bytes, ver, ad, content, nonce=None):
    """docs/push-v3.md envelope: base64([ver] || nonce || ciphertext || tag). The plaintext is compact
    sorted-key JSON padded with spaces to a multiple of 256 bytes. Raises ValueError when it can't."""
    enc, mac = _machine_keys(key_bytes)
    nonce = os.urandom(16) if nonce is None else bytes(nonce)
    if len(nonce) != 16:
        raise ValueError("nonce must be 16 bytes")
    plain = json.dumps(content, ensure_ascii=False, separators=(",", ":"), sort_keys=True).encode("utf-8")
    plain += b" " * (-len(plain) % PAD)
    cipher = bytes(x ^ y for x, y in zip(plain, _keystream(enc, nonce, len(plain))))
    e = base64.b64encode(bytes([ver]) + nonce + cipher + _tag(mac, ver, nonce, ad, cipher)).decode("ascii")
    if len(e) > MAX_ENVELOPE:
        raise ValueError("envelope too long")
    return e


def open_envelope(key_bytes, ver, ad, e):
    """The JSON object in an envelope; ValueError when it is malformed, changed, or bound to another ad."""
    enc, mac = _machine_keys(key_bytes)
    if not isinstance(e, str) or len(e) > MAX_ENVELOPE:
        raise ValueError("bad envelope")
    blob = base64.b64decode(e, validate=True)
    if len(blob) < 1 + 16 + 32 or blob[0] != ver:
        raise ValueError("bad envelope")
    nonce, cipher, tag = blob[1:17], blob[17:-32], blob[-32:]
    if not hmac.compare_digest(_tag(mac, ver, nonce, ad, cipher), tag):
        raise ValueError("bad tag")
    content = json.loads(bytes(x ^ y for x, y in zip(cipher, _keystream(enc, nonce, len(cipher)))))
    if not isinstance(content, dict):
        raise ValueError("bad envelope")
    return content


def collapse_id(key_bytes, kind, address):
    """The relay's apns-collapse-id for this alert: a finished agent never replaces a pending question."""
    _, mac = _machine_keys(key_bytes)
    return b64url(_hmac(mac, f"bergr-v3-collapse|{kind}|{address}".encode("utf-8")))[:22]


def encrypt_alert(key_bytes, machine, title, body, address="", kind="alert", q=None, a=None,
                  now=None, event_id=None, nonce=None):
    """A sealed v3 alert (ver 0x04). Alerts expire in an hour, quiet ones in a day."""
    now = int(time.time() if now is None else now)
    content = {"t": title[:100], "b": body[:400], "addr": address[:64], "k": kind,
               "i": event_id or os.urandom(16).hex(), "x": now + (86400 if kind == "quiet" else 3600)}
    if q:
        content["q"] = q  # {"title", "options" (up to 4), "keys"}: the phone's answer buttons
        if a:
            content["a"] = a  # the answerID: the buttons answer through the relay, without opening the app
    return seal(key_bytes, ENV_ALERT, alert_ad(machine), content, nonce)


def decrypt_alert(key_bytes, machine, e):
    """Inverse of encrypt_alert (for tests)."""
    return open_envelope(key_bytes, ENV_ALERT, alert_ad(machine), e)


def device_key_bytes(device):
    return base64.b64decode(device["key"], validate=True)


def relay_request(device, title, body, address, host, state=None, q=None, a=None, now=None, nonce=None):
    """(url, headers, body bytes) for a push through the relay, or None when the alert can't be sealed
    (it is then skipped, never sent in the clear). Body: {e, c, level?}; the relay sees no text."""
    try:
        key = device_key_bytes(device)
        machine = device["machine"]
        e = encrypt_alert(key, machine, title, body, address, "health" if address == "health" else "alert",
                          q=q, a=a, now=now, nonce=nonce)
        c = collapse_id(key, "question" if q else "alert", address[:64])
    except Exception as err:
        log(f"alert sealing failed ({type(err).__name__}); alert skipped")
        return None
    payload = {"e": e, "c": c}
    if state in URGENCY:
        payload["level"] = URGENCY[state]
    # Cloudflare turns away Python's default User-Agent (error 1010), so name ourselves.
    headers = {"authorization": "Bearer " + device["credential"], "content-type": "application/json",
               "user-agent": "bergr-notify"}
    return device["relay"].rstrip("/") + "/v1/push", headers, json.dumps(payload).encode("utf-8")


def send_relay(device, title, body, address, host, state=None, q=None, a=None):
    """Sends one push through the device's relay."""
    request = relay_request(device, title, body, address, host, state, q, a)
    if request is None:
        raise RuntimeError("could not seal the alert; skipped")
    url, headers, data = request
    req = urllib.request.Request(url, data=data, method="POST", headers=headers)
    try:
        with urllib.request.urlopen(req, timeout=15) as resp:
            resp.read()
    except urllib.error.HTTPError as e:
        if e.code == 410:
            raise RuntimeError("the phone is no longer registered (turn push alerts off and on again in Bergr)")
        raise RuntimeError(f"relay HTTP {e.code}")


def send_alert(cfg, title, body, address, host, jwt_cache, state=None, q=None, a=None):
    """Sends one alert to every device (through its relay, or straight to APNs with a key on this
    machine) or to the ntfy topic. Returns the successful sends."""
    mode = cfg.get("mode", "apns")
    sent = 0
    devices = [d for d in cfg.get("devices") or [] if isinstance(d, dict)]
    # Devices registered through a relay carry its address, a helper credential and this machine's key.
    # A device with "alerts": false wants no notifications.
    def wanted(d):
        verdict = prefs_verdict(d.get("prefs"), state, address)
        if verdict == "quiet" and _drop_path and d.get("alerts", True) is not False:
            record_quiet_drop(_drop_path, d, state, address, title)
        return verdict == "send"

    for device in [d for d in devices if d.get("relay") and d.get("credential") and d.get("alerts", True) is not False
                   and wanted(d)]:
        try:
            send_relay(device, title, body, address, host, state, q, a)
            sent += 1
        except Exception as e:
            log(f"push to {device.get('name', 'device')} through the relay failed: {e}")
    cfg = dict(cfg, devices=[d for d in devices if not d.get("relay")])
    if mode == "apns":
        now = int(time.time())
        for device in cfg.get("devices") or []:
            if isinstance(device, dict) and not wanted(device):
                continue
            try:
                send_apns(cfg, device, title, body, address, host, jwt_cache, now, state)
                sent += 1
            except Exception as e:
                name = device.get("name", "device") if isinstance(device, dict) else "device"
                log(f"push to {name} failed: {e}")
    elif mode == "ntfy":
        try:
            send_ntfy(cfg, title, body, address)
            sent += 1
        except Exception as e:
            log(f"ntfy push failed: {e}")
    else:
        log(f"unknown push mode {mode!r}")
    return sent


# Tidy up (v34): closes chats that have been idle for the hours chosen in Bergr (off by default), to
# free their memory. The conversation stays on disk, and closed.json next to push.json says how to
# reopen it. The choice is the machine's (tidy.json), not a phone's: several phones share a machine.
# Whatever can't be told for sure leaves the chat open.
TIDY_HOURS = (24, 72, 168)
TIDY_KEEP = "bergr.keep"
TIDY_QUIET = 3600
TIDY_KEPT = 200
CONVERSATION_ID = re.compile(r"[A-Za-z0-9][A-Za-z0-9_-]{7,80}")


def tidy_path(name, config_path=None):
    return os.path.join(os.path.dirname(config_path or default_config_path()), name)


def read_json(path, fallback):
    """The file's JSON; `fallback` when there is no such file. Anything else raises."""
    try:
        with open(path, encoding="utf-8") as f:
            return json.load(f)
    except FileNotFoundError:
        return fallback


def write_private(path, value):
    os.makedirs(os.path.dirname(path), mode=0o700, exist_ok=True)
    tmp = f"{path}.{os.getpid()}.{threading.get_ident()}.tmp"
    with os.fdopen(os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "w", encoding="utf-8") as f:
        json.dump(value, f)
    os.replace(tmp, path)


class TidyLock:
    """One at a time on this machine: the service, and what the phones run over SSH."""

    def __init__(self, path=None, wait=30):
        self.path, self.wait, self.file = path or tidy_path("tidy.lock"), wait, None

    def __enter__(self):
        os.makedirs(os.path.dirname(self.path), mode=0o700, exist_ok=True)
        self.file = open(self.path, "a+")
        end = time.time() + self.wait
        while True:
            try:
                if os.name == "nt":
                    import msvcrt
                    self.file.seek(0)
                    msvcrt.locking(self.file.fileno(), msvcrt.LK_NBLCK, 1)
                else:
                    import fcntl
                    fcntl.flock(self.file, fcntl.LOCK_EX | fcntl.LOCK_NB)
                return self
            except OSError:
                if time.time() > end:
                    self.file.close()
                    raise RuntimeError("another tidy up is running")
                time.sleep(0.2)

    def __exit__(self, *_):
        if os.name == "nt":
            import msvcrt
            self.file.seek(0)
            msvcrt.locking(self.file.fileno(), msvcrt.LK_UNLCK, 1)
        self.file.close()


def tidy_hours(config_path=None):
    try:
        hours = read_json(tidy_path("tidy.json", config_path), {}).get("hours")
    except (OSError, ValueError, AttributeError):
        return 0
    return hours if hours in TIDY_HOURS else 0


def agent_kind(term):
    app = _text((term.get("status") if isinstance(term.get("status"), dict) else {}).get("app")).lower()
    return "claude" if app.startswith("claude") else "codex" if app.startswith("codex") \
        else "antigravity" if app.startswith(("agy", "antigravity")) else None


def process_files(pid):
    """The files this process and its children have open."""
    pids, kids = [pid], {}
    out = subprocess.run(["ps", "-A", "-o", "pid=,ppid="], capture_output=True, text=True, timeout=10).stdout
    for row in out.splitlines():
        parts = row.split()
        if len(parts) == 2:
            kids.setdefault(int(parts[1]), []).append(int(parts[0]))
    for p in pids:
        pids += kids.get(p, [])
    if not os.path.isdir("/proc"):
        out = subprocess.run(["lsof", "-Fn", "-p", ",".join(map(str, pids))], capture_output=True, text=True, timeout=10).stdout
        return [l[1:] for l in out.splitlines() if l.startswith("n")]
    files = []
    for p in pids:
        try:
            for fd in os.listdir(f"/proc/{p}/fd"):
                files.append(os.readlink(f"/proc/{p}/fd/{fd}"))
        except OSError:
            pass
    return files


def codex_main(path):
    try:
        with open(path, "rb") as f:
            meta = json.loads(f.readline()).get("payload") or {}
    except (OSError, ValueError, AttributeError):
        return False
    return meta.get("thread_source") in (None, "user") and not meta.get("parent_thread_id") \
        and "subagent" not in str(meta.get("source") or "")


def conversation(term, home=None, files=process_files):
    """(id, file) of the conversation this terminal's agent has open now; None unless there is exactly
    one answer. An empty file name: nobody has written in it yet. What it was started with isn't enough: the agent can switch conversations."""
    home = home or os.path.expanduser("~")
    kind, fg = agent_kind(term), term.get("foreground") if isinstance(term.get("foreground"), dict) else {}
    pid = fg.get("pid")
    if not kind or not isinstance(pid, int):
        return None
    if kind == "claude":
        try:
            with open(os.path.join(home, ".claude", "sessions", f"{pid}.json"), encoding="utf-8") as f:
                sid = json.JSONDecoder().raw_decode(f.read().strip())[0].get("sessionId")
        except (OSError, ValueError, AttributeError):
            return None
        if not isinstance(sid, str) or not CONVERSATION_ID.fullmatch(sid):
            return None
        found = glob.glob(os.path.join(home, ".claude", "projects", "*", f"{sid}.jsonl"))
        if not found and term.get("turn") == 0:
            return sid, ""  # never used: nothing to keep
        return (sid, found[0]) if len(found) == 1 else None
    found, present = {}, set()
    opened = [f.replace("\\", "/") for f in files(pid)]
    for path in opened:
        name = os.path.basename(path)
        if kind == "codex":
            m = re.fullmatch(r"rollout-.*?([0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12})\.jsonl", name)
            if m and "/.codex/sessions/" in path and codex_main(path):
                found[m.group(1)] = path
        elif "/antigravity-cli/conversations/" in path:
            m = re.fullmatch(r"([A-Za-z0-9_-]+)\.db(?:-wal|-shm)?", name)
            if m and CONVERSATION_ID.fullmatch(m.group(1)):
                found[m.group(1)] = os.path.join(os.path.dirname(path), m.group(1) + ".db")
        elif "/antigravity-cli/presence/" in path and name.endswith(".lock") and CONVERSATION_ID.fullmatch(name[:-5]):
            present.add(name[:-5])
    if present:
        # Antigravity (CLI 1.6.1) holds a lock named after the conversation it's in, and only that one
        # (v35); the files of earlier ones stay open after /clear, or none is open for a while.
        folder = os.path.join(home, ".gemini", "antigravity-cli", "conversations")
        found = {cid: os.path.join(folder, cid + ".db") for cid in present}
    if not found:
        # Neither keeps its file open all the time: the id it was started with, if that conversation
        # was still written to when the agent last finished (it can have switched to another since).
        since = (term.get("status_ms") or 0) / 1000 - 600
        argv = [str(x) for x in fg.get("argv") or []]
        flags = ("resume",) if kind == "codex" else ("--conversation", "--resume", "-r")
        ids = [b for a, b in zip(argv, argv[1:]) if a in flags and CONVERSATION_ID.fullmatch(b)]
        if len(ids) == 1:
            where = (".codex", "sessions", "*", "*", "*", f"rollout-*{ids[0]}.jsonl") if kind == "codex" \
                else (".gemini", "antigravity-cli", "conversations", ids[0] + ".db")
            for path in glob.glob(os.path.join(home, *where)):
                if since > 0 and max(os.path.getmtime(p) for p in (path, path + "-wal") if os.path.exists(p)) >= since:
                    found[ids[0]] = path
    return next(iter(found.items())) if len(found) == 1 and os.path.isfile(next(iter(found.values()))) else None


def typed_text(lines):
    """Whether the agent's input line holds something not sent yet. (Another hint shown there also
    counts, which only leaves the chat open.)"""
    for line in reversed(lines[-14:]):
        m = re.match(r"^[\s│┃|]*[❯›>]\s?(.*?)[\s│┃|]*$", line)
        if m:
            return m.group(1).strip() not in ("", "Ask Codex to do anything")
    return False


class Tidy:
    """What may be closed, and closing it. The machine is asked anew each time."""

    def __init__(self, run=_hc_run, home=None, config_path=None, now=time.time, files=process_files,
                 background=claude_open_tasks, blocked=None):
        self.run, self.home, self.config_path, self.now = lambda args: run(["hc"] + args), home, config_path, now
        self.files, self.background, self.blocked = files, background, blocked or blocked_command
        self.screens = {}  # address -> (digest, since)

    def terminals(self):
        """Every live terminal's full record; raises when herdr-core doesn't answer."""
        listed = json.loads(self.run(["ls"]))["terminals"]
        out = {}
        for t in listed:
            address = t.get("address")
            if isinstance(address, str) and "/" not in address and t.get("state") == "live":
                out[address] = json.loads(self.run(["get", address]))
        return out

    def scheduled(self):
        items = read_json(scheduled_path(self.config_path), [])
        return {i.get("address") for i in items if isinstance(i, dict)}

    def screen(self, address):
        return [l.rstrip() for l in self.run(["read", address]).splitlines()]

    def verdict(self, term, terms, scheduled, hours):
        """(why it stays open or None, its conversation)."""
        status, since = term.get("status") if isinstance(term.get("status"), dict) else {}, term.get("status_ms")
        address = term["address"]
        if (term.get("labels") or {}).get(TIDY_KEEP) == "1":
            return "kept open", None
        if status.get("state") not in ("done", "idle"):
            return "busy", None
        if not isinstance(since, (int, float)) or since <= 0 or self.now() * 1000 - since < hours * 3600 * 1000:
            return "recent", None
        if any(t.get("parent") == address for t in terms.values()):
            return "has helpers", None
        if address in scheduled:
            return "has a scheduled message", None
        found = conversation(term, self.home, self.files)
        if not found:
            return "its conversation couldn't be identified", None
        if agent_kind(term) == "claude":
            tasks = self.background(term["foreground"]["pid"], self.home) if found[1] else {}
            if tasks is None:
                return "its background work couldn't be checked", None
            # A shell that ended with an older Claude Code is never reported as over: after a week it is.
            if any(self.now() - at < 7 * 86400 for at in tasks.values()):
                return "has background work", None
            if self.blocked(address):
                return "waits for a permission", None
        if typed_text(self.screen(address)):
            return "has unsent text", None
        return None, found

    def survey(self, hours):
        """{"close": [...], "skipped": [...]} for every idle agent of this machine."""
        terms, scheduled = self.terminals(), self.scheduled()
        close, skipped = [], []
        for term in terms.values():
            if not agent_kind(term):
                continue
            try:
                why, found = self.verdict(term, terms, scheduled, hours)
            except Exception as e:
                why, found = f"couldn't be checked ({type(e).__name__})", None
            if why in ("busy", "recent"):
                continue
            row = self.row(term, found)
            (skipped if why else close).append(dict(row, why=why) if why else row)
        close.sort(key=lambda r: r["idleSince"])
        return {"close": close, "skipped": skipped}

    @staticmethod
    def row(term, found):
        labels, status = term.get("labels") or {}, term["status"]
        fg = term.get("foreground") or {}
        return {"address": term["address"], "agent": agent_kind(term), "id": found[0] if found else "",
                "file": found[1] if found else "", "folder": _text(fg.get("cwd")) or _text(term.get("cwd")),
                "title": (_text(status.get("title")) or _text(term.get("title")))[:200],
                "space": _text(labels.get("herdr.space")),
                "codeMode": "CLAUDE_CODE_EXPERIMENTAL_CODE_MODE=1" in " ".join(map(str, term.get("argv") or [])),
                "idleSince": int(term.get("status_ms") or 0) // 1000}

    def digest(self, address):
        return hashlib.sha256("\n".join(self.screen(address)).encode("utf-8", "replace")).hexdigest()

    def settled(self, address):
        """For closing on its own: the screen also stood still for an hour (somebody may be reading or typing)."""
        digest = self.digest(address)
        seen = self.screens.get(address)
        if not seen or seen[0] != digest:
            self.screens[address] = seen = (digest, self.now())
        return self.now() - seen[1] >= TIDY_QUIET

    def closed(self):
        """The closed chats, newest first, without those whose conversation is gone."""
        rows = read_json(tidy_path("closed.json", self.config_path), [])
        return [r for r in rows if isinstance(r, dict) and os.path.isfile(_text(r.get("file")))]

    def reopened(self, rows):
        """Those of these conversations that are open again (resumed on the machine itself, say)."""
        ids, live = {r.get("id") for r in rows}, set()
        for path in glob.glob(os.path.join(self.home or os.path.expanduser("~"), ".claude", "sessions", "*.json")):
            try:
                with open(path, encoding="utf-8") as f:
                    sid = json.JSONDecoder().raw_decode(f.read().strip())[0].get("sessionId")
                if sid in ids and os.name != "nt":
                    os.kill(int(os.path.basename(path)[:-5]), 0)
                    live.add(sid)
            except (OSError, ValueError, AttributeError):
                pass
        if ids - live:
            try:
                for term in self.terminals().values():
                    fg = term.get("foreground") if isinstance(term.get("foreground"), dict) else {}
                    live |= ids & {str(x) for x in fg.get("argv") or []}
            except Exception:
                pass
        return live

    def save(self, rows):
        write_private(tidy_path("closed.json", self.config_path), rows[:TIDY_KEPT])

    def claim(self, cid, claimed=True):
        """Marks a closed chat as being opened again, so that no other device opens it too; False when
        one did in the last two minutes or it's open. It stays listed until it's seen open."""
        rows = self.closed()
        row = next((r for r in rows if r.get("id") == cid), None)
        if not row or claimed and (self.now() - (row.get("claimedAt") or 0) < 120 or cid in self.reopened([row])):
            return False
        row["claimedAt"] = self.now() if claimed else 0
        self.save(rows)
        return True

    def close(self, wanted, hours, digests=None):
        """Closes these ({address: conversation id}) if they still may be. Call it holding the lock.
        Written down before the kill: a chat closed and not listed would look lost."""
        closed, kept = [], []
        for address, cid in wanted.items():
            try:
                terms = self.terminals()
                term = terms.get(address)
                why, found = self.verdict(term, terms, self.scheduled(), hours) if term and agent_kind(term) else ("gone", None)
                if not why and found[0] != cid:
                    why = "has another conversation now"
                if not why and digests is not None and self.digest(address) != digests.get(address):
                    why = "in use"
                if why:
                    kept.append({"address": address, "why": why})
                    continue
                row = dict(self.row(term, found), closedAt=int(self.now()))
                before = self.closed()
                if row["file"]:
                    self.save([row] + [r for r in before if r.get("id") != cid])
                try:
                    self.run(["kill", address])
                except Exception:
                    # A kill that timed out may still have worked: only a chat still there is unlisted.
                    if address in self.terminals():
                        self.save(before)
                        raise
                closed.append(row)
            except Exception as e:
                kept.append({"address": address, "why": f"couldn't be closed ({type(e).__name__})"})
        return {"closed": closed, "kept": kept}

    def tick(self):
        hours = tidy_hours(self.config_path)
        if not hours:
            self.screens = {}
            return []
        rows = self.survey(hours)["close"]
        self.screens = {a: v for a, v in self.screens.items() if a in {r["address"] for r in rows}}
        due = {r["address"]: r["id"] for r in rows if self.settled(r["address"])}
        if not due:
            return []
        with TidyLock(tidy_path("tidy.lock", self.config_path)):
            digests = {a: v[0] for a, v in self.screens.items()}
            return self.close(due, hours, digests)["closed"] if tidy_hours(self.config_path) == hours else []


def tidy_command(request, tidy=None):
    """What Bergr asks over SSH: {"do": "status" | "survey" | "close" | "set" | "claim" | "release", ...}."""
    tidy = tidy or Tidy()
    do, hours = request.get("do"), request.get("hours")
    if do in ("survey", "close") and hours not in TIDY_HOURS or do == "set" and hours not in (0,) + TIDY_HOURS:
        raise ValueError("hours")
    if do == "survey":
        return tidy.survey(hours)
    out = {}
    if do != "status":
        with TidyLock(tidy_path("tidy.lock", tidy.config_path)):
            if do == "close":
                out = tidy.close({str(k): str(v) for k, v in dict(request.get("chats") or {}).items()}, hours)
            elif do == "set":
                write_private(tidy_path("tidy.json", tidy.config_path), {"hours": hours})
            elif do in ("claim", "release"):
                out = {"claimed": tidy.claim(request.get("id"), do == "claim")}
            else:
                raise ValueError("do")
    rows = tidy.closed()
    live = tidy.reopened(rows) if rows else set()
    if live:
        with TidyLock(tidy_path("tidy.lock", tidy.config_path)):
            tidy.save([r for r in tidy.closed() if r.get("id") not in live])
    return dict(out, hours=tidy_hours(tidy.config_path), chats=[r for r in rows if r.get("id") not in live])


LOG_MAX = 2 << 20
TURNS_KEPT = 30 * 86400


def trim_log(fd=2, most=LOG_MAX):
    """Keeps the end of a log file nobody else trims (macOS: launchd writes stderr to one for good).
    Only one opened for appending: elsewhere writing would go on at the old position."""
    if os.name == "nt":
        return False
    import fcntl
    import stat
    info = os.fstat(fd)
    if not stat.S_ISREG(info.st_mode) or info.st_size <= most or not fcntl.fcntl(fd, fcntl.F_GETFL) & os.O_APPEND:
        return False
    path = os.path.expanduser("~/Library/Logs/bergr-notify.log") if fd == 2 else fd
    if fd == 2 and not os.path.samestat(info, os.stat(path)):
        return False
    with open(path, "rb", closefd=fd == 2) as f:
        f.seek(-most // 8, os.SEEK_END)
        end = f.read().split(b"\n", 1)[-1]
        os.ftruncate(fd, 0)
        os.write(fd, end)
    return True


def forget_turns(live, config_path=None, now=None, git=_git):
    """Drops the last-turn snapshots of terminals that ended over a month ago: their git refs keep
    the files of that turn from ever being cleaned up."""
    now, gone, live = time.time() if now is None else now, 0, {ref_name(a) for a in live}
    for path in glob.glob(os.path.join(turns_dir(config_path), "*.json")):
        name = os.path.basename(path)[:-5]
        try:
            if name in live or now - os.path.getmtime(path) < TURNS_KEPT:
                continue
            cwd = (read_json(path, {}) or {}).get("cwd")
            if isinstance(cwd, str) and os.path.isdir(cwd):
                if None in [git(cwd, ["update-ref", "-d", ref + name]) for ref in (TURN_REF, TURN_UNTRACKED_REF)]:
                    continue
            os.remove(path)
            gone += 1
        except (OSError, ValueError, AttributeError):
            pass
    return gone


class TidyThread(threading.Thread):
    EVERY = 600

    def housekeep(self, tidy):
        if trim_log():
            log("trimmed this log")
        gone = forget_turns(tidy.terminals())
        if gone:
            log(f"dropped the snapshots of {gone} ended terminals")

    def run(self):
        tidy, kept_at = Tidy(), 0
        while True:
            time.sleep(self.EVERY)
            if time.time() - kept_at > 86400:
                kept_at = time.time()
                try:
                    self.housekeep(tidy)
                except Exception as e:
                    log(f"housekeeping failed: {type(e).__name__}: {e}")
            try:
                for row in tidy.tick():
                    log(f"closed {row['address']}: idle since {time.strftime('%Y-%m-%d %H:%M', time.localtime(row['idleSince']))}")
            except Exception as e:
                log(f"tidy up failed: {type(e).__name__}: {e}")


def run():
    watcher = ConfigWatcher(default_config_path())
    jwt_cache = JwtCache()
    host = socket.gethostname()
    state = initial_state()
    beater = Heartbeat()
    health_at = 0.0
    health_path = health_state_path()
    global _drop_path
    _drop_path = quiet_drops_path()
    quiet_at = 0.0
    awake = KeepAwake()
    atexit.register(awake.release)
    answers_path = remote_answers_path()
    AnswerPoller(watcher, answers_path, host, jwt_cache).start()
    watchdog = Watchdog(host=host)
    shared = {"terms": {}}
    WatchdogThread(watcher, shared, watchdog, host, jwt_cache, answers_path).start()
    TidyThread(daemon=True).start()
    while True:
        try:
            proc = subprocess.Popen(["hc", "events", "--json"], stdout=subprocess.PIPE,
                                    text=True, encoding="utf-8", errors="replace", **NO_WINDOW)
        except OSError as e:
            log(f"cannot run hc events: {e}")
        else:
            try:
                for raw in proc.stdout:
                    line = raw.strip()
                    if not line:
                        continue
                    try:
                        before = state
                        state, alerts = alerts_for(state, line, host)
                        shared["terms"] = state.get("terms", {})
                        for address in started_working(before, state):
                            cwd = (state.get("terms", {}).get(address) or {}).get("cwd")
                            threading.Thread(target=baseline_turn, args=(address, cwd), daemon=True).start()
                    except Exception as e:
                        log(f"could not process event line: {e}")
                        continue
                    cfg = watcher.get()
                    if cfg is None:
                        continue
                    if time.time() - health_at >= HEALTH_INTERVAL:
                        health_at = time.time()
                        try:
                            check_health(cfg, host, jwt_cache, health_path, disk_reading(), battery_reading())
                        except Exception as e:
                            log(f"health check failed: {e}")
                    forget_background({(t.get("foreground") or {}).get("pid") for t in shared["terms"].values()})
                    wanted = keep_awake_wanted(cfg)
                    awake.update(working_count(state.get("terms", {})) if wanted else 0, wanted)
                    if time.time() - quiet_at >= QUIET_INTERVAL:
                        quiet_at = time.time()
                        try:
                            flush_quiet_drops(cfg, host, jwt_cache, _drop_path)
                        except Exception as e:
                            log(f"quiet-hours summary failed: {e}")
                    # Every line (a change, or the 15 s tick): a heartbeat may be due (every 5 minutes).
                    for device in cfg.get("devices") or []:
                        if isinstance(device, dict) and device.get("relay") and device.get("credential"):
                            beater.beat(device, state.get("terms", {}), host, time.time())
                    if not alerts:
                        continue
                    for a in alerts:
                        done = auto_answer(cfg, a["address"]) if a["state"] == "blocked" else None
                        if done:
                            command, rule, term = done
                            log(f"auto-approved for {a['address']}")
                            record_auto_answer(auto_log_path(), command, rule, term)
                            # Quiet (passive, like a finished agent): nothing to do.
                            send_alert(cfg, f"Auto-approved `{command}` on {host}", a["body"], a["address"], host,
                                       jwt_cache, state="done")
                            continue
                        log(f"alert for {a['address']}: {a['title']}")
                        q = alert_answers(cfg, a)
                        watchdog.note_alert(a, q)
                        send_with_answer(cfg, a, q, host, jwt_cache, answers_path)
            finally:
                if proc.poll() is None:
                    proc.kill()
                code = proc.wait()
            log(f"hc events exited with {code}")
        time.sleep(RETRY_DELAY)


def compiled_path(home=None):
    return os.path.join(home or os.path.expanduser("~"), ".cache", "bergr", "bergr-notify.pyc")


def restart_compiled(script, argv, path=None, replace=os.execv):
    """Starts over from this script's bytecode, in the same process (v34). Compiling the script leaves
    7 to 10 MB of the compiler's memory in the process for as long as it runs. Returns only when that
    isn't possible: the service then runs as it is."""
    if os.name == "nt" or not sys.executable or script.endswith(".pyc"):
        return
    path = path or compiled_path()
    try:
        import py_compile
        os.makedirs(os.path.dirname(path), mode=0o700, exist_ok=True)
        py_compile.compile(script, cfile=path, doraise=True, invalidation_mode=py_compile.PycInvalidationMode.UNCHECKED_HASH)
        replace(sys.executable, [sys.executable, "-I", path] + argv)
    except Exception as e:
        log(f"running from source: {type(e).__name__}: {e}")


def main(argv):
    windows_setup()
    if "--version" in argv:
        print(VERSION)
        return 0
    if "--tidy" in argv:
        # Over SSH PATH is often the bare one, without hc.
        os.environ["PATH"] = os.pathsep.join([os.path.expanduser("~/.local/bin"), os.environ.get("PATH", ""),
                                              "/opt/homebrew/bin", "/usr/local/bin"])
        try:
            answer = tidy_command(json.loads(base64.b64decode(argv[argv.index("--tidy") + 1])))
        except Exception as e:
            answer = {"error": f"{type(e).__name__}: {e}"[:200]}
        print("bergr-tidy " + json.dumps(answer))
        return 1 if "error" in answer else 0
    if "--test" in argv:
        cfg = ConfigWatcher(default_config_path()).get()
        if cfg is None:
            return 1
        sent = send_alert(cfg, "Bergr test", "Push alerts work", "test", socket.gethostname(), JwtCache())
        log(f"test alert sent {sent} time(s)")
        return 0 if sent else 1
    restart_compiled(__file__, argv)
    run()
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
