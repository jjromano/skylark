#!/bin/bash
# Compare cleanup models on this Mac: accuracy and speed over ~45 synthetic
# phrases. Prints a table and saves the full report. Costs well under a cent.
#
#   Scripts/compare-cleanup.sh                      cloud models, Apple Intelligence, downloaded Qwen
#   SKYLARK_COMPARE_CLOUD= Scripts/compare-cleanup.sh          on-device only
#   SKYLARK_COMPARE_GGUF=/path/a.gguf Scripts/compare-cleanup.sh   also test model files
set -euo pipefail
cd "$(dirname "$0")/.."
export DEVELOPER_DIR=/Library/Developer/CommandLineTools
export SKYLARK_CLEANUP_COMPARE=1 SKYLARK_COMPARE_APPLE=1 SKYLARK_COMPARE_INSTALLED=1
export SKYLARK_COMPARE_CLOUD="${SKYLARK_COMPARE_CLOUD-openai/gpt-oss-120b,openai/gpt-oss-20b,openai/gpt-6-luna,anthropic/claude-haiku-5.5}"
report="${TMPDIR:-/tmp}/skylark-cleanup-comparison.txt"

echo "Building, then comparing (a few minutes the first time)."
echo "If macOS asks to use the Skylark key in your Keychain, click Allow."
status=0
make test TESTFLAGS='--filter CleanupComparisonTests' >"$report" 2>&1 || status=$?
if grep -q '^COMPARISON' "$report"; then
  sed -n '/^COMPARISON/,/^[^|C]/p' "$report" | grep -E '^(COMPARISON|\|)'
else
  tail -20 "$report"
fi
echo "Full report: $report"
exit "$status"
