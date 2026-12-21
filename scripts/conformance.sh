#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
contract=${DUCKPANEL_CONTRACT:-$(./scripts/contract.sh)}

mix compile --warnings-as-errors
node "$contract/dist/cli.js" --adapter 'mix run --no-halt conformance/adapter.exs'
exec node "$contract/dist/cli.js" --adapter 'mix run --no-halt conformance/server_adapter.exs'
