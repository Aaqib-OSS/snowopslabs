import { describe, expect, it } from "vitest";
import { validateBatch } from "../src/validate";

const now = new Date("2026-12-16T10:00:00Z");
const base = {
  event: "fault_resolved",
  first: true,
  version: "1.13.0",
  os: "linux",
  arch: "arm64",
  profile: "k3d",
  item: "oom-kill",
  day: "2026-12-16",
};
const init = { ...base, event: "init_succeeded", item: undefined };

describe("validateBatch", () => {
  it("accepts a good event and an init event without item", () => {
    const r = validateBatch([base, init, { ...init, item: "" }], now);
    expect(r.ok).toBe(true);
    if (r.ok) expect(r.events.map((e) => e.item)).toEqual(["oom-kill", "", ""]);
  });

  it("accepts external and the edge days", () => {
    expect(validateBatch([{ ...base, item: "external", day: "2026-12-14" }], now).ok).toBe(true);
    expect(validateBatch([{ ...base, day: "2026-12-17" }], now).ok).toBe(true);
  });

  const bad: [string, unknown][] = [
    ["not an array", base],
    ["empty array", []],
    ["101 events", Array(101).fill(base)],
    ["non-object entry", ["x"]],
    ["unknown field", [{ ...base, ip: "1.2.3.4" }]],
    ["bad event", [{ ...base, event: "other" }]],
    ["first as string", [{ ...base, first: "true" }]],
    ["version too long", [{ ...base, version: "1".repeat(33) }]],
    ["version bad char", [{ ...base, version: "1.0/x" }]],
    ["bad os", [{ ...base, os: "plan9" }]],
    ["bad arch", [{ ...base, arch: "386" }]],
    ["bad profile", [{ ...base, profile: "minikube" }]],
    ["missing item", [{ ...base, item: undefined }]],
    ["uppercase item", [{ ...base, item: "OOM" }]],
    ["item too long", [{ ...base, item: "a".repeat(65) }]],
    ["init with item", [{ ...init, item: "x" }]],
    ["day too old", [{ ...base, day: "2026-12-13" }]],
    ["day past tomorrow", [{ ...base, day: "2026-12-18" }]],
    ["day not a date", [{ ...base, day: "2026-02-30" }]],
    ["day wrong shape", [{ ...base, day: "16-12-2026" }]],
    ["day not a string", [{ ...base, day: 20261216 }]],
  ];
  it.each(bad)("rejects %s", (_name, body) => {
    expect(validateBatch(body, now).ok).toBe(false);
  });

  it("rejects the whole batch when one event is bad", () => {
    expect(validateBatch([base, { ...base, os: "x" }], now).ok).toBe(false);
  });
});
