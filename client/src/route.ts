/**
 * Strict request routing for the relay HTTP server.
 *
 * The server never builds a path from user input, so there is no id or path parameter to interpolate. The
 * only safe shape is an exact match: the raw request target must be one of the routes below, byte for byte.
 * Anything that merely normalises to a route (`/x/../relay`, `/%2e%2e/relay`, `//relay`, `/relay/`) is not
 * served, so a path check in front of this server (reverse proxy, WAF, tunnel) and this server always agree on
 * what a path means.
 *
 * Verdicts: 400 for a malformed or evasive target (dot segments, any percent encoding, so `%2e`, `%2E` and
 * double encodings like `%252e`, backslashes, control or non ASCII bytes, empty segments, absolute form), 404
 * for a well formed path that is not a route. The query string is never routed on.
 */

export const ROUTES: ReadonlySet<string> = new Set(["/health", "/status", "/relay"]);

export type RouteVerdict = { ok: true; path: string } | { ok: false; status: 400 | 404; error: string };

const MAX_TARGET = 2048;

export function matchRoute(target: unknown): RouteVerdict {
  const bad = (error: string): RouteVerdict => ({ ok: false, status: 400, error });
  if (typeof target !== "string" || target.length === 0 || target.length > MAX_TARGET) return bad("bad request target");
  // origin form only: "/path". Rejects "*", "http://host/path", "host:port" and "//host/path".
  if (target[0] !== "/" || target[1] === "/") return bad("bad request target");
  const q = target.indexOf("?");
  const path = q < 0 ? target : target.slice(0, q);
  // control chars, space, backslash, fragment and every non ASCII byte
  if (/[\x00-\x20\x7f-\uffff\\#]/.test(path)) return bad("bad path");
  // No route contains a percent sign, so any percent encoding (%2e, %2E, %2f, %5c, %252e ...) is refused instead of decoded.
  if (path.includes("%")) return bad("encoded characters are not allowed in the path");
  const segments = path.split("/").slice(1);
  if (segments.some((s) => s === "." || s === "..")) return bad("dot segments are not allowed");
  if (segments.some((s, i) => s === "" && i < segments.length - 1)) return bad("empty path segment");
  if (!ROUTES.has(path)) return { ok: false, status: 404, error: "not found" };
  return { ok: true, path };
}
