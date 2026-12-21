import test from "node:test";
import assert from "node:assert/strict";
import { Device } from "../src/index.js";
import { Storage } from "./helpers.js";

test("rate buckets survive eviction (kept in Durable Object storage)", async () => {
  const storage = new Storage();
  const now = 1_000_000;
  let d = new Device({ storage }, {});
  let n = 0;
  while (await d.take("answer:m", now)) n++;
  assert.equal(n, 120);
  d = new Device({ storage }, {}); // evicted and recreated: same storage, still empty
  assert.equal(await d.take("answer:m", now), false);
  assert.ok(storage.m.has("rb:answer:m"));
});
