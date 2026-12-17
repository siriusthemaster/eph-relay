import { test } from "node:test";
import assert from "node:assert/strict";
import { randomNotBefore } from "../src/wallet.js";

// randomNotBefore(nowSec, minSec, maxSec) = nowSec + minSec + floor(r * max(0, maxSec - minSec)), with r in [0, 1).
// So the delay is at least minSec and strictly below maxSec when the range is not empty.

test("randomNotBefore with minSec equal to maxSec is always now plus that delay", () => {
  for (let i = 0; i < 200; i++) assert.equal(randomNotBefore(1000n, 60, 60), 1060n);
});

test("randomNotBefore with both bounds 0 returns now", () => {
  for (let i = 0; i < 200; i++) assert.equal(randomNotBefore(1000n, 0, 0), 1000n);
});

test("randomNotBefore with minSec above maxSec uses minSec and ignores maxSec (recorded behaviour)", () => {
  // The span is clamped to 0, so an inverted range does not throw and does not go below now.
  for (let i = 0; i < 200; i++) {
    const t = randomNotBefore(1000n, 3600, 60);
    assert.equal(t, 4600n);
    assert.ok(t >= 1000n);
  }
});

test("randomNotBefore never returns less than minSec after now", () => {
  for (let i = 0; i < 1000; i++) assert.ok(randomNotBefore(1000n, 60, 3600) >= 1060n);
});

test("randomNotBefore upper bound is exclusive: a range one second wide always returns minSec", () => {
  for (let i = 0; i < 200; i++) assert.equal(randomNotBefore(1000n, 60, 61), 1060n);
});

test("randomNotBefore reaches both ends of a small range", () => {
  const seen = new Set<bigint>();
  for (let i = 0; i < 2000; i++) seen.add(randomNotBefore(0n, 10, 14));
  assert.deepEqual([...seen].sort(), [10n, 11n, 12n, 13n]);
});

test("randomNotBefore returns a bigint offset from now for a large now", () => {
  const now = 2n ** 40n;
  const t = randomNotBefore(now, 5, 5);
  assert.equal(t, now + 5n);
  assert.equal(typeof t, "bigint");
});
