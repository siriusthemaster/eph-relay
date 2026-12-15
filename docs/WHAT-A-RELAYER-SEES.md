**What a relayer sees**

This page says exactly what an eph-relay relayer sees, keeps and logs when it relays a withdrawal. It is written from the server code in this repository (client/src/server.ts, client/src/schema.ts, client/src/relayer.ts, client/scripts/serve.ts) at the commit this page was added in, and a test checks the logging claims (client/test/privacy-logs.test.ts). It describes what the code does, it is not a promise about how any particular operator runs it.

**Short version**

- The relayer sees the full withdrawal request: stealth address, token, amount, recipient, signatures. It has to, to submit it.
- It sees the network address the request came from. It does not log it.
- It writes no request log, no database and no file. State lives in process memory and is gone on restart.
- Its console output contains error codes and transaction hashes, never request fields, never IP addresses.
- Everything it submits is public on chain anyway. The relayer adds no extra data to that.

**1. What arrives in a request**

`POST /relay` takes one JSON body. The schema is strict, unknown fields are rejected, and the body is capped (16 KiB by default).

- `withdrawal`: stealth, token, amount, recipient, maxFee, nonce, notBefore, deadline, exclusiveRelayer, exclusiveUntil
- `stealthSig`: the stealth key's signature over the withdrawal (65 bytes)
- `pull`: how the token is pulled (mode, permit or Permit2 signature fields)
- optional `authorization` (an EIP-7702 authorization, DELEGATE mode only), `sponsor` (gas credit voucher) and `sink` (a contract hook for the recipient)

So the relayer learns which stealth address pays which recipient, how much of which token, and the fee cap. That link is also visible on chain once the transaction is mined. A relayer is not a privacy layer for the amount or the recipient, it is a way to withdraw with zero ETH on the stealth address without a funding transaction.

**2. The network address**

- Without `TRUST_PROXY`, the address is the TCP peer address of the connection.
- With `TRUST_PROXY=1`, the first entry of `X-Forwarded-For` is used instead. Only set this behind your own proxy or tunnel.
- The address is used for one thing: the per IP rate limit. It is kept as a key in an in memory map with a list of request timestamps, only the last window (60 seconds by default) counts, and the map is cleaned when it grows past 10,000 keys. It is never written to disk and never logged.
- Anything in front of the process (a tunnel, a reverse proxy, a CDN, the host firewall) has its own logs under its operator's settings. That is outside this repository. To hide the address from the relayer, send the request through Tor or an OHTTP relay.

**3. What the server remembers**

All in memory, none persisted:

- Rate limit map: IP to recent request timestamps (see above).
- Duplicate guard: the withdrawal digest and the key `chainId:stealth:nonce`, with the time they were accepted. A repeat within 10 minutes gets 409. Old entries are dropped when the map passes 5,000 entries, so a restart or a busy day clears them.
- In flight lock: the `chainId:stealth:nonce` key while a request is being processed, removed when it finishes.
- Counters: accepted, submitted, failed, rejected, rateLimited, dryRun, reverted, feeShort, unconfirmed. Plain numbers, exposed on `GET /status` together with the relayer address and balance and the public config.

`GET /health` and `GET /status` are read only and contain no request data.

**4. What it writes to the console**

The only calls to `console` in the server are these:

- start and stop lines: chain id, relayer address, listen address, dry run or live
- `[relay-server] unconfirmed <txHash> <short error>`
- `[relay-server] rebuttal not sent <txHash> <short error>`
- `[relay-server] <error code> <txHash>` after a reverted or not executed relay
- `[relay-server] fee_not_received <txHash> <received> < <quoted fee>`
- `[relay-server] <message>` for an unexpected internal error

Error text is cut to the first line and 300 characters. Request bodies, IP addresses, headers, signatures, the stealth address and the recipient are not logged. `RELAYER_PRIVATE_KEY` is read from the environment once and deleted from `process.env`. The `keepLogs` option of the relayer is typed as `false`, so a relayer built from this code cannot be configured to keep request logs.

**5. Who else sees the request**

- The RPC provider the relayer uses. To check a request the relayer calls `getCode` on the stealth address, `estimateGas`, and `eth_call` with the exact transaction. These calls carry the same withdrawal fields. A relayer that runs its own node keeps this to itself.
- Everyone, after submission. The transaction goes to the public mempool and into a block. The stealth address, token, amount, recipient and the relayer address are in the calldata and events.
- The relayer returns a signed Receipt to the caller. It contains the relayer address, the withdrawal digest and a relayBy time, nothing else.

**6. What a relayer does not see**

- The stealth private key. The wallet signs the withdrawal locally, and the relayer only receives the signature.
- The user's main wallet or any other stealth address. A request names one stealth address and one recipient.
- ERC-5564 scanning. The wallet scans announcements locally, the relayer is never asked which payments belong to it.
- Anything about the wallet app or the user, except what the transport reveals (the network address, the headers the client sends).

**7. Check it yourself**

```
cd client && npm install
npm test
```

`test/privacy-logs.test.ts` sends requests with unique marker values through the real HTTP server (dry run, live success, revert, unconfirmed, internal error, behind `TRUST_PROXY`), captures everything written to stdout and stderr, and fails if a stealth address, recipient, amount, signature or IP address appears in it.

**8. Limits of this page**

- It covers the relay server in `client/`. Other relayers can run different software. Registered relayers are bonded on chain, but what they log is not enforced on chain.
- It does not cover the contracts. For those see SPEC.md and the Deployments section of the README.
- Independent review of this project is being scoped, not done yet.
