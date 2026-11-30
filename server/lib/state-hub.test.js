'use strict';
const { test } = require('node:test');
const assert = require('node:assert/strict');
const { createStateWatcher } = require('./state-hub');

// zero window: windowMs = (startTimeout + SLACK_S) * 1000, so -5 s makes the check run on the next tick
const CONF = { hubStartTimeout: '-5s' };

function rig(read, state = 'provisioning') {
  const written = [];
  const store = {
    catalog: { cameras: {
      get: async () => ({ id: 'cam-1', state }),
      setStates: async (rows) => written.push(...rows),
    } },
    ops: { events: { list: async () => [], append: async () => ({}) } },
  };
  return { watcher: createStateWatcher({ store, conf: CONF, hubApi: {}, read }), written };
}
const tick = () => new Promise((resolve) => setTimeout(resolve, 10));

test('a read that arrived as <id>/sub probes the base path', async () => {
  const reads = [];
  // only the primary is ready: the old code asked for <id>/sub/sub and declared the camera offline
  const { watcher, written } = rig(async (_api, name) => { reads.push(name); return name === 'cam-1'; });
  watcher.readAttempt('cam-1/sub');
  await tick();
  assert.deepEqual(reads, ['cam-1']);
  assert.deepEqual(written, [{ id: 'cam-1', state: 'online', error_code: null }]);
});

test('the secondary is the fallback when the primary is not ready', async () => {
  const reads = [];
  const { watcher, written } = rig(async (_api, name) => { reads.push(name); return name === 'cam-1/sub'; });
  watcher.readAttempt('cam-1/sub');
  await tick();
  assert.deepEqual(reads, ['cam-1', 'cam-1/sub']);
  assert.deepEqual(written, [{ id: 'cam-1', state: 'online', error_code: null }]);
});

test('no ready path marks the camera offline', async () => {
  const { watcher, written } = rig(async () => false);
  watcher.readAttempt('cam-1');
  await tick();
  assert.deepEqual(written, [{ id: 'cam-1', state: 'offline', error_code: 'timeout' }]);
});

test('the consumer-refusal hook no longer exists', () => {
  const { watcher } = rig(async () => false);
  assert.equal('readRefused' in watcher, false);
});
