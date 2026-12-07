// SPDX-License-Identifier: Apache-2.0
//
// Traffic view behaviour. Requests go through the real client to the
// contract server (test/contract.ts); each test serves the answers it needs.
import { render, screen, waitFor } from '@testing-library/react'
import userEvent from '@testing-library/user-event'
import { QueryClient, QueryClientProvider } from '@tanstack/react-query'
import { MemoryRouter } from 'react-router-dom'
import { afterEach, describe, it, expect, vi } from 'vitest'
import { serveContract, type ContractServer } from '../test/contract'
import { Traffic } from './Traffic'

afterEach(() => {
  vi.unstubAllGlobals()
})

// The traffic targets come from the apps API - each app's in-cluster address is
// the one it declares in its contract, not one the UI reconstructs.
const APPS = [
  { name: 'go-api', buildStrategy: 'docker', deployStrategy: 'helm', deployed: true,
    serviceUrl: 'http://go-api.go-api.svc.cluster.local:8080/' },
  { name: 'java-api', buildStrategy: 'docker', deployStrategy: 'helm', deployed: true,
    serviceUrl: 'http://java-api.team-a.svc.cluster.local:9090/' },
]

function renderTraffic(url = '/traffic') {
  const client = new QueryClient({ defaultOptions: { queries: { retry: false } } })
  const notify = vi.fn()
  render(
    <QueryClientProvider client={client}>
      <MemoryRouter initialEntries={[url]}><Traffic notify={notify} /></MemoryRouter>
    </QueryClientProvider>,
  )
  return { notify }
}

/** A contract server answering GET /traffic with traffic and GET /apps with apps. */
function serveTraffic(traffic: object | Error, apps: unknown[] = APPS): ContractServer {
  const server = serveContract()
  if (traffic instanceof Error) {
    server.override('GET', '/traffic', 500, { type: 'internal_error', title: 'Internal Server Error', status: 500, detail: traffic.message })
  } else {
    server.override('GET', '/traffic', 200, traffic)
  }
  server.override('GET', '/apps', 200, apps)
  return server
}

/** The body of the one POST /traffic/start the view sent. */
function startBody(server: ContractServer) {
  return server.calls.find(c => c.method === 'POST' && c.path === '/traffic/start')?.body
}

describe('Traffic view - prefill from the query string', () => {
  const PROFILES = { profiles: ['steady', 'spike', 'soak'] }
  const DEFAULTS = { profile: 'steady', rps: '50', duration: '', app: 'go-api' }

  async function formValues() {
    await screen.findByRole('option', { name: /go-api/ })
    return {
      profile: (screen.getByRole('combobox', { name: /traffic profile/i }) as HTMLSelectElement).value,
      rps: (screen.getByRole('spinbutton', { name: /requests per second/i }) as HTMLInputElement).value,
      duration: (screen.getByRole('textbox', { name: 'Duration' }) as HTMLInputElement).value,
      app: (screen.getByRole('combobox', { name: /traffic target/i }) as HTMLSelectElement).value,
    }
  }

  it.each([
    ['direct visit keeps the defaults', '/traffic', DEFAULTS],
    ['profile and rps', '/traffic?profile=spike&rps=10', { ...DEFAULTS, profile: 'spike', rps: '10' }],
    ['every field', '/traffic?profile=soak&rps=20&duration=4h&app=java-api',
      { profile: 'soak', rps: '20', duration: '4h', app: 'java-api' }],
    ['unknown profile falls back to the default', '/traffic?profile=nope&rps=10', { ...DEFAULTS, rps: '10' }],
    ['unknown app falls back to the default', '/traffic?app=nope', DEFAULTS],
    ['rps above the maximum is ignored', '/traffic?profile=spike&rps=99999', { ...DEFAULTS, profile: 'spike' }],
    ['rps below the minimum is ignored', '/traffic?rps=0', DEFAULTS],
    ['rps that is not a number is ignored', '/traffic?rps=lots', DEFAULTS],
  ])('%s', async (_name, url, want) => {
    serveTraffic(PROFILES)
    renderTraffic(url)
    expect(await formValues()).toEqual(want)
  })

  it('starts the prefilled run', async () => {
    const server = serveTraffic(PROFILES)
    const user = userEvent.setup()
    renderTraffic('/traffic?profile=spike&rps=10')
    await formValues()
    await user.click(screen.getByRole('button', { name: /start traffic/i }))
    await waitFor(() => expect(startBody(server)).toEqual({
      profile: 'spike', rps: 10, target: 'http://go-api.go-api.svc.cluster.local:8080/',
    }))
  })
})

describe('Traffic view', () => {
  it('reads the profiles and apps the server reports', async () => {
    serveContract()
    renderTraffic()
    expect(await screen.findByRole('option', { name: 'spike' })).toBeInTheDocument()
    expect(await screen.findByRole('option', { name: /demo-app/ })).toBeInTheDocument()
  })

  it('lists the k6 profiles and offers start/stop controls', async () => {
    serveTraffic({ profiles: ['steady', 'spike', 'soak'] })
    renderTraffic()

    const select = await screen.findByRole('combobox', { name: /traffic profile/i })
    expect(select).toHaveValue('steady') // defaults to the first profile
    expect(screen.getByRole('option', { name: 'spike' })).toBeInTheDocument()
    expect(screen.getByRole('button', { name: /start traffic/i })).toBeInTheDocument()
    expect(screen.getByRole('button', { name: /stop traffic/i })).toBeInTheDocument()
  })

  it('starts the selected profile with the chosen rps', async () => {
    const server = serveTraffic({ profiles: ['steady', 'spike'] })

    const user = userEvent.setup()
    const { notify } = renderTraffic()

    await screen.findByRole('combobox', { name: /traffic profile/i })
    await screen.findByRole('option', { name: /go-api/ })
    await user.selectOptions(screen.getByRole('combobox', { name: /traffic profile/i }), 'spike')
    await user.click(screen.getByRole('button', { name: /start traffic/i }))

    await waitFor(() =>
      expect(startBody(server)).toEqual({
        profile: 'spike',
        rps: 50,
        target: 'http://go-api.go-api.svc.cluster.local:8080/',
      }))
    await waitFor(() =>
      expect(notify).toHaveBeenCalledWith('info', expect.stringMatching(/Traffic \(spike → go-api\) started/), expect.anything()))
  })

  it('stops traffic', async () => {
    const server = serveTraffic({ profiles: ['steady'] })

    const user = userEvent.setup()
    renderTraffic()
    await screen.findByRole('button', { name: /stop traffic/i })
    await user.click(screen.getByRole('button', { name: /stop traffic/i }))
    await waitFor(() => expect(server.requests).toContain('POST /traffic/stop'))
  })

  it('shows an empty state when no profiles exist', async () => {
    serveTraffic({ profiles: [] })
    renderTraffic()
    expect(await screen.findByText(/No traffic profiles found/)).toBeInTheDocument()
  })

  it('shows a designed error state when the profiles fail to load', async () => {
    serveTraffic(new Error('boom'))
    renderTraffic()
    expect(await screen.findByText(/Failed to load traffic profiles/)).toBeInTheDocument()
  })

  // A new app - or one on a non-default port - must appear as a target without
  // any UI change. The address is the app's own, never rebuilt by the client.
  it('offers every app the API reports, at its declared in-cluster address', async () => {
    const server = serveTraffic({ profiles: ['steady'] })

    const user = userEvent.setup()
    renderTraffic()

    const target = await screen.findByRole('combobox', { name: /traffic target/i })
    expect(await screen.findByRole('option', { name: /java-api/ })).toBeInTheDocument()

    await user.selectOptions(target, 'java-api')
    await user.click(screen.getByRole('button', { name: /start traffic/i }))

    await waitFor(() =>
      expect(startBody(server)).toEqual(expect.objectContaining({
        target: 'http://java-api.team-a.svc.cluster.local:9090/',
      })))
  })

  it('says so rather than silently targeting nothing when no app declares an address', async () => {
    serveTraffic({ profiles: ['steady'] }, [])
    renderTraffic()

    await screen.findByRole('combobox', { name: /traffic target/i })
    expect(await screen.findByText(/No app declares an in-cluster address/i)).toBeInTheDocument()
  })

  // Load aimed at a workload nobody is looking at is worse than no default, and
  // the first app alphabetically is not the one the lab is working on.
  it('preselects the bound workload rather than the first app', async () => {
    serveTraffic({
      profiles: ['steady'],
      workload: { app: 'go-api', namespace: 'go-api', service: 'go-api.go-api.svc.cluster.local', port: '8080', metric: 'm' },
    }, [
      { name: 'echo-server', buildStrategy: 'docker', deployStrategy: 'helm', deployed: true, serviceUrl: 'http://echo-server.echo-server.svc.cluster.local:8080/' },
      { name: 'go-api', buildStrategy: 'docker', deployStrategy: 'helm', deployed: true, serviceUrl: 'http://go-api.go-api.svc.cluster.local:8080/' },
    ])
    renderTraffic()

    const target = await screen.findByRole('combobox', { name: /traffic target/i }) as HTMLSelectElement
    await waitFor(() => expect(target.value).toBe('go-api'))
    expect(await screen.findByText('http://go-api.go-api.svc.cluster.local:8080/')).toBeInTheDocument()
  })
})

// The run that is on comes from the cluster, so it shows whatever the form
// holds and whichever page started it.
describe('Traffic view - the run in the cluster', () => {
  const RUNNING = {
    state: 'running', profile: 'spike', rps: 10,
    target: 'http://go-api.go-api.svc.cluster.local:8080/',
    startedAt: new Date(Date.now() - 2 * 60_000).toISOString(),
  }

  afterEach(() => {
    vi.useRealTimers()
  })

  it('shows the running profile and rate while the form keeps its defaults', async () => {
    const server = serveTraffic({ profiles: ['steady', 'spike'] })
    server.override('GET', '/traffic/status', 200, RUNNING)
    renderTraffic()

    expect(await screen.findByText(/Running: spike @ 10 rps · started 2m ago/)).toBeInTheDocument()
    expect(screen.getByRole('combobox', { name: /traffic profile/i })).toHaveValue('steady')
  })

  it.each([
    ['a run started seconds ago', 20_000, /started just now/],
    ['a run started over an hour ago', 90 * 60_000, /started 1h 30m ago/],
  ])('says how long ago %s started', async (_name, age, text) => {
    const server = serveTraffic({ profiles: ['steady'] })
    server.override('GET', '/traffic/status', 200, { ...RUNNING, startedAt: new Date(Date.now() - age).toISOString() })
    renderTraffic()
    expect(await screen.findByText(text)).toBeInTheDocument()
  })

  it('shows nothing when no run is on', async () => {
    serveTraffic({ profiles: ['steady'] })
    renderTraffic()
    await screen.findByRole('combobox', { name: /traffic profile/i })
    expect(screen.queryByText(/Running:/)).not.toBeInTheDocument()
    expect(screen.queryByText(/Last run/)).not.toBeInTheDocument()
  })

  it('clears within one poll after the run stops', async () => {
    vi.useFakeTimers({ shouldAdvanceTime: true })
    const server = serveTraffic({ profiles: ['steady'] })
    server.overrideEach('GET', '/traffic/status', 200, [RUNNING, { state: 'none' }])
    renderTraffic()

    expect(await screen.findByText(/Running: spike/)).toBeInTheDocument()
    await vi.advanceTimersByTimeAsync(5000)
    await waitFor(() => expect(screen.queryByText(/Running: spike/)).not.toBeInTheDocument())
  })

  it('stops the run from the banner', async () => {
    const server = serveTraffic({ profiles: ['steady'] })
    server.override('GET', '/traffic/status', 200, RUNNING)
    const user = userEvent.setup()
    renderTraffic()

    await user.click(await screen.findByRole('button', { name: 'Stop this run' }))
    await waitFor(() => expect(server.requests).toContain('POST /traffic/stop'))
  })

  it.each([
    ['completed', /Last run completed: spike @ 10 rps/],
    ['failed', /Last run failed: spike @ 10 rps/],
  ])('says when the last run %s', async (state, text) => {
    const server = serveTraffic({ profiles: ['steady'] })
    server.override('GET', '/traffic/status', 200, { ...RUNNING, state, startedAt: undefined })
    renderTraffic()
    expect(await screen.findByText(text)).toBeInTheDocument()
    expect(screen.queryByRole('button', { name: 'Stop this run' })).not.toBeInTheDocument()
  })

  it('keeps the page working when the cluster does not answer', async () => {
    const server = serveTraffic({ profiles: ['steady'] })
    server.override('GET', '/traffic/status', 503, {
      type: 'unavailable', title: 'Service Unavailable', status: 503, detail: 'reading the traffic job: connection refused',
    })
    const { notify } = renderTraffic()
    expect(await screen.findByRole('button', { name: /start traffic/i })).toBeInTheDocument()
    expect(screen.queryByText(/Running:/)).not.toBeInTheDocument()
    expect(notify).not.toHaveBeenCalledWith('error', expect.anything(), expect.anything())
  })
})