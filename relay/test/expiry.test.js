import test from "node:test";
import assert from "node:assert/strict";
import { call, auth, makeEnv, setup, hook, TOKEN, M1 } from "./helpers.js";

const E = "QUJD".repeat(20);
const min = 60 * 1000;
const device = (env) => env.DEVICE.all()[0];
const beat = (env, h, body = {}) => call(env, "/v1/heartbeat", "POST", body, auth(h));

test("quiet alarm sends the stored e once, then re-arms on the next beat", async (t) => {
  const s = hook(t);
  const env = await makeEnv();
  const { h1 } = await setup(env);
  await beat(env, h1, { quiet: E });
  assert.equal(device(env).storage.alarm, s.clock + 15 * min);
  s.advance(14 * min);
  await device(env).obj.alarm();
  assert.equal(s.calls.length, 0);
  s.advance(1 * min);
  await device(env).obj.alarm();
  assert.equal(s.calls.length, 1);
  const { url, init } = s.calls[0];
  assert.equal(url, "https://api.sandbox.push.apple.com/3/device/" + TOKEN);
  assert.equal(init.headers["apns-push-type"], "alert");
  assert.deepEqual(JSON.parse(init.body), {
    aps: { alert: { title: "Bergr", body: "A machine went quiet" }, "mutable-content": 1, sound: "default", "thread-id": M1, "interruption-level": "active" },
    m: M1, e: E,
  });
  assert.equal(device(env).storage.m.get("hb:" + M1).alerted, true);
  s.advance(20 * min);
  await device(env).obj.alarm();
  assert.equal(s.calls.length, 1);
  await beat(env, h1, { quiet: E });
  assert.equal(device(env).storage.m.get("hb:" + M1).alerted, false);
  s.advance(16 * min);
  await device(env).obj.alarm();
  assert.equal(s.calls.length, 2);
});

test("a heartbeat without quiet never alerts", async (t) => {
  const s = hook(t);
  const env = await makeEnv();
  const { h1 } = await setup(env);
  await beat(env, h1);
  s.advance(60 * min);
  await device(env).obj.alarm();
  assert.equal(s.calls.length, 0);
});

test("quiet alarm: 410 deletes the registration", async (t) => {
  const s = hook(t);
  const env = await makeEnv();
  const { h1 } = await setup(env);
  await beat(env, h1, { quiet: E });
  s.apns = () => new Response("{}", { status: 410 });
  s.advance(16 * min);
  await device(env).obj.alarm();
  assert.equal(device(env).storage.m.size, 0);
  assert.equal(device(env).storage.alarm, null);
});

test("heartbeats expire after 24 h (alarm and reads)", async (t) => {
  const s = hook(t);
  const env = await makeEnv();
  const { admin, h1 } = await setup(env);
  await beat(env, h1);
  assert.equal(device(env).storage.alarm, s.clock + 24 * 60 * min);
  s.advance(24 * 60 * min - 1);
  assert.equal((await (await call(env, "/v1/machines", "GET", undefined, auth(admin))).json()).machines.length, 1);
  s.advance(1);
  assert.equal((await (await call(env, "/v1/machines", "GET", undefined, auth(admin))).json()).machines.length, 0);
  await device(env).obj.alarm();
  assert.ok(!device(env).storage.m.has("hb:" + M1));
});

test("answers expire after 10 minutes (alarm and reads)", async (t) => {
  const s = hook(t);
  const env = await makeEnv();
  const { admin, h1 } = await setup(env);
  const put = (id) => call(env, "/v1/answer", "POST", { m: M1, id, e: E }, auth(admin));
  await put("a".repeat(32));
  assert.equal(device(env).storage.alarm, s.clock + 10 * min);
  s.advance(10 * min);
  assert.deepEqual(await (await call(env, "/v1/answers", "GET", undefined, auth(h1))).json(), { answers: [] });
  await put("b".repeat(32));
  s.advance(10 * min);
  await device(env).obj.alarm();
  assert.ok(!device(env).storage.m.has("a:" + M1));
});

test("90 days without an admin call deletes everything; admin calls postpone it", async (t) => {
  const s = hook(t);
  const env = await makeEnv();
  const { admin, h1 } = await setup(env);
  s.advance(60 * 86400 * 1000);
  assert.equal((await call(env, "/v1/machines", "GET", undefined, auth(admin))).status, 200);
  s.advance(60 * 86400 * 1000); // 120 days since register, 60 since the admin call
  await beat(env, h1); // helper calls don't count as idle resets
  assert.equal((await call(env, "/v1/machines", "GET", undefined, auth(admin))).status, 200);
  s.advance(91 * 86400 * 1000);
  await device(env).obj.alarm();
  assert.equal(device(env).storage.m.size, 0);
  assert.equal((await call(env, "/v1/machines", "GET", undefined, auth(admin))).status, 401);
});

test("idle expiry is enforced on reads even before the alarm runs", async (t) => {
  const s = hook(t);
  const env = await makeEnv();
  const { h1 } = await setup(env);
  s.advance(90 * 86400 * 1000);
  assert.equal((await beat(env, h1)).status, 401);
  assert.equal(device(env).storage.m.size, 0);
});
