/**
 * Event-driven anvil launcher for the integration tests (C-186).
 *
 * The tests used to pick a random port and poll eth_chainId every 100 ms until anvil answered. That could collide with a
 * port already in use (two suites run in parallel) and failed on a slow machine once the 10 s poll budget ran out.
 * Here anvil binds port 0 (the OS picks a free port) and the launcher resolves on anvil's own "Listening on" line, so
 * readiness is an event, not a guess. Startup errors and an early exit reject at once. A child that stays alive but
 * never prints a usable "Listening on" line is killed after `readyMs` and the launcher rejects, so a failed start
 * never leaves an anvil process behind (the callers' try/finally only covers a started anvil).
 *
 * Termination is bounded: stop() sends SIGTERM, waits up to `killMs`, then sends SIGKILL, and resolves only once the
 * child has exited. A failed start rejects only after that, so a child that ignores SIGTERM cannot outlive the test.
 */
import { spawn, type ChildProcess } from "node:child_process";
import { createInterface } from "node:readline";

export type Anvil = { rpc: string; port: number; proc: ChildProcess; stop: () => Promise<void> };

export function startAnvil(bin: string, args: string[] = ["--hardfork", "prague"], readyMs = 30_000, killMs = 2_000): Promise<Anvil> {
  const proc = spawn(bin, ["--port", "0", ...args], { stdio: ["ignore", "pipe", "pipe"] });
  const exited = new Promise<void>((r) => {
    proc.once("exit", () => r());
    proc.once("error", () => { if (proc.pid === undefined) r(); }); // never spawned: there is no process to wait for
  });
  const running = () => proc.pid !== undefined && proc.exitCode === null && proc.signalCode === null;
  const stop = async () => {
    if (running()) {
      proc.kill("SIGTERM");
      let t: ReturnType<typeof setTimeout> | undefined;
      const graceful = await Promise.race([
        exited.then(() => true),
        new Promise<boolean>((r) => (t = setTimeout(() => r(false), killMs))),
      ]);
      clearTimeout(t);
      if (!graceful && running()) proc.kill("SIGKILL"); // ignored SIGTERM: escalate, SIGKILL cannot be caught
    }
    await exited;
  };
  return new Promise<Anvil>((resolve, reject) => {
    let stderr = "";
    proc.stderr!.on("data", (b) => void (stderr += String(b)));
    const lines = createInterface({ input: proc.stdout! });
    let settled = false;
    const fail = (why: string) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      lines.close();
      const err = new Error(`anvil did not start: ${why}${stderr ? `\n${stderr.trim()}` : ""}`);
      void stop().then(() => reject(err)); // reject only once the child is gone
    };
    const timer = setTimeout(() => fail(`no "Listening on" line within ${readyMs} ms`), readyMs);
    proc.once("error", (e) => fail(e.message));
    const early = (code: number | null, sig: NodeJS.Signals | null) => fail(`exited early (code ${code}, signal ${sig})`);
    proc.once("exit", early);
    lines.on("line", (line) => {
      // IPv4 ("127.0.0.1:8545") or bracketed IPv6 ("[::1]:8545").
      const m = /Listening on (\[[0-9a-fA-F:]+\]|[\d.]+):(\d+)/.exec(line);
      if (!m || settled) return;
      settled = true;
      clearTimeout(timer);
      proc.off("exit", early);
      lines.close();
      // Keep draining stdout so anvil never blocks on a full pipe while it logs transactions.
      proc.stdout!.resume();
      const port = Number(m[2]);
      resolve({ rpc: `http://${m[1]}:${port}`, port, proc, stop });
    });
  });
}
