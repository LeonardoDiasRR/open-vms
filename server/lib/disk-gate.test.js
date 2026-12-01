'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const { runDiskRemediation, applyDiskGate } = require('./disk-gate');

test('limited: the ingest is cut first, motion is unarmed, then one warning', async () => {
  const calls = [];
  await applyDiskGate({
    limited: true, notice: 'disk full',
    cut: async () => calls.push('cut'),
    unarm: async () => calls.push('unarm'),
    rearm: async () => calls.push('rearm'),
    warn: async (message) => calls.push('warn:' + message),
  });
  assert.deepEqual(calls, ['cut', 'unarm', 'warn:disk full']);
});

test('not limited: only rearm runs and no warning is emitted', async () => {
  const calls = [];
  await applyDiskGate({
    limited: false, notice: null,
    cut: async () => calls.push('cut'),
    unarm: async () => calls.push('unarm'),
    rearm: async () => calls.push('rearm'),
    warn: async () => calls.push('warn'),
  });
  assert.deepEqual(calls, ['rearm']);
});

test('the warning never runs when the cut fails', async () => {
  let warned = false;
  await assert.rejects(applyDiskGate({
    limited: true, notice: 'disk full',
    cut: async () => { throw new Error('worker stop failed'); },
    unarm: async () => {}, rearm: async () => {},
    warn: async () => { warned = true; },
  }), /worker stop failed/);
  assert.equal(warned, false);
});

test('overlapping remediations cut before warning and warn exactly once', async () => {
  const order = [];
  const disk = { limited: false, used_percent: null, total_bytes: null, free_bytes: null, error: null };
  let inRearmA;
  const aRearm = new Promise((resolve) => { inRearmA = resolve; });
  let releaseA;
  const paused = new Promise((resolve) => { releaseA = resolve; });
  let measurements = 0;
  const measure = async () => (++measurements === 1
    ? { blocks: 100, bavail: 90, bsize: 1 }     // 10% used
    : { blocks: 100, bavail: 10, bsize: 1 });   // 90% used
  const deps = (overrides) => ({ disk, measure, limit: () => 80,
    cut: () => order.push('cut'), unarm: () => order.push('unarm'),
    warn: (m) => order.push('warn:' + m), ...overrides });
  const runA = runDiskRemediation(deps({ rearm: () => { order.push('rearm'); inRearmA(); return paused; } }));
  await aRearm;
  await runDiskRemediation(deps({ rearm: () => { throw new Error('must not rearm'); } }));
  releaseA();
  await runA;
  assert.deepEqual(order, ['rearm', 'cut', 'unarm',
    'warn:recordings interrupted: disk at 90% (limit 80%)']);
});
