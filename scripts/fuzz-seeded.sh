#!/usr/bin/env bash
# Runs forge test with the fuzz and invariant seed taken from a commit SHA, so a CI run on a given commit
# replays the exact same campaign locally. Each new commit fuzzes a new seed; reruns of one commit do not drift.
#
#   scripts/fuzz-seeded.sh [forge test args...]            seed from FUZZ_SHA, else GITHUB_SHA, else git HEAD
#   FUZZ_SHA=<40 hex sha> scripts/fuzz-seeded.sh -vv        reproduce a CI run of that commit
#
# Author: Sirius (@siriusthemaster)
set -euo pipefail

sha="${FUZZ_SHA:-${GITHUB_SHA:-}}"
if [ -z "$sha" ]; then
  sha="$(git rev-parse HEAD)"
fi
if ! printf '%s' "$sha" | grep -Eq '^[0-9a-fA-F]{40}$'; then
  echo "fuzz-seeded: not a 40 hex commit sha: $sha" >&2
  exit 2
fi

seed="0x${sha}"
echo "fuzz-seeded: commit ${sha}"
echo "fuzz-seeded: forge test --fuzz-seed ${seed} $*"
echo "fuzz-seeded: reproduce with FUZZ_SHA=${sha} scripts/fuzz-seeded.sh $*"
exec forge test --fuzz-seed "${seed}" "$@"
