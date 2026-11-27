#!/usr/bin/env node
// Stdio MCP adapter over the `talkread` CLI: one tool per control command, no dependencies (Node 18+).
// The tool list comes from `talkread mcp-manifest`, so the CLI stays the single source of truth.
// Connect with: claude mcp add talkread -- node "/Applications/JuniorOS Apps/Talk & Read.app/Contents/Resources/mcp/talkread-mcp.mjs"
// Codex: [mcp_servers.talkread] command = "node", args = ["<same path>"]
// Env: TALKREAD_CLI overrides the helper path (tests). TALKREAD_HOME is passed through to the CLI.
// Two eras side by side: `initialize` (2025-06-18, 2025-11-25) answers as before, and any request carrying 2026-07-28
// `_meta` (or `server/discover`) is served statelessly with resultType, serverInfo, hints and structuredContent.
import { createInterface } from 'node:readline';
import { execFile as execFileCallback } from 'node:child_process';
import { promisify } from 'node:util';
import { randomUUID } from 'node:crypto';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { existsSync, readFileSync } from 'node:fs';

const execFile = promisify(execFileCallback);
const here = dirname(fileURLToPath(import.meta.url));            // Contents/Resources/mcp inside the app bundle
const bundledCLI = join(here, '..', '..', 'Helpers', 'talkread');  // Contents/Helpers/talkread
const cli = process.env.TALKREAD_CLI || (existsSync(bundledCLI) ? bundledCLI : 'talkread');
// One caller id for this adapter's whole life, so the app can tell two agents apart and scope replay and ownership.
const caller = `mcp-${process.pid}-${randomUUID()}`;

function appVersion() {
  try {
    const plist = readFileSync(join(here, '..', '..', 'Info.plist'), 'utf8');
    return /<key>CFBundleShortVersionString<\/key>\s*<string>([^<]+)<\/string>/.exec(plist)?.[1];
  } catch { return undefined; }
}

let tools;
try {
  const { stdout } = await execFile(cli, ['mcp-manifest'], { maxBuffer: 16 * 1024 * 1024 });
  tools = JSON.parse(stdout);
  if (!Array.isArray(tools)) throw new Error('mcp-manifest must return a JSON array');
} catch (error) {
  process.stderr.write(`talkread-mcp: cannot load the tool list from ${cli}: ${error.message}\n`);
  process.exit(1);
}
// Titles, hints and descriptions for the modern tool list come from `talkread manifest`; an older CLI without it still serves both eras.
let about = {};
try {
  const { stdout } = await execFile(cli, ['manifest'], { maxBuffer: 16 * 1024 * 1024 });
  const object = JSON.parse(stdout);
  if (Array.isArray(object?.tools)) about = object;
} catch (error) {
  process.stderr.write(`talkread-mcp: no titles or hints from ${cli} manifest: ${error.message}\n`);
}
const version = appVersion() ?? about.version ?? '0.1.0';

function reply(id, result, error) {
  process.stdout.write(`${JSON.stringify(error ? { jsonrpc: '2.0', id, error } : { jsonrpc: '2.0', id, result })}\n`);
}

/** The CLI argv for a tool call, every value as one literal --key=value element. */
function argvFor(id, tool, args) {
  const argv = [tool.name.replaceAll('_', '-')];
  for (const [key, value] of Object.entries(args)) {
    if (value === null || value === undefined) continue;
    if (key === 'force') { if (value === true) argv.push('--force'); continue; }
    argv.push(`--${key}=${String(value)}`);   // always the = form, so a value starting with -- is still data
  }
  // The request id is this call's JSON-RPC id: a retried call that reuses it acts once (the app replays the answer).
  return [...argv, '--json', '--caller', caller, '--request-id', String(id)];
}

async function runCLI(args) {
  try {
    const { stdout, stderr } = await execFile(cli, args, { maxBuffer: 16 * 1024 * 1024 });
    return { content: [{ type: 'text', text: stdout.trim() || stderr.trim() }], isError: false };
  } catch (error) {
    return { content: [{ type: 'text', text: error.stdout?.trim() || error.stderr?.trim() || error.message }], isError: true };
  }
}

async function callTool(id, params) {
  if (!params || typeof params !== 'object' || Array.isArray(params) ||
      (params.arguments != null && (typeof params.arguments !== 'object' || Array.isArray(params.arguments)))) {
    return reply(id, null, { code: -32602, message: 'Invalid tool arguments' });
  }
  const tool = tools.find(item => item.name === params.name);
  if (!tool) return reply(id, null, { code: -32602, message: `Unknown tool: ${params.name}` });
  const known = tool.inputSchema?.properties ?? {};
  for (const key of Object.keys(params.arguments ?? {})) {
    if (!(key in known)) return reply(id, null, { code: -32602, message: `Unknown argument '${key}' for ${tool.name}` });
  }
  reply(id, await runCLI(argvFor(id, tool, params.arguments ?? {})));
}

// MARK: 2026-07-28

const MODERN = '2026-07-28', VERSION = 'io.modelcontextprotocol/protocolVersion', CAPS = 'io.modelcontextprotocol/clientCapabilities';
const INSTRUCTIONS = 'Talk & Read reads text aloud and dictates on this Mac. Start with status. Every tool runs the talkread CLI ' +
  'against the app; a closed app starts in the background with no window (status never starts it). history, library, ' +
  'vocabulary and pronunciations give the ids other tools take. history_delete, library_remove, vocabulary_remove, ' +
  'pronunciation_remove and shortcuts_reset remove things for good and need yes: true. A busy error means another caller ' +
  'is reading or dictating; force: true takes over where the tool description says so. Repeating a call with the same JSON-RPC id acts once. ' +
  'models download with a model returns at once; status shows its progress.';
// The CLI's --json reply: the app's ControlResponse.
const OUTPUT = { type: 'object', properties: { ok: { type: 'boolean' }, code: { type: 'string' }, message: { type: 'string' }, data: { type: 'object' } }, required: ['ok'] };
const titled = Object.fromEntries((about.tools ?? []).map(t => [t.name, t]));
const modernTools = tools.map(t => ({ ...t, ...(titled[t.name] && { title: titled[t.name].title, description: titled[t.name].description ?? t.description, annotations: titled[t.name].annotations }), outputSchema: OUTPUT }));
const uncached = { ttlMs: 0, cacheScope: 'private' };
const isObject = v => !!v && typeof v === 'object' && !Array.isArray(v);
const complete = result => ({ resultType: 'complete', ...result, _meta: { 'io.modelcontextprotocol/serverInfo': { name: 'talkread', version } } });

/** Why an argument breaks the tool's inputSchema, or undefined. */
function invalidArgument(tool, args) {
  const properties = tool.inputSchema?.properties ?? {};
  for (const [key, value] of Object.entries(args)) {
    const p = properties[key];
    if (!p) return `unknown argument ${key}`;   // no property is nullable, so an explicit null fails its type check below
    const ok = p.type === 'integer' ? Number.isSafeInteger(value) : p.type === 'number' ? Number.isFinite(value) : typeof value === p.type;
    if (!ok) return `${key} must be ${p.type === 'integer' ? 'an' : 'a'} ${p.type}`;
    if (p.enum && !p.enum.includes(value)) return `${key} must be one of ${p.enum.join(', ')}`;
  }
  for (const key of tool.inputSchema?.required ?? []) if (args[key] === undefined || args[key] === null) return `missing ${key}`;
}

function structured(result) {
  try { const value = JSON.parse(result.content[0].text); if (isObject(value)) return { ...result, structuredContent: value }; } catch {}
  return result;
}

async function modern(id, method, params, meta) {
  const fail = (code, message, data) => reply(id, null, { code, message, ...(data && { data }) });
  if (typeof meta[VERSION] !== 'string') return fail(-32602, `Missing _meta ${VERSION}`);
  if (meta[VERSION] !== MODERN) return fail(-32022, 'Unsupported protocol version', { supported: [MODERN], requested: meta[VERSION] });
  if (!isObject(meta[CAPS])) return fail(-32602, `Missing _meta ${CAPS}`);
  if (method === 'server/discover') return reply(id, complete({ ...uncached, supportedVersions: [MODERN], capabilities: { tools: {} }, instructions: INSTRUCTIONS }));
  if (method === 'tools/list') return reply(id, complete({ ...uncached, tools: modernTools }));
  if (method !== 'tools/call') return fail(-32601, `Method not found: ${method}`);
  const tool = tools.find(item => item.name === params.name), args = 'arguments' in params ? params.arguments : {};   // null is not {}
  if (!tool || !isObject(args)) return fail(-32602, tool ? 'Invalid tool arguments' : `Unknown tool: ${params.name}`);
  const problem = invalidArgument(tool, args);
  if (problem) {
    const error = { ok: false, code: 'usage', message: `Invalid arguments for ${tool.name}: ${problem}. See its inputSchema in tools/list, then call again.` };
    return reply(id, complete({ content: [{ type: 'text', text: JSON.stringify(error) }], structuredContent: error, isError: true }));
  }
  reply(id, complete(structured(await runCLI(argvFor(id, tool, args)))));
}

async function handle(message) {
  let request;
  try { request = JSON.parse(message); } catch {
    return reply(null, null, { code: -32700, message: 'Parse error' });
  }
  if (!request || request.jsonrpc !== '2.0' || typeof request.method !== 'string') {
    if (request?.id !== undefined) reply(request.id, null, { code: -32600, message: 'Invalid Request' });
    return;
  }
  if (request.id === undefined) return;   // notification
  const { id, method, params } = request;
  const meta = isObject(params) && isObject(params._meta) ? params._meta : null;
  if (method === 'server/discover' || (meta && (VERSION in meta || CAPS in meta))) return modern(id, method, isObject(params) ? params : {}, meta ?? {});
  if (method === 'initialize') {
    reply(id, { protocolVersion: params?.protocolVersion === '2025-11-25' ? '2025-11-25' : '2025-06-18', capabilities: { tools: {} }, serverInfo: { name: 'talkread', version } });
  } else if (method === 'ping') {
    reply(id, {});
  } else if (method === 'tools/list') {
    reply(id, { tools });
  } else if (method === 'tools/call') {
    await callTool(id, params);
  } else {
    reply(id, null, { code: -32601, message: `Method not found: ${method}` });
  }
}

createInterface({ input: process.stdin, crlfDelay: Infinity }).on('line', line => { void handle(line); });
