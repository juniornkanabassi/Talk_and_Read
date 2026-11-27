#!/usr/bin/env node
// Protocol test for talkread-mcp.mjs against a fake CLI (TALKREAD_CLI): needs no running app. Run: node mcp/test-mcp.mjs
import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { chmod, mkdtemp, readFile, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';

const adapter = fileURLToPath(new URL('./talkread-mcp.mjs', import.meta.url));
const dir = await mkdtemp(join(tmpdir(), 'talkread-mcp-'));
const fake = join(dir, 'talkread');
await writeFile(fake, `#!/usr/bin/env node
const args = process.argv.slice(2);
require('node:fs').appendFileSync(${JSON.stringify(join(dir, 'calls.log'))}, args[0] + '\\n');
if (args[0] === 'mcp-manifest') {
  console.log(JSON.stringify([
    { name: 'status', description: 'state', inputSchema: { type: 'object', properties: {}, required: [] } },
    { name: 'speak', description: 'read', inputSchema: { type: 'object', properties: { text: { type: 'string' }, force: { type: 'boolean' } }, required: ['text'] } },
    { name: 'dictate_file', description: 'file', inputSchema: { type: 'object', properties: { path: { type: 'string' } }, required: ['path'] } },
    { name: 'history_delete', description: 'delete', inputSchema: { type: 'object', properties: { id: { type: 'string' }, yes: { type: 'boolean' } }, required: ['id', 'yes'] } }
  ]));
  process.exit(0);
}
if (args[0] === 'manifest') {   // only speak gets a modern title, hints and description; the others keep the legacy text
  console.log(JSON.stringify({ name: 'talkread', tools: [{ name: 'speak', title: 'Read text aloud', description: 'read. With force: true another read stops.',
    annotations: { readOnlyHint: false, destructiveHint: false, idempotentHint: false, openWorldHint: true } }] }));
  process.exit(0);
}
if (args[0] === 'dictate-file') { console.log(JSON.stringify({ ok: false, code: 'busy' })); process.exit(1); }
console.log(JSON.stringify({ ok: true, data: { argv: args } }));
`);
await chmod(fake, 0o755);

function start() {
  const child = spawn(process.execPath, [adapter], { env: { ...process.env, TALKREAD_CLI: fake }, stdio: ['pipe', 'pipe', 'pipe'] });
  const lines = [];
  let buffer = '';
  child.stdout.setEncoding('utf8').on('data', chunk => {
    buffer += chunk;
    for (let i = buffer.indexOf('\n'); i >= 0; i = buffer.indexOf('\n')) { lines.push(JSON.parse(buffer.slice(0, i))); buffer = buffer.slice(i + 1); }
  });
  const send = message => child.stdin.write(`${JSON.stringify({ jsonrpc: '2.0', ...message })}\n`);
  const reply = async id => {
    for (let n = 0; n < 300; n++) {
      const found = lines.find(m => m.id === id);
      if (found) return found;
      await new Promise(resolve => setTimeout(resolve, 10));
    }
    throw new Error(`no reply to ${id}`);
  };
  const call = async (id, name, args) => { send({ id, method: 'tools/call', params: { name, arguments: args } }); return reply(id); };
  return { child, send, reply, call };
}
const zip = (x, y) => x.map((v, i) => [v, y[i]]);
const argvOf = r => JSON.parse(r.result.content[0].text).data.argv;

try {
  const a = start(), b = start();
  a.send({ id: 1, method: 'initialize' });
  const init = (await a.reply(1)).result;
  assert.equal(init.serverInfo.name, 'talkread');
  assert.equal(init.serverInfo.version, '0.1.0');   // no Info.plist beside this script: fallback
  a.send({ id: 2, method: 'tools/list' });
  assert.deepEqual((await a.reply(2)).result.tools.map(t => t.name), ['status', 'speak', 'dictate_file', 'history_delete']);

  const spoken = await a.call(3, 'speak', { text: '--help me', force: true });
  assert.equal(spoken.result.isError, false);
  const argv = argvOf(spoken);
  assert.deepEqual(argv.slice(0, 3), ['speak', '--text=--help me', '--force']);   // a value starting with -- stays data
  assert.equal(argv[argv.indexOf('--request-id') + 1], '3');
  const callerA = argv[argv.indexOf('--caller') + 1];
  assert.match(callerA, /^mcp-\d+-[0-9a-f-]{36}$/);
  assert.ok(argv.includes('--json'));

  const other = argvOf(await b.call(3, 'speak', { text: 'hi' }));            // same tool-call id, different adapter
  assert.notEqual(other[other.indexOf('--caller') + 1], callerA);
  assert.equal(other.includes('--force'), false);
  for (const id of [4, 5]) {   // the caller is stable for the adapter's life
    const again = argvOf(await a.call(id, 'status', {}));
    assert.equal(again[again.indexOf('--caller') + 1], callerA);
  }

  // A confirmation reaches the CLI as --yes=true (the CLI refuses a destructive command without it, or with false).
  const deleted = argvOf(await a.call(6, 'history_delete', { id: 'abc', yes: true }));
  assert.deepEqual(deleted.slice(0, 3), ['history-delete', '--id=abc', '--yes=true']);

  const failed = await a.call(7, 'dictate_file', { path: '/x' });
  assert.equal(failed.result.isError, true);
  assert.equal(JSON.parse(failed.result.content[0].text).code, 'busy');
  assert.equal((await a.call(8, 'speak', { nope: 1 })).error.code, -32602);
  assert.equal((await a.call(9, 'missing', {})).error.code, -32602);
  a.send({ id: 10, method: 'ping' });
  assert.deepEqual((await a.reply(10)).result, {});
  a.send({ id: 11, method: 'bogus' });
  assert.equal((await a.reply(11)).error.code, -32601);
  // 2025-11-25 is echoed; anything else keeps the 2025-06-18 answer.
  a.send({ id: 12, method: 'initialize', params: { protocolVersion: '2025-11-25' } });
  assert.equal((await a.reply(12)).result.protocolVersion, '2025-11-25');
  a.send({ id: 13, method: 'initialize', params: { protocolVersion: '2024-11-05' } });
  assert.equal((await a.reply(13)).result.protocolVersion, '2025-06-18');

  // 2026-07-28, per request in the same process: discovery, tools, calls, errors.
  const meta = { 'io.modelcontextprotocol/protocolVersion': '2026-07-28', 'io.modelcontextprotocol/clientCapabilities': {} };
  const modern = async (id, method, params = {}, m = meta) => { a.send({ id, method, params: { ...params, _meta: m } }); return a.reply(id); };
  const found = (await modern(20, 'server/discover')).result;
  assert.equal(found.resultType, 'complete');
  assert.deepEqual(found.supportedVersions, ['2026-07-28']);
  assert.equal(found._meta['io.modelcontextprotocol/serverInfo'].version, '0.1.0');
  assert.deepEqual([found.ttlMs, found.cacheScope], [0, 'private']);
  const listed = (await modern(21, 'tools/list')).result;
  assert.deepEqual(listed.tools.map(t => t.name), ['status', 'speak', 'dictate_file', 'history_delete']);
  assert.ok(listed.tools.every(t => t.outputSchema?.type === 'object'));
  // Review fix 1: the modern list carries the manifest's description (with its side-effect notes), not the legacy one.
  const speakTool = listed.tools.find(t => t.name === 'speak');
  assert.equal(speakTool.description, 'read. With force: true another read stops.');
  assert.equal(speakTool.title, 'Read text aloud');
  assert.equal(speakTool.annotations.openWorldHint, true);
  assert.equal(listed.tools.find(t => t.name === 'status').description, 'state');   // not in the manifest: legacy text
  const read = (await modern(22, 'tools/call', { name: 'speak', arguments: { text: 'hi', force: true } })).result;
  assert.equal(read.isError, false);
  assert.deepEqual(read.structuredContent, JSON.parse(read.content[0].text));
  assert.deepEqual(read.structuredContent.data.argv.slice(0, 3), ['speak', '--text=hi', '--force']);
  const busy = (await modern(23, 'tools/call', { name: 'dictate_file', arguments: { path: '/x' } })).result;
  assert.equal(busy.isError, true);
  assert.equal(busy.structuredContent.code, 'busy');
  for (const [id, args] of [[24, { text: 1 }], [25, { nope: 1 }], [26, {}]]) {   // wrong type, unknown key, missing required
    const bad = (await modern(id, 'tools/call', { name: 'speak', arguments: args })).result;
    assert.equal(bad.isError, true);
    assert.equal(bad.structuredContent.code, 'usage');
  }
  assert.equal((await modern(27, 'tools/call', { name: 'missing', arguments: {} })).error.code, -32602);
  assert.equal((await modern(28, 'tools/call', { name: 'speak', arguments: [1] })).error.code, -32602);
  assert.equal((await modern(29, 'ping')).error.code, -32601);
  const old = await modern(30, 'tools/list', {}, { ...meta, 'io.modelcontextprotocol/protocolVersion': '1900-01-01' });
  assert.equal(old.error.code, -32022);
  assert.deepEqual(old.error.data, { supported: ['2026-07-28'], requested: '1900-01-01' });
  assert.equal((await modern(31, 'tools/list', {}, { 'io.modelcontextprotocol/protocolVersion': '2026-07-28' })).error.code, -32602);
  // Either namespaced key makes a request modern, and then both are required: capabilities alone never runs a tool.
  const calls = async () => (await readFile(join(dir, 'calls.log'), 'utf8')).split('\n').filter(c => c && !c.includes('manifest')).length;
  const before = await calls();
  const capsOnly = { 'io.modelcontextprotocol/clientCapabilities': {} };
  assert.equal((await modern(33, 'tools/call', { name: 'speak', arguments: { text: 'hi' } }, capsOnly)).error.code, -32602);
  assert.equal((await modern(34, 'tools/list', {}, capsOnly)).error.code, -32602);
  // Only an absent arguments key means {}: null, arrays and scalars are -32602.
  for (const [id, value] of [[35, null], [36, [1]], [37, 'x'], [38, 1]]) {
    assert.equal((await modern(id, 'tools/call', { name: 'status', arguments: value })).error.code, -32602, JSON.stringify(value));
  }
  // Review fix 2: an explicit null for an optional or required property is a usage error, never dropped and run.
  for (const [id, args] of [[40, { text: 'hi', force: null }], [41, { text: null }]]) {
    const bad = (await modern(id, 'tools/call', { name: 'speak', arguments: args })).result;
    assert.equal(bad.isError, true, JSON.stringify(args));
    assert.equal(bad.structuredContent.code, 'usage');
    assert.match(bad.structuredContent.message, args.text === null ? /text must be a string/ : /force must be a boolean/);
  }
  assert.equal(await calls(), before, 'no rejected modern request reached the CLI');
  assert.equal((await modern(39, 'tools/call', { name: 'status' })).result.isError, false);   // absent arguments: {}
  assert.equal(await calls(), before + 1);
  a.send({ id: 32, method: 'tools/list' });   // legacy again: no resultType, the CLI's list as is
  const legacyList = (await a.reply(32)).result;
  assert.equal(legacyList.resultType, undefined);
  assert.equal(legacyList.tools.find(t => t.name === 'speak').description, 'read');
  assert.equal(legacyList.tools.find(t => t.name === 'speak').title, undefined);
  // Legacy null handling is unchanged: a null optional is dropped and the call runs, as in 1.3.0.
  const legacyNull = await a.call(42, 'speak', { text: 'hi', force: null });
  assert.equal(legacyNull.result.isError, false);
  assert.deepEqual(argvOf(legacyNull).slice(0, 2), ['speak', '--text=hi']);
  assert.equal(argvOf(legacyNull).includes('--force'), false);

  a.child.kill(); b.child.kill();

  // The legacy path is byte-exact with 1.3.0 (9417451) on odd input: these replies were recorded from that adapter.
  const oddIn = [
    "{not json",
    "null",
    "[]",
    "42",
    "\"x\"",
    "{}",
    "{\"jsonrpc\":\"2.0\"}",
    "{\"jsonrpc\":\"1.0\",\"id\":5,\"method\":\"ping\"}",
    "{\"jsonrpc\":\"2.0\",\"id\":6}",
    "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":7}",
    "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}",
    "{\"jsonrpc\":\"2.0\",\"method\":\"tools/call\",\"params\":{\"name\":\"status\"}}",
    "{\"jsonrpc\":\"2.0\",\"method\":\"tools/list\",\"params\":{\"_meta\":{\"io.modelcontextprotocol/protocolVersion\":\"2026-07-28\"}}}",
    "{\"jsonrpc\":\"2.0\",\"id\":{\"a\":1},\"method\":\"ping\"}",
    "{\"jsonrpc\":\"2.0\",\"id\":[1],\"method\":\"ping\"}",
    "{\"jsonrpc\":\"2.0\",\"id\":null,\"method\":\"ping\"}",
    "{\"jsonrpc\":\"2.0\",\"id\":true,\"method\":\"ping\"}",
    "{\"jsonrpc\":\"2.0\",\"id\":1.5,\"method\":\"bogus/x\"}",
    "{\"jsonrpc\":\"2.0\",\"id\":\"s\",\"method\":\"initialize\",\"params\":null}",
    "{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-06-18\"}}",
    "{\"jsonrpc\":\"2.0\",\"id\":10,\"method\":\"tools/call\"}",
    "{\"jsonrpc\":\"2.0\",\"id\":11,\"method\":\"tools/call\",\"params\":[1]}",
    "{\"jsonrpc\":\"2.0\",\"id\":13,\"method\":\"tools/call\",\"params\":{\"name\":\"status\",\"arguments\":[1]}}",
    "{\"jsonrpc\":\"2.0\",\"id\":14,\"method\":\"tools/call\",\"params\":{\"name\":\"status\",\"arguments\":{\"nope\":1}}}",
    "{\"jsonrpc\":\"2.0\",\"id\":15,\"method\":\"tools/call\",\"params\":{\"name\":\"nope\"}}",
    "{\"jsonrpc\":\"2.0\",\"id\":16,\"method\":\"ping\",\"params\":{\"_meta\":{}}}",
  ];
  const oddOut = [
    "{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32700,\"message\":\"Parse error\"}}",
    "{\"jsonrpc\":\"2.0\",\"id\":5,\"error\":{\"code\":-32600,\"message\":\"Invalid Request\"}}",
    "{\"jsonrpc\":\"2.0\",\"id\":6,\"error\":{\"code\":-32600,\"message\":\"Invalid Request\"}}",
    "{\"jsonrpc\":\"2.0\",\"id\":7,\"error\":{\"code\":-32600,\"message\":\"Invalid Request\"}}",
    "{\"jsonrpc\":\"2.0\",\"id\":{\"a\":1},\"result\":{}}",
    "{\"jsonrpc\":\"2.0\",\"id\":[1],\"result\":{}}",
    "{\"jsonrpc\":\"2.0\",\"id\":null,\"result\":{}}",
    "{\"jsonrpc\":\"2.0\",\"id\":true,\"result\":{}}",
    "{\"jsonrpc\":\"2.0\",\"id\":1.5,\"error\":{\"code\":-32601,\"message\":\"Method not found: bogus/x\"}}",
    "{\"jsonrpc\":\"2.0\",\"id\":\"s\",\"result\":{\"protocolVersion\":\"2025-06-18\",\"capabilities\":{\"tools\":{}},\"serverInfo\":{\"name\":\"talkread\",\"version\":\"0.1.0\"}}}",
    "{\"jsonrpc\":\"2.0\",\"id\":9,\"result\":{\"protocolVersion\":\"2025-06-18\",\"capabilities\":{\"tools\":{}},\"serverInfo\":{\"name\":\"talkread\",\"version\":\"0.1.0\"}}}",
    "{\"jsonrpc\":\"2.0\",\"id\":10,\"error\":{\"code\":-32602,\"message\":\"Invalid tool arguments\"}}",
    "{\"jsonrpc\":\"2.0\",\"id\":11,\"error\":{\"code\":-32602,\"message\":\"Invalid tool arguments\"}}",
    "{\"jsonrpc\":\"2.0\",\"id\":13,\"error\":{\"code\":-32602,\"message\":\"Invalid tool arguments\"}}",
    "{\"jsonrpc\":\"2.0\",\"id\":14,\"error\":{\"code\":-32602,\"message\":\"Unknown argument 'nope' for status\"}}",
    "{\"jsonrpc\":\"2.0\",\"id\":15,\"error\":{\"code\":-32602,\"message\":\"Unknown tool: nope\"}}",
    "{\"jsonrpc\":\"2.0\",\"id\":16,\"result\":{}}",
  ];
  const odd = spawn(process.execPath, [adapter], { env: { ...process.env, TALKREAD_CLI: fake }, stdio: ['pipe', 'pipe', 'ignore'] });
  let oddText = '';
  odd.stdout.setEncoding('utf8').on('data', chunk => { oddText += chunk; });
  odd.stdin.end(oddIn.join('\n') + '\n');
  await new Promise(resolve => odd.on('close', resolve));
  assert.deepEqual(oddText.split('\n').filter(Boolean).sort(), [...oddOut].sort());

  // The adapter refuses to start when the CLI cannot give a tool list.
  const dead = spawn(process.execPath, [adapter], { env: { ...process.env, TALKREAD_CLI: join(dir, 'missing') }, stdio: 'ignore' });
  assert.equal(await new Promise(resolve => dead.on('close', resolve)), 1);
  // With the real CLI (TALKREAD_CLI, as the conformance wrapper sets it): the adapter's lists equal the CLI's own.
  // Both lists are offline (`mcp-manifest`, `manifest`); a disposable TALKREAD_HOME keeps any socket away.
  const real = process.env.TALKREAD_CLI;
  if (real) {
    const { execFileSync } = await import('node:child_process');
    const env = { ...process.env, TALKREAD_CLI: real, TALKREAD_HOME: dir };
    const manifest = JSON.parse(execFileSync(real, ['manifest'], { env, encoding: 'utf8' }));
    const legacyTools = JSON.parse(execFileSync(real, ['mcp-manifest'], { env, encoding: 'utf8' }));
    const r = spawn(process.execPath, [adapter], { env, stdio: ['pipe', 'pipe', 'ignore'] });
    let text = '';
    r.stdout.setEncoding('utf8').on('data', chunk => { text += chunk; });
    r.stdin.end([{ jsonrpc: '2.0', id: 1, method: 'tools/list', params: { _meta: meta } }, { jsonrpc: '2.0', id: 2, method: 'tools/list' }]
      .map(m => JSON.stringify(m)).join('\n') + '\n');
    await new Promise(resolve => r.on('close', resolve));
    const got = Object.fromEntries(text.split('\n').filter(Boolean).map(l => JSON.parse(l)).map(m => [m.id, m.result.tools]));
    assert.deepEqual(got[2], legacyTools, 'legacy tools/list is mcp-manifest as is');
    assert.equal(got[1].length, manifest.tools.length);
    for (const [tool, m] of zip(got[1], manifest.tools)) {
      assert.deepEqual({ name: tool.name, title: tool.title, description: tool.description, annotations: tool.annotations, inputSchema: tool.inputSchema },
        { name: m.name, title: m.title, description: m.description, annotations: m.annotations, inputSchema: m.inputSchema }, tool.name);
    }
    console.log(`real CLI: modern tools/list matches manifest (${got[1].length} tools)`);
  } else {
    console.log('real CLI comparison skipped: TALKREAD_CLI not set');
  }
  console.log('MCP adapter checks passed');
} finally {
  await rm(dir, { recursive: true, force: true });
}
