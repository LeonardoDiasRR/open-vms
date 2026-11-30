'use strict';
const { test } = require('node:test');
const assert = require('node:assert/strict');
const http = require('node:http');
const { reconcile } = require('./publicacao');

function fakeHub(paths) {
  const replaced = [];
  const server = http.createServer((req, res) => {
    const url = new URL(req.url, 'http://127.0.0.1');
    res.setHeader('content-type', 'application/json');
    if (req.method === 'GET' && url.pathname === '/v3/config/paths/list') {
      return res.end(JSON.stringify({ items: paths, pageCount: 1 }));
    }
    if (req.method === 'GET' && url.pathname === '/v3/paths/list') {
      return res.end(JSON.stringify({ items: [], pageCount: 1 }));
    }
    if (req.method === 'POST' && url.pathname.startsWith('/v3/config/paths/replace/')) {
      replaced.push(decodeURIComponent(url.pathname.slice('/v3/config/paths/replace/'.length)));
      return res.end('{}');
    }
    res.statusCode = 404;
    return res.end('{}');
  });
  return new Promise((resolve) => server.listen(0, '127.0.0.1', () => {
    resolve({ server, replaced, base: `http://127.0.0.1:${server.address().port}` });
  }));
}

const STORE = {
  catalog: {
    cameras: { listCatalog: async () => [{ id: 'cam-a' }, { id: 'cam-b' }] },
    profiles: { listAll: async () => [] },
  },
};

test('an inert path already parked as publisher is not replaced again', async () => {
  const hub = await fakeHub([
    { name: 'cam-a', source: 'publisher' },
    { name: 'cam-a/sub', source: 'publisher' },
    { name: 'cam-b', source: 'rtsp://cam-b' },
    { name: 'stranger', source: 'rtsp://stranger' },
  ]);
  try {
    const out = await reconcile(hub.base, { store: STORE, deps: {}, conf: {} });
    assert.deepEqual(hub.replaced, ['cam-b']);
    assert.deepEqual(out.dropped, ['cam-b']);
  } finally {
    await new Promise((resolve) => hub.server.close(resolve));
  }
});
