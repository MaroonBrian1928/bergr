import test from "node:test";
import assert from "node:assert/strict";
import { createHmac } from "node:crypto";
import { call, makeEnv, hook, IP } from "./helpers.js";

const TOKEN = "AAAAAAAAAAAAAAAAAAAAAA";
const hdr = (t = TOKEN) => ({ authorization: "Pair " + t });
const post = (env, body, t) => call(env, "/v1/pair", "POST", body, hdr(t));
const get = (env, t) => call(env, "/v1/pair", "GET", undefined, hdr(t));

test("pair: POST then GET returns the message once; then 404; no re-create (409)", async (t) => {
  hook(t);
  const env = await makeEnv();
  const p = await post(env, "sealed");
  assert.equal(p.status, 204);
  assert.equal(p.headers.get("cache-control"), "no-store");
  const r = await get(env);
  assert.equal(r.status, 200);
  assert.equal(await r.text(), "sealed");
  assert.equal((await get(env)).status, 404);
  assert.equal((await post(env, "again")).status, 409);
});

test("pair: create-only, 409 when a message exists", async (t) => {
  hook(t);
  const env = await makeEnv();
  assert.equal((await post(env, "first")).status, 204);
  assert.equal((await post(env, "second")).status, 409);
  assert.equal(await (await get(env)).text(), "first");
});

test("pair: needs the Authorization header; the old path is gone", async (t) => {
  hook(t);
  const env = await makeEnv();
  assert.equal((await call(env, "/v1/pair", "POST", "x")).status, 404);
  assert.equal((await call(env, "/v1/pair", "POST", "x", { authorization: "Bearer " + TOKEN })).status, 404);
  assert.equal((await post(env, "x", "short")).status, 404);
  assert.equal((await call(env, "/pair/" + TOKEN, "POST", "x")).status, 404);
  assert.equal((await get(env)).status, 404);
});

test("pair: mailbox is named by a hash of the token, gone after 5 minutes (alarm and read)", async (t) => {
  const s = hook(t);
  const env = await makeEnv();
  await post(env, "x");
  const [box] = env.PAIR.all();
  assert.ok(![...env.PAIR.items.keys()].some((k) => k.includes(TOKEN)));
  assert.equal(box.storage.alarm, s.clock + 5 * 60 * 1000);
  s.advance(5 * 60 * 1000);
  assert.equal((await get(env)).status, 404);
  assert.equal(box.storage.m.size, 0);
  assert.equal((await post(env, "fresh")).status, 204);
});

test("pair: rejects bodies over 4 KB and empty ones", async (t) => {
  hook(t);
  const env = await makeEnv();
  assert.equal((await post(env, "x".repeat(4097))).status, 413);
  assert.equal((await post(env, "")).status, 400);
  assert.equal((await post(env, "x".repeat(4096))).status, 204);
});

test("pair: rate limit key is an HMAC of ip and day", async (t) => {
  const s = hook(t);
  const keys = [];
  const env = await makeEnv({ PAIR_LIMITER: { limit: async ({ key }) => { keys.push(key); return { success: keys.length <= 1 }; } } });
  assert.equal((await post(env, "x")).status, 204);
  assert.equal((await get(env)).status, 429);
  const day = new Date(s.clock).toISOString().slice(0, 10);
  assert.equal(keys[0], createHmac("sha256", "hash-key").update("pair|" + day + "|" + IP).digest("hex"));
  const noKey = await makeEnv({ PAIR_LIMITER: { limit: async () => ({ success: true }) }, IP_HASH_KEY: undefined });
  assert.equal((await post(noKey, "x")).status, 503);
});

test("pair: never logs the token", async (t) => {
  const s = hook(t);
  const env = await makeEnv();
  await post(env, "x");
  await get(env);
  await get(env);
  assert.ok(!s.logs.some((l) => l.includes(TOKEN)));
});
