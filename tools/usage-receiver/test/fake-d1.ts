import type { Env } from "../src/index";

export interface Call {
  sql: string;
  args: unknown[];
}

// Records every statement and returns canned rows for SELECTs, keyed by a SQL fragment.
export function fakeDB(canned: Record<string, unknown[]> = {}) {
  const batches: Call[][] = [];
  const stmt = (sql: string, args: unknown[] = []) => ({
    sql,
    args,
    bind: (...a: unknown[]) => stmt(sql, a),
  });
  const db = {
    prepare: (sql: string) => stmt(sql),
    batch: async (stmts: { sql: string; args: unknown[] }[]) => {
      batches.push(stmts.map((s) => ({ sql: s.sql, args: s.args })));
      return stmts.map((s) => {
        const key = Object.keys(canned).find((k) => s.sql.includes(k));
        return { results: key ? canned[key] : [], success: true };
      });
    },
  };
  return { env: { DB: db as unknown as D1Database } as Env, batches };
}
