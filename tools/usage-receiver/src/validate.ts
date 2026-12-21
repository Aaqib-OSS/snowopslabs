export const EVENTS = ["init_succeeded", "fault_resolved", "module_passed", "challenge_passed"] as const;
export const OSES = ["linux", "darwin", "windows"] as const;
export const ARCHES = ["amd64", "arm64"] as const;
export const PROFILES = ["k3d", "kind", "incluster"] as const;

export interface UsageEvent {
  day: string;
  event: string;
  first: boolean;
  version: string;
  os: string;
  arch: string;
  profile: string;
  item: string;
}

export type Result = { ok: true; events: UsageEvent[] } | { ok: false; error: string };

const FIELDS = ["event", "first", "version", "os", "arch", "profile", "item", "day"];
const VERSION = /^[0-9A-Za-z.+-]{1,32}$/;
const ITEM = /^[a-z0-9][a-z0-9-]{0,63}$/;
const DAY = /^\d{4}-\d{2}-\d{2}$/;
const DAY_MS = 86_400_000;

function parseDay(s: string): number | null {
  if (!DAY.test(s)) return null;
  const t = Date.parse(`${s}T00:00:00Z`);
  if (Number.isNaN(t) || new Date(t).toISOString().slice(0, 10) !== s) return null;
  return t;
}

function oneOf(list: readonly string[], v: unknown): v is string {
  return typeof v === "string" && list.includes(v);
}

function validateOne(o: unknown, i: number, now: Date): string | UsageEvent {
  const at = `event ${i}`;
  if (typeof o !== "object" || o === null || Array.isArray(o)) return `${at}: must be an object`;
  const rec = o as Record<string, unknown>;
  for (const k of Object.keys(rec)) {
    if (!FIELDS.includes(k)) return `${at}: unknown field "${k.slice(0, 32)}"`;
  }
  if (!oneOf(EVENTS, rec.event)) return `${at}: bad event`;
  if (typeof rec.first !== "boolean") return `${at}: first must be a boolean`;
  if (typeof rec.version !== "string" || !VERSION.test(rec.version)) return `${at}: bad version`;
  if (!oneOf(OSES, rec.os)) return `${at}: bad os`;
  if (!oneOf(ARCHES, rec.arch)) return `${at}: bad arch`;
  if (!oneOf(PROFILES, rec.profile)) return `${at}: bad profile`;

  let item = "";
  if (rec.event === "init_succeeded") {
    if (rec.item !== undefined && rec.item !== "") return `${at}: item must be empty for init_succeeded`;
  } else if (typeof rec.item !== "string" || !(rec.item === "external" || ITEM.test(rec.item))) {
    return `${at}: bad item`;
  } else {
    item = rec.item;
  }

  if (typeof rec.day !== "string") return `${at}: bad day`;
  const t = parseDay(rec.day);
  if (t === null) return `${at}: bad day`;
  const today = Date.UTC(now.getUTCFullYear(), now.getUTCMonth(), now.getUTCDate());
  if (t < today - 2 * DAY_MS || t > today + DAY_MS) return `${at}: day out of range`;

  return {
    day: rec.day,
    event: rec.event,
    first: rec.first,
    version: rec.version,
    os: rec.os,
    arch: rec.arch,
    profile: rec.profile,
    item,
  };
}

export function validateBatch(body: unknown, now: Date): Result {
  if (!Array.isArray(body)) return { ok: false, error: "body must be a JSON array" };
  if (body.length < 1 || body.length > 100) return { ok: false, error: "send 1 to 100 events" };
  const events: UsageEvent[] = [];
  for (let i = 0; i < body.length; i++) {
    const r = validateOne(body[i], i, now);
    if (typeof r === "string") return { ok: false, error: r };
    events.push(r);
  }
  return { ok: true, events };
}
