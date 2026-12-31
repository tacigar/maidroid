import assert from 'node:assert/strict';
import http from 'node:http';
import { afterEach, beforeEach, test } from 'node:test';
import { createServer } from './server.mjs';

let server, base;

beforeEach(async () => {
  server = createServer({ holdTime: 200, commandTimeout: 300, reconnectTime: 100 });
  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  base = `http://127.0.0.1:${server.address().port}`;
});

afterEach(() => {
  server.closeAllConnections();
  server.close();
});

const poll = (session = 'a') => fetch(`${base}/poll?session=${session}`);
const post = (path, body, options = {}) =>
  fetch(base + path, { method: 'POST', body: JSON.stringify(body), ...options });
const rpc = async (method, params, options) =>
  (await post('/mcp', { jsonrpc: '2.0', id: 1, method, params }, options)).json();
const callTool = (name, args, options) => rpc('tools/call', { name, arguments: args }, options);
const textOf = ({ result }) => JSON.parse(result.content[0].text);

test('initialize negotiates the version', async () => {
  const known = await rpc('initialize', { protocolVersion: '2025-06-18' });
  assert.equal(known.result.protocolVersion, '2025-06-18');
  const unknown = await rpc('initialize', { protocolVersion: '1999-01-01' });
  assert.equal(unknown.result.protocolVersion, '2025-11-25');
});

test('a tool call goes to the game and back', async () => {
  const held = poll();
  const call = callTool('move_to', { x: 1, y: 2, z: 3 });
  const command = await (await held).json();
  assert.equal(command.op, 'move_to');
  assert.deepEqual(command.args, { x: 1, y: 2, z: 3 });
  await post('/result', { id: command.id, result: { arrived: true } });
  const response = await call;
  assert.equal(response.result.isError, false);
  assert.deepEqual(textOf(response), { arrived: true });
});

test('a call fails at once without a game', async () => {
  const response = await callTool('observe', {});
  assert.equal(response.result.isError, true);
  assert.match(textOf(response).error, /not connected/);
});

test('an idle poll ends with 204', async () => {
  assert.equal((await poll()).status, 204);
});

test('a command without an answer times out and is canceled', async () => {
  const held = poll();
  const call = callTool('observe', {});
  const command = await (await held).json();
  assert.match(textOf(await call).error, /timeout/);
  assert.deepEqual(await (await poll()).json(), { id: command.id, op: 'cancel' });
});

test('a disconnected agent cancels the command', async () => {
  const controller = new AbortController();
  const held = poll();
  const call = callTool('move_to', {}, { signal: controller.signal }).catch(() => {});
  const command = await (await held).json();
  controller.abort();
  await call;
  assert.deepEqual(await (await poll()).json(), { id: command.id, op: 'cancel' });
});

test('a restart of the game fails the old commands', async () => {
  const held = poll('a');
  const call = callTool('observe', {});
  await (await held).json();
  const next = poll('b');
  assert.match(textOf(await call).error, /restarted/);
  assert.equal((await next).status, 204);
});

test('unknown tools and methods are errors', async () => {
  assert.equal((await callTool('eval', {})).error.code, -32602);
  assert.equal((await rpc('foo')).error.code, -32601);
});

test('requests of web pages are refused', async () => {
  const ping = { jsonrpc: '2.0', id: 1, method: 'ping' };
  const withOrigin = await post('/mcp', ping, { headers: { origin: 'http://evil.example' } });
  assert.equal(withOrigin.status, 403);
  // fetch can't change Host.
  const status = await new Promise((resolve, reject) => {
    http.get(`${base}/poll`, { headers: { host: 'evil.example' } },
      (res) => { res.resume(); resolve(res.statusCode); }).on('error', reject);
  });
  assert.equal(status, 403);
});

test('broken and other requests', async () => {
  assert.equal((await fetch(`${base}/mcp`, { method: 'POST', body: '{' })).status, 400);
  assert.equal((await fetch(`${base}/mcp`)).status, 405);
  const notification = await post('/mcp', { jsonrpc: '2.0', method: 'notifications/initialized' });
  assert.equal(notification.status, 202);
});
