// SPDX-License-Identifier: Apache-2.0
//
// A game day round (docs/game-day.md) as its two roles see it: the operator
// injects a fault silently, the participant works it without being told which
// one it is, and the leaderboard credits a fix but not the escape hatch.
//
// GameDay stands in for the server. Both browsers read the same round from it,
// and it follows the rules of internal/httpapi and internal/results.
import { expect, problem, stubApi, test as base } from './fixtures'
import type { Page } from '@playwright/test'
import type {
  AuthRole, AuthStatus, Fault, IncidentActive, IncidentHistoryRecord, IncidentList,
  IncidentStatus, LeaderboardEntry, ResultRecord,
} from '../src/types'

const HOUR_MS = 3600 * 1000
const ROUND_SECONDS = 90

const FAULTS: Fault[] = [
  {
    name: 'service-selector-broken', displayName: 'Service selector mismatch: empty endpoints',
    description: 'Every request to the app is a 503.',
    verified: true, category: 'config', severity: 'medium', pinnedApps: [],
  },
  {
    name: 'oom-kill', displayName: 'OOMKilled: memory limit too low',
    description: 'The app is killed and restarted over and over.',
    verified: true, category: 'resources', severity: 'high', pinnedApps: [],
  },
]
const FAULT = FAULTS[0]

/** A recorded round, injected hoursAgo. */
function round(user: string, outcome: 'resolved' | 'auto-resolved', hoursAgo = 0): ResultRecord {
  const ended = Date.now() - hoursAgo * HOUR_MS
  return {
    kind: 'incident', name: FAULT.name, user, outcome, score: -1,
    startedAt: new Date(ended - ROUND_SECONDS * 1000).toISOString(),
    endedAt: new Date(ended).toISOString(),
    elapsedSeconds: ROUND_SECONDS,
  }
}

class GameDay {
  records: ResultRecord[] = []
  /** Set once the participant has repaired the app with kubectl. */
  repaired = false
  private active: IncidentActive | null = null

  /** The API as a signed-in user of this role gets it. */
  stubs(user: string, role: AuthRole) {
    const operatorOnly = (answer: (url: URL) => unknown) => (url: URL) =>
      role === 'operator' ? answer(url) : problem(403, 'this action requires the operator role')
    return {
      '/auth/me': { authEnabled: true, authenticated: true, user, role } satisfies AuthStatus,
      '/incidents': () => ({ faults: FAULTS, active: this.masked() }) satisfies IncidentList,
      [`/incidents/${FAULT.name}/inject`]: operatorOnly(url => this.inject(url)),
      '/incidents/resolve': operatorOnly(() => {
        this.end(user, 'auto-resolved')
        return { status: 'resolved', fault: FAULT.name }
      }),
      '/incidents/status': () => this.check(user),
      '/incidents/history': () => this.records.map(r => ({
        fault: r.name, injectedAt: r.startedAt, resolvedAt: r.endedAt,
        resolveSeconds: r.elapsedSeconds, hintsUsed: 0,
      })) satisfies IncidentHistoryRecord[],
      '/results': () => this.records,
      '/leaderboard': (url: URL) => this.leaderboard(url.searchParams.get('since')),
    }
  }

  private inject(url: URL) {
    const silent = url.searchParams.get('silent') === 'true'
    this.repaired = false
    this.active = { fault: FAULT.name, injectedAt: new Date().toISOString(), silent, hintsRevealed: 0 }
    return { status: 'injected', silent, ...(silent ? {} : { fault: FAULT }) }
  }

  /** The active incident without its fault's name while it is silent. */
  private masked(): IncidentActive | null {
    return this.active?.silent ? { ...this.active, fault: '(hidden)' } : this.active
  }

  /** The detection check. The first one to pass ends the round and credits user. */
  private check(user: string): IncidentStatus {
    const active = this.active
    if (!active) return { active: null }
    if (!this.repaired) return { active: this.masked(), resolved: false, check: { name: '', pass: false } }
    this.end(user, 'resolved')
    return { active, fault: FAULT, resolved: true, check: { name: 'service-has-endpoints', pass: true } }
  }

  private end(user: string, outcome: 'resolved' | 'auto-resolved') {
    this.records.push(round(user, outcome))
    this.active = null
  }

  /** Every run counts as a run; only a round fixed by hand counts as an incident. */
  private leaderboard(since: string | null): LeaderboardEntry[] {
    const kept = this.records.filter(r => !since || Date.parse(r.startedAt) >= Date.parse(since))
    return [...new Set(kept.map(r => r.user ?? ''))].map(user => {
      const runs = kept.filter(r => r.user === user)
      const fixed = runs.filter(r => r.outcome === 'resolved')
      return {
        user, totalScore: 0, challengesCompleted: 0, modulesCompleted: 0, hintsUsed: 0,
        incidentsResolved: fixed.length,
        avgMttrSeconds: fixed.length > 0 ? ROUND_SECONDS : 0,
        runs: runs.length,
      }
    }).sort((a, b) => b.incidentsResolved - a.incidentsResolved)
  }
}

/** `operator` and `participant` are two browsers signed in to the same game day. */
const test = base.extend<{ day: GameDay; operator: Page; participant: Page }>({
  // eslint-disable-next-line no-empty-pattern -- Playwright reads a fixture's needs from this pattern
  day: async ({}, provide) => {
    await provide(new GameDay())
  },
  operator: async ({ page, day }, provide) => {
    const unstubbed = await stubApi(page, day.stubs('olive', 'operator'))
    await provide(page)
    expect(unstubbed, 'operator requests with no stub').toEqual([])
  },
  participant: async ({ browser, day }, provide) => {
    const context = await browser.newContext()
    const page = await context.newPage()
    const unstubbed = await stubApi(page, day.stubs('pat', 'participant'))
    await provide(page)
    expect(unstubbed, 'participant requests with no stub').toEqual([])
    await context.close()
  },
})

/** Sends a POST from the page, for a request the UI has no control for. */
function post(page: Page, path: string) {
  return page.evaluate(async p => {
    const res = await fetch(`/api/v2${p}`, { method: 'POST' })
    return { status: res.status, body: await res.json() as { title?: string; fault?: unknown } }
  }, path)
}

/** The facilitator's `labctl incident inject <fault> --silent`. */
async function injectSilently(operator: Page) {
  await operator.goto('/incidents')
  const injected = await post(operator, `/incidents/${FAULT.name}/inject?silent=true`)
  expect(injected).toEqual({ status: 200, body: { status: 'injected', silent: true } })
  await operator.reload()
}

/** The Incidents page runs an incident and does not say which one: the fault is
 *  in the library with the others, and nothing marks it. */
async function expectHiddenOnIncidents(page: Page) {
  await expect(page.getByText('Active incident - hidden (silent mode)')).toBeVisible()
  await expect(page.getByText('Active', { exact: true })).toHaveCount(0)
  await expect(page.getByText(FAULT.displayName)).toHaveCount(1)
  await expect(page.getByText(FAULT.name)).toHaveCount(0)
}

test('a participant works a silent round without being told the fault', async ({ day, operator, participant }) => {
  await injectSilently(operator)

  await test.step('neither page names the fault', async () => {
    await participant.goto('/dashboard')
    await expect(participant.getByText('Active incident (its name is hidden)')).toBeVisible()
    await expect(participant.getByText(FAULT.displayName)).toHaveCount(0)
    await expect(participant.getByText(FAULT.name)).toHaveCount(0)

    await participant.goto('/incidents')
    await expectHiddenOnIncidents(participant)
  })

  await test.step('inject and resolve are the operator\'s', async () => {
    await expect(operator.getByRole('button', { name: 'Resolve', exact: true })).toBeVisible()
    await expect(participant.getByRole('button', { name: 'Resolve', exact: true })).toHaveCount(0)
    await expect(participant.getByRole('button', { name: /^Inject/ })).toHaveCount(0)
    await participant.getByRole('button', { name: 'Details' }).first().click()
    await expect(participant.getByRole('dialog')).toBeVisible()
    await expect(participant.getByRole('button', { name: /^Inject/ })).toHaveCount(0)
    await participant.getByRole('button', { name: 'Close', exact: true }).click()

    for (const path of ['/incidents/resolve', `/incidents/${FAULT.name}/inject`]) {
      const refused = await post(participant, path)
      expect(refused.status, path).toBe(403)
      expect(refused.body.title).toBe('this action requires the operator role')
    }
    await participant.reload()
    await expectHiddenOnIncidents(participant)
  })

  await test.step('a check that fails keeps the name hidden', async () => {
    await participant.getByRole('button', { name: 'Check if resolved' }).click()
    await expect(participant.getByText(/^Not resolved yet - keep digging/).first()).toBeVisible()
    await expectHiddenOnIncidents(participant)
    await participant.goto('/results')
    await expect(participant.getByText('No runs recorded yet.')).toBeVisible()
  })

  await test.step('a check that passes ends the round and credits the participant', async () => {
    day.repaired = true
    await participant.goto('/incidents')
    await participant.getByRole('button', { name: 'Check if resolved' }).click()
    await expect(participant.getByText('Detection check passes', { exact: true })).toBeVisible()
    await expect(participant.getByText('No active incident. Only an operator can inject one.')).toBeVisible()

    await participant.goto('/results')
    const run = participant.getByRole('row', { name: FAULT.name })
    await expect(run.getByRole('cell').nth(5)).toHaveText('resolved')
    await expect(run.getByRole('cell').nth(6)).toHaveText('pat')
  })
})

test('the leaderboard counts a fixed round and not one the operator ended', async ({ day, operator, participant }) => {
  // Two days ago, so All time and Last 4 hours give different answers.
  day.records.push(round('pat', 'resolved', 48), round('pat', 'resolved', 1))

  await injectSilently(operator)
  await operator.getByRole('button', { name: 'Resolve', exact: true }).click()
  await operator.getByRole('alertdialog').getByRole('button', { name: 'Resolve', exact: true }).click()
  await expect(operator.getByText('Incident resolved', { exact: true })).toBeVisible()

  for (const page of [operator, participant]) {
    await page.goto('/leaderboard')
    // Rank, user, score, challenges, incidents, modules, hints, average MTTR.
    const rows = page.getByRole('row')
    await expect(rows.nth(1).getByRole('cell')).toHaveText(['1', 'pat', '0', '0', '2', '0', '0', '1:30'])
    await expect(rows.nth(2).getByRole('cell')).toHaveText(['2', 'olive', '0', '0', '0', '0', '0', '-'])

    await page.getByLabel('Runs to rank').selectOption('Last 4 hours')
    await expect(rows.nth(1).getByRole('cell')).toHaveText(['1', 'pat', '0', '0', '1', '0', '0', '1:30'])
    await expect(rows.nth(2).getByRole('cell')).toHaveText(['2', 'olive', '0', '0', '0', '0', '0', '-'])
  }
})
