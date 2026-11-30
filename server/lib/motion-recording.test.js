'use strict';
const { test } = require('node:test');
const assert = require('node:assert/strict');
const { MotionRecording } = require('./motion-recording');

const CAMERA = {
  cameraId: 'cam-1', profileId: 'prof-1', detectSource: 'rtsp://hub/cam-1/sub',
  recordSource: 'rtsp://hub/cam-1', outDir: '/rec/prof-1', base: '/rec', sensitivity: 5,
};

function rig({ detectorAlive = true, prerollAlive = true } = {}) {
  const calls = [];
  const preroll = { running: () => prerollAlive,
    start: async () => calls.push('preroll.start'), stop: async () => calls.push('preroll.stop') };
  const motion = new MotionRecording({
    detector: { running: () => detectorAlive,
      start: async () => calls.push('detector.start'), stop: async () => calls.push('detector.stop') },
    preroll,
    ingest: { start: () => calls.push('ingest.start'), stop: () => calls.push('ingest.stop') },
  });
  return { motion, calls, preroll };
}

test('arm with unchanged inputs and live processes keeps everything', async () => {
  const { motion, calls } = rig();
  await motion.arm(CAMERA);
  calls.length = 0;
  assert.deepEqual(await motion.arm(CAMERA), { armed: true });
  assert.deepEqual(calls, []);
  assert.equal(motion.stateOf('cam-1'), 'idle');
});

test('arm with a changed input restarts the camera', async () => {
  const { motion, calls } = rig();
  await motion.arm(CAMERA);
  calls.length = 0;
  await motion.arm({ ...CAMERA, sensitivity: 7 });
  assert.deepEqual(calls, ['detector.stop', 'preroll.stop', 'ingest.stop', 'preroll.start', 'detector.start']);
});

test('arm recovers a dead pre-recording', async () => {
  const { motion, calls } = rig({ prerollAlive: false });
  await motion.arm(CAMERA);
  calls.length = 0;
  await motion.arm(CAMERA);
  assert.ok(calls.includes('preroll.start'));
});

test('arm under the disk limit does nothing', async () => {
  const { motion, calls } = rig();
  motion.diskLimited = () => true;
  assert.deepEqual(await motion.arm(CAMERA), { armed: false });
  assert.deepEqual(calls, []);
});

test('a promotion finishing after disarm does not reopen ingest', async () => {
  const { motion, calls, preroll } = rig();
  let started, finish;
  const promoting = new Promise((resolve) => { started = resolve; });
  const promotion = new Promise((resolve) => { finish = resolve; });
  preroll.promote = () => { started(); return promotion; };
  await motion.arm(CAMERA);
  const moving = motion._onMotion(motion.cameras.get('cam-1'));
  await promoting;
  await motion.disarm('cam-1');
  finish([]);
  await moving;
  assert.equal(motion.stateOf('cam-1'), 'off');
  assert.ok(!calls.includes('ingest.start'));
});
