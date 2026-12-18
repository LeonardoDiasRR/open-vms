'use strict';
const { test } = require('node:test');
const assert = require('node:assert/strict');
const { listBrands } = require('./rtsp');

test('listBrands devolve nome, caminho principal e secundario de cada marca', () => {
  const brands = listBrands();
  assert.equal(brands.length, 8);
  const hik = brands.find((b) => b.name === 'Hikvision');
  assert.deepEqual(hik, { name: 'Hikvision', primary: '/Streaming/Channels/101', secondary: '/Streaming/Channels/102' });
  const axis = brands.find((b) => b.name === 'Axis');
  assert.deepEqual(axis, { name: 'Axis', primary: '/axis-media/media.amp', secondary: null });
  assert.ok(brands.every((b) => typeof b.name === 'string' && typeof b.primary === 'string' && b.primary.startsWith('/')));
});
