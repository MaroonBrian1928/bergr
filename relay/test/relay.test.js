import test from "node:test";
import assert from "node:assert/strict";
import { createHmac } from "node:crypto";
import { call, auth, makeEnv, setup, hook, TOKEN, M1, M2, IP } from "./helpers.js";

const E = "QUJD".repeat(20);
const C = "DnhZZFD8hRUpET9RnEW2eV";
const push = (env, cred, extra = {}) => call(env, "/v1/push", "POST", { e: E, c: C, ...extra }, auth(cred));
const device = (env) => env.DEVICE.all()[0];

test("register: 503 without ALLOWED_BUNDLE_IDS or IP_HASH_KEY", async (t) => {
  hook(t);
  for (const k of ["ALLOWED_BUNDLE_IDS", "IP_HASH_KEY"]) {
    const env = await makeEnv({ [k]: undefined });
    const r = await call(env, "/v1/register", "POST", { token: TOKEN, bundle_id: "app.bergr", sandbox: true });
    assert.equal(r.status, 503);
  }
});

test("register: allowlist, validation, no-store, stores only {token,bundle_id,sandbox}", async (t) => {
  hook(t);
  const env = await makeEnv();
  const bad = await call(env, "/v1/register", "POST", { token: TOKEN, bundle_id: "evil.app", sandbox: true });
  assert.equal(bad.status, 403);
  assert.equal(bad.headers.get("cache-control"), "no-store");
  assert.equal((await call(env, "/v1/register", "POST", { token: "xyz", bundle_id: "app.bergr", sandbox: true })).status, 400);
  const r = await call(env, "/v1/register", "POST", { token: TOKEN, bundle_id: "app.bergr", sandbox: true });
  assert.equal(r.status, 200);
  assert.equal(r.headers.get("cache-control"), "no-store");
  const { credential } = await r.json();
  assert.match(credential, /^[A-Za-z0-9_-]{22}\.[A-Za-z0-9_-]{43}$/);
  const st = device(env).storage.m;
  assert.deepEqual(st.get("reg"), { token: TOKEN, bundle_id: "app.bergr", sandbox: true });
  assert.ok(!JSON.stringify([...st]).includes(credential.split(".")[1]));
});

test("register: rate-limit key is an HMAC, never the raw IP", async (t) => {
  const s = hook(t);
  const keys = [];
  const env = await makeEnv({ REGISTER_LIMITER: { limit: async ({ key }) => { keys.push(key); return { success: keys.length < 2 }; } } });
  const body = { token: TOKEN, bundle_id: "app.bergr", sandbox: true };
  assert.equal((await call(env, "/v1/register", "POST", body)).status, 200);
  assert.equal((await call(env, "/v1/register", "POST", body)).status, 429);
  const day = new Date(s.clock).toISOString().slice(0, 10);
  const want = createHmac("sha256", "hash-key").update("register|" + day + "|" + IP).digest("hex");
  assert.deepEqual(keys, [want, want]);
  assert.ok(!keys[0].includes(IP));
});

test("credential scopes: helper vs admin, bad and unknown credentials", async (t) => {
  hook(t);
  const env = await makeEnv();
  const { admin, h1 } = await setup(env);
  // helper can't call admin endpoints
  assert.equal((await call(env, "/v1/helpers", "POST", { machine: M2 }, auth(h1))).status, 401);
  assert.equal((await call(env, "/v1/machines", "GET", undefined, auth(h1))).status, 401);
  assert.equal((await call(env, "/v1/register", "DELETE", undefined, auth(h1))).status, 401);
  assert.equal((await call(env, "/v1/answer", "POST", { m: M1, id: "a".repeat(32), e: E }, auth(h1))).status, 401);
  // admin can't call helper endpoints
  assert.equal((await push(env, admin)).status, 401);
  assert.equal((await call(env, "/v1/heartbeat", "POST", {}, auth(admin))).status, 401);
  assert.equal((await call(env, "/v1/answers", "GET", undefined, auth(admin))).status, 401);
  // malformed / missing / wrong secret
  assert.equal((await push(env, "nope")).status, 401);
  assert.equal((await call(env, "/v1/push", "POST", { e: E, c: C })).status, 401);
  assert.equal((await push(env, admin.split(".")[0] + "." + "A".repeat(43))).status, 401);
  assert.equal((await push(env, h1)).status, 200);
});

test("helpers: reissue replaces, revoke 401s, clears heartbeat and answers, max 20", async (t) => {
  hook(t);
  const env = await makeEnv();
  const { admin, h1 } = await setup(env);
  await call(env, "/v1/heartbeat", "POST", {}, auth(h1));
  await call(env, "/v1/answer", "POST", { m: M1, id: "a".repeat(32), e: E }, auth(admin));
  const h1b = (await (await call(env, "/v1/helpers", "POST", { machine: M1 }, auth(admin))).json()).credential;
  assert.notEqual(h1, h1b);
  assert.equal((await push(env, h1)).status, 401);
  assert.equal((await push(env, h1b)).status, 200);
  assert.deepEqual([...device(env).storage.m.keys()].filter((k) => /^(hb|a):/.test(k)), []);
  assert.equal((await call(env, "/v1/helpers", "DELETE", { machine: M1 }, auth(admin))).status, 204);
  assert.equal((await push(env, h1b)).status, 401);
  assert.equal((await call(env, "/v1/helpers", "POST", { machine: "short" }, auth(admin))).status, 400);
  for (let i = 0; i < 20; i++) {
    const r = await call(env, "/v1/helpers", "POST", { machine: String(i).padStart(22, "x") }, auth(admin));
    assert.equal(r.status, i < 20 ? 200 : 400);
  }
  const over = await call(env, "/v1/helpers", "POST", { machine: "z".repeat(22) }, auth(admin));
  assert.equal(over.status, 400);
  assert.deepEqual(await over.json(), { error: "too many machines" });
});

test("push: payload sent to APNs is generic with m, e, thread-id and collapse-id", async (t) => {
  const s = hook(t);
  const env = await makeEnv();
  const { h1 } = await setup(env);
  const r = await push(env, h1, { level: "passive" });
  assert.equal(r.status, 200);
  assert.deepEqual(await r.json(), { ok: true });
  const { url, init } = s.calls[0];
  assert.equal(url, "https://api.sandbox.push.apple.com/3/device/" + TOKEN);
  assert.equal(init.headers["apns-push-type"], "alert");
  assert.equal(init.headers["apns-topic"], "app.bergr");
  assert.equal(init.headers["apns-collapse-id"], C);
  assert.deepEqual(JSON.parse(init.body), {
    aps: { alert: { title: "Bergr", body: "New activity on a machine" }, "mutable-content": 1, sound: "default", "thread-id": M1, "interruption-level": "passive" },
    m: M1, e: E,
  });
  await push(env, h1);
  assert.ok(!("interruption-level" in JSON.parse(s.calls[1].init.body).aps));
});

test("push: production host; no plaintext or unknown fields; invalid input", async (t) => {
  const s = hook(t);
  const env = await makeEnv();
  const { h1 } = await setup(env, "app.bergr", false);
  await push(env, h1);
  assert.ok(s.calls[0].url.startsWith("https://api.push.apple.com/"));
  s.calls.length = 0;
  for (const extra of [{ title: "T" }, { body: "B" }, { address: "x" }, { host: "h" }]) {
    assert.equal((await push(env, h1, extra)).status, 400);
  }
  assert.equal((await push(env, h1, { level: "loud" })).status, 400);
  assert.equal((await call(env, "/v1/push", "POST", { c: C }, auth(h1))).status, 400);
  assert.equal((await push(env, h1, { e: "A".repeat(3001) })).status, 400);
  assert.equal(s.calls.length, 0);
});

test("push: 120 per hour per machine", async (t) => {
  hook(t);
  const env = await makeEnv();
  const { admin, h1 } = await setup(env);
  const h2 = (await (await call(env, "/v1/helpers", "POST", { machine: M2 }, auth(admin))).json()).credential;
  for (let i = 0; i < 120; i++) assert.equal((await push(env, h1)).status, 200);
  assert.equal((await push(env, h1)).status, 429);
  assert.equal((await push(env, h2)).status, 200);
});

test("push: APNs 410 and BadDeviceToken delete the registration", async (t) => {
  const s = hook(t);
  for (const res of [() => new Response("{}", { status: 410 }), () => new Response('{"reason":"BadDeviceToken"}', { status: 400 })]) {
    const env = await makeEnv();
    const { admin, h1 } = await setup(env);
    s.apns = res;
    const p = await push(env, h1);
    assert.equal(p.status, 410);
    assert.deepEqual(await p.json(), { error: "unregistered" });
    assert.equal(device(env).storage.m.size, 0);
    assert.equal((await call(env, "/v1/machines", "GET", undefined, auth(admin))).status, 401);
  }
});

test("push: other APNs errors are 502 with an allowlisted reason", async (t) => {
  const s = hook(t);
  const env = await makeEnv();
  const { h1 } = await setup(env);
  s.apns = () => new Response('{"reason":"TooManyRequests"}', { status: 429 });
  const p = await push(env, h1);
  assert.equal(p.status, 502);
  assert.deepEqual(await p.json(), { error: "TooManyRequests" });
});

test("heartbeat: storage holds only {at, quiet, alerted}; machines lists id and at", async (t) => {
  const s = hook(t);
  const env = await makeEnv();
  const { admin, h1 } = await setup(env);
  assert.equal((await call(env, "/v1/heartbeat", "POST", { quiet: E, name: "pop", working: 3 }, auth(h1))).status, 200);
  assert.deepEqual(device(env).storage.m.get("hb:" + M1), { at: s.clock, quiet: E, alerted: false });
  await call(env, "/v1/heartbeat", "POST", {}, auth(h1));
  assert.deepEqual(device(env).storage.m.get("hb:" + M1), { at: s.clock, quiet: null, alerted: false });
  assert.equal((await call(env, "/v1/heartbeat", "POST", { quiet: "not base64!" }, auth(h1))).status, 400);
  const m = await call(env, "/v1/machines", "GET", undefined, auth(admin));
  assert.deepEqual(await m.json(), { machines: [{ id: M1, at: s.clock }], now: s.clock });
});

test("answers: admin puts, helper takes once; ids deduped, 16 kept, unknown machine 400", async (t) => {
  hook(t);
  const env = await makeEnv();
  const { admin, h1 } = await setup(env);
  const put = (id, m = M1) => call(env, "/v1/answer", "POST", { m, id, e: E }, auth(admin));
  assert.equal((await put("a".repeat(32))).status, 204);
  assert.equal((await put("a".repeat(32))).status, 204);
  assert.equal((await put("b".repeat(32), M2)).status, 400);
  assert.equal((await call(env, "/v1/answer", "POST", { m: M1, id: "zz", e: E }, auth(admin))).status, 400);
  const got = await call(env, "/v1/answers", "GET", undefined, auth(h1));
  assert.deepEqual(await got.json(), { answers: [{ id: "a".repeat(32), e: E }] });
  assert.deepEqual(await (await call(env, "/v1/answers", "GET", undefined, auth(h1))).json(), { answers: [] });
  for (let i = 0; i < 20; i++) await put(i.toString(16).padStart(32, "0"));
  const list = (await (await call(env, "/v1/answers", "GET", undefined, auth(h1))).json()).answers;
  assert.equal(list.length, 16);
  assert.equal(list[15].id, (19).toString(16).padStart(32, "0"));
});

test("answers: 120 per hour", async (t) => {
  hook(t);
  const env = await makeEnv();
  const { admin } = await setup(env);
  let last;
  for (let i = 0; i < 121; i++) last = await call(env, "/v1/answer", "POST", { m: M1, id: i.toString(16).padStart(32, "0"), e: E }, auth(admin));
  assert.equal(last.status, 429);
});

test("DELETE /v1/register deletes everything for the route", async (t) => {
  hook(t);
  const env = await makeEnv();
  const { admin, h1 } = await setup(env);
  await call(env, "/v1/heartbeat", "POST", { quiet: E }, auth(h1));
  assert.equal((await call(env, "/v1/register", "DELETE", undefined, auth(admin))).status, 204);
  assert.equal(device(env).storage.m.size, 0);
  assert.equal(device(env).storage.alarm, null);
  assert.equal((await push(env, h1)).status, 401);
});

test("logs never contain token, credential, route or body", async (t) => {
  const s = hook(t);
  const env = await makeEnv();
  const { admin, h1 } = await setup(env);
  s.apns = () => new Response('{"reason":"InternalServerError"}', { status: 500 });
  await push(env, h1);
  s.apns = () => { throw new Error("boom " + TOKEN + E); };
  await push(env, h1);
  await call(env, "/v1/heartbeat", "POST", { quiet: E }, auth(h1));
  s.advance(16 * 60 * 1000);
  await device(env).obj.alarm();
  const all = s.logs.join("\n");
  assert.ok(s.logs.length > 0);
  for (const secret of [TOKEN, E, admin, h1, admin.split(".")[0], admin.split(".")[1], h1.split(".")[1], M1]) {
    assert.ok(!all.includes(secret));
  }
});

test("unknown paths are 404", async (t) => {
  hook(t);
  const env = await makeEnv();
  for (const [p, m] of [["/v1/prefs", "POST"], ["/v1/activity", "POST"], ["/pair/" + "A".repeat(22), "POST"]]) {
    assert.equal((await call(env, p, m, {})).status, 404);
  }
});
