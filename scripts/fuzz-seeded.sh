#!/usr/bin/env bash
# Runs forge test with the fuzz and invariant seed taken from a commit SHA. Each new commit fuzzes a new seed and
# reruns of one commit reuse the same seed.
#
#   scripts/fuzz-seeded.sh [forge test args...]            seed from FUZZ_SHA, else GITHUB_SHA, else git HEAD
#   FUZZ_SHA=<40 hex sha> scripts/fuzz-seeded.sh -vv        reuse the seed of a CI run
#
# Scope: this wrapper fixes only the seed. An exact replay of a CI campaign also needs the same source tree and the
# same forge build. On pull_request events CI tests the merge of the PR head into the base branch while the seed is
# the PR head SHA, so check out that merge (or rebase the head on the same base) before replaying. The forge version
# is printed below so the toolchain can be matched.
#
# Forwarded arguments are never echoed, so a --fork-url carrying an API key does not end up in logs.
#
# Author: Sirius (@siriusthemaster)
set -euo pipefail

sha="${FUZZ_SHA:-${GITHUB_SHA:-}}"
if [ -z "$sha" ]; then
  sha="$(git rev-parse HEAD)"
fi
# Anchored match on the whole value: rejects embedded newlines, prefixes and suffixes.
if ! [[ "$sha" =~ ^[0-9a-fA-F]{40}$ ]]; then
  echo "fuzz-seeded: FUZZ_SHA/GITHUB_SHA is not a single 40 hex commit sha" >&2
  exit 2
fi

seed="0x${sha}"
echo "fuzz-seeded: commit ${sha}"
echo "fuzz-seeded: fuzz seed ${seed}"
echo "fuzz-seeded: $(forge --version 2>/dev/null | head -n 1 || echo 'forge version unknown')"
echo "fuzz-seeded: reuse this seed with FUZZ_SHA=${sha} scripts/fuzz-seeded.sh [same forge test args]"
exec forge test --fuzz-seed "${seed}" "$@"
