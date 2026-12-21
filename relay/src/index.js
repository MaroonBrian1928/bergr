// Bergr push relay v3 (docs/push-v3.md): holds the APNs key; stores the minimum.

const MAX_BODY = 4096;
const JWT_TTL_MS = 50 * 60 * 1000;
const PUSH_LIMIT_PER_HOUR = 120;
const BUNDLE_RE = /^[A-Za-z0-9.-]{3,100}$/;
const TOKEN_RE = /^[0-9a-fA-F]{64,200}$/;

// Test hooks.
export const stats = { signs: 0 };
const jwtCache = new Map();
export function _resetCache() {
  jwtCache.clear();
  stats.signs = 0;
}

async function sha256Hex(text) {
  const d = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(text));
  return [...new Uint8Array(d)].map((b) => b.toString(16).padStart(2, "0")).join("");
}

function b64url(bytes) {
  let s = "";
  for (const b of bytes) s += String.fromCharCode(b);
  return btoa(s).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}

function pemToDer(pem) {
  const body = pem.replace(/-----[A-Z ]+-----/g, "").replace(/\s+/g, "");
  const bin = atob(body);
  const out = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
  return out;
}

async function apnsJwt(env, sandbox) {
  const name = sandbox ? "sandbox" : "production";
  const keyId = sandbox ? env.APNS_SANDBOX_KEY_ID : env.APNS_PRODUCTION_KEY_ID;
  const pem = sandbox ? env.APNS_SANDBOX_KEY : env.APNS_PRODUCTION_KEY;
  const team = env.APNS_TEAM_ID;
  if (!keyId || !pem || !team) return null;
  const cacheKey = `${name}:${team}:${keyId}`;
  const cached = jwtCache.get(cacheKey);
  const now = Date.now();
  if (cached && cached.exp > now) return cached.jwt;
  const key = await crypto.subtle.importKey(
    "pkcs8",
    pemToDer(pem),
    { name: "ECDSA", namedCurve: "P-256" },
    false,
    ["sign"],
  );
  const enc = (o) => b64url(new TextEncoder().encode(JSON.stringify(o)));
  const signingInput =
    enc({ alg: "ES256", kid: keyId }) + "." + enc({ iss: team, iat: Math.floor(now / 1000) });
  // WebCrypto ECDSA already yields raw r||s.
  const sig = await crypto.subtle.sign(
    { name: "ECDSA", hash: "SHA-256" },
    key,
    new TextEncoder().encode(signingInput),
  );
  stats.signs++;
  const jwt = signingInput + "." + b64url(new Uint8Array(sig));
  jwtCache.set(cacheKey, { jwt, exp: now + JWT_TTL_MS });
  return jwt;
}


const enc = new TextEncoder();
const hex = (buf) => [...new Uint8Array(buf)].map((b) => b.toString(16).padStart(2, "0")).join("");

async function hmacHex(key, text) {
  const k = await crypto.subtle.importKey("raw", enc.encode(key), { name: "HMAC", hash: "SHA-256" }, false, ["sign"]);
  return hex(await crypto.subtle.sign("HMAC", k, enc.encode(text)));
}

const MACHINE_RE = /^[A-Za-z0-9_-]{22}$/;
const CRED_RE = /^([A-Za-z0-9_-]{22})\.([A-Za-z0-9_-]{43})$/;
const E_RE = /^[A-Za-z0-9+/]+={0,2}$/;
const E_MAX = 3000;
const ANSWER_E_MAX = 1024;
const ANSWER_MAX = 2048;
const ANSWER_ID_RE = /^[0-9a-f]{32}$/;
const PAIR_MAX = 4096;
const PAIR_TTL_MS = 5 * 60 * 1000;
const PAIR_TOKEN_RE = /^[A-Za-z0-9_-]{22,64}$/;
const COLLAPSE_RE = /^[A-Za-z0-9_-]{1,64}$/;

const QUIET_MS = 15 * 60 * 1000;
const HB_TTL_MS = 24 * 3600 * 1000;
export const ANSWER_TTL_MS = 10 * 60 * 1000;
const IDLE_MS = 90 * 86400 * 1000;
const MAX_MACHINES = 20;
const ANSWERS_PER_MACHINE = 16;
const BUCKETS = { push: PUSH_LIMIT_PER_HOUR, answer: 120 };

function json(status, obj) {
  const headers = { "cache-control": "no-store" };
  if (status === 204) return new Response(null, { status, headers });
  headers["content-type"] = "application/json";
  return new Response(JSON.stringify(obj), { status, headers });
}
const err = (status, message) => json(status, { error: message });

async function readJson(request, max = MAX_BODY) {
  const declared = parseInt(request.headers.get("content-length") || "0", 10);
  if (declared > max) return err(413, "body too large");
  const text = await request.text();
  if (enc.encode(text).length > max) return err(413, "body too large");
  try {
    const v = JSON.parse(text);
    if (v && typeof v === "object" && !Array.isArray(v)) return v;
  } catch {}
  return err(400, "invalid json");
}

function bearer(request) {
  const m = /^Bearer\s+(\S+)$/i.exec(request.headers.get("authorization") || "");
  return m ? m[1] : null;
}

const hosts = (sandbox) => (sandbox ? "https://api.sandbox.push.apple.com" : "https://api.push.apple.com");

async function apnsReason(res) {
  try {
    const r = (await res.json()).reason;
    return typeof r === "string" && /^[A-Za-z]{1,40}$/.test(r) ? r : "unknown";
  } catch {
    return "unknown";
  }
}
const isGone = (status, reason) => status === 410 || (status === 400 && reason === "BadDeviceToken");

// One APNs alert. Returns {status, reason}; never throws (network error: 0, no key: -1).
async function sendApns(env, reg, collapse, payload) {
  let jwt;
  try {
    jwt = await apnsJwt(env, reg.sandbox);
  } catch {
    console.error("jwt error");
    return { status: -1 };
  }
  if (!jwt) return { status: -1 };
  const headers = {
    authorization: "bearer " + jwt,
    "apns-topic": reg.bundle_id,
    "apns-push-type": "alert",
    "content-type": "application/json",
  };
  if (collapse) headers["apns-collapse-id"] = collapse;
  try {
    const res = await fetch(hosts(reg.sandbox) + "/3/device/" + reg.token, {
      method: "POST", headers, body: JSON.stringify(payload),
    });
    return { status: res.status, reason: res.status === 200 ? "" : await apnsReason(res) };
  } catch {
    console.error("apns fetch failed");
    return { status: 0 };
  }
}

// ---- Device Durable Object: one per registration (named by the credential's route).
// Keys: reg {token, bundle_id, sandbox}, admin (sha256 of the phone's secret), h:<m> (helper hash),
// hr:<hash> (reverse index: hash -> m), hb:<m> {at, quiet, alerted}, a:<m> [{id, e, at}], idle (ms).
// One alarm, at the earliest deadline (quiet alert, hb 24 h, answers 10 min, idle 90 days).

export class Device {
  constructor(ctx, env) {
    this.ctx = ctx;
    this.env = env || {};
  }

  async fetch(request) {
    const out = await this.run(await request.json());
    return new Response(JSON.stringify(out), { headers: { "content-type": "application/json" } });
  }

  // Buckets live in storage (rb:<name>), so evicting the object doesn't refill them.
  async take(name, now) {
    const cap = BUCKETS[name.split(":")[0]];
    const key = "rb:" + name;
    const b = (await this.ctx.storage.get(key)) || { tokens: cap, at: now };
    b.tokens = Math.min(cap, b.tokens + ((now - b.at) * cap) / 3600000);
    b.at = now;
    if (b.tokens < 1) { await this.ctx.storage.put(key, b); return false; }
    b.tokens -= 1;
    await this.ctx.storage.put(key, b);
    return true;
  }

  async forget() {
    await this.ctx.storage.deleteAll();
    if (this.ctx.storage.deleteAlarm) await this.ctx.storage.deleteAlarm();
    return { ok: true };
  }

  async reschedule() {
    const s = this.ctx.storage;
    const idle = await s.get("idle");
    if (idle === undefined) {
      if (s.deleteAlarm) await s.deleteAlarm();
      return;
    }
    let next = idle + IDLE_MS;
    for (const v of (await s.list({ prefix: "hb:" })).values()) {
      next = Math.min(next, v.at + HB_TTL_MS);
      if (v.quiet && !v.alerted) next = Math.min(next, v.at + QUIET_MS);
    }
    for (const list of (await s.list({ prefix: "a:" })).values()) {
      for (const x of list) next = Math.min(next, x.at + ANSWER_TTL_MS);
    }
    await s.setAlarm(next);
  }

  async alarm() {
    const s = this.ctx.storage;
    const now = Date.now();
    const got = await s.get(["reg", "idle"]);
    const reg = got.get("reg");
    if (!reg) return;
    if (now - got.get("idle") >= IDLE_MS) { await this.forget(); return; }
    const quiet = [];
    for (const [k, v] of await s.list({ prefix: "hb:" })) {
      if (now - v.at >= HB_TTL_MS) { await s.delete(k); continue; }
      if (v.quiet && !v.alerted && now - v.at >= QUIET_MS) quiet.push([k, v]);
    }
    for (const [k, list] of await s.list({ prefix: "a:" })) {
      const keep = list.filter((x) => now - x.at < ANSWER_TTL_MS);
      if (!keep.length) await s.delete(k);
      else if (keep.length !== list.length) await s.put(k, keep);
    }
    for (const [k, v] of quiet) {
      const m = k.slice(3);
      await s.put(k, { ...v, alerted: true });
      const res = await sendApns(this.env, reg, null, {
        aps: {
          alert: { title: "Bergr", body: "A machine went quiet" },
          "mutable-content": 1, sound: "default", "thread-id": m, "interruption-level": "active",
        },
        m, e: v.quiet,
      });
      if (isGone(res.status, res.reason)) { await this.forget(); return; }
      if (res.status !== 200) console.error("apns error", res.status, res.reason);
    }
    await this.reschedule();
  }

  async run(b) {
    const s = this.ctx.storage;
    const now = Date.now();
    if (b.op === "seed") {
      await s.put({ reg: b.reg, admin: b.hash, idle: now });
      await this.reschedule();
      return { ok: true };
    }
    if (b.op === "clear") return this.forget();
    const got = await s.get(["reg", "admin", "idle"]);
    const reg = got.get("reg");
    if (!reg) return { unauth: true };
    if (now - got.get("idle") >= IDLE_MS) { await this.forget(); return { unauth: true }; }
    let m = null;
    if (b.role === "admin") {
      if (typeof b.hash !== "string" || b.hash !== got.get("admin")) return { unauth: true };
      await s.put("idle", now);
    } else {
      m = typeof b.hash === "string" ? await s.get("hr:" + b.hash) : undefined;
      if (!m || (await s.get("h:" + m)) !== b.hash) return { unauth: true };
    }

    switch (b.op) {
      case "unregister":
        return this.forget();

      case "helperPut": {
        const had = await s.get("h:" + b.machine);
        if (!had && (await s.list({ prefix: "h:" })).size >= MAX_MACHINES) return { invalid: "too many machines" };
        if (had) await s.delete(["hr:" + had, "hb:" + b.machine, "a:" + b.machine]);
        await s.put({ ["h:" + b.machine]: b.helper, ["hr:" + b.helper]: b.machine });
        await this.reschedule();
        return { ok: true };
      }

      case "helperDelete": {
        const had = await s.get("h:" + b.machine);
        await s.delete([...(had ? ["h:" + b.machine, "hr:" + had] : []), "hb:" + b.machine, "a:" + b.machine]);
        await this.reschedule();
        return { ok: true };
      }

      case "push":
        if (!(await this.take("push:" + m, now))) return { limited: true };
        return { reg: { token: reg.token, bundle_id: reg.bundle_id, sandbox: reg.sandbox }, m };

      case "heartbeat":
        await s.put("hb:" + m, { at: now, quiet: b.quiet || null, alerted: false });
        await this.reschedule();
        return { ok: true };

      case "machines": {
        const out = [];
        for (const [k, v] of await s.list({ prefix: "hb:" })) {
          if (now - v.at < HB_TTL_MS) out.push({ id: k.slice(3), at: v.at });
        }
        return { machines: out, now };
      }

      case "answerPut": {
        if (!(await s.get("h:" + b.m))) return { invalid: "unknown machine" };
        if (!(await this.take("answer:" + b.m, now))) return { limited: true };
        const key = "a:" + b.m;
        const list = ((await s.get(key)) || []).filter((x) => now - x.at < ANSWER_TTL_MS && x.id !== b.id);
        list.push({ id: b.id, e: b.e, at: now });
        await s.put(key, list.slice(-ANSWERS_PER_MACHINE));
        await this.reschedule();
        return { ok: true };
      }

      case "answerTake": {
        const key = "a:" + m;
        const list = (await s.get(key)) || [];
        if (list.length) { await s.delete(key); await this.reschedule(); }
        return { answers: list.filter((x) => now - x.at < ANSWER_TTL_MS).map(({ id, e }) => ({ id, e })) };
      }
    }
    return { error: "bad op" };
  }
}

// ---- Pair mailbox Durable Object (named sha256(token)): one message, taken once, gone in 5 minutes.
export class Pair {
  constructor(ctx) {
    this.ctx = ctx;
  }

  async fetch(request) {
    const b = await request.json();
    const s = this.ctx.storage;
    const now = Date.now();
    const cur = await s.get("p");
    const live = cur && now - cur.at < PAIR_TTL_MS ? cur : null;
    if (cur && !live) await this.alarm();
    if (b.op === "put") {
      if (live) return Response.json({ status: 409 });
      await s.put("p", { body: b.body, at: now, taken: false });
      await s.setAlarm(now + PAIR_TTL_MS);
      return Response.json({ status: 204 });
    }
    if (!live || live.taken) return Response.json({ status: 404 });
    await s.put("p", { body: "", at: live.at, taken: true }); // tombstone: no second put for this token
    return Response.json({ status: 200, body: live.body });
  }

  async alarm() {
    await this.ctx.storage.deleteAll();
  }
}

// ---- Worker

const stubFor = (env, ns, name) => ns.get(ns.idFromName(name));
async function call(stub, payload) {
  const res = await stub.fetch(new Request("https://do/", { method: "POST", body: JSON.stringify(payload) }));
  return res.json();
}

function day() {
  return new Date(Date.now()).toISOString().slice(0, 10);
}

async function limited(request, env, limiter, label) {
  if (!limiter) return false;
  const ip = request.headers.get("CF-Connecting-IP") || "unknown";
  const key = await hmacHex(env.IP_HASH_KEY, label + "|" + day() + "|" + ip);
  const { success } = await limiter.limit({ key });
  return !success;
}

/// Parses the bearer credential and runs one DO op. Returns {out} or {resp} (a Response to return).
async function authed(request, env, role, payload) {
  const m = CRED_RE.exec(bearer(request) || "");
  if (!m) return { resp: err(401, "unauthorized") };
  const hash = await sha256Hex(m[2]);
  const out = await call(stubFor(env, env.DEVICE, m[1]), { ...payload, role, hash });
  if (out.unauth) return { resp: err(401, "unauthorized") };
  return { out, route: m[1], hash };
}

async function register(request, env) {
  if (!env.ALLOWED_BUNDLE_IDS || !env.IP_HASH_KEY) return err(503, "not configured");
  const body = await readJson(request);
  if (body instanceof Response) return body;
  const { token, bundle_id: bundleId, sandbox } = body;
  if (typeof token !== "string" || !TOKEN_RE.test(token)) return err(400, "invalid token");
  if (typeof bundleId !== "string" || !BUNDLE_RE.test(bundleId)) return err(400, "invalid bundle_id");
  if (typeof sandbox !== "boolean") return err(400, "invalid sandbox");
  const allowed = env.ALLOWED_BUNDLE_IDS.split(",").map((x) => x.trim()).filter(Boolean);
  if (!allowed.includes(bundleId)) return err(403, "bundle_id not allowed");
  if (await limited(request, env, env.REGISTER_LIMITER, "register")) return err(429, "rate limited");
  const rnd = (n) => b64url(crypto.getRandomValues(new Uint8Array(n)));
  const route = rnd(16);
  const secret = rnd(32);
  await call(stubFor(env, env.DEVICE, route), {
    op: "seed", hash: await sha256Hex(secret), reg: { token, bundle_id: bundleId, sandbox },
  });
  return json(200, { credential: route + "." + secret });
}

async function unregister(request, env) {
  const a = await authed(request, env, "admin", { op: "unregister" });
  return a.resp || json(204);
}

async function helperIssue(request, env) {
  const body = await readJson(request);
  if (body instanceof Response) return body;
  if (typeof body.machine !== "string" || !MACHINE_RE.test(body.machine)) return err(400, "invalid machine");
  const secret = b64url(crypto.getRandomValues(new Uint8Array(32)));
  const helper = await sha256Hex(secret);
  const a = await authed(request, env, "admin", { op: "helperPut", machine: body.machine, helper });
  if (a.resp) return a.resp;
  if (a.out.invalid) return err(400, a.out.invalid);
  return json(200, { credential: a.route + "." + secret });
}

async function helperRevoke(request, env) {
  const body = await readJson(request);
  if (body instanceof Response) return body;
  if (typeof body.machine !== "string" || !MACHINE_RE.test(body.machine)) return err(400, "invalid machine");
  const a = await authed(request, env, "admin", { op: "helperDelete", machine: body.machine });
  return a.resp || json(204);
}

const LEVELS = new Set(["active", "passive"]);

async function push(request, env) {
  const body = await readJson(request);
  if (body instanceof Response) return body;
  for (const k of Object.keys(body)) if (!["e", "c", "level"].includes(k)) return err(400, "invalid field");
  if (typeof body.e !== "string" || !body.e || body.e.length > E_MAX || !E_RE.test(body.e)) return err(400, "invalid e");
  if (typeof body.c !== "string" || !COLLAPSE_RE.test(body.c)) return err(400, "invalid c");
  if (body.level !== undefined && !LEVELS.has(body.level)) return err(400, "invalid level");
  const a = await authed(request, env, "helper", { op: "push" });
  if (a.resp) return a.resp;
  if (a.out.limited) return err(429, "rate limited");
  const { reg, m } = a.out;
  const res = await sendApns(env, reg, body.c, {
    aps: {
      alert: { title: "Bergr", body: "New activity on a machine" },
      "mutable-content": 1, sound: "default", "thread-id": m,
      ...(body.level ? { "interruption-level": body.level } : {}),
    },
    m, e: body.e,
  });
  if (res.status === 200) return json(200, { ok: true });
  if (res.status === -1) return err(503, "no key for " + (reg.sandbox ? "sandbox" : "production"));
  if (res.status === 0) return err(502, "apns unreachable");
  if (isGone(res.status, res.reason)) {
    await call(stubFor(env, env.DEVICE, a.route), { op: "clear" });
    return err(410, "unregistered");
  }
  console.error("apns error", res.status, res.reason);
  return err(502, res.reason);
}

async function heartbeat(request, env) {
  const body = await readJson(request);
  if (body instanceof Response) return body;
  let quiet = null;
  if (body.quiet !== undefined && body.quiet !== null) {
    if (typeof body.quiet !== "string" || !body.quiet || body.quiet.length > E_MAX || !E_RE.test(body.quiet)) {
      return err(400, "invalid quiet");
    }
    quiet = body.quiet;
  }
  const a = await authed(request, env, "helper", { op: "heartbeat", quiet });
  return a.resp || json(200, { ok: true });
}

async function machines(request, env) {
  const a = await authed(request, env, "admin", { op: "machines" });
  return a.resp || json(200, { machines: a.out.machines, now: a.out.now });
}

async function answerPut(request, env) {
  const body = await readJson(request, ANSWER_MAX);
  if (body instanceof Response) return body;
  if (typeof body.m !== "string" || !MACHINE_RE.test(body.m)) return err(400, "invalid machine");
  if (typeof body.id !== "string" || !ANSWER_ID_RE.test(body.id)) return err(400, "invalid id");
  if (typeof body.e !== "string" || !body.e || body.e.length > ANSWER_E_MAX || !E_RE.test(body.e)) return err(400, "invalid e");
  const a = await authed(request, env, "admin", { op: "answerPut", m: body.m, id: body.id, e: body.e });
  if (a.resp) return a.resp;
  if (a.out.invalid) return err(400, a.out.invalid);
  if (a.out.limited) return err(429, "rate limited");
  return json(204);
}

async function answerTake(request, env) {
  const a = await authed(request, env, "helper", { op: "answerTake" });
  return a.resp || json(200, { answers: a.out.answers });
}

async function pair(request, env, method) {
  const m = /^Pair\s+(\S+)$/.exec(request.headers.get("authorization") || "");
  if (!m || !PAIR_TOKEN_RE.test(m[1])) return err(404, "not found");
  if (env.PAIR_LIMITER) {
    if (!env.IP_HASH_KEY) return err(503, "not configured");
    if (await limited(request, env, env.PAIR_LIMITER, "pair")) return err(429, "rate limited");
  }
  const stub = stubFor(env, env.PAIR, await sha256Hex(m[1]));
  if (method === "POST") {
    const text = await request.text();
    if (enc.encode(text).length > PAIR_MAX) return err(413, "body too large");
    if (!text) return err(400, "empty body");
    const r = await call(stub, { op: "put", body: text });
    return r.status === 204 ? json(204) : err(r.status, "already sent");
  }
  const r = await call(stub, { op: "take" });
  if (r.status !== 200) return err(404, "not found");
  return new Response(r.body, { status: 200, headers: { "content-type": "text/plain", "cache-control": "no-store" } });
}

export async function handle(request, env) {
  const { pathname } = new URL(request.url);
  const m = request.method;
  const route = m + " " + pathname;
  try {
    switch (route) {
      case "POST /v1/register": return await register(request, env);
      case "DELETE /v1/register": return await unregister(request, env);
      case "POST /v1/helpers": return await helperIssue(request, env);
      case "DELETE /v1/helpers": return await helperRevoke(request, env);
      case "POST /v1/push": return await push(request, env);
      case "POST /v1/heartbeat": return await heartbeat(request, env);
      case "GET /v1/machines": return await machines(request, env);
      case "POST /v1/answer": return await answerPut(request, env);
      case "GET /v1/answers": return await answerTake(request, env);
      case "POST /v1/pair": return await pair(request, env, "POST");
      case "GET /v1/pair": return await pair(request, env, "GET");
    }
  } catch {
    console.error("internal error");
    return err(500, "internal error");
  }
  return err(404, "not found");
}

export default { fetch: handle };
