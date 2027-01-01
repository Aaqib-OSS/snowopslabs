// SPDX-License-Identifier: Apache-2.0
import { render, screen, waitFor } from '@testing-library/react'
import { MemoryRouter } from 'react-router-dom'
import { QueryClient, QueryClientProvider } from '@tanstack/react-query'
import { http, HttpResponse } from 'msw'
import { afterEach, describe, it, expect, vi } from 'vitest'
import App from './App'
import { serveContract } from './test/contract'
import { server, API } from './test/server'

// Render the app at a specific URL. App declares <Routes> (not a Router) and its
// views read from the query cache, so the test supplies both the MemoryRouter
// (standing in for main.tsx's BrowserRouter) and a fresh QueryClient - fresh so
// no cached data leaks between tests. Retries off so an error surfaces at once.
function renderAt(path: string) {
  const queryClient = new QueryClient({ defaultOptions: { queries: { retry: false } } })
  return render(
    <QueryClientProvider client={queryClient}>
      <MemoryRouter initialEntries={[path]}>
        <App />
      </MemoryRouter>
    </QueryClientProvider>,
  )
}

describe('routing', () => {
  it('deep-links directly to a section from its URL', async () => {
    renderAt('/scenarios')
    // The Scenarios nav link is marked active because the URL selected it -
    // proving the view is chosen by the route, not by in-memory tab state.
    const link = await screen.findByRole('link', { name: 'Scenarios' })
    await waitFor(() => expect(link).toHaveClass('active'))
    expect(link).toHaveAttribute('aria-current', 'page')
  })

  it('redirects the index path to the dashboard', async () => {
    // Dashboard mounts here and fetches /dashboards; mock it so the strict
    // unhandled-request policy is satisfied.
    server.use(http.get(`${API}/dashboards`, () => HttpResponse.json([])))
    renderAt('/')
    // The redirect resolves asynchronously; wait for the active state rather
    // than asserting on the (always-present) link the instant it renders.
    const link = await screen.findByRole('link', { name: 'Dashboard' })
    await waitFor(() => expect(link).toHaveClass('active'))
  })

  it('falls back to the dashboard for an unknown path', async () => {
    server.use(http.get(`${API}/dashboards`, () => HttpResponse.json([])))
    renderAt('/does-not-exist')
    const link = await screen.findByRole('link', { name: 'Dashboard' })
    await waitFor(() => expect(link).toHaveClass('active'))
  })
})

// The Facilitator section holds what participants must not see, so only a
// logged-in operator gets the link and the route.
describe('the Facilitator section', () => {
  afterEach(() => {
    vi.unstubAllGlobals()
  })

  // fetch itself is replaced here: a real one may refuse jsdom's AbortSignal,
  // and the app reads a failed /auth/me as login off.
  function serveAs(me: object) {
    const contract = serveContract()
    contract.override('GET', '/auth/me', 200, me)
    contract.override('GET', '/incidents/round', 200, { round: null })
    return contract
  }

  it('is in an operator\'s menu when login is on', async () => {
    const contract = serveAs({ authEnabled: true, authenticated: true, user: 'olive', role: 'operator' })
    renderAt('/facilitator')
    const link = await screen.findByRole('link', { name: 'Facilitator' })
    await waitFor(() => expect(link).toHaveClass('active'))
    expect(await screen.findByText('No round yet.')).toBeInTheDocument()
    expect(contract.unanswered).toEqual([])
  })

  it.each([
    ['a participant', { authEnabled: true, authenticated: true, user: 'pat', role: 'participant' }],
    ['anyone when login is off', { authEnabled: false, authenticated: true }],
  ])('is not there for %s, and its address leads to the dashboard', async (_who, me) => {
    const contract = serveAs(me)
    renderAt('/facilitator')
    const dashboard = await screen.findByRole('link', { name: 'Dashboard' })
    await waitFor(() => expect(dashboard).toHaveClass('active'))
    expect(screen.queryByRole('link', { name: 'Facilitator' })).not.toBeInTheDocument()
    expect(contract.requests).toContain('GET /auth/me')
    expect(contract.unanswered).toEqual([])
  })
})

// A WebSocket the test opens and closes, so the connection's state does not
// depend on how the Node version under test treats a socket to nowhere.
class ControlledSocket {
  static opened: ControlledSocket[] = []
  onopen: (() => void) | null = null
  onclose: (() => void) | null = null
  onerror: (() => void) | null = null
  onmessage: ((e: MessageEvent<string>) => void) | null = null
  constructor() { ControlledSocket.opened.push(this) }
  close() { this.onclose?.() }
}

describe('live updates', () => {
  afterEach(() => {
    vi.unstubAllGlobals()
    ControlledSocket.opened = []
  })

  it('says it is reconnecting while the server is gone, and when updates are back', async () => {
    vi.stubGlobal('WebSocket', ControlledSocket)
    server.use(http.get(`${API}/dashboards`, () => HttpResponse.json([])))
    renderAt('/')
    await waitFor(() => expect(ControlledSocket.opened).toHaveLength(1))
    ControlledSocket.opened[0].onopen?.()

    ControlledSocket.opened[0].close()
    expect(await screen.findByText(/Live updates unavailable/)).toBeInTheDocument()

    // The hook retries after a backoff of about a second.
    await waitFor(() => expect(ControlledSocket.opened).toHaveLength(2), { timeout: 3000 })
    ControlledSocket.opened[1].onopen?.()
    expect(await screen.findByText('Reconnected')).toBeInTheDocument()
    expect(screen.queryByText(/Live updates unavailable/)).not.toBeInTheDocument()
  })
})
