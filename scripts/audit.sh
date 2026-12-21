#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
mix deps.audit
