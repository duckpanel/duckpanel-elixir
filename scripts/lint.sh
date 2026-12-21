#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
mix compile --warnings-as-errors
mix credo --strict
