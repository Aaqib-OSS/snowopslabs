// Completion profile - a burst of text-generation requests against an LLM
// server: POST a JSON prompt to llama.cpp's /completion endpoint. TRAFFIC_TARGET
// is the endpoint URL; a bare origin gets /completion appended. TRAFFIC_RPS sets
// the baseline and the burst is 8x that, on a fixed ~6-minute shape, so
// TRAFFIC_DURATION and TRAFFIC_METHOD are ignored.
import http from 'k6/http';
import { check } from 'k6';

const raw = __ENV.TRAFFIC_TARGET || 'http://llm.llm-serving.svc.cluster.local:8080/completion';
const target = /^https?:\/\/[^/]+\/?$/.test(raw) ? raw.replace(/\/?$/, '/completion') : raw;
const rps = Number(__ENV.TRAFFIC_RPS || 1);

// A few prompts in rotation, so the server's prompt cache does not answer
// every request from the previous one.
const prompts = [
  'Explain in one sentence what a Kubernetes Service does.',
  'Write a short haiku about a pod that will not start.',
  'List three reasons a container gets OOMKilled.',
  'What is the difference between a request and a limit?',
  'Describe a queue in one sentence.',
];

export const options = {
  scenarios: {
    burst: {
      executor: 'ramping-arrival-rate',
      startRate: rps,
      timeUnit: '1s',
      // Generation is slow next to a plain GET, so requests stay in flight for
      // seconds; enough VUs let the burst build a queue at the server.
      preAllocatedVUs: Math.max(10, rps * 10),
      maxVUs: Math.max(60, rps * 60),
      stages: [
        { duration: '1m', target: rps },       // baseline
        { duration: '30s', target: rps * 8 },  // ramp up
        { duration: '2m', target: rps * 8 },   // hold the burst
        { duration: '30s', target: rps },      // ramp down
        { duration: '2m', target: rps },       // recovery baseline
      ],
    },
  },
};

// Every request generates the full 64 tokens (ignore_eos), so each costs the
// server the same time whatever the model answers, and the burst outruns one
// replica while the baseline does not.
export default function () {
  const prompt = prompts[__ITER % prompts.length];
  const body = { prompt: prompt, n_predict: 64, ignore_eos: true };
  const res = http.post(target, JSON.stringify(body), {
    headers: { 'Content-Type': 'application/json' },
    timeout: '120s',
  });
  check(res, { 'status is 200': (r) => r.status === 200 });
}
