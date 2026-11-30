#!/bin/bash
# Usage: test/non_ascii_test.sh <image>
set -euo pipefail

image="${1:?usage: $0 <image>}"
fixtures="$(cd "$(dirname "$0")/fixtures" && pwd)"
expected="ok ✓ — done, José"

# Same Checkov call as entrypoint.sh, minus --quiet/--soft-fail so the
# failed-check code blocks (which echo the param value) are printed.
set +e
output=$(docker run --rm --entrypoint bash -v "$fixtures:/fixtures:ro" -w /tmp "$image" -c \
  'cp /fixtures/non-ascii-tfplan.json tfplan.json && LOG_LEVEL=error checkov --repo-root-for-plan-enrichment . --deep-analysis --framework terraform_plan -f tfplan.json' 2>&1)
rc=$?
set -e

# 1 means checks failed, which this plan is built to do. Anything else is a crash.
if [ "$rc" -ne 1 ]; then
  echo "$output"
  echo "FAIL: checkov exited $rc, expected 1"
  exit 1
fi

if ! grep -qF "$expected" <<<"$output"; then
  echo "$output"
  echo "FAIL: checkov output does not contain '$expected' unchanged"
  exit 1
fi

if grep -qE 'Traceback|UnicodeEncodeError|UnicodeDecodeError' <<<"$output"; then
  echo "$output"
  echo "FAIL: checkov raised an encoding error"
  exit 1
fi

echo "PASS: checkov handles non-ASCII params"
