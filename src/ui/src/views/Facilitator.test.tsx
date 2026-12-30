// SPDX-License-Identifier: Apache-2.0
//
// Facilitator view behaviour. Requests go through the real client to the
// contract server (test/contract.ts); each test serves the round it needs.
import { render, screen, waitFor, within } from '@testing-library/react'
import userEvent from '@testing-library/user-event'
import { QueryClient, QueryClientProvider } from '@tanstack/react-query'
import { MemoryRouter } from 'react-router-dom'
import { axe, toHaveNoViolations } from 'jest-axe'
import { afterEach, describe, it, expect, vi } from 'vitest'
import { serveContract, type ContractServer } from '../test/contract'
import type { ConfirmRequest } from '../components/ConfirmDialog'
import type { IncidentRound } from '../types'
import { Facilitator } from './Facilitator'

expect.extend(toHaveNoViolations)

afterEach(() => {
  vi.unstubAllGlobals()
})

function renderFacilitator() {
  const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
  const notify = vi.fn()
  // The confirm dialog is the app shell's; here a request is confirmed at once.
  const requestConfirm = vi.fn((req: ConfirmRequest) => { void req.onConfirm() })
  const { container } = render(
    <QueryClientProvider client={client}>
      <MemoryRouter><Facilitator notify={notify} requestConfirm={requestConfirm} /></MemoryRouter>
    </QueryClientProvider>,
  )
  return { notify, requestConfirm, container }
}

/** A contract server whose GET /incidents/round answers with round. */
function serveRound(round: IncidentRound | null): ContractServer {
  const server = serveContract()
  server.override('GET', '/incidents/round', 200, { round })
  return server
}

const minutesAgo = (m: number) => new Date(Date.now() - m * 60_000).toISOString()

function runningRound(): IncidentRound {
  return {
    fault: 'demo-fault', app: 'demo-app', silent: true, running: true,
    injectedAt: minutesAgo(4), hintsRevealed: 1, hintsTotal: 3,
    checks: [
      { at: minutesAgo(3), user: 'pat', pass: false },
      { at: minutesAgo(1), user: 'quinn', pass: false },
    ],
  }
}

function sent(server: ContractServer, method: string, path: string) {
  return server.calls.find(c => c.method === method && c.path === path)
}

describe('Facilitator view', () => {
  it('with no round, says so and offers to start one', async () => {
    const server = serveRound(null)
    const { container } = renderFacilitator()

    expect(await screen.findByText('No round yet.')).toBeInTheDocument()
    expect(await axe(container)).toHaveNoViolations()
    expect(screen.getByRole('button', { name: 'Inject' })).toBeEnabled()
    expect(screen.queryByRole('button', { name: 'Resolve' })).not.toBeInTheDocument()
    expect(screen.queryByRole('table')).not.toBeInTheDocument()
    expect(server.unanswered).toEqual([])
  })

  it('shows a running round: the fault, time since inject, hints and every check', async () => {
    const server = serveRound(runningRound())
    const { container } = renderFacilitator()

    expect(await screen.findByText('Round in play')).toBeInTheDocument()
    expect(await axe(container)).toHaveNoViolations()
    const facts = screen.getByLabelText('Round')
    expect(within(facts).getByText('demo-fault')).toBeInTheDocument()
    expect(within(facts).getByText(/Demo fault/)).toBeInTheDocument()
    expect(within(facts).getByText(/silent/)).toBeInTheDocument()
    expect(within(facts).getByText(/^4m \d+s ago$/)).toBeInTheDocument()
    expect(within(facts).getByText('1 of 3 revealed')).toBeInTheDocument()

    const rows = within(screen.getByRole('table')).getAllByRole('row').slice(1)
    expect(rows).toHaveLength(2)
    expect(within(rows[0]).getByText('pat')).toBeInTheDocument()
    expect(within(rows[0]).getByText('Not resolved')).toBeInTheDocument()
    expect(within(rows[1]).getByText('quinn')).toBeInTheDocument()

    // A round in play is ended, not started.
    expect(screen.getByRole('button', { name: 'Resolve' })).toBeEnabled()
    expect(screen.queryByRole('button', { name: 'Inject' })).not.toBeInTheDocument()
    expect(server.unanswered).toEqual([])
  })

  it('shows how the last round ended, with its checks, and offers the next one', async () => {
    serveRound({
      fault: 'demo-fault', app: 'demo-app', silent: false, running: false,
      injectedAt: minutesAgo(30), endedAt: minutesAgo(24), outcome: 'resolved',
      hintsRevealed: 2, hintsTotal: 3,
      checks: [
        { at: minutesAgo(27), user: 'pat', pass: false },
        { at: minutesAgo(24), user: 'pat', pass: true },
      ],
    })
    renderFacilitator()

    expect(await screen.findByText('Last round')).toBeInTheDocument()
    expect(screen.getByText(/solved, the check passed/)).toBeInTheDocument()
    expect(screen.getByText(/after 6m 0s/)).toBeInTheDocument()
    expect(screen.getByText('2 of 3 revealed')).toBeInTheDocument()
    const rows = within(screen.getByRole('table')).getAllByRole('row').slice(1)
    expect(within(rows[1]).getByText('Passed')).toBeInTheDocument()
    expect(screen.getByRole('button', { name: 'Inject' })).toBeEnabled()
    expect(screen.queryByRole('button', { name: 'Resolve' })).not.toBeInTheDocument()
  })

  it('says when Resolve ended the round', async () => {
    serveRound({
      fault: 'demo-fault', silent: true, running: false,
      injectedAt: minutesAgo(30), endedAt: minutesAgo(20), outcome: 'auto-resolved',
      hintsRevealed: 0, hintsTotal: 3, checks: [],
    })
    renderFacilitator()

    expect(await screen.findByText(/ended with Resolve, not solved/)).toBeInTheDocument()
    expect(screen.getByText('Nobody ran the check in this round.')).toBeInTheDocument()
  })

  it('injects the chosen fault silently unless silent is switched off', async () => {
    const user = userEvent.setup()
    const server = serveRound(null)
    const { notify } = renderFacilitator()

    await user.selectOptions(await screen.findByRole('combobox', { name: 'Fault to inject' }), 'demo-fault')
    await user.click(screen.getByRole('button', { name: 'Inject' }))
    await waitFor(() => expect(sent(server, 'POST', '/incidents/demo-fault/inject')).toBeDefined())
    expect(sent(server, 'POST', '/incidents/demo-fault/inject')?.query.get('silent')).toBe('true')
    await waitFor(() => expect(notify).toHaveBeenCalledWith('success', 'Injected Demo fault silently'))

    server.calls.length = 0
    await user.selectOptions(screen.getByRole('combobox', { name: 'Fault to inject' }), '')
    await user.click(screen.getByRole('checkbox', { name: /Silent/ }))
    await user.click(screen.getByRole('button', { name: 'Inject' }))
    await waitFor(() => expect(sent(server, 'POST', '/incidents/inject-random')).toBeDefined())
    expect(sent(server, 'POST', '/incidents/inject-random')?.query.get('silent')).toBeNull()
  })

  it('ends the round with Resolve after a confirmation', async () => {
    const user = userEvent.setup()
    const server = serveRound(runningRound())
    const { notify, requestConfirm } = renderFacilitator()

    await user.click(await screen.findByRole('button', { name: 'Resolve' }))
    expect(requestConfirm).toHaveBeenCalledWith(expect.objectContaining({ confirmLabel: 'Resolve' }))
    await waitFor(() => expect(sent(server, 'POST', '/incidents/resolve')).toBeDefined())
    await waitFor(() => expect(notify).toHaveBeenCalledWith('success', 'Round ended'))
  })

  it('reports a refused request', async () => {
    const user = userEvent.setup()
    const server = serveRound(null)
    server.override('POST', '/incidents/inject-random', 409, {
      type: 'no_eligible_fault', title: 'Conflict', status: 409, detail: 'no fault fits the lab',
    })
    const { notify } = renderFacilitator()

    await user.click(await screen.findByRole('button', { name: 'Inject' }))
    await waitFor(() => expect(notify).toHaveBeenCalledWith('error', 'Inject failed', expect.stringContaining('no fault fits the lab')))
  })

  it('keeps the last round on screen when a refresh fails', async () => {
    const server = serveContract()
    server.overrideEach('GET', '/incidents/round', 200, [{ round: runningRound() }])
    renderFacilitator()
    expect(await screen.findByText('Round in play')).toBeInTheDocument()

    server.override('GET', '/incidents/round', 500, { type: 'internal_error', title: 'Internal Server Error', status: 500, detail: 'boom' })
    await userEvent.setup().click(screen.getByRole('button', { name: 'Resolve' }))
    expect(await screen.findByText(/Refresh failed/)).toBeInTheDocument()
    expect(screen.getByText('Round in play')).toBeInTheDocument()
  })
})
