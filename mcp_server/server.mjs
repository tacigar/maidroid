// MCP server for maidroids.
//
//   agent --MCP (POST /mcp)--> this server <--long polling (GET /poll)-- Luanti
//
// Luanti mods can't listen for connections, so that the game fetches commands
// from /poll and sends their results to /result.

import http from 'node:http';
import { pathToFileURL } from 'node:url';
import { instructions, tools } from './tools.mjs';

const PROTOCOL_VERSIONS = ['2025-11-25', '2025-06-18', '2025-03-26'];
const MAX_BODY_SIZE = 1024 * 1024;

export function createServer({
  allowedHosts = [],
  holdTime = 20_000, // how long a poll of the game is held.
  commandTimeout = 55_000,
  reconnectTime = 5_000, // how long the game may be away before commands are refused.
} = {}) {
  const hosts = new Set(['127.0.0.1', 'localhost', '[::1]', ...allowedHosts]);
  const queue = []; // commands that the game hasn't fetched yet.
  const pending = new Map(); // command ID -> function to settle its call.
  const idPrefix = Date.now().toString(36);
  let poll = null; // the held request of the game.
  let lastPollTime = -Infinity;
  let session = null;
  let count = 0;

  const isGameConnected = () => poll || Date.now() - lastPollTime < reconnectTime;

  function deliver() {
    if (poll && queue.length > 0) {
      const { res, timer } = poll;
      poll = null;
      clearTimeout(timer);
      lastPollTime = Date.now();
      sendJson(res, 200, queue.shift());
    }
  }

  // execute sends a command to the game and resolves to its result.
  function execute(op, args, signal) {
    if (!isGameConnected()) {
      return Promise.resolve({
        error: 'Luanti is not connected. Is a world with maidroid_agent running?',
      });
    }
    return new Promise((resolve) => {
      const id = `${idPrefix}-${++count}`;
      const settle = (result) => {
        clearTimeout(timer);
        signal.removeEventListener('abort', onAbort);
        pending.delete(id);
        resolve(result);
      };
      const cancel = (reason) => {
        const index = queue.findIndex((command) => command.id === id);
        if (index >= 0) queue.splice(index, 1);
        else queue.push({ id, op: 'cancel' });
        settle({ error: reason });
        deliver();
      };
      const onAbort = () => cancel('canceled');
      const timer = setTimeout(
        () => cancel('timeout: the game did not answer. It may be paused.'), commandTimeout);
      signal.addEventListener('abort', onAbort);
      pending.set(id, settle);
      queue.push({ id, op, args });
      deliver();
    });
  }

  function handlePoll(url, res) {
    const newSession = url.searchParams.get('session');
    if (newSession !== session) {
      // the game was restarted, so that nobody will answer the old commands.
      session = newSession;
      queue.length = 0;
      for (const settle of [...pending.values()]) settle({ error: 'the game was restarted' });
    }
    if (poll) {
      clearTimeout(poll.timer);
      poll.res.writeHead(204).end();
    }
    lastPollTime = Date.now();
    const current = { res };
    current.timer = setTimeout(() => {
      poll = null;
      lastPollTime = Date.now();
      res.writeHead(204).end();
    }, holdTime);
    res.on('close', () => {
      if (poll === current) {
        clearTimeout(current.timer);
        poll = null;
      }
    });
    poll = current;
    deliver();
  }

  async function handleRpc(message, signal) {
    const { method, params = {} } = message;
    switch (method) {
      case 'initialize':
        return {
          protocolVersion: PROTOCOL_VERSIONS.includes(params.protocolVersion)
            ? params.protocolVersion : PROTOCOL_VERSIONS[0],
          capabilities: { tools: {} },
          serverInfo: { name: 'maidroid', version: '0.1.0' },
          instructions,
        };
      case 'ping':
        return {};
      case 'tools/list':
        return { tools };
      case 'tools/call': {
        if (!tools.some(({ name }) => name === params.name)) {
          throw Object.assign(new Error(`unknown tool: ${params.name}`), { code: -32602 });
        }
        const result = await execute(params.name, params.arguments ?? {}, signal);
        return {
          content: [{ type: 'text', text: JSON.stringify(result) }],
          isError: result?.error !== undefined,
        };
      }
      default:
        throw Object.assign(new Error(`unknown method: ${method}`), { code: -32601 });
    }
  }

  async function handleMcp(req, res) {
    const message = await readJson(req);
    if (message === null || typeof message !== 'object' || Array.isArray(message)
      || typeof message.method !== 'string') {
      return sendJson(res, 400, rpcError(null, -32600, 'invalid request'));
    }
    if (message.id === undefined) return res.writeHead(202).end(); // a notification.

    // stop the maid if the agent disconnects before the result.
    const controller = new AbortController();
    res.on('close', () => {
      if (!res.writableFinished) controller.abort();
    });
    try {
      const result = await handleRpc(message, controller.signal);
      sendJson(res, 200, { jsonrpc: '2.0', id: message.id, result });
    } catch (error) {
      sendJson(res, 200, rpcError(message.id, error.code ?? -32603, error.message));
    }
  }

  async function handle(req, res) {
    // refuse web pages: they send Origin, or an unknown Host by DNS rebinding.
    const host = (req.headers.host ?? '').replace(/:\d+$/, '');
    if (req.headers.origin !== undefined || !hosts.has(host)) {
      return res.writeHead(403).end();
    }

    const url = new URL(req.url, 'http://localhost');
    const route = `${req.method} ${url.pathname}`;
    if (route === 'POST /mcp') return handleMcp(req, res);
    if (route === 'GET /poll') return handlePoll(url, res);
    if (route === 'POST /result') {
      const { id, result } = await readJson(req);
      pending.get(id)?.(result);
      return res.writeHead(200).end();
    }
    // no server-sent events or sessions are offered on /mcp.
    return res.writeHead(url.pathname === '/mcp' ? 405 : 404).end();
  }

  return http.createServer((req, res) => {
    handle(req, res).catch((error) => {
      if (res.headersSent) res.destroy();
      else sendJson(res, 400, rpcError(null, -32700, error.message));
    });
  });
}

const rpcError = (id, code, message) => ({ jsonrpc: '2.0', id, error: { code, message } });

function sendJson(res, status, body) {
  res.writeHead(status, { 'content-type': 'application/json' });
  res.end(JSON.stringify(body));
}

async function readJson(req) {
  const chunks = [];
  let size = 0;
  for await (const chunk of req) {
    size += chunk.length;
    if (size > MAX_BODY_SIZE) throw new Error('the request is too large');
    chunks.push(chunk);
  }
  return JSON.parse(Buffer.concat(chunks).toString('utf8'));
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const port = Number(process.env.MAIDROID_PORT ?? 8765);
  const allowedHosts = (process.env.MAIDROID_ALLOWED_HOSTS ?? '').split(',').filter(Boolean);
  const server = createServer({ allowedHosts });
  server.on('error', (error) => {
    console.error(`maidroid MCP server: ${error.message}`);
    process.exit(1);
  });
  server.listen(port, '127.0.0.1', () => {
    console.log(`maidroid MCP server: http://127.0.0.1:${port}/mcp`);
  });
}
