#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
shiki --version
for pkg in . examples/booking examples/persistent; do
  shiki fmt --check "$pkg"
  shiki check "$pkg" --locked
  shiki lint "$pkg"
done
shiki test
# Keep unexpected sample output out of the CI log, even on failure.
log=$(mktemp)
trap 'unlink "$log"' EXIT
if ! shiki run examples/booking --locked --policy examples/booking/policy.json >"$log" 2>&1; then
  echo "Booking demo failed. Run the example locally for diagnostics." >&2
  exit 1
fi
if ! cmp -s examples/booking/expected.txt "$log"; then
  echo "Unexpected output from booking demo. Check for credential logging." >&2
  exit 1
fi
echo "Booking and OIDC checks passed. Only approved messages were logged."
