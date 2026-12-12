#!/usr/bin/env bash
set -euo pipefail

# Prefer Homebrew Node (>=26) when the default nvm Node is older than Promptfoo requires.
if [ -x /opt/homebrew/bin/node ]; then
  PATH="/opt/homebrew/bin:$PATH"
  export PATH
fi

cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.."
exec node evals/rewrite/lib/run.mjs "$@"
