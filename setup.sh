#!/bin/bash
# One-shot setup: installs dependencies, builds, runs the tests.
set -e
cd "$(dirname "$0")"
export GIT_AUTHOR_NAME="maxx" GIT_AUTHOR_EMAIL="maxx@example.com"
export GIT_COMMITTER_NAME="maxx" GIT_COMMITTER_EMAIL="maxx@example.com"
git init -q 2>/dev/null || true
git add -A
git commit -qm "initial import" 2>/dev/null || true
forge install foundry-rs/forge-std OpenZeppelin/openzeppelin-contracts@v5.1.0
forge build
forge test -vv
