// Proposal branches only: classify pins.json mismatches by runtime code without the CBOR metadata.
//
// Why: solc appends CBOR metadata to the runtime code of every contract. The metadata holds a hash of
// all sources of the compilation unit, so a contract that imports a changed file gets new metadata
// even when its own code is the same. RelayerRegistry imports StealthForwarder, and GasTank imports
// the Sponsor struct from StealthForwarder.sol, so a change to StealthForwarder.sol changes their
// metadata and their pinned hash, although their runtime code without metadata is unchanged.
//
// What this does: rebuilds the base branch commit (the pull request base, or the merge base with
// origin/mainnet-kit) in a temporary git worktree. That base is what the strict check accepts on
// mainnet-kit. pins.json sourceCommit is not used, because src/RelayerParams.sol changed after it.
// then for every contract compares the runtime code without metadata (immutables zeroed) of this
// build with that pinned build.
//   - same code, different metadata: reported as "metadata only", not a failure
//   - different code: FAIL
// Exit status is non-zero only if some contract's code differs. pins.json is never written.
//
// scripts/pins-check.sh runs this only when the branch is proposal/* or the pull request head branch
// is proposal/*. On every other branch the strict check in scripts/pins.mjs stays as it is.
import { readFileSync, mkdtempSync, rmSync } from 'node:fs';
import { execFileSync } from 'node:child_process';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

const keccak = (hex) => execFileSync('cast', ['keccak', hex], { encoding: 'utf8' }).trim();

function mask(hex, ranges) {
  let out = hex.toLowerCase();
  for (const [start, length] of ranges) out = out.slice(0, start * 2) + '00'.repeat(length) + out.slice((start + length) * 2);
  return out;
}

function stripMetadata(hex) {
  const n = parseInt(hex.slice(-4), 16);
  return hex.slice(0, hex.length - (n + 2) * 2);
}

function codeOf(dir, name) {
  const j = JSON.parse(readFileSync(join(dir, 'out/' + name + '.sol/' + name + '.json'), 'utf8'));
  const ranges = Object.values(j.deployedBytecode.immutableReferences ?? {}).flat().map(({ start, length }) => [start, length]);
  const full = j.deployedBytecode.object.replace(/^0x/, '');
  return { full: keccak('0x' + mask(full, ranges)), code: stripMetadata(mask(full, ranges)) };
}

const root = process.cwd();
const pins = JSON.parse(readFileSync('pins.json', 'utf8'));
execFileSync('forge', ['build'], { stdio: 'ignore' });

const tmp = mkdtempSync(join(tmpdir(), 'pins-proposal-'));
const wt = join(tmp, 'pinned');
let failed = false;
try {
  let ref = process.env.PINS_BASE_SHA;
  if (!ref) {
    try { execFileSync('git', ['fetch', '--no-tags', '--quiet', 'origin', 'mainnet-kit'], { stdio: 'ignore' }); } catch {}
    ref = execFileSync('git', ['merge-base', 'HEAD', 'origin/mainnet-kit'], { encoding: 'utf8' }).trim();
  }
  const basePins = execFileSync('git', ['show', ref + ':pins.json'], { encoding: 'utf8' });
  if (basePins !== readFileSync('pins.json', 'utf8')) {
    throw new Error('FAIL pins.json differs from the base branch; proposal branches must not edit pins.json');
  }
  try { execFileSync('git', ['cat-file', '-e', ref + '^{commit}'], { stdio: 'ignore' }); }
  catch { execFileSync('git', ['fetch', '--no-tags', '--quiet', 'origin', ref], { stdio: 'ignore' }); }
  execFileSync('git', ['worktree', 'add', '--detach', wt, ref], { stdio: 'ignore' });
  execFileSync('git', ['-C', wt, 'submodule', 'update', '--init'], { stdio: 'ignore' });
  execFileSync('forge', ['build'], { cwd: wt, stdio: 'ignore' });
  console.log('proposal branch: comparing runtime code without CBOR metadata against the base commit ' + ref);
  for (const [key, pin] of Object.entries(pins.contracts)) {
    const now = codeOf(root, pin.name);
    const base = codeOf(wt, pin.name);
    if (now.code === base.code) {
      const note = now.full === base.full ? 'same runtime code as the base build' : 'metadata only, runtime code without metadata is unchanged';
      console.log('ok   ' + key + ' ' + pin.name + ': ' + note);
    } else {
      console.log('FAIL ' + key + ' ' + pin.name + ': runtime code without metadata differs from the base commit');
      failed = true;
    }
  }
} finally {
  try { execFileSync('git', ['worktree', 'remove', '--force', wt], { stdio: 'ignore' }); } catch {}
  rmSync(tmp, { recursive: true, force: true });
}

if (failed) {
  console.error('pins (proposal): FAIL');
  process.exit(1);
}
console.log('pins (proposal): OK');
