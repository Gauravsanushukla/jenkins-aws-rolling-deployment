#!/usr/bin/env bash
# Jenkins entry point. A single Python process owns SSM results, rollout order
# and failure handling, including exceptions raised while parsing AWS output.
set -Eeuo pipefail
exec python3 -u "$(dirname "$0")/rollout.py" "$@"
