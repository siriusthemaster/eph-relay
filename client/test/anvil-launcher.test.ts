/** startAnvil (test/support/anvil.ts) failure paths, with stand-in executables: no anvil needed (C-186). */
import { test } from "node:test";
import assert from "node:assert/strict";
import { chmodSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { startAnvil } from "./support/anvil.js";
import { DEADLINE } from "./support/deadline.js";

const alive = (pid: number) => { try { process.kill(pid, 0); return true; } catch { return false; } };

function script(body: string): { bin: string; done: () => void } {
  const dir = mkdtempSync(join(tmpdir(), "anvil-launcher-"));
  const bin = join(dir, "fake-anvil");
  writeFileSync(bin, `#!/bin/sh\n${body}\n`);
  chmodSync(bin, 0o755);
  return { bin, done: () => rmSync(dir, { recursive: true, force: true }) };
}

test("startAnvil: a live child that never prints readiness is killed after readyMs and rejects", DEADLINE, async () => {
  const s = script('echo $$ > "$(dirname "$0")/pid"; exec sleep 30');
  try {
    const t0 = Date.now();
    await assert.rejects(startAnvil(s.bin, [], 300), /no "Listening on" line within 300 ms/);
    assert.ok(Date.now() - t0 < 5_000);
    const pid = Number(readFileSync(join(dirname(s.bin), "pid"), "utf8"));
    for (let i = 0; i < 50 && alive(pid); i++) await new Promise((r) => setTimeout(r, 20));
    assert.equal(alive(pid), false, "the stalled child was killed");
  } finally { s.done(); }
});

test("startAnvil: an early exit rejects at once", DEADLINE, async () => {
  const s = script("echo boom >&2; exit 3");
  try {
    await assert.rejects(startAnvil(s.bin, [], 10_000), /exited early \(code 3.*\n.*boom/s);
  } finally { s.done(); }
});

test("startAnvil: parses an IPv6 \"Listening on\" line and stop() ends the child", DEADLINE, async () => {
  const s = script("echo 'Listening on [::1]:48545'; exec sleep 30");
  try {
    const a = await startAnvil(s.bin, [], 10_000);
    assert.equal(a.rpc, "http://[::1]:48545");
    assert.equal(a.port, 48545);
    await a.stop();
    assert.notEqual(a.proc.exitCode === null && a.proc.signalCode === null, true);
  } finally { s.done(); }
});

test("startAnvil: a stalled child that ignores SIGTERM is SIGKILLed after killMs, and the launcher rejects only once it is gone", DEADLINE, async () => {
  // SIG_IGN survives exec, so the sleep itself ignores SIGTERM.
  const s = script(`trap '' TERM; echo $$ > "$(dirname "$0")/pid"; exec sleep 30`);
  try {
    const t0 = Date.now();
    await assert.rejects(startAnvil(s.bin, [], 300, 300), /no "Listening on" line within 300 ms/);
    assert.ok(Date.now() - t0 < 5_000);
    const pid = Number(readFileSync(join(dirname(s.bin), "pid"), "utf8"));
    assert.equal(alive(pid), false, "the TERM-ignoring child was killed before the launcher rejected");
  } finally { s.done(); }
});

test("startAnvil: stop() on a started child that ignores SIGTERM escalates to SIGKILL", DEADLINE, async () => {
  const s = script("trap '' TERM; echo 'Listening on 127.0.0.1:48546'; exec sleep 30");
  try {
    const a = await startAnvil(s.bin, [], 10_000, 300);
    const t0 = Date.now();
    await a.stop();
    assert.ok(Date.now() - t0 < 5_000);
    assert.equal(a.proc.signalCode, "SIGKILL");
  } finally { s.done(); }
});

test("startAnvil: a missing binary rejects without hanging", DEADLINE, async () => {
  await assert.rejects(startAnvil("/nonexistent/anvil-c186", [], 10_000), /anvil did not start: .*ENOENT/);
});
