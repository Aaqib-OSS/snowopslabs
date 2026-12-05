// SPDX-License-Identifier: Apache-2.0

/** The Traffic form fields a link can prefill. Every field is optional. */
export interface TrafficPrefill {
  profile?: string
  rps?: number
  duration?: string
  app?: string
}

export const RPS_MIN = 1
export const RPS_MAX = 10000

/** Reads a `labctl traffic start ...` command into the form fields it sets.
 *  Returns null for any other command, so only traffic commands get a link.
 *  Flags the form has no field for (--target, --method) are dropped. */
export function parseTrafficCommand(command: string): TrafficPrefill | null {
  const tokens = command.trim().split(/\s+/)
  if (tokens[0] !== 'labctl' || tokens[1] !== 'traffic' || tokens[2] !== 'start') return null

  const flags: Record<string, string> = {}
  for (let i = 3; i < tokens.length; i++) {
    const m = /^--([a-z-]+)(?:=(.*))?$/.exec(tokens[i])
    if (!m) continue
    const value = m[2] ?? tokens[i + 1]
    if (value === undefined || (m[2] === undefined && value.startsWith('--'))) continue
    flags[m[1]] = value
    if (m[2] === undefined) i++
  }

  const prefill: TrafficPrefill = {}
  if (flags.profile) prefill.profile = flags.profile
  if (flags.rps !== undefined && /^\d+$/.test(flags.rps)) prefill.rps = Number(flags.rps)
  if (flags.duration) prefill.duration = flags.duration
  if (flags.app) prefill.app = flags.app
  return prefill
}

/** The Traffic page URL that opens the form with these fields filled in. */
export function trafficPath(prefill: TrafficPrefill): string {
  const q = new URLSearchParams()
  if (prefill.profile) q.set('profile', prefill.profile)
  if (prefill.rps !== undefined) q.set('rps', String(prefill.rps))
  if (prefill.duration) q.set('duration', prefill.duration)
  if (prefill.app) q.set('app', prefill.app)
  const s = q.toString()
  return s ? `/traffic?${s}` : '/traffic'
}

/** Reads the form fields from a query string. An rps outside 1-10000 (or not a
 *  whole number) is ignored rather than clamped, so a bad link leaves the
 *  default instead of silently running a load the author did not ask for. */
export function prefillFromQuery(params: URLSearchParams): TrafficPrefill {
  const prefill: TrafficPrefill = {}
  const profile = params.get('profile')
  if (profile) prefill.profile = profile
  const rps = params.get('rps')
  if (rps !== null && /^\d+$/.test(rps)) {
    const n = Number(rps)
    if (n >= RPS_MIN && n <= RPS_MAX) prefill.rps = n
  }
  const duration = params.get('duration')
  if (duration) prefill.duration = duration
  const app = params.get('app')
  if (app) prefill.app = app
  return prefill
}
