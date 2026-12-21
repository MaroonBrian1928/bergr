import { Device, Pair, handle, _resetCache } from "../src/index.js";

export class Storage {
  constructor() { this.m = new Map(); this.alarm = null; }
  async get(k) {
    if (Array.isArray(k)) return new Map(k.filter((x) => this.m.has(x)).map((x) => [x, structuredClone(this.m.get(x))]));
    return this.m.has(k) ? structuredClone(this.m.get(k)) : undefined;
  }
  async put(k, v) {
    if (typeof k === "string") this.m.set(k, structuredClone(v));
    else for (const [a, b] of Object.entries(k)) this.m.set(a, structuredClone(b));
  }
  async delete(k) { for (const x of Array.isArray(k) ? k : [k]) this.m.delete(x); }
  async deleteAll() { this.m.clear(); }
  async list({ prefix = "" } = {}) {
    return new Map([...this.m].filter(([k]) => k.startsWith(prefix)).sort().map(([k, v]) => [k, structuredClone(v)]));
  }
  async setAlarm(t) { this.alarm = t; }
  async getAlarm() { return this.alarm; }
  async deleteAlarm() { this.alarm = null; }
}

export class NS {
  constructor(Cls, env) { this.Cls = Cls; this.env = env; this.items = new Map(); }
  idFromName(n) { return n; }
  get(id) {
    if (!this.items.has(id)) {
      const storage = new Storage();
      this.items.set(id, { storage, obj: new this.Cls({ storage }, this.env), tail: Promise.resolve() });
    }
    const it = this.items.get(id);
    return { fetch: (r) => { const run = it.tail.then(() => it.obj.fetch(r)); it.tail = run.catch(() => {}); return run; } };
  }
  all() { return [...this.items.values()]; }
}

export const IP = "1.2.3.4";
export const TOKEN = "ab".repeat(32);
export const M1 = "aDHAf21jV8vSqPzW-4CmCJ";
export const M2 = "bDHAf21jV8vSqPzW-4CmCJ";

export async function makeEnv(extra = {}) {
  const { privateKey } = await crypto.subtle.generateKey({ name: "ECDSA", namedCurve: "P-256" }, true, ["sign", "verify"]);
  const der = Buffer.from(await crypto.subtle.exportKey("pkcs8", privateKey)).toString("base64");
  const pem = "-----BEGIN PRIVATE KEY-----\n" + der.match(/.{1,64}/g).join("\n") + "\n-----END PRIVATE KEY-----\n";
  const env = {
    APNS_TEAM_ID: "TEAM", APNS_SANDBOX_KEY_ID: "K", APNS_SANDBOX_KEY: pem,
    APNS_PRODUCTION_KEY_ID: "K", APNS_PRODUCTION_KEY: pem,
    ALLOWED_BUNDLE_IDS: "app.bergr, app.bergr.dev", IP_HASH_KEY: "hash-key", ...extra,
  };
  env.DEVICE = new NS(Device, env);
  env.PAIR = new NS(Pair, env);
  return env;
}

export const req = (path, method, body, headers = {}) =>
  new Request("https://relay.test" + path, {
    method,
    headers: { "CF-Connecting-IP": IP, ...headers },
    body: body === undefined ? undefined : typeof body === "string" ? body : JSON.stringify(body),
  });
export const auth = (cred) => ({ authorization: "Bearer " + cred });
export const call = (env, path, method, body, headers) => handle(req(path, method, body, headers), env);

export async function setup(env, bundle = "app.bergr", sandbox = true) {
  const r = await call(env, "/v1/register", "POST", { token: TOKEN, bundle_id: bundle, sandbox });
  const admin = (await r.json()).credential;
  const h1 = (await (await call(env, "/v1/helpers", "POST", { machine: M1 }, auth(admin))).json()).credential;
  return { admin, h1 };
}

export function hook(t) {
  const st = { calls: [], clock: 1_700_000_000_000, apns: () => new Response("", { status: 200 }), logs: [] };
  _resetCache();
  t.mock.method(Date, "now", () => st.clock);
  t.mock.method(globalThis, "fetch", async (url, init) => { st.calls.push({ url, init }); return st.apns(); });
  for (const f of ["log", "error", "warn", "info"]) t.mock.method(console, f, (...a) => st.logs.push(a.join(" ")));
  st.advance = (ms) => { st.clock += ms; };
  return st;
}
