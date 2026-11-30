'use strict';
const { MotionDetector } = require('./motion-detector');
const { Preroll } = require('./preroll');

// Spec 2026-10-23 (§6.5): per camera, it turns the detector and the pre-recording on. On the event it
// promotes the buffer, opens the ingest session and turns the pre-roll off (two pulls of the same stream
// do not add up). It stops `postRollMs` after the last motion. A new motion before that cancels the stop (D6).
const POST_ROLL_MS = 60000;

class MotionRecording {
  constructor({ detector = new MotionDetector(), preroll = new Preroll(), ingest,
                diskLimited = () => false, postRollMs = POST_ROLL_MS,
                schedule = (fn, ms) => setTimeout(fn, ms), cancel = (h) => clearTimeout(h),
                log = () => {} } = {}) {
    this.detector = detector; this.preroll = preroll; this.ingest = ingest;
    this.diskLimited = diskLimited; this.postRollMs = postRollMs;
    this.schedule = schedule; this.cancel = cancel; this.log = log;
    this.cameras = new Map();
    this.promoting = new Map(); // cameraId -> in-flight promotion (see _onMotion)
  }
  stateOf(id) { const c = this.cameras.get(id); return c ? c.state : 'off'; }

  async arm({ cameraId, profileId, detectSource, recordSource, outDir, base, sensitivity = 5 }) {
    if (this.diskLimited()) { this.log(`motion ${cameraId}: disk limit reached, not arming`); return { armed: false }; }
    // Idempotent (report 16): rearmIngest() runs every 60 s. The same camera with the same inputs already
    // owns its processes — stopping them would cut the RTSP session and split the recording file.
    const current = this.cameras.get(cameraId);
    const same = current && current.profileId === profileId && current.detectSource === detectSource
      && current.recordSource === recordSource && current.outDir === outDir
      && current.base === base && current.sensitivity === sensitivity;
    const alive = current && this.detector.running(cameraId)
      && (current.state === 'recording' || this.preroll.running(cameraId));
    if (same && alive) return { armed: true };
    // The continuous worker of the same profile survives a mode switch; `disarm` only stops the ingest the
    // motion entry owns, so the first motion arming has to stop it here.
    if (!current) this.ingest.stop(profileId);
    if (current) current.invalidated = true; // the in-flight promotion must never reopen the ingest (review 2)
    // the promotion in flight cleans up by cameraId (preroll.js drops the buffer on stop): let it finish
    // before this disarm + preroll.start or the old cleanup kills the fresh buffer (report 16, review 1)
    await (this.promoting.get(cameraId) || Promise.resolve()).catch(() => {});
    // the wait yields: the disk may have closed meanwhile — disarm the stale entry and refuse
    if (this.diskLimited()) { await this.disarm(cameraId).catch(() => {}); return { armed: false }; }
    await this.disarm(cameraId).catch(() => {});
    const c = { cameraId, profileId, detectSource, recordSource, outDir, base, sensitivity,
      state: 'idle', stopHandle: null };
    this.cameras.set(cameraId, c);
    await this.preroll.start(cameraId, { source: recordSource }).catch((e) => this.log(`preroll ${cameraId}: ${e.message}`));
    await this.detector.start(cameraId, {
      source: detectSource, sensitivity,
      onMotion: () => this._onMotion(c),
      onIdle: () => this._onIdle(c),
    });
    return { armed: true };
  }

  async _onMotion(c) {
    if (this.diskLimited()) return;
    if (c.state === 'recording') {
      if (c.stopHandle !== null) { this.cancel(c.stopHandle); c.stopHandle = null; }
      return;
    }
    c.state = 'recording';
    // the promote + preroll.stop pair acts by cameraId: a real rearm waits on this promise so the old
    // cleanup cannot drop or stop the buffer the new arming starts
    const promoting = this._promote(c);
    this.promoting.set(c.cameraId, promoting);
    try {
      await promoting;
    } finally {
      if (this.promoting.get(c.cameraId) === promoting) this.promoting.delete(c.cameraId);
    }
    // the promotion awaits: the disk may have closed, the camera disarmed, or a rearm invalidated this entry
    if (this.cameras.get(c.cameraId) !== c || c.invalidated || c.state !== 'recording' || this.diskLimited()) return;
    this.ingest.start(c.profileId, { source: c.recordSource, outDir: c.outDir, maxSessions: 90 });
  }

  async _promote(c) {
    try {
      const promoted = await this.preroll.promote(c.cameraId, { base: c.base, profileId: c.profileId, seconds: 60 });
      if (!promoted.length) this.log(`motion ${c.cameraId}: no pre-recording available`);
    } catch (e) {
      // pre-recording is best-effort: the live session starts anyway
      this.log(`motion ${c.cameraId}: promotion failed (${e.message})`);
    }
    await this.preroll.stop(c.cameraId).catch(() => {});
  }

  _onIdle(c) {
    if (c.state !== 'recording' || c.stopHandle !== null) return;
    const handle = this.schedule(() => {
      // handle identity: a cancelled timer (motion came back) cannot stop the session
      if (c.stopHandle !== handle) return;
      c.stopHandle = null;
      if (c.state !== 'recording') return;
      c.state = 'idle';
      this.ingest.stop(c.profileId);
      this.preroll.start(c.cameraId, { source: c.recordSource })
        .catch((e) => this.log(`preroll ${c.cameraId}: ${e.message}`));
    }, this.postRollMs);
    c.stopHandle = handle;
  }

  async disarm(cameraId) {
    const c = this.cameras.get(cameraId);
    if (!c) return;
    if (c.stopHandle !== null && c.stopHandle !== undefined) { this.cancel(c.stopHandle); c.stopHandle = null; }
    this.cameras.delete(cameraId);
    await this.detector.stop(cameraId).catch(() => {});
    // ponytail: while recording, the pre-roll was already dropped when the session opened. One more stop
    // would duplicate the call and test 6 counts exactly one. While idle (armed or post-timer) it is up.
    if (c.state !== 'recording') await this.preroll.stop(cameraId).catch(() => {});
    this.ingest.stop(c.profileId);
  }

  async disarmAll() { await Promise.all([...this.cameras.keys()].map((id) => this.disarm(id))); }
  stats() { return [...this.cameras.values()].map((c) => ({ cameraId: c.cameraId, profileId: c.profileId, state: c.state })); }
}

module.exports = { MotionRecording, POST_ROLL_MS };
