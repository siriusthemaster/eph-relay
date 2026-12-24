// Unit tests for scripts/pins.mjs onchain checks. eth_getCode is mocked, so no RPC and no cast run.
//   node --test scripts/pins.test.mjs
//
// Author: Sirius (@siriusthemaster)
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { checkOnchain, isDelegatedEoaCode, mask } from './pins.mjs';

// Stand-in hash: the tests only need a deterministic function of the hex, not real keccak256.
const hash = (hex) => `0x${createHash('sha256').update(hex.replace(/^0x/, '').toLowerCase()).digest('hex')}`;

const CODE = `6080604052${'aa'.repeat(20)}5b00`; // 27 bytes; bytes 5..24 are an immutable address slot
const RANGES = [[5, 20]];
const PIN = { name: 'StealthForwarder', bytes: CODE.length / 2, immutableRanges: RANGES, maskedCodehash: hash(`0x${mask(CODE, RANGES)}`) };
const pins = { contracts: { forwarder: PIN } };
const ADDR = '0x1111111111111111111111111111111111111111';
const DELEGATE = '2222222222222222222222222222222222222222';
const run = (code) => checkOnchain({ pins, dep: { forwarder: ADDR }, file: 'dep.json', getCode: async () => code, keccak: hash, log: () => {} });

test('isDelegatedEoaCode matches the 0xef0100 designator only', () => {
  assert.equal(isDelegatedEoaCode(`0xef0100${DELEGATE}`), true);
  assert.equal(isDelegatedEoaCode(`0xEF0100${DELEGATE.toUpperCase()}`), true);
  assert.equal(isDelegatedEoaCode(`0x${CODE}`), false);
  assert.equal(isDelegatedEoaCode('0x'), false);
});

test('onchain: mocked 0xef0100 code is reported as a delegated EOA and fails', async () => {
  const fail = await run(`0xef0100${DELEGATE}`);
  assert.equal(fail.length, 1);
  assert.match(fail[0], /^forwarder at 0x1{40}: delegated EOA \(EIP-7702 designator 0xef0100, delegate 0x2{40}\)/);
  assert.doesNotMatch(fail[0], /masked/);
});

test('onchain: 0xef0100 code fails even when its length equals the pinned length', async () => {
  // a pin of 23 bytes, so only the explicit 7702 branch can reject it
  const p = { contracts: { forwarder: { ...PIN, bytes: 23, immutableRanges: [], maskedCodehash: hash(`0xef0100${DELEGATE}`) } } };
  const fail = await checkOnchain({ pins: p, dep: { forwarder: ADDR }, file: 'dep.json', getCode: async () => `0xef0100${DELEGATE}`, keccak: hash, log: () => {} });
  assert.equal(fail.length, 1);
  assert.match(fail[0], /delegated EOA/);
});

test('onchain: real contract code still passes on masked codehash and byte length', async () => {
  const deployed = `6080604052${'bb'.repeat(20)}5b00`; // different immutable value, same masked code
  assert.deepEqual(await run(`0x${deployed}`), []);
});

test('onchain: real contract with changed code or length still fails the masked check', async () => {
  const changed = await run(`0x6080604053${'bb'.repeat(20)}5b00`);
  assert.equal(changed.length, 1);
  assert.match(changed[0], /masked .* \(27 B\) != pinned/);
  const longer = await run(`0x${CODE}00`);
  assert.equal(longer.length, 1);
  assert.match(longer[0], /\(28 B\) != pinned .* \(27 B\)/);
});

test('onchain: empty code still fails as no code', async () => {
  assert.deepEqual(await run('0x'), [`forwarder: no code at ${ADDR}`]);
});
