// Short post-deployment check through the gateway: 1 request/s for 30 s, far below the 120/min quota.
import http from 'k6/http';
import { check, fail, sleep } from 'k6';

const GATEWAY = 'http://api-gateway:8080';

export const options = {
  vus: 1,
  duration: '30s',
  setupTimeout: '90s',
  thresholds: {
    'http_req_failed{scenario:default}': ['rate==0'],
    'http_req_duration{scenario:default}': ['p(95)<2000'],
  },
};

export function setup() {
  // a new pod is refused until the NetworkPolicies know its address; a request without a token only returns 401
  for (let i = 0; i < 30; i += 1) {
    if (http.get(`${GATEWAY}/api/v1/customers`).status === 401) break;
    sleep(1);
  }
  const response = http.post(`${GATEWAY}/api/v1/auth/login`,
    JSON.stringify({ email: 'admin@bank.internal', password: __ENV.ADMIN_PASSWORD }),
    { headers: { 'Content-Type': 'application/json' } });
  if (response.status !== 200) fail(`login returned ${response.status}`);
  return { token: response.json('accessToken') };
}

export default function (data) {
  const response = http.get(`${GATEWAY}/api/v1/decision-rules`,
    { headers: { Authorization: `Bearer ${data.token}` } });
  check(response, { 'status is 200': (r) => r.status === 200 });
  sleep(1);
}
