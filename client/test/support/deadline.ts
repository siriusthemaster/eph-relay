/**
 * Bounded waits for event-driven tests (C-186). Awaiting an event instead of polling removes timing guesses, but a
 * regression that never fires the event would then hang the run: `npm test` has no global timeout. `within` turns
 * that into a prompt, named failure, and clears its own timer on success so it never keeps the process alive.
 */
export async function within<T>(p: Promise<T>, ms: number, what: string): Promise<T> {
  let t: ReturnType<typeof setTimeout> | undefined;
  try {
    return await Promise.race([
      p,
      new Promise<never>((_, reject) => {
        t = setTimeout(() => reject(new Error(`timed out after ${ms} ms waiting for ${what}`)), ms);
      }),
    ]);
  } finally {
    clearTimeout(t);
  }
}

/** Per-test deadline for node:test, so a hung test fails instead of blocking the suite. */
export const DEADLINE = { timeout: 15_000 };
