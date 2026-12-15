// pins.json for eph-relay: expected runtime code of every contract the mainnet kit deploys.
//
//   node scripts/pins.mjs gen                      write pins.json from forge out/ (after `forge build`)
//   node scripts/pins.mjs check                    compare forge out/ with pins.json (CI: source still builds to the pinned code)
//   node scripts/pins.mjs onchain <deploy.json> <rpc>
//                                                  compare deployed code with pins.json (after the mainnet deploy)
//
// Immutables (addresses and constructor values) live inside runtime code, so the pinned hash is
// keccak256 of the runtime code with every immutable slot zeroed (`maskedCodehash`). `onchain` zeroes
// the same byte ranges in the deployed code, compares, prints the real EXTCODEHASH, and checks the
// immutable values themselves in 40-post-deploy-check.sh. Read-only: eth_getCode only.
import { readFileSync, writeFileSync } from 'node:fs';
import { execFileSync } from 'node:child_process';

const CONTRACTS = {
  params: 'RelayerParams',
  forwarder: 'StealthForwarder',
  registry: 'RelayerRegistry',
  tank: 'GasTank',
  delegate: 'StealthDelegate',
  spotSource: 'V4SpotSource',
  oracle: 'SampledTwapOracle',
};
const OPTIONAL = new Set(['spotSource', 'oracle']); // not deployed with ETH_ONLY=true

const keccak = (hex) => execFileSync('cast', ['keccak', hex], { encoding: 'utf8' }).trim();

function artifact(name) {
  const j = JSON.parse(readFileSync(`out/${name}.sol/${name}.json`, 'utf8'));
  const ranges = Object.values(j.deployedBytecode.immutableReferences ?? {}).flat().map(({ start, length }) => [start, length]).sort((a, b) => a[0] - b[0]);
  return { code: j.deployedBytecode.object.replace(/^0x/, ''), ranges, compiler: j.metadata?.compiler?.version };
}

function mask(hex, ranges) {
  let out = hex.toLowerCase();
  for (const [start, length] of ranges) out = out.slice(0, start * 2) + '00'.repeat(length) + out.slice((start + length) * 2);
  return out;
}

function pinOf(name) {
  const { code, ranges, compiler } = artifact(name);
  return { bytes: code.length / 2, immutableRanges: ranges, maskedCodehash: keccak(`0x${mask(code, ranges)}`), compiler };
}

async function rpc(url, method, params) {
  const res = await fetch(url, { method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify({ jsonrpc: '2.0', id: 1, method, params }) });
  const j = await res.json();
  if (j.error) throw new Error(`${method}: ${j.error.message}`);
  return j.result;
}

const [mode, ...args] = process.argv.slice(2);
const fail = [];

if (mode === 'gen') {
  const foundry = readFileSync('foundry.toml', 'utf8');
  const pins = {
    comment: 'Expected runtime code of the eph-relay contracts. maskedCodehash = keccak256(runtime code with immutable slots zeroed). Checked by scripts/pins-check.sh.',
    sourceCommit: execFileSync('git', ['rev-parse', 'HEAD'], { encoding: 'utf8' }).trim(),
    build: { evmVersion: /evm_version\s*=\s*"([^"]+)"/.exec(foundry)?.[1], viaIR: /via_ir\s*=\s*true/.test(foundry), optimizerRuns: Number(/optimizer_runs\s*=\s*(\d+)/.exec(foundry)?.[1]) },
    contracts: Object.fromEntries(Object.entries(CONTRACTS).map(([key, name]) => [key, { name, ...pinOf(name) }])),
  };
  writeFileSync('pins.json', `${JSON.stringify(pins, null, 2)}\n`);
  console.log('wrote pins.json');
} else if (mode === 'check') {
  const pins = JSON.parse(readFileSync('pins.json', 'utf8'));
  for (const [key, pin] of Object.entries(pins.contracts)) {
    const got = pinOf(pin.name);
    const same = got.maskedCodehash === pin.maskedCodehash && got.bytes === pin.bytes;
    console.log(`${same ? 'ok  ' : 'FAIL'} ${key} ${pin.name} ${got.maskedCodehash}`);
    if (!same) fail.push(`${key}: build ${got.maskedCodehash} (${got.bytes} B) != pinned ${pin.maskedCodehash} (${pin.bytes} B)`);
  }
} else if (mode === 'onchain') {
  const [file, url] = args;
  if (!file || !url) throw new Error('usage: onchain <deployments/mainnet.json> <rpc-url>');
  const pins = JSON.parse(readFileSync('pins.json', 'utf8'));
  const dep = JSON.parse(readFileSync(file, 'utf8'));
  for (const [key, pin] of Object.entries(pins.contracts)) {
    const addr = dep[key];
    if (!addr || /^0x0{40}$/i.test(addr)) {
      if (OPTIONAL.has(key)) { console.log(`skip ${key} (not deployed)`); continue; }
      fail.push(`${key}: no address in ${file}`); continue;
    }
    const code = (await rpc(url, 'eth_getCode', [addr, 'latest'])).replace(/^0x/, '');
    if (!code) { fail.push(`${key}: no code at ${addr}`); continue; }
    const masked = keccak(`0x${mask(code, pin.immutableRanges)}`);
    const same = masked === pin.maskedCodehash && code.length / 2 === pin.bytes;
    console.log(`${same ? 'ok  ' : 'FAIL'} ${key} ${addr} extcodehash ${keccak(`0x${code}`)}`);
    if (!same) fail.push(`${key} at ${addr}: masked ${masked} (${code.length / 2} B) != pinned ${pin.maskedCodehash} (${pin.bytes} B)`);
  }
} else {
  console.error('usage: node scripts/pins.mjs gen | check | onchain <deploy.json> <rpc>');
  process.exit(2);
}

if (fail.length) {
  console.error(`pins: FAIL\n- ${fail.join('\n- ')}`);
  process.exit(1);
}
if (mode !== 'gen') console.log('pins: OK');
