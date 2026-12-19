// SPDX-License-Identifier: Apache-2.0
import { afterEach, describe, it, expect, vi } from 'vitest'
import {
  addsLine, labContents, loadPathStep, loadScenarioDetails, missingPrereqs, moduleCommand, prereqInstalled,
  stepOf, suggestScenario,
} from './nextStep'
import { page, serveContract } from '../test/contract'
import type { LearnModule, LearnPath, PlatformProviderEntry, Scenario } from '../types'

const traefik: PlatformProviderEntry = { category: 'ingress', name: 'traefik', installed: true }
const prometheus: PlatformProviderEntry = { category: 'monitoring/metrics', name: 'prometheus', installed: true }
const grafana: PlatformProviderEntry = { category: 'monitoring', name: 'grafana', installed: true }
const opencostOff: PlatformProviderEntry = { category: 'cost', name: 'opencost', installed: false }

function scenario(name: string, platform: string[], extra: Partial<Scenario> = {}): Scenario {
  return { name, displayName: name, description: '', category: 'x', active: false, prerequisites: { platform }, ...extra }
}

describe('prereqInstalled', () => {
  it.each([
    { name: 'a category takes any of its providers', pre: 'ingress', lab: [traefik], want: true },
    { name: 'a subcategory takes any of its providers', pre: 'monitoring/metrics', lab: [prometheus], want: true },
    { name: 'a category/provider pair takes that provider', pre: 'monitoring/grafana', lab: [grafana], want: true },
    { name: 'a provider that is listed but not installed does not count', pre: 'cost/opencost', lab: [opencostOff], want: false },
    { name: 'a lab without it', pre: 'data/kafka', lab: [traefik, prometheus], want: false },
    { name: 'a different provider in the same category does not count', pre: 'monitoring/grafana', lab: [{ ...grafana, name: 'other' }], want: false },
  ])('$name', ({ pre, lab, want }) => {
    expect(prereqInstalled(pre, lab)).toBe(want)
  })
})

describe('missingPrereqs and addsLine', () => {
  it('lists what the lab lacks, in the scenario\'s order', () => {
    const s = scenario('obs', ['ingress', 'monitoring/metrics', 'monitoring/grafana'])
    expect(missingPrereqs(s, [traefik])).toEqual(['monitoring/metrics', 'monitoring/grafana'])
    expect(addsLine(missingPrereqs(s, [traefik]))).toBe('Adds metrics, grafana first.')
  })

  it('says the scenario runs as the lab is when nothing is missing', () => {
    expect(addsLine(missingPrereqs(scenario('drain', ['ingress']), [traefik]))).toBe('Runs on what your lab has now.')
  })
})

describe('suggestScenario', () => {
  const lean = [traefik]

  it('picks the scenario that adds the fewest components', () => {
    const got = suggestScenario([
      scenario('kafka', ['ingress', 'data/kafka'], { level: 'beginner' }),
      scenario('drain', ['ingress'], { level: 'advanced' }),
    ], lean)
    expect(got?.name).toBe('drain')
  })

  it('breaks a tie with the easier level, then the catalog order', () => {
    const got = suggestScenario([
      scenario('a', ['ingress'], { level: 'advanced' }),
      scenario('b', ['ingress'], { level: 'beginner' }),
      scenario('c', ['ingress'], { level: 'beginner' }),
    ], lean)
    expect(got?.name).toBe('b')
  })

  it('leaves out a running scenario and one that needs more agent nodes than the cluster has', () => {
    const got = suggestScenario([
      scenario('running', [], { active: true }),
      scenario('drill', [], { requirements: { agents: 2 } }),
      scenario('fits', ['data/kafka']),
    ], lean, 2)
    expect(got?.name).toBe('fits')
  })

  it('does not judge agent nodes when the cluster size is unknown', () => {
    expect(suggestScenario([scenario('drill', [], { requirements: { agents: 2 } })], lean)?.name).toBe('drill')
  })

  it('is null when nothing fits', () => {
    expect(suggestScenario([scenario('running', [], { active: true })], lean)).toBeNull()
  })
})

describe('labContents', () => {
  it('reads ingress, metrics and Grafana from the installed providers', () => {
    expect(labContents([traefik])).toEqual({ ingress: true, metrics: false, grafana: false })
    expect(labContents([traefik, prometheus, grafana])).toEqual({ ingress: true, metrics: true, grafana: true })
  })
})

const mod = (type: string, ref: string): LearnModule => ({ name: ref, displayName: ref, hasIntro: false, completed: false, action: { type, ref } })

describe('moduleCommand', () => {
  it.each([
    { type: 'incident', ref: 'oom-kill', want: 'labctl incident inject oom-kill --deploy-prereqs' },
    { type: 'scenario', ref: 'observability-sre', want: 'labctl scenario up observability-sre --deploy-prereqs' },
    { type: 'command', ref: 'labctl challenge start on-call-shift', want: 'labctl challenge start on-call-shift' },
  ])('$type', ({ type, ref, want }) => {
    expect(moduleCommand(mod(type, ref))).toBe(want)
  })
})

describe('stepOf', () => {
  const path: LearnPath = {
    name: 'kubernetes-on-call', displayName: 'Kubernetes on-call', description: '', tags: [],
    modules: [mod('incident', 'crashloop-bad-config'), mod('incident', 'oom-kill')],
  }

  it('is the module progress names next', () => {
    expect(stepOf(path, { path: path.name, started: true, completed: [0], nextIdx: 1 })?.module.name).toBe('oom-kill')
  })

  it('is the first unfinished module when progress names none', () => {
    expect(stepOf(path, { path: path.name, started: true, completed: [0] })?.index).toBe(1)
  })

  it('is null for a path not started, or finished', () => {
    expect(stepOf(path, { path: path.name, started: false })).toBeNull()
    expect(stepOf(path, { path: path.name, started: true, completed: [0, 1], nextIdx: -1 })).toBeNull()
  })
})

describe('loading through the API', () => {
  afterEach(() => { vi.unstubAllGlobals() })

  it('keeps a scenario\'s catalog row when its details cannot be read', async () => {
    const server = serveContract()
    server.override('GET', '/scenarios', 200, page([scenario('a', []), scenario('b', [])]))
    server.override('GET', '/scenarios/a', 200, scenario('a', ['ingress']))
    server.override('GET', '/scenarios/b', 500, { title: 'Error', status: 500, detail: 'boom' })
    const got = await loadScenarioDetails()
    expect(got.map(s => [s.name, s.prerequisites?.platform])).toEqual([['a', ['ingress']], ['b', []]])
  })

  it('skips finished and unstarted paths, and asks no more once it finds a step', async () => {
    const server = serveContract()
    const summary = (name: string, completedCount: number) =>
      ({ name, displayName: name, description: '', tags: [], estimatedMinutes: 0, moduleCount: 1, completedCount })
    server.override('GET', '/learn/paths', 200, page([summary('done', 1), summary('fresh', 0), summary('going', 0), summary('later', 0)]))
    server.override('GET', '/learn/paths/fresh/progress', 200, { path: 'fresh', started: false })
    server.override('GET', '/learn/paths/going/progress', 200, { path: 'going', started: true, completed: [], nextIdx: 0 })
    server.override('GET', '/learn/paths/going', 200, { name: 'going', displayName: 'Going', description: '', tags: [], modules: [mod('incident', 'oom-kill')] })
    const got = await loadPathStep()
    expect(got?.path.name).toBe('going')
    expect(server.requests).not.toContain('GET /learn/paths/done/progress')
    expect(server.requests).not.toContain('GET /learn/paths/later/progress')
  })

  it('is null when no path is in progress', async () => {
    serveContract()
    expect(await loadPathStep()).toBeNull()
  })
})
