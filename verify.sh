#!/usr/bin/env bash
#
# verify.sh — sanity-check the Hermes-Kimi cost controls installation.
#
# Run this after installing prefill.json and updating config.yaml.
# It checks the things that are easy to verify automatically; the actual
# behavior validation (does the bot stop at 3 tool calls, is the response
# terse) still requires you to send a real prompt and observe.
#
# Usage:
#   ./verify.sh
#   ./verify.sh --hermes-config-dir /custom/path
#
# Default Hermes config dir: ~/.hermes
#

set -euo pipefail

HERMES_DIR="${HOME}/.hermes"
PREFILL_PATH=""
CONFIG_PATH=""
EXIT_CODE=0

# Parse args
while [[ $# -gt 0 ]]; do
  case "$1" in
    --hermes-config-dir)
      HERMES_DIR="$2"
      shift 2
      ;;
    -h|--help)
      sed -n '2,18p' "$0" | sed 's/^# \?//'
      exit 0
      ;;
    *)
      echo "Unknown argument: $1" >&2
      echo "Usage: $0 [--hermes-config-dir PATH]" >&2
      exit 1
      ;;
  esac
done

PREFILL_PATH="${HERMES_DIR}/prefill.json"
CONFIG_PATH="${HERMES_DIR}/config.yaml"

pass() { echo "  ✓ $1"; }
fail() { echo "  ✗ $1" >&2; EXIT_CODE=1; }
warn() { echo "  ⚠ $1"; }

echo
echo "Hermes-Kimi cost controls — verification"
echo "Hermes config dir: ${HERMES_DIR}"
echo

# Check 1: Files exist
echo "[1/5] File presence"
if [[ -f "${PREFILL_PATH}" ]]; then
  pass "prefill.json exists at ${PREFILL_PATH}"
else
  fail "prefill.json NOT FOUND at ${PREFILL_PATH}"
fi

if [[ -f "${CONFIG_PATH}" ]]; then
  pass "config.yaml exists at ${CONFIG_PATH}"
else
  fail "config.yaml NOT FOUND at ${CONFIG_PATH}"
fi
echo

# Check 2: prefill.json is valid JSON
echo "[2/5] prefill.json is valid JSON"
if [[ -f "${PREFILL_PATH}" ]]; then
  if python3 -c "import json,sys; json.load(open('${PREFILL_PATH}'))" 2>/dev/null; then
    pass "prefill.json parses as valid JSON"
  else
    fail "prefill.json IS NOT valid JSON — Hermes will silently fail to load it"
    echo "      Run: python3 -c \"import json; json.load(open('${PREFILL_PATH}'))\""
    echo "      to see the specific error."
  fi
else
  warn "skipped (prefill.json missing)"
fi
echo

# Check 3: prefill.json is a JSON array of message dicts
echo "[3/5] prefill.json has the expected shape"
if [[ -f "${PREFILL_PATH}" ]]; then
  SHAPE_CHECK=$(python3 <<EOF
import json
try:
    data = json.load(open("${PREFILL_PATH}"))
    if not isinstance(data, list):
        print("NOT_ARRAY")
    elif len(data) == 0:
        print("EMPTY_ARRAY")
    else:
        for i, msg in enumerate(data):
            if not isinstance(msg, dict):
                print(f"ITEM_{i}_NOT_DICT")
                break
            if "role" not in msg or "content" not in msg:
                print(f"ITEM_{i}_MISSING_KEYS")
                break
        else:
            print("OK")
except Exception as e:
    print(f"PARSE_ERROR: {e}")
EOF
  )
  case "${SHAPE_CHECK}" in
    OK) pass "prefill.json is a JSON array of {role, content} dicts" ;;
    NOT_ARRAY) fail "prefill.json top-level value is not an array — Hermes requires a JSON array" ;;
    EMPTY_ARRAY) fail "prefill.json is an empty array — no rules to inject" ;;
    *) fail "prefill.json shape problem: ${SHAPE_CHECK}" ;;
  esac
else
  warn "skipped (prefill.json missing)"
fi
echo

# Check 4: config.yaml references prefill correctly
echo "[4/5] config.yaml references the prefill file"
if [[ -f "${CONFIG_PATH}" ]]; then
  if grep -q "prefill_messages_file:" "${CONFIG_PATH}"; then
    REFERENCED_PATH=$(grep "prefill_messages_file:" "${CONFIG_PATH}" | head -1 | sed 's/.*prefill_messages_file:[[:space:]]*//; s/[[:space:]]*$//; s/^["'"'"']//; s/["'"'"']$//')
    pass "config.yaml has 'prefill_messages_file:' set to: ${REFERENCED_PATH}"
    if [[ -f "${REFERENCED_PATH}" ]]; then
      pass "referenced prefill path exists on disk"
    else
      fail "referenced prefill path does NOT exist on disk"
    fi
  else
    fail "config.yaml does not contain 'prefill_messages_file:' — soft caps will not load"
  fi

  if grep -q "max_tokens:" "${CONFIG_PATH}"; then
    MAX_TOKENS_VAL=$(grep "max_tokens:" "${CONFIG_PATH}" | head -1 | sed 's/.*max_tokens:[[:space:]]*//; s/[[:space:]]*$//')
    pass "config.yaml has 'max_tokens:' set to: ${MAX_TOKENS_VAL}"
    if [[ "${MAX_TOKENS_VAL}" -gt 2000 ]]; then
      warn "max_tokens=${MAX_TOKENS_VAL} is high — recommended cap is 800"
    fi
  else
    fail "config.yaml does not contain 'max_tokens:' — hard cap will not be enforced"
  fi
else
  warn "skipped (config.yaml missing)"
fi
echo

# Check 5: Recent journal for prefill-load warnings
echo "[5/5] Recent service journal (last 100 lines) for prefill errors"
if command -v journalctl >/dev/null 2>&1; then
  JOURNAL_ERRORS=$(journalctl --user -u hermes-gateway -n 100 --no-pager 2>/dev/null | grep -iE "failed to load prefill|expecting value" | head -5 || true)
  if [[ -z "${JOURNAL_ERRORS}" ]]; then
    pass "no prefill-load errors in recent hermes-gateway journal"
  else
    fail "prefill-load errors found in recent journal:"
    echo "${JOURNAL_ERRORS}" | sed 's/^/      /'
  fi
else
  warn "skipped (journalctl not available — likely not on the host running Hermes)"
fi
echo

# Final report
echo "===================================="
if [[ ${EXIT_CODE} -eq 0 ]]; then
  echo "✓ All automated checks passed."
  echo
  echo "Next step: send a research-heavy prompt through your bot (something"
  echo "that would historically trigger a tool-call spiral) and confirm:"
  echo "  - bot stops and checks in after the 3rd tool call"
  echo "  - response is terse"
  echo "  - no unexpected output bloat"
else
  echo "✗ One or more checks failed. See output above."
  echo
  echo "Common fixes:"
  echo "  - prefill.json invalid: rewrite as a JSON array of {role,content} dicts"
  echo "  - config.yaml missing keys: see config.yaml.example in this repo"
  echo "  - referenced path missing: check the path in config.yaml matches reality"
fi
echo

exit ${EXIT_CODE}
