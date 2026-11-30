'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const { diskNotice, applyDiskGate } = require('./disk-gate');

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

test('diskNotice: the text belongs to a measured new limit hit only', () => {
  assert.equal(diskNotice({ measured: true, limited: true, before: false, usedPercent: 97, limit: 90 }),
    'recordings interrupted: disk at 97% (limit 90%)');
  assert.equal(diskNotice({ measured: true, limited: true, before: true, usedPercent: 97, limit: 90 }), null);
  assert.equal(diskNotice({ measured: false, limited: true, before: false, usedPercent: null, limit: 90 }), null);
  assert.equal(diskNotice({ measured: true, limited: false, before: false, usedPercent: 10, limit: 90 }), null);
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
