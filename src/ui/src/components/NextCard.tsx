// SPDX-License-Identifier: Apache-2.0
//
// The dashboard's first card: the one thing to do next. That is the active
// incident when there is one, else the next step of a path in progress, else
// the on-call path once an incident has been fixed, else the first incident;
// with one scenario that fits the lab as it is.
import { useEffect, useState } from 'react'
import { Link } from 'react-router-dom'
import { api } from '../api/client'
import { qk } from '../lib/queryClient'
import { useApiQuery } from '../hooks/useApiQuery'
import {
  FIRST_INCIDENT, ON_CALL_PATH, addsLine, loadPathStep, loadScenarioDetails, missingPrereqs, moduleCommand,
  suggestScenario,
} from '../lib/nextStep'
import type { IncidentHint, IncidentStatus, NotifyFn, PlatformProviderEntry } from '../types'
import { Icon } from './Icon'

interface NextCardProps {
  notify: NotifyFn
  /** Installed platform providers, from the dashboard's platform read. */
  installed: PlatformProviderEntry[]
  /** Nodes in the cluster, when known: a scenario that needs more agent nodes is not suggested. */
  nodeCount?: number
}

export function NextCard({ notify, installed, nodeCount }: NextCardProps) {
  const incidentsQ = useApiQuery(qk.incidents, api.listIncidents, { refetchInterval: 30_000 })
  const stepQ = useApiQuery(qk.learnStep, loadPathStep)
  const historyQ = useApiQuery(qk.incidentHistory, api.getIncidentHistory)
  const scenariosQ = useApiQuery(qk.scenarioDetails, loadScenarioDetails)

  const active = incidentsQ.data?.active ?? null
  const step = stepQ.data ?? null
  const fixedOne = (historyQ.data?.length ?? 0) > 0
  const suggestion = scenariosQ.data ? suggestScenario(scenariosQ.data, installed, nodeCount) : null

  if (incidentsQ.loading) {
    return <div className="card full-width"><div className="loading" role="status">Finding your next step…</div></div>
  }

  return (
    <div className="card card-accent full-width" aria-label="Next step" role="region">
      {active ? (
        <ActiveIncident
          notify={notify}
          name={active.fault}
          silent={active.silent}
          displayName={incidentsQ.data?.faults.find(f => f.name === active.fault)?.displayName}
          reload={incidentsQ.reload}
        />
      ) : step ? (
        <>
          <div className="card-header">
            <span className="card-title card-title-accent">Next on {step.path.displayName}</span>
            <span className="hint-text">step {step.index + 1} of {step.path.modules.length}</span>
          </div>
          <div className="stack-3">
            <div>{step.module.displayName}</div>
            <Command text={moduleCommand(step.module)} />
            <div className="hint-inline">
              When it is done, <code>labctl learn next {step.path.name}</code> checks it and moves you on.
            </div>
            <div className="row-flex">
              <Link to="/learn" className="btn btn-sm">Open the path <Icon name="arrow-right" size={14} /></Link>
            </div>
          </div>
        </>
      ) : fixedOne ? (
        <>
          <div className="card-header">
            <span className="card-title card-title-accent">Keep going: the Kubernetes Troubleshooting path</span>
          </div>
          <div className="stack-3">
            <div className="hint-inline">
              You have fixed an incident. The path puts the failures that page on-call engineers most in order,
              and checks each fix on the cluster.
            </div>
            <Command text={`labctl learn start ${ON_CALL_PATH}`} />
            <div className="row-flex">
              <Link to="/learn" className="btn btn-sm">Open the path <Icon name="arrow-right" size={14} /></Link>
            </div>
          </div>
        </>
      ) : (
        <>
          <div className="card-header">
            <span className="card-title card-title-accent">Start your first incident</span>
          </div>
          <div className="stack-3">
            <div className="hint-inline">
              The app goes down minutes after a config change. Find why every pod keeps restarting, and fix it.
              This deploys the app first if it is not running.
            </div>
            <Command text={`labctl start ${FIRST_INCIDENT}`} />
            <div className="row-flex">
              <Link to="/incidents" className="btn btn-sm">Open incidents <Icon name="arrow-right" size={14} /></Link>
            </div>
          </div>
        </>
      )}

      {suggestion && (
        <div className="card-footer">
          <div className="stack-2">
            <div>
              <span className="hint-text">A scenario that fits this lab: </span>
              <strong>{suggestion.displayName || suggestion.name}</strong>
            </div>
            <div className="hint-inline">{addsLine(missingPrereqs(suggestion, installed))}</div>
            <Command text={`labctl scenario up ${suggestion.name}`} />
          </div>
        </div>
      )}
    </div>
  )
}

function Command({ text }: { text: string }) {
  return (
    <div className="cmd-block">
      <code>{text}</code>
    </div>
  )
}

interface ActiveIncidentProps {
  notify: NotifyFn
  name: string
  displayName?: string
  silent: boolean
  reload: () => void
}

function ActiveIncident({ notify, name, displayName, silent, reload }: ActiveIncidentProps) {
  const [status, setStatus] = useState<IncidentStatus | null>(null)
  const [hint, setHint] = useState<IncidentHint | null>(null)
  const [busy, setBusy] = useState<'status' | 'hint' | null>(null)

  // A different incident starts with no answer and no hint shown.
  useEffect(() => { setStatus(null); setHint(null) }, [name])

  const resolved = status?.resolved === true
  const hidden = silent && !resolved

  async function check() {
    setBusy('status')
    try {
      const st = await api.getIncidentStatus()
      setStatus(st)
      if (st.resolved) {
        notify('success', 'Fixed', 'The incident\'s check passes.')
        reload()
      }
    } catch (e) {
      notify('error', 'Status check failed', e instanceof Error ? e.message : String(e))
    } finally { setBusy(null) }
  }

  async function nextHint() {
    setBusy('hint')
    try {
      setHint(await api.nextIncidentHint())
    } catch (e) {
      const msg = e instanceof Error ? e.message : String(e)
      notify(/no more hints/i.test(msg) ? 'info' : 'error', 'Hint', msg)
    } finally { setBusy(null) }
  }

  const why = status?.check && !resolved && !hidden
    ? (status.check.explanation || status.check.error || '').replace(/[.\s]+$/, '')
    : ''

  return (
    <>
      <div className="card-header">
        <span className="card-title card-title-accent">
          {hidden ? 'Active incident (its name is hidden)' : `Active incident: ${displayName || name}`}
        </span>
      </div>
      <div className="stack-3">
        {status && (
          <div className={`banner check-banner ${resolved ? 'banner-success' : 'banner-warn'}`} role="status">
            <Icon name={resolved ? 'check-circle' : 'alert-triangle'} size={16} className="banner-icon" />
            <span className="banner-body">
              {resolved ? 'Fixed: the incident\'s check passes.' : `Not fixed yet${why ? `: ${why}` : ''}.`}
            </span>
          </div>
        )}
        {hint && (
          <div className="hint-card">
            <span className="hint-card-label">HINT {hint.index}/{hint.total}</span>
            <div className="hint-card-text">{hint.text}</div>
          </div>
        )}
        <div className="row-flex">
          <button className="btn btn-sm btn-primary" onClick={check} disabled={busy !== null}>
            {busy === 'status' ? 'Checking…' : (<><Icon name="target" size={14} />Check if fixed</>)}
          </button>
          <button className="btn btn-sm" onClick={nextHint} disabled={busy !== null}>
            <Icon name="lightbulb" size={14} />{busy === 'hint' ? 'Getting a hint…' : hint ? 'Next hint' : 'Get a hint'}
          </button>
          <Link to="/incidents" className="btn btn-sm">Open incidents <Icon name="arrow-right" size={14} /></Link>
        </div>
      </div>
    </>
  )
}
