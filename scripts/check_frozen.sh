#!/usr/bin/env bash
# Fails if the frozen beat matcher, its golden vectors or the Python reference changed.
# Changing them requires a new matcher version (config `version`), regenerated golden
# vectors from Python, and re-analysis of every recording.
set -euo pipefail
cd "$(dirname "$0")/.."
sha256sum --check --strict FROZEN.sha256
