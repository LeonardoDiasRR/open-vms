'use strict';
const { test } = require('node:test');
const assert = require('node:assert/strict');
const { MotionRecording } = require('./motion-recording');

const CAMERA = {
  cameraId: 'cam-1', profileId: 'prof-1', detectSource: 'rtsp://hub/cam-1/sub',
  recordSource: 'rtsp://hub/cam-1', outDir: '/rec/prof-1', base: '/rec', sensitivity: 5,
};

function rig() {
  const calls = [];
  let prerollUp = false, detectorUp = false;
  const preroll = { running: () => prerollUp, die: () => { prerollUp = false; },
    start: async () => { calls.push('preroll.start'); prerollUp = true; },
    stop: async () => { calls.push('preroll.stop'); prerollUp = false; } };
  const motion = new MotionRecording({
    detector: { running: () => detectorUp,
      start: async () => { calls.push('detector.start'); detectorUp = true; },
      stop: async () => { calls.push('detector.stop'); detectorUp = false; } },
    preroll,
    ingest: { start: () => calls.push('ingest.start'), stop: () => calls.push('ingest.stop') },
  });
  return { motion, calls, preroll };
}

test('arm with unchanged inputs and live processes keeps everything', async () => {
  const { motion, calls } = rig();
  await motion.arm(CAMERA);
  // first arming stops the continuous ingest of the profile (`!current`) and starts both processes
  assert.deepEqual(calls, ['ingest.stop', 'preroll.start', 'detector.start']);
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
  const { motion, calls, preroll } = rig();
  await motion.arm(CAMERA);
  preroll.die(); // the buffer process died after arming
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

test('an identical rearm while recording does not touch the processes', async () => {
  const { motion, calls, preroll } = rig();
  preroll.promote = () => Promise.resolve(['seg']);
  await motion.arm(CAMERA);
  await motion._onMotion(motion.cameras.get('cam-1')); // transitions to `recording` and stops the buffer
  assert.equal(motion.stateOf('cam-1'), 'recording');
  assert.ok(!preroll.running()); // the buffer is down on purpose while recording
  calls.length = 0;
  assert.deepEqual(await motion.arm(CAMERA), { armed: true });
  assert.deepEqual(calls, []);
});

test('motion with the disk limit already active does nothing', async () => {
  const { motion, calls, preroll } = rig();
  let promoted = false;
  preroll.promote = () => { promoted = true; return Promise.resolve([]); };
  await motion.arm(CAMERA);
  motion.diskLimited = () => true;
  calls.length = 0;
  await motion._onMotion(motion.cameras.get('cam-1'));
  assert.ok(!promoted);
  assert.deepEqual(calls, []);
});

test('the disk limit closing during promotion keeps the ingest closed', async () => {
  const { motion, calls, preroll } = rig();
  let finish;
  preroll.promote = () => new Promise((resolve) => { finish = resolve; });
  await motion.arm(CAMERA);
  calls.length = 0;
  const moving = motion._onMotion(motion.cameras.get('cam-1'));
  await new Promise((resolve) => setImmediate(resolve));
  motion.diskLimited = () => true;
  finish([]);
  await moving;
  // the camera is still armed in `recording`: only the disk guard can stop the ingest here
  assert.equal(motion.stateOf('cam-1'), 'recording');
  assert.ok(!calls.includes('ingest.start'));
});

test('a real rearm waits for the in-flight promotion before restarting', async () => {
  const { motion, calls, preroll } = rig();
  let finish;
  preroll.promote = () => new Promise((resolve) => { finish = resolve; });
  await motion.arm(CAMERA);
  calls.length = 0;
  const moving = motion._onMotion(motion.cameras.get('cam-1'));
  const rearming = motion.arm({ ...CAMERA, sensitivity: 7 });
  await new Promise((resolve) => setImmediate(resolve));
  // the old cleanup promotes and stops by cameraId: nothing may restart while it is in flight
  assert.deepEqual(calls, []);
  finish([]);
  await Promise.all([moving, rearming]);
  const stop = calls.indexOf('preroll.stop');
  const start = calls.indexOf('preroll.start');
  assert.ok(stop !== -1 && start !== -1 && stop < start);
  assert.equal(calls.lastIndexOf('preroll.stop'), stop); // no stop hits the new buffer
  // the invalidated entry must not open a session under the old configuration either
  assert.ok(!calls.includes('ingest.start'));
});

test('arm bails out when the disk limit closes during the promotion wait', async () => {
  const { motion, calls, preroll } = rig();
  let finish;
  preroll.promote = () => new Promise((resolve) => { finish = resolve; });
  await motion.arm(CAMERA);
  calls.length = 0;
  const moving = motion._onMotion(motion.cameras.get('cam-1'));
  const rearming = motion.arm({ ...CAMERA, sensitivity: 7 });
  await new Promise((resolve) => setImmediate(resolve));
  motion.diskLimited = () => true;
  finish([]);
  assert.deepEqual(await rearming, { armed: false });
  await moving;
  assert.equal(motion.stateOf('cam-1'), 'off'); // the stale entry is disarmed, nothing left running
  assert.ok(!calls.includes('preroll.start'));
  assert.ok(!calls.includes('detector.start'));
  assert.ok(!calls.includes('ingest.start'));
});
