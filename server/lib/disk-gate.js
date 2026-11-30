'use strict';

const { usedPercent, decideLimit } = require('./disk');

// Report 16: measures, decides, cuts, unarms and warns in ONE place. The notice is captured from the
// measurement that detected the transition BEFORE any await, so an overlapping run cannot duplicate or
// lose the warning. `limit` is a callback so config reloads apply the current value.
async function runDiskRemediation({ disk, measure, limit, cut, unarm, rearm, warn }) {
  let before = disk.limited;
  let st = null;
  try { st = await measure(); disk.error = null; } catch (e) { disk.error = e.message; }
  if (!st) {
    disk.limited = true; // fail-safe (E8): without a measurement, do NOT record — root gone, mount down
  } else {
    disk.used_percent = usedPercent(st);
    disk.total_bytes = st.blocks * st.bsize;
    disk.free_bytes = st.bavail * st.bsize;
    before = disk.limited;
    disk.limited = decideLimit({ used_percent: disk.used_percent, limit: limit(), limited: disk.limited });
  }
  const notice = st && disk.limited && !before
    ? `recordings interrupted: disk at ${disk.used_percent}% (limit ${limit()}%)` : null;
  await applyDiskGate({ limited: disk.limited, notice, cut, unarm, rearm, warn });
  return disk;
}

// The ingest is the process writing to the disk, so the gate cuts it first, then unarms motion, and only
// then persists the warning; a failing cut skips the warning because the remediation did not complete.
async function applyDiskGate({ limited, notice, cut, unarm, rearm, warn }) {
  if (limited) {
    await cut();
    await unarm();
  } else {
    await rearm();
  }
  if (notice) await warn(notice);
}

module.exports = { runDiskRemediation, applyDiskGate };
