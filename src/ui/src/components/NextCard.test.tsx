// SPDX-License-Identifier: Apache-2.0
//
// The dashboard's next-step card, against the server's real answers
// (test/contract.ts) with the states the goldens do not hold set per test.
import { render, screen, within } from '@testing-library/react'
import userEvent from '@testing-library/user-event'
import { QueryClient, QueryClientProvider } from '@tanstack/react-query'
import { MemoryRouter } from 'react-router-dom'
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest'
import { golden, page, serveContract, type ContractServer } from '../test/contract'
import { NextCard } from './NextCard'
import type { IncidentList, PlatformProviderEntry, Scenario } from '../types'

let server: ContractServer
beforeEach(() => { server = serveContract() })
afterEach(() => { vi.unstubAllGlobals() })

const traefik: PlatformProviderEntry = { category: 'ingress', name: 'traefik', installed: true }

function renderCard(installed: PlatformProviderEntry[] = [traefik], nodeCount?: number) {
  const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
  const notify = vi.fn()
  render(
    <QueryClientProvider client={client}>
      <MemoryRouter><NextCard notify={notify} installed={installed} nodeCount={nodeCount} /></MemoryRouter>
    </QueryClientProvider>,
  )
  return { notify }
}

function activeIncident(silent: boolean) {
  const list = golden<IncidentList>('GET', '/incidents')
  server.override('GET', '/incidents', 200, {
    ...list,
    active: { fault: 'demo-fault', injectedAt: '2026-05-01T10:00:00Z', silent, hintsRevealed: 0 },
  })
}

function serveScenarios(list: Scenario[]) {
  server.override('GET', '/scenarios', 200, page(list))
  for (const s of list) server.override('GET', `/scenarios/${s.name}`, 200, s)
}

const sc = (name: string, platform: string[], level = 'intermediate'): Scenario =>
  ({ name, displayName: `The ${name} scenario`, description: '', category: 'x', active: false, level, prerequisites: { platform } })

describe('NextCard', () => {
  it('offers the first incident when nothing is running and no path is started', async () => {
    server.override('GET', '/incidents/history', 200, [])
    renderCard()
    const card = await screen.findByRole('region', { name: 'Next step' })
    expect(await within(card).findByText('Start your first incident')).toBeInTheDocument()
    expect(within(card).getByText('labctl start crashloop-bad-config')).toBeInTheDocument()
  })

  it('offers the on-call path once an incident has been fixed', async () => {
    server.override('GET', '/incidents/history', 200, [{
      fault: 'crashloop-bad-config', injectedAt: '2026-05-01T10:00:00Z', resolvedAt: '2026-05-01T10:03:00Z',
      resolveSeconds: 180, hintsUsed: 0,
    }])
    renderCard()
    const card = await screen.findByRole('region', { name: 'Next step' })
    expect(await within(card).findByText('Keep going: the Kubernetes Troubleshooting path')).toBeInTheDocument()
    expect(within(card).getByText('labctl learn start kubernetes-on-call')).toBeInTheDocument()
    expect(within(card).queryByText('Start your first incident')).not.toBeInTheDocument()
  })

  it('shows the active incident first, with its check and hints', async () => {
    activeIncident(false)
    server.override('GET', '/incidents/status', 200, {
      active: { fault: 'demo-fault', injectedAt: '2026-05-01T10:00:00Z', silent: false, hintsRevealed: 1 },
      check: { name: 'marker-gone', pass: false, explanation: 'the marker is still there.' },
      resolved: false,
    })
    renderCard()
    expect(await screen.findByText('Active incident: Demo fault')).toBeInTheDocument()
    expect(screen.queryByText('Start your first incident')).not.toBeInTheDocument()

    await userEvent.click(screen.getByRole('button', { name: /Check if fixed/ }))
    expect(await screen.findByText('Not fixed yet: the marker is still there.')).toBeInTheDocument()

    await userEvent.click(screen.getByRole('button', { name: /Get a hint/ }))
    expect(await screen.findByText('look at the pods')).toBeInTheDocument()
    expect(screen.getByText('HINT 1/3')).toBeInTheDocument()
  })

  it('keeps a silent incident\'s name hidden', async () => {
    activeIncident(true)
    renderCard()
    expect(await screen.findByText('Active incident (its name is hidden)')).toBeInTheDocument()
    expect(screen.queryByText(/Demo fault/)).not.toBeInTheDocument()
  })

  it('shows the next step of a path in progress', async () => {
    server.override('GET', '/learn/paths', 200, page([
      { name: 'kubernetes-on-call', displayName: 'Kubernetes on-call', description: '', tags: [], estimatedMinutes: 155, moduleCount: 2, completedCount: 1 },
    ]))
    server.override('GET', '/learn/paths/kubernetes-on-call/progress', 200, { path: 'kubernetes-on-call', started: true, completed: [0], total: 2, nextIdx: 1 })
    server.override('GET', '/learn/paths/kubernetes-on-call', 200, {
      name: 'kubernetes-on-call', displayName: 'Kubernetes on-call', description: '', tags: [],
      modules: [
        { name: 'crashloop-bad-config', displayName: 'CrashLoop', hasIntro: true, completed: true, action: { type: 'incident', ref: 'crashloop-bad-config' } },
        { name: 'oom-kill', displayName: 'OOMKilled: memory limit too low', hasIntro: true, completed: false, action: { type: 'incident', ref: 'oom-kill' } },
      ],
    })
    renderCard()
    expect(await screen.findByText('Next on Kubernetes on-call')).toBeInTheDocument()
    expect(screen.getByText('step 2 of 2')).toBeInTheDocument()
    expect(screen.getByText('OOMKilled: memory limit too low')).toBeInTheDocument()
    expect(screen.getByText('labctl incident inject oom-kill --deploy-prereqs')).toBeInTheDocument()
  })

  it('suggests the scenario that adds least to this lab, and says what it adds', async () => {
    serveScenarios([
      sc('observability', ['ingress', 'monitoring/metrics', 'monitoring/grafana'], 'beginner'),
      sc('gitops', ['ingress', 'gitops/argocd']),
    ])
    renderCard()
    expect(await screen.findByText('The gitops scenario')).toBeInTheDocument()
    expect(screen.getByText('Adds argocd first.')).toBeInTheDocument()
    expect(screen.getByText('labctl scenario up gitops')).toBeInTheDocument()
    expect(screen.queryByText('The observability scenario')).not.toBeInTheDocument()
  })
})
