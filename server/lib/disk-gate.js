'use strict';

// Report 16: the ingest is the process writing to the disk, so the gate cuts it first, then unarms motion,
// and only then persists the warning. The warning text is captured with the measurement that detected the
// transition, so overlapping runs cannot duplicate or lose it.
function diskNotice({ measured, limited, before, usedPercent, limit }) {
  if (!measured || !limited || before) return null;
  return `recordings interrupted: disk at ${usedPercent}% (limit ${limit}%)`;
}

async function applyDiskGate({ limited, notice, cut, unarm, rearm, warn }) {
  if (limited) {
    await cut();
    await unarm();
  } else {
    await rearm();
  }
  if (notice) await warn(notice);
}

module.exports = { diskNotice, applyDiskGate };
