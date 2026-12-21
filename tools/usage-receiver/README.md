# Usage receiver

A small Cloudflare Worker with a D1 database. It receives the opt-in anonymous
usage counts that `labctl` can send, as designed in
[RFC 0003](../../docs/rfcs/0003-opt-in-usage-counts.md). Reading this source is
how you check that it stores what the RFC says it stores.

## What it stores

One row per event, with only these fields: `day` (UTC date), `event`, `first`,
`version`, `os`, `arch`, `profile` and `item` (a catalog name, `external`, or
empty for `init_succeeded`).

Raw rows are kept for 13 months. A daily job then adds them to a monthly total
per event, version, OS and profile, and deletes them.

## What it never stores

- IP addresses, request headers, user agents, or any time finer than the day.
- Any identifier for a machine, a person or a session.
- Anything outside the fields above. A request with an unknown field, a wrong
  type or a bad value is rejected whole with `400`.

The code reads only the `content-type` and `content-length` headers, and never
logs a request.

## Endpoints

| Route | What it does |
|---|---|
| `POST /v1/events` | Body: a JSON array of 1 to 100 events. `202 {"accepted":N}`; `400` bad body; `413` over 32 KB; `415` not `application/json`; `405` wrong method |
| `GET /v1/summary` | Public counts per month, event, version, OS and profile |
| `GET /` | One line saying what this is, with a link to the RFC |

An event's `day` must be within 2 days of the server's UTC date and no later
than tomorrow.

## Tests

```bash
cd tools/usage-receiver
npm ci
npm test
npm run typecheck
```

The tests run offline against a small in-memory stand-in for the D1 calls.

## Deploy

You need a Cloudflare account and Node (the `npx wrangler` commands below fetch `wrangler` on first use).

1. Create the database and copy the `database_id` it prints:

   ```bash
   npx wrangler d1 create snowopslabs-usage
   ```

2. Put that id in `wrangler.toml`, replacing `REPLACE-WITH-D1-DATABASE-ID`.
3. Create the tables:

   ```bash
   npx wrangler d1 migrations apply snowopslabs-usage --remote
   ```

4. Deploy:

   ```bash
   npx wrangler deploy
   ```

5. Attach a custom domain: in the Cloudflare dashboard open the Worker, then
   Settings, Domains and Routes, and add the domain. Or add a `routes` entry
   with `custom_domain = true` to `wrangler.toml`.

## Forks and internal use

`labctl` sends to the maintainers' receiver by default, and only when a user has
turned counts on. A fork or a team running the lab internally deploys its own
copy of this Worker and sets `SNOWOPS_USAGE_URL` to its address.
