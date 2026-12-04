// SPDX-License-Identifier: Apache-2.0
import { describe, it, expect } from 'vitest'
import { parseTrafficCommand, prefillFromQuery, trafficPath } from './trafficLink'

describe('parseTrafficCommand', () => {
  it.each([
    ['profile and rps', 'labctl traffic start --profile spike --rps 10', { profile: 'spike', rps: 10 }],
    ['all four flags', 'labctl traffic start --app go-api --profile soak --rps 20 --duration 4h',
      { app: 'go-api', profile: 'soak', rps: 20, duration: '4h' }],
    ['equals form', 'labctl traffic start --profile=steady --rps=25', { profile: 'steady', rps: 25 }],
    ['unknown flags dropped', 'labctl traffic start --target http://x/ --method POST --rps 5', { rps: 5 }],
    ['no flags', 'labctl traffic start', {}],
    ['non-numeric rps dropped', 'labctl traffic start --rps fast --profile spike', { profile: 'spike' }],
    ['flag without a value', 'labctl traffic start --profile --rps 5', { rps: 5 }],
  ])('%s', (_n, cmd, want) => {
    expect(parseTrafficCommand(cmd)).toEqual(want)
  })

  it.each([
    'labctl traffic stop',
    'labctl scenario up autoscaling-under-load',
    'kubectl get hpa',
    'echo labctl traffic start --rps 5',
    '',
  ])('is null for %j', cmd => {
    expect(parseTrafficCommand(cmd)).toBeNull()
  })
})

describe('trafficPath', () => {
  it.each([
    [{ profile: 'spike', rps: 10 }, '/traffic?profile=spike&rps=10'],
    [{ profile: 'soak', duration: '4h', app: 'go-api' }, '/traffic?profile=soak&duration=4h&app=go-api'],
    [{}, '/traffic'],
  ])('%j', (p, want) => {
    expect(trafficPath(p)).toBe(want)
  })
})

describe('prefillFromQuery', () => {
  it.each([
    ['valid', 'profile=spike&rps=10&duration=5m&app=go-api', { profile: 'spike', rps: 10, duration: '5m', app: 'go-api' }],
    ['empty', '', {}],
    ['rps too high', 'rps=10001', {}],
    ['rps zero', 'rps=0', {}],
    ['rps negative', 'rps=-5', {}],
    ['rps fractional', 'rps=2.5', {}],
    ['rps at the upper limit', 'rps=10000', { rps: 10000 }],
    ['rps at the lower limit', 'rps=1', { rps: 1 }],
  ])('%s', (_n, qs, want) => {
    expect(prefillFromQuery(new URLSearchParams(qs))).toEqual(want)
  })
})
