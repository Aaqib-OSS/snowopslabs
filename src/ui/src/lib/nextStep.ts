// SPDX-License-Identifier: Apache-2.0
//
// What the dashboard offers as the learner's next step, and what a scenario
// adds to the lab. Pure functions over what the API already returns, so the
// choice is tested without rendering anything.

import { api } from '../api/client'
import type { LearnModule, LearnPath, LearnProgress, PlatformProviderEntry, Scenario } from '../types'

/** The incident a learner with no path and no active incident starts with. */
export const FIRST_INCIDENT = 'crashloop-bad-config'

/** The path the docs send a learner to after their first fix. */
export const ON_CALL_PATH = 'kubernetes-on-call'

/** True when an installed provider satisfies a platform prerequisite. It
 *  matches labctl: a (sub)category such as "ingress" or "monitoring/metrics"
 *  takes any of its providers, and "cost/opencost" takes that provider. */
export function prereqInstalled(pre: string, installed: PlatformProviderEntry[]): boolean {
  const slash = pre.lastIndexOf('/')
  return installed.some(e => e.installed && (
    e.category === pre ||
    (slash >= 0 && e.category === pre.slice(0, slash) && e.name === pre.slice(slash + 1))
  ))
}

/** The platform prerequisites a scenario needs that the lab does not have:
 *  what `labctl scenario up` installs first. */
export function missingPrereqs(s: Scenario, installed: PlatformProviderEntry[]): string[] {
  return (s.prerequisites?.platform ?? []).filter(p => !prereqInstalled(p, installed))
}

/** A prerequisite as a person reads it: "monitoring/grafana" is "grafana". */
export function prereqLabel(pre: string): string {
  return pre.split('/').pop() || pre
}

/** What a scenario will add before it runs, as one sentence. */
export function addsLine(missing: string[]): string {
  if (missing.length === 0) return 'Runs on what your lab has now.'
  return `Adds ${missing.map(prereqLabel).join(', ')} first.`
}

const LEVEL_RANK: Record<string, number> = { beginner: 0, intermediate: 1, advanced: 2 }

/** The scenario that fits this lab best: not running, needs no more agent
 *  nodes than the cluster has, adds the fewest components, then the easiest.
 *  Ties keep the catalog's order. Null when nothing fits. */
export function suggestScenario(scenarios: Scenario[], installed: PlatformProviderEntry[], nodeCount?: number): Scenario | null {
  const agents = nodeCount && nodeCount > 0 ? nodeCount - 1 : undefined
  const fits = scenarios.filter(s => !s.active &&
    !(agents !== undefined && (s.requirements?.agents ?? 0) > agents))
  let best: Scenario | null = null
  let bestKey: [number, number] = [Infinity, Infinity]
  for (const s of fits) {
    const key: [number, number] = [missingPrereqs(s, installed).length, LEVEL_RANK[s.level ?? 'intermediate'] ?? 1]
    if (key[0] < bestKey[0] || (key[0] === bestKey[0] && key[1] < bestKey[1])) {
      best = s
      bestKey = key
    }
  }
  return best
}

/** What the lab has of the three things most content needs. */
export interface LabContents {
  ingress: boolean
  metrics: boolean
  grafana: boolean
}

export function labContents(installed: PlatformProviderEntry[]): LabContents {
  return {
    ingress: prereqInstalled('ingress', installed),
    metrics: prereqInstalled('monitoring/metrics', installed),
    grafana: prereqInstalled('monitoring/grafana', installed),
  }
}

/** The command that does a path module's work. */
export function moduleCommand(m: LearnModule): string {
  switch (m.action.type) {
    case 'scenario': return `labctl scenario up ${m.action.ref} --deploy-prereqs`
    case 'incident': return `labctl incident inject ${m.action.ref} --deploy-prereqs`
    default: return m.action.ref
  }
}

/** The next step of a path the learner has started and not finished. */
export interface PathStep {
  path: LearnPath
  progress: LearnProgress
  module: LearnModule
  index: number
}

/** Picks the step from a started path's progress, or null when it is done. */
export function stepOf(path: LearnPath, progress: LearnProgress): PathStep | null {
  if (!progress.started) return null
  const index = progress.nextIdx ?? path.modules.findIndex((_, i) => !progress.completed?.includes(i))
  if (index < 0 || index >= path.modules.length) return null
  return { path, progress, module: path.modules[index], index }
}

/** Reads the first started, unfinished path's next step, or null when no path
 *  is in progress. The API has no "active path", so this asks each unfinished
 *  path for its progress. */
export async function loadPathStep(): Promise<PathStep | null> {
  const paths = await api.listLearnPaths()
  for (const p of paths) {
    if (p.moduleCount > 0 && p.completedCount >= p.moduleCount) continue
    const progress = await api.getLearnProgress(p.name)
    if (!progress.started) continue
    const step = stepOf(await api.getLearnPath(p.name), progress)
    if (step) return step
  }
  return null
}

/** Reads every scenario with its details: the catalog rows carry no
 *  prerequisites, so each scenario's own answer supplies them. */
export async function loadScenarioDetails(): Promise<Scenario[]> {
  const rows = await api.listScenarios()
  return Promise.all(rows.map(async row => {
    try {
      return { ...row, ...(await api.getScenario(row.name)) }
    } catch {
      return row
    }
  }))
}
