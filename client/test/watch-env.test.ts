import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { watcherMaxGas } from "../scripts/watch-env.js";
import { DEFAULT_WATCHER_CONFIG } from "../src/watcher.js";

test("WATCH_MAX_GAS unset: watcher default, no note", () => {
  assert.deepEqual(watcherMaxGas({}), { maxGas: 2_000_000n, note: undefined });
  assert.equal(DEFAULT_WATCHER_CONFIG.maxGas, 2_000_000n);
});

test("server MAX_GAS alone does not lower the watcher cap, and says so", () => {
  const r = watcherMaxGas({ MAX_GAS: "1500000" });
  assert.equal(r.maxGas, 2_000_000n);
  assert.match(r.note ?? "", /MAX_GAS=1500000 is the relay server cap and is ignored/);
  assert.match(r.note ?? "", /WATCH_MAX_GAS/);
});

test("WATCH_MAX_GAS wins over MAX_GAS, no note", () => {
  assert.deepEqual(watcherMaxGas({ MAX_GAS: "1500000", WATCH_MAX_GAS: "2500000" }), { maxGas: 2_500_000n });
  assert.deepEqual(watcherMaxGas({ WATCH_MAX_GAS: " 1200000 " }), { maxGas: 1_200_000n });
});

test("empty WATCH_MAX_GAS falls back to the default", () => {
  assert.equal(watcherMaxGas({ WATCH_MAX_GAS: "" }).maxGas, 2_000_000n);
  assert.equal(watcherMaxGas({ WATCH_MAX_GAS: "", MAX_GAS: "" }).note, undefined);
});

test("bad WATCH_MAX_GAS is rejected", () => {
  for (const v of ["0", "-1", "1e6", "0x10", "abc", "2000000.5"]) {
    assert.throws(() => watcherMaxGas({ WATCH_MAX_GAS: v }), /WATCH_MAX_GAS/, v);
  }
});

test("client/.env.example as shipped: server MAX_GAS 1500000, watcher cap 2000000", () => {
  const path = fileURLToPath(new URL("../.env.example", import.meta.url));
  const env: Record<string, string> = {};
  for (const line of readFileSync(path, "utf8").split("\n")) {
    const m = /^([A-Z_][A-Z0-9_]*)=(\S*)/.exec(line);
    if (m) env[m[1]] = m[2];
  }
  assert.equal(env.MAX_GAS, "1500000");
  assert.equal(watcherMaxGas(env).maxGas, 2_000_000n);
});
