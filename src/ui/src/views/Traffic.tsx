// SPDX-License-Identifier: Apache-2.0
import { useEffect, useState, useMemo } from 'react'
import { useSearchParams } from 'react-router-dom'
import { api } from '../api/client'
import { qk } from '../lib/queryClient'
import { useApiQuery } from '../hooks/useApiQuery'
import type { NotifyFn } from '../types'
import { ErrorState } from '../components/ErrorState'
import { Icon } from '../components/Icon'
import { useJobRunner } from '../hooks/useJobRunner'
import { prefillFromQuery } from '../lib/trafficLink'
import type { TrafficRun } from '../types'

interface TrafficProps {
  notify: NotifyFn
}

// How often the page re-reads the run in the cluster, so a run that ends by
// itself, or is started or stopped from the CLI, shows within a few seconds.
const RUN_POLL_MS = 5000

/** "spike @ 10 rps · started 2m ago", from what the Job itself says. */
function describeRun(run: TrafficRun): string {
  let text = run.profile ?? 'unknown profile'
  if (run.rps) text += ` @ ${run.rps} rps`
  const then = run.startedAt ? new Date(run.startedAt).getTime() : NaN
  if (!Number.isNaN(then)) {
    const m = Math.floor(Math.max(0, Date.now() - then) / 60_000)
    if (m < 1) text += ' · started just now'
    else if (m < 60) text += ` · started ${m}m ago`
    else text += ` · started ${Math.floor(m / 60)}h ${m % 60}m ago`
  }
  return text
}

// Short blurbs so the operator knows what each k6 profile does before running it.
const PROFILE_BLURB: Record<string, string> = {
  steady: 'Constant request rate for the duration - a stable baseline to watch autoscaling and latency settle.',
  spike:  'Baseline, then a sharp ~10× spike and recovery (~6 min) - see how the stack absorbs and sheds a burst.',
  soak:   'Sustained moderate load over a long window (default 2h) - surface slow leaks and gradual degradation.',
  browse: 'Weighted read-mix across /, /version, /health - the shape of everyday traffic, spread over routes.',
  write:  'POSTs a JSON body against the target\u2019s write path - exercises a write path, not just reads.',
  errors: 'Toggles the target into simulated failure under load (needs the readiness-toggle capability) - watch error rate, readiness, and alerts react.',
}


export function Traffic({ notify }: TrafficProps) {
  const { data, loading, loaded, loadError, refreshing, reload: load } = useApiQuery(qk.traffic, api.getTraffic)
  const profiles = useMemo(() => data?.profiles ?? [], [data])
  // A scenario's "Run this" link prefills the form from the query string. Values
  // the form cannot accept (unknown profile or app, rps outside 1-10000) are
  // ignored so the default applies, never silently changed to something else.
  const [params] = useSearchParams()
  const [prefill] = useState(() => prefillFromQuery(params))
  const [profile, setProfile] = useState('')
  const [rps, setRps] = useState(prefill.rps ?? 50)
  const [duration, setDuration] = useState(prefill.duration ?? '')
  const [targetApp, setTargetApp] = useState('')
  const [customUrl, setCustomUrl] = useState('')
  const { busy, run } = useJobRunner(notify)

  // The targets are whatever apps the lab has, with the in-cluster address each
  // one declares in its contract. Hardcoding the list here meant a new app - or
  // an app on a non-default port - was invisible to the traffic generator.
  const { data: apps } = useApiQuery(qk.apps, api.listApps)
  const targets = (apps ?? []).filter(a => a.serviceUrl)

  // The run that is on in the cluster, read from its Job rather than from the
  // form, which resets to its defaults whenever the page is opened again.
  const { data: liveRun, reload: reloadRun } = useApiQuery(qk.trafficStatus, api.getTrafficStatus, { refetchInterval: RUN_POLL_MS })

  useEffect(() => {
    if (profile || profiles.length === 0) return
    setProfile(prefill.profile && profiles.includes(prefill.profile) ? prefill.profile : profiles[0])
  }, [profile, profiles, prefill.profile])

  // Default to the app the lab is bound to, not whichever app sorts first -
  // load aimed at a workload nobody is looking at is worse than no default.
  const boundApp = data?.workload?.app
  useEffect(() => {
    if (targetApp || targets.length === 0) return
    const requested = targets.find(a => a.name === prefill.app)?.name
    setTargetApp(requested ?? targets.find(a => a.name === boundApp)?.name ?? targets[0].name)
  }, [targetApp, targets, boundApp, prefill.app])

  // Resolve the target URL from the picker; 'custom' uses the typed URL.
  const resolvedTarget = targetApp === 'custom'
    ? customUrl.trim()
    : targets.find(a => a.name === targetApp)?.serviceUrl
  const targetInvalid = targetApp === 'custom' && !/^https?:\/\//.test(customUrl.trim())

  function start() {
    run('traffic', `Traffic (${profile} → ${targetApp})`, () => api.startTraffic({
      profile,
      rps,
      duration: duration.trim() || undefined,
      target: resolvedTarget || undefined,
    }), reloadRun)
  }
  function stop() {
    run('traffic', 'Stop traffic', () => api.stopTraffic(), reloadRun)
  }

  if (loading) return <div className="loading" role="status">Loading traffic profiles…</div>

  if (loadError && !loaded) {
    return <ErrorState title="Failed to load traffic profiles" message={loadError} onRetry={load} retrying={refreshing} />
  }

  const running = Boolean(busy['traffic'])

  return (
    <>
      {loadError && (
        <div className="banner banner-warn" role="alert">
          <Icon name="alert-triangle" size={16} className="banner-icon" />
          <span className="banner-body">Refresh failed ({loadError}) - showing last known data.</span>
          <span className="banner-actions">
            <button className="btn btn-sm" onClick={load} disabled={refreshing}>Retry</button>
          </span>
        </div>
      )}

      {liveRun?.state === 'running' && (
        <div className="banner banner-info" role="status">
          <Icon name="zap" size={16} className="banner-icon" />
          <span className="banner-body">
            {`Running: ${describeRun(liveRun)}`}
            {liveRun.target && <> against <code>{liveRun.target}</code></>}
          </span>
          <span className="banner-actions">
            <button className="btn btn-sm btn-danger" disabled={running} onClick={stop}>Stop this run</button>
          </span>
        </div>
      )}
      {(liveRun?.state === 'completed' || liveRun?.state === 'failed') && (
        <div className={`banner ${liveRun.state === 'failed' ? 'banner-warn' : 'banner-success'}`} role="status">
          <Icon name={liveRun.state === 'failed' ? 'alert-triangle' : 'check-circle'} size={16} className="banner-icon" />
          <span className="banner-body">
            {`Last run ${liveRun.state}: ${describeRun(liveRun)}. `}
            <code>labctl traffic status</code> shows its k6 output.
          </span>
        </div>
      )}

      <div className="card">
        <div className="card-header">
          <span className="card-title">Traffic Generator</span>
        </div>

        <p className="page-intro">
          Drive synthetic load (k6) against the lab apps in-cluster, then watch the impact live in Grafana next
          to the app's own metrics. Starting replaces any active run; stopping removes the generator and its pods.
        </p>

        {profiles.length === 0 ? (
          <div className="empty-state">
            <span className="empty-icon"><Icon name="traffic" size={24} /></span>
            <div>No traffic profiles found.</div>
            <div className="empty-hint">Profiles live in <code>services/traffic/profiles/*.js</code>.</div>
          </div>
        ) : (
          <div className="traffic-form">
            <label className="field">
              <span className="field-label">Profile</span>
              <select
                className="select"
                value={profile}
                aria-label="Traffic profile"
                onChange={e => setProfile(e.target.value)}
              >
                {profiles.map(p => <option key={p} value={p}>{p}</option>)}
              </select>
              {PROFILE_BLURB[profile] && <span className="field-help">{PROFILE_BLURB[profile]}</span>}
            </label>

            <label className="field">
              <span className="field-label">Target</span>
              <select
                className="select"
                value={targetApp}
                aria-label="Traffic target"
                onChange={e => setTargetApp(e.target.value)}
              >
                {targets.map(a => (
                  <option key={a.name} value={a.name}>
                    {a.name}{a.name === boundApp ? ' (bound workload)' : ''}{a.deployed ? '' : ' - not deployed'}
                  </option>
                ))}
                <option value="custom">Custom URL…</option>
              </select>
              <span className="field-help">
                {targetApp === 'custom'
                  ? 'Any http(s) URL reachable from the cluster.'
                  : resolvedTarget
                    ? <>Requests go to <code>{resolvedTarget}</code></>
                    : 'No app declares an in-cluster address - check apps/<name>/app.env, or use a custom URL.'}
              </span>
            </label>

            {targetApp === 'custom' && (
              <label className="field">
                <span className="field-label">Custom target URL</span>
                <input
                  type="text"
                  className="input maxw-input"
                  placeholder="http://my-svc.my-ns.svc.cluster.local:8080/"
                  value={customUrl}
                  aria-label="Custom target URL"
                  onChange={e => setCustomUrl(e.target.value)}
                />
                {targetInvalid && <span className="field-help field-error">Enter an http(s) URL.</span>}
              </label>
            )}

            <label className="field">
              <span className="field-label">Requests / second</span>
              <input
                type="number"
                className="input maxw-input"
                min={1}
                max={10000}
                value={rps}
                aria-label="Requests per second"
                onChange={e => setRps(Number(e.target.value))}
              />
            </label>

            <label className="field">
              <span className="field-label">Duration <span className="field-optional">(optional)</span></span>
              <input
                type="text"
                className="input maxw-input"
                placeholder="profile default (e.g. 10m, 1h30m)"
                value={duration}
                aria-label="Duration"
                onChange={e => setDuration(e.target.value)}
              />
            </label>

            <div className="row-flex mt-1">
              <button
                className="btn btn-primary"
                disabled={!profile || running || targetInvalid}
                onClick={start}
              >
                {running ? 'Working…' : (<><Icon name="play" size={15} />Start traffic</>)}
              </button>
              <button
                className="btn btn-danger"
                disabled={running}
                onClick={stop}
              >
                <Icon name="stop" size={15} />Stop traffic
              </button>
            </div>
          </div>
        )}
      </div>
    </>
  )
}
