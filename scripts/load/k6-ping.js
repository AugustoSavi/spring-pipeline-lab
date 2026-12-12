// k6 load test for the homelab Spring app (contract: GET /ping -> "pong").
//
// Arrival-rate model (not VU-bound): the rate is requests/second, so the
// result is reproducible regardless of how fast the load generator is.
// Stages: ramp up (10s) -> sustain at RATE for DURATION -> ramp down (5s).
//
// Env vars (override with k6 --env NAME=value, the runner script does):
//   BASE_URL           default http://galaxy-a50:30081 (tailnet socat forwarder)
//   RATE               target requests/second at the sustain stage (default 30)
//   DURATION           sustain stage length, k6 duration syntax (default 60s)
//   PREALLOCATED_VUS   pre-allocated VUs (default 50)
//   MAX_VUS            max VUs if iterations queue up (default 200)
import http from 'k6/http';
import { check } from 'k6';

const BASE_URL = (__ENV.BASE_URL || 'http://galaxy-a50:30081').replace(/\/+$/, '');
const RATE = parseInt(__ENV.RATE || '30', 10);
const DURATION = __ENV.DURATION || '60s';
const PREALLOCATED_VUS = parseInt(__ENV.PREALLOCATED_VUS || '50', 10);
const MAX_VUS = parseInt(__ENV.MAX_VUS || '200', 10);

export const options = {
  scenarios: {
    ping_ramp: {
      executor: 'ramping-arrival-rate',
      startRate: Math.max(1, Math.round(RATE / 5)),
      timeUnit: '1s',
      preAllocatedVUs: PREALLOCATED_VUS,
      maxVUs: MAX_VUS,
      stages: [
        { duration: '10s', target: RATE },
        { duration: DURATION, target: RATE },
        { duration: '5s', target: 0 },
      ],
    },
  },
  thresholds: {
    http_req_failed: ['rate<0.05'],
    http_req_duration: ['p(95)<5000', 'p(99)<10000'],
    checks: ['rate>0.95'],
  },
  summaryTrendStats: ['avg', 'min', 'med', 'max', 'p(90)', 'p(95)', 'p(99)'],
};

export default function () {
  const res = http.get(`${BASE_URL}/ping`, { tags: { endpoint: 'ping' } });
  check(res, {
    'status is 200': (r) => r.status === 200,
    'body is pong': (r) => (r.body || '').trim() === 'pong',
  });
}
