// SPDX-License-Identifier: Apache-2.0
import { useEffect, useState } from 'react'
import { api, RequestTimeoutError } from '../api/client'
import { qk } from '../lib/queryClient'
import { useApiQuery } from '../hooks/useApiQuery'
import type { IncidentRound, NotifyFn } from '../types'
import type { ConfirmRequest } from '../components/ConfirmDialog'
import { ErrorState } from '../components/ErrorState'
import { Icon } from '../components/Icon'

interface FacilitatorProps {
  notify: NotifyFn
  requestConfirm: (req: ConfirmRequest) => void
}

// How often the page re-reads the round, so a check or a hint shows within a
// few seconds of a participant asking for it.
const ROUND_POLL_MS = 5000

// The fault picker's entry for a random pick.
const RANDOM = ''

/** "4m 12s", "1h 3m" or "38s" between two instants. */
function elapsed(fromIso: string, toMs: number): string {
  const from = new Date(fromIso).getTime()
  if (!Number.isFinite(from)) return ''
  const s = Math.max(0, Math.floor((toMs - from) / 1000))
  if (s < 60) return `${s}s`
  const m = Math.floor(s / 60)
  if (m < 60) return `${m}m ${s % 60}s`
  return `${Math.floor(m / 60)}h ${m % 60}m`
}

function clock(iso: string): string {
  const t = new Date(iso)
  if (Number.isNaN(t.getTime())) return ''
  return t.toLocaleTimeString('en-US', { hour12: false, hour: '2-digit', minute: '2-digit', second: '2-digit' })
}

/** How a round that is over ended, in the facilitator's words. */
function ending(round: IncidentRound): string {
  return round.outcome === 'resolved' ? 'solved, the check passed' : 'ended with Resolve, not solved'
}

export function Facilitator({ notify, requestConfirm }: FacilitatorProps) {
  const { data, loading, loaded, loadError, refreshing, reload } =
    useApiQuery(qk.incidentRound, api.getIncidentRound, { refetchInterval: ROUND_POLL_MS })
  const { data: catalog } = useApiQuery(qk.incidents, api.listIncidents)
  const faults = catalog?.faults ?? []
  const round = data?.round ?? null
  const running = round?.running === true

  const [fault, setFault] = useState(RANDOM)
  const [silent, setSilent] = useState(true)
  const [busy, setBusy] = useState<'inject' | 'resolve' | null>(null)

  // The time since the inject counts up between two reads of the round.
  const [now, setNow] = useState(() => Date.now())
  useEffect(() => {
    if (!running) return
    const timer = setInterval(() => setNow(Date.now()), 1000)
    return () => clearInterval(timer)
  }, [running])

  function label(name: string) {
    return faults.find(f => f.name === name)?.displayName || name
  }

  /** Runs one request that starts or ends a round. A request the client stops
   *  waiting for is still running on the server, and the next read shows it. */
  async function act(kind: 'inject' | 'resolve', what: string, send: () => Promise<unknown>, done: string) {
    if (busy) return
    setBusy(kind)
    try {
      await send()
      notify('success', done)
    } catch (e) {
      if (e instanceof RequestTimeoutError) {
        notify('info', `${what} still running`, 'The request timed out, but the server carries on with it. This page updates when it finishes.')
      } else {
        notify('error', `${what} failed`, e instanceof Error ? e.message : String(e))
      }
    } finally {
      setBusy(null)
      reload()
    }
  }

  function inject() {
    const send = fault === RANDOM
      ? () => api.injectRandomIncident(silent)
      : () => api.injectIncident(fault, undefined, silent)
    const what = fault === RANDOM ? 'a random incident' : label(fault)
    void act('inject', 'Inject', send, `Injected ${what}${silent ? ' silently' : ''}`)
  }

  function resolve() {
    requestConfirm({
      title: 'End the round with Resolve?',
      message: 'This restores the lab and ends the round as not solved. Nobody is credited with it.',
      confirmLabel: 'Resolve',
      onConfirm: () => act('resolve', 'Resolve', () => api.resolveIncident(), 'Round ended'),
    })
  }

  if (loading) return <div className="loading" role="status">Loading the round…</div>

  if (loadError && !loaded) {
    return <ErrorState title="Failed to load the round" message={loadError} onRetry={reload} retrying={refreshing} />
  }

  return (
    <>
      {loadError && (
        <div className="banner banner-warn" role="alert">
          <Icon name="alert-triangle" size={16} className="banner-icon" />
          <span className="banner-body">Refresh failed ({loadError}) - showing last known data.</span>
          <span className="banner-actions">
            <button className="btn btn-sm" onClick={reload} disabled={refreshing}>Retry</button>
          </span>
        </div>
      )}

      <div className="card">
        <div className="card-header">
          <span className="card-title">{running ? 'Round in play' : round ? 'Last round' : 'Round'}</span>
          <div className="card-tools">
            {running && (
              <button className="btn btn-sm btn-danger" onClick={resolve} disabled={busy !== null}>
                <Icon name="stop" size={14} />{busy === 'resolve' ? 'Resolving…' : 'Resolve'}
              </button>
            )}
          </div>
        </div>

        <p className="page-intro">
          Only operators see this page. Participants never receive the name of a silent fault
          or the list of checks from it.
        </p>

        {!round ? (
          <div className="empty-state">
            <span className="empty-icon"><Icon name="incidents" size={24} /></span>
            <div>No round yet.</div>
            <div className="empty-hint">Inject an incident below to start one.</div>
          </div>
        ) : (
          <>
            <dl className="conditions" aria-label="Round">
              <div>
                <dt>Fault</dt>
                <dd>
                  {label(round.fault)} <code>{round.fault}</code>
                  {round.app && <> on <code>{round.app}</code></>}
                  {round.silent && <> · silent</>}
                </dd>
              </div>
              {running ? (
                <div>
                  <dt>Injected</dt>
                  <dd>{elapsed(round.injectedAt, now)} ago</dd>
                </div>
              ) : (
                <div>
                  <dt>Ended</dt>
                  <dd>
                    {ending(round)}
                    {round.endedAt && <> after {elapsed(round.injectedAt, new Date(round.endedAt).getTime())}</>}
                  </dd>
                </div>
              )}
              <div>
                <dt>Hints</dt>
                <dd>{round.hintsRevealed} of {round.hintsTotal} revealed</dd>
              </div>
            </dl>

            {round.checks.length === 0 ? (
              <div className="empty-hint">
                {running ? 'Nobody has run the check yet.' : 'Nobody ran the check in this round.'}
              </div>
            ) : (
              <div className="table-scroll">
                <table className="data-table">
                  <caption className="sr-only">Checks run in this round</caption>
                  <thead>
                    <tr>
                      <th>Check</th>
                      <th>Time</th>
                      <th>After inject</th>
                      <th>User</th>
                      <th>Result</th>
                    </tr>
                  </thead>
                  <tbody>
                    {round.checks.map((c, i) => (
                      <tr key={`${c.at}-${i}`}>
                        <td className="tnum">{i + 1}</td>
                        <td className="tnum td-nowrap">{clock(c.at)}</td>
                        <td className="tnum td-nowrap">{elapsed(round.injectedAt, new Date(c.at).getTime())}</td>
                        <td className="truncate" title={c.user}>{c.user}</td>
                        <td>{c.pass ? 'Passed' : 'Not resolved'}</td>
                      </tr>
                    ))}
                  </tbody>
                </table>
              </div>
            )}
          </>
        )}
      </div>

      {!running && (
        <div className="card">
          <div className="card-header">
            <span className="card-title">Start a round</span>
          </div>
          <div className="traffic-form">
            <label className="field">
              <span className="field-label">Fault</span>
              <select
                className="select"
                value={fault}
                aria-label="Fault to inject"
                onChange={e => setFault(e.target.value)}
              >
                <option value={RANDOM}>Random pick</option>
                {faults.map(f => <option key={f.name} value={f.name}>{f.displayName || f.name}</option>)}
              </select>
              <span className="field-help">
                The fault goes into the app the lab is bound to. To break another app, inject from the Incidents page.
              </span>
            </label>
            <label className="row-flex">
              <input type="checkbox" checked={silent} onChange={e => setSilent(e.target.checked)} />
              <span>Silent: participants see the incident as hidden until a check passes</span>
            </label>
            <div className="row-flex mt-1">
              <button className="btn btn-primary" onClick={inject} disabled={busy !== null}>
                {busy === 'inject' ? 'Injecting…' : (<><Icon name="zap" size={15} />Inject</>)}
              </button>
            </div>
          </div>
        </div>
      )}
    </>
  )
}
