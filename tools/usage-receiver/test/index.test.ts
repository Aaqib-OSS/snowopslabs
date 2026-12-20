import { describe, expect, it } from "vitest";
import { cutoffDay, fold, handle } from "../src/index";
import { fakeDB } from "./fake-d1";

const now = new Date("2026-12-16T10:00:00Z");
const ev = {
  event: "module_passed",
  first: false,
  version: "1.13.0",
  os: "darwin",
  arch: "arm64",
  profile: "kind",
  item: "pods",
  day: "2026-12-16",
};

function post(body: string, headers: Record<string, string> = { "content-type": "application/json" }) {
  return new Request("https://x.test/v1/events", { method: "POST", body, headers });
}

describe("POST /v1/events", () => {
  it("stores the batch in one call and answers 202", async () => {
    const { env, batches } = fakeDB();
    const res = await handle(post(JSON.stringify([ev, ev])), env, now);
    expect(res.status).toBe(202);
    expect(await res.json()).toEqual({ accepted: 2 });
    expect(batches).toHaveLength(1);
    expect(batches[0]).toHaveLength(2);
    expect(batches[0][0].args).toEqual(["2026-12-16", "module_passed", 0, "1.13.0", "darwin", "arm64", "kind", "pods"]);
  });

  it("accepts a charset on the content type", async () => {
    const { env } = fakeDB();
    const res = await handle(post(JSON.stringify([ev]), { "content-type": "application/json; charset=utf-8" }), env, now);
    expect(res.status).toBe(202);
  });

  it("rejects a bad batch with 400 and stores nothing", async () => {
    const { env, batches } = fakeDB();
    const res = await handle(post(JSON.stringify([ev, { ...ev, extra: 1 }])), env, now);
    expect(res.status).toBe(400);
    expect(Object.keys((await res.json()) as object)).toEqual(["error"]);
    expect(batches).toHaveLength(0);
  });

  it("rejects invalid JSON with 400", async () => {
    const { env } = fakeDB();
    expect((await handle(post("{nope"), env, now)).status).toBe(400);
  });

  it("rejects a wrong content type with 415", async () => {
    const { env } = fakeDB();
    const res = await handle(post("[]", { "content-type": "text/plain" }), env, now);
    expect(res.status).toBe(415);
  });

  it("rejects a body over 32 KB with 413", async () => {
    const { env, batches } = fakeDB();
    const res = await handle(post(JSON.stringify([{ ...ev, version: "1".repeat(40000) }])), env, now);
    expect(res.status).toBe(413);
    expect(batches).toHaveLength(0);
  });

  it("rejects other methods with 405", async () => {
    const { env } = fakeDB();
    const res = await handle(new Request("https://x.test/v1/events"), env, now);
    expect(res.status).toBe(405);
    expect(res.headers.get("allow")).toBe("POST");
  });
});

describe("other routes", () => {
  it("GET / says what the endpoint is and links the RFC", async () => {
    const { env } = fakeDB();
    const text = await (await handle(new Request("https://x.test/"), env, now)).text();
    expect(text).toContain("0003-opt-in-usage-counts");
  });

  it("answers 404 on unknown paths", async () => {
    const { env } = fakeDB();
    expect((await handle(new Request("https://x.test/nope"), env, now)).status).toBe(404);
  });

  it("GET /v1/summary merges raw rows and monthly totals", async () => {
    const row = { month: "2026-11", event: "init_succeeded", version: "1.12.0", os: "linux", profile: "k3d" };
    const { env } = fakeDB({
      "FROM events": [{ ...row, n: 2 }],
      "FROM monthly": [{ ...row, n: 5 }, { ...row, month: "2025-01", n: 1 }],
    });
    const res = await handle(new Request("https://x.test/v1/summary"), env, now);
    expect(res.status).toBe(200);
    const body = (await res.json()) as { counts: { month: string; n: number }[] };
    expect(body.counts.map((c) => [c.month, c.n])).toEqual([
      ["2025-01", 1],
      ["2026-11", 7],
    ]);
  });
});

describe("scheduled fold", () => {
  it("cuts at the start of the month 13 months back", () => {
    expect(cutoffDay(now)).toBe("2025-11-01");
    expect(cutoffDay(new Date("2026-01-05T00:00:00Z"))).toBe("2024-12-01");
  });

  it("folds then deletes in one batch", async () => {
    const { env, batches } = fakeDB();
    await fold(env, now);
    expect(batches).toHaveLength(1);
    expect(batches[0].map((c) => c.sql.split(" ")[0])).toEqual(["INSERT", "DELETE"]);
    expect(batches[0].map((c) => c.args)).toEqual([["2025-11-01"], ["2025-11-01"]]);
  });
});
