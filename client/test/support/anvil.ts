/**
 * Event-driven anvil launcher for the integration tests (C-186).
 *
 * The tests used to pick a random port and poll eth_chainId every 100 ms until anvil answered. That could collide with a
 * port already in use (two suites run in parallel) and failed on a slow machine once the 10 s poll budget ran out.
 * Here anvil binds port 0 (the OS picks a free port) and the launcher resolves on anvil's own "Listening on" line, so
 * readiness is an event, not a guess. Startup errors and an early exit reject at once instead of timing out.
 */
import { spawn, type ChildProcess } from "node:child_process";
import { createInterface } from "node:readline";

export type Anvil = { rpc: string; port: number; proc: ChildProcess; stop: () => Promise<void> };

export function startAnvil(bin: string, args: string[] = ["--hardfork", "prague"]): Promise<Anvil> {
  const proc = spawn(bin, ["--port", "0", ...args], { stdio: ["ignore", "pipe", "pipe"] });
  const exited = new Promise<void>((r) => proc.once("exit", () => r()));
  const stop = async () => {
    if (proc.exitCode === null && proc.signalCode === null) proc.kill();
    await exited;
  };
  return new Promise<Anvil>((resolve, reject) => {
    let stderr = "";
    proc.stderr!.on("data", (b) => void (stderr += String(b)));
    const lines = createInterface({ input: proc.stdout! });
    const fail = (why: string) => {
      lines.close();
      void stop();
      reject(new Error(`anvil did not start: ${why}${stderr ? `\n${stderr.trim()}` : ""}`));
    };
    proc.once("error", (e) => fail(e.message));
    const early = (code: number | null, sig: NodeJS.Signals | null) => fail(`exited early (code ${code}, signal ${sig})`);
    proc.once("exit", early);
    lines.on("line", (line) => {
      const m = /Listening on ([\d.]+):(\d+)/.exec(line);
      if (!m) return;
      proc.off("exit", early);
      lines.close();
      // Keep draining stdout so anvil never blocks on a full pipe while it logs transactions.
      proc.stdout!.resume();
      const port = Number(m[2]);
      resolve({ rpc: `http://${m[1]}:${port}`, port, proc, stop });
    });
  });
}
