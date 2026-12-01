'use strict';
const { test } = require('node:test');
const assert = require('node:assert/strict');
const { restreamRoutes } = require('./restream');

const store = {
  access: { userGet: async () => null, camerasWithLevel: async () => [] },
  catalog: { cameras: { get: async () => null } },
};
const req = { socket: { remoteAddress: '127.0.0.1' } };

function rig() {
  const calls = { attempts: [], refused: [] };
  const deps = {
    publishCredential: () => ({ username: 'svc', password: 'secret' }),
    tokens: { isValid: async () => false },
    hubState: {
      readAttempt: (p) => calls.attempts.push(p),
      readRefused: (p, reason) => calls.refused.push([p, reason]),
    },
    rtsp: () => ({ enabled: true, port: 8554, active: [] }),
  };
  return { calls, route: restreamRoutes(store, deps)['POST /api/v1/rtsp/auth'] };
}

test('a consumer credential refusal does not touch the camera state', async () => {
  const { calls, route } = rig();
  await assert.rejects(
    route({ action: 'read', path: 'cam-1', user: 'admin', password: 'wrong', query: '' }, req),
    (e) => e.code === 'invalid_credentials');
  assert.deepEqual(calls.refused, []);
  assert.deepEqual(calls.attempts, []);
});

test('the service credential read still signals the watcher', async () => {
  const { calls, route } = rig();
  assert.deepEqual(await route({ action: 'read', path: 'cam-1', user: 'svc', password: 'secret' }, req),
    { ok: true });
  assert.deepEqual(calls.attempts, ['cam-1']);
  assert.deepEqual(calls.refused, []);
});

test('the anonymous probe wakes no hook', async () => {
  const { calls, route } = rig();
  await assert.rejects(route({ action: 'read', path: 'cam-1' }, req), (e) => e.code === 'invalid_credentials');
  assert.deepEqual(calls, { attempts: [], refused: [] });
});
