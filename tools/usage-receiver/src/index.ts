import { validateBatch } from "./validate";

export interface Env {
  DB: D1Database;
}

const MAX_BODY = 32 * 1024;
const RFC = "https://github.com/snowops-oss/snowopslabs/blob/main/docs/rfcs/0003-opt-in-usage-counts.md";

const INSERT_EVENT =
  "INSERT INTO events (day, event, first, version, os, arch, profile, item) VALUES (?, ?, ?, ?, ?, ?, ?, ?)";
const RAW_COUNTS =
  "SELECT substr(day, 1, 7) AS month, event, version, os, profile, COUNT(*) AS n FROM events GROUP BY 1, 2, 3, 4, 5";
const MONTHLY_COUNTS = "SELECT month, event, version, os, profile, n FROM monthly";
const FOLD =
  "INSERT INTO monthly (month, event, version, os, profile, n) " +
  "SELECT substr(day, 1, 7), event, version, os, profile, COUNT(*) FROM events WHERE day < ? " +
  "GROUP BY 1, 2, 3, 4, 5 " +
  "ON CONFLICT (month, event, version, os, profile) DO UPDATE SET n = n + excluded.n";
const PRUNE = "DELETE FROM events WHERE day < ?";

function json(status: number, body: unknown, headers: Record<string, string> = {}): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { "content-type": "application/json", ...headers },
  });
}

const fail = (status: number, error: string, headers?: Record<string, string>) =>
  json(status, { error }, headers);

async function receive(request: Request, env: Env, now: Date): Promise<Response> {
  const type = request.headers.get("content-type") ?? "";
  if (!/^application\/json\s*(;|$)/i.test(type)) return fail(415, "content-type must be application/json");

  const declared = Number(request.headers.get("content-length") ?? "0");
  if (declared > MAX_BODY) return fail(413, "body over 32 KB");
  const raw = await request.arrayBuffer();
  if (raw.byteLength > MAX_BODY) return fail(413, "body over 32 KB");

  let body: unknown;
  try {
    body = JSON.parse(new TextDecoder("utf-8", { fatal: true, ignoreBOM: false }).decode(raw));
  } catch {
    return fail(400, "body is not valid JSON");
  }
  const result = validateBatch(body, now);
  if (!result.ok) return fail(400, result.error);

  await env.DB.batch(
    result.events.map((e) =>
      env.DB.prepare(INSERT_EVENT).bind(e.day, e.event, e.first ? 1 : 0, e.version, e.os, e.arch, e.profile, e.item),
    ),
  );
  return json(202, { accepted: result.events.length });
}

interface Row {
  month: string;
  event: string;
  version: string;
  os: string;
  profile: string;
  n: number;
}

async function summary(env: Env): Promise<Response> {
  const [raw, monthly] = await env.DB.batch<Row>([env.DB.prepare(RAW_COUNTS), env.DB.prepare(MONTHLY_COUNTS)]);
  const merged = new Map<string, Row>();
  for (const r of [...(raw.results ?? []), ...(monthly.results ?? [])]) {
    const key = [r.month, r.event, r.version, r.os, r.profile].join("\u0000");
    const have = merged.get(key);
    if (have) have.n += r.n;
    else merged.set(key, { ...r });
  }
  const counts = [...merged.values()].sort((a, b) =>
    (a.month + a.event + a.version + a.os + a.profile).localeCompare(b.month + b.event + b.version + b.os + b.profile),
  );
  return json(200, { counts }, { "cache-control": "public, max-age=300" });
}

export function cutoffDay(now: Date): string {
  const d = new Date(Date.UTC(now.getUTCFullYear(), now.getUTCMonth() - 13, 1));
  return d.toISOString().slice(0, 10);
}

export async function fold(env: Env, now: Date): Promise<void> {
  const cutoff = cutoffDay(now);
  await env.DB.batch([env.DB.prepare(FOLD).bind(cutoff), env.DB.prepare(PRUNE).bind(cutoff)]);
}

export async function handle(request: Request, env: Env, now: Date = new Date()): Promise<Response> {
  const path = new URL(request.url).pathname;
  if (path === "/v1/events") {
    if (request.method !== "POST") return fail(405, "use POST", { allow: "POST" });
    return receive(request, env, now);
  }
  if (path === "/v1/summary") {
    if (request.method !== "GET") return fail(405, "use GET", { allow: "GET" });
    return summary(env);
  }
  if (path === "/") {
    if (request.method !== "GET") return fail(405, "use GET", { allow: "GET" });
    return new Response(`SnowOps Labs opt-in usage counts receiver. Design: ${RFC}\n`, {
      headers: { "content-type": "text/plain; charset=utf-8" },
    });
  }
  return fail(404, "not found");
}

export default {
  fetch: (request: Request, env: Env) => handle(request, env),
  scheduled: (_event: ScheduledController, env: Env, ctx: ExecutionContext) => {
    ctx.waitUntil(fold(env, new Date()));
  },
};
