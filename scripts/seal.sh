#!/usr/bin/env bash
# Runseal Verify, seal mode: run one program as a sealed Runseal
# run, verify the fresh receipt in the same job, and report.
#
# Inputs arrive as environment variables from action.yml:
#   RS_RUN       program file to execute as the sealed run (required)
#   RS_LANGUAGE  "python" or "javascript" (optional; inferred from
#                the file extension when empty)
#   RS_INPUTS    JSON object passed to the run as its inputs (optional)
#   RS_GRADER    grader program file (optional; implies the
#                sealed-eval profile, as the CLI does)
#   RS_OUT       receipt output path (default runseal-receipt.json)
#   RS_FAIL_ON   "any" (default) fails the job when no receipt is
#                produced or the fresh receipt fails verification;
#                "never" only reports
#   RS_VENV      venv directory holding the runseal executable
#
# The guest program's own exit code is recorded in the receipt and
# reported in the summary; it is not by itself an action failure. A
# failing program still seals an authentic receipt, and the record
# states the failure. The action fails (under fail-on: any) when
# the run produces no receipt (NO VERDICT: the sandbox itself
# failed) or when the fresh receipt does not verify.
set -u

SUMMARY="${GITHUB_STEP_SUMMARY:-/dev/stdout}"
OUTPUT_FILE="${GITHUB_OUTPUT:-/dev/null}"
FAIL_ON="${RS_FAIL_ON:-any}"
OUT="${RS_OUT:-runseal-receipt.json}"
RUNSEAL="${RS_VENV:-.runseal-venv}/bin/runseal"

case "$FAIL_ON" in
  any|never) ;;
  *) echo "::warning::Unknown fail-on value '$FAIL_ON'; treating it as 'any'."; FAIL_ON="any" ;;
esac

LANGUAGE="${RS_LANGUAGE:-}"
if [ -z "$LANGUAGE" ]; then
  case "$RS_RUN" in
    *.py) LANGUAGE="python" ;;
    *.js|*.mjs|*.cjs) LANGUAGE="javascript" ;;
    *) LANGUAGE="python" ;;
  esac
fi

finish() {
  # $1 verdict (PASS or FAIL)
  echo "verdict=$1" >> "$OUTPUT_FILE"
  echo "receipt=$OUT" >> "$OUTPUT_FILE"
  if [ "$1" = "FAIL" ] && [ "$FAIL_ON" = "any" ]; then
    exit 1
  fi
  exit 0
}

{
  echo "## Runseal Seal"
  echo ""
} >> "$SUMMARY"

if [ ! -f "$RS_RUN" ]; then
  echo "::error::The run input '$RS_RUN' is not a file."
  echo "**Overall verdict: FAIL** (no program to run)" >> "$SUMMARY"
  finish "FAIL"
fi

mkdir -p "$(dirname "$OUT")"

ARGS=(run "$RS_RUN" --language "$LANGUAGE" --out "$OUT")
if [ -n "${RS_INPUTS:-}" ]; then
  ARGS+=(--inputs "$RS_INPUTS")
fi
if [ -n "${RS_GRADER:-}" ]; then
  ARGS+=(--grader "$RS_GRADER")
fi

echo "Sealing run: $RS_RUN (language: $LANGUAGE)"
"$RUNSEAL" "${ARGS[@]}"
RUN_RC=$?
echo "runseal run exit code: $RUN_RC"

if [ ! -f "$OUT" ]; then
  echo "::error::The sealed run produced no receipt (NO VERDICT: the sandbox itself failed, exit code $RUN_RC)."
  {
    echo "| Program | Receipt ID | Verdict |"
    echo "| --- | --- | --- |"
    echo "| $RS_RUN | (none) | FAIL |"
    echo ""
    echo "**Overall verdict: FAIL** (no receipt produced)"
  } >> "$SUMMARY"
  finish "FAIL"
fi

ID="$(python3 - "$OUT" <<'PYEOF'
import json, sys
try:
    print(json.load(open(sys.argv[1]))["id"])
except Exception:
    print("(unknown id)")
PYEOF
)"
VERIFY_OUT="$("$RUNSEAL" verify "$OUT" 2>&1)"
VERIFY_RC=$?
echo "$VERIFY_OUT"
if [ $VERIFY_RC -eq 0 ] && printf '%s' "$VERIFY_OUT" | grep -q "VERDICT: PASS"; then
  VERDICT="PASS"
else
  VERDICT="FAIL"
fi

{
  echo "| Program | Receipt ID | Verdict |"
  echo "| --- | --- | --- |"
  echo "| $RS_RUN | $ID | $VERDICT |"
  echo ""
  echo "The receipt is written to \`$OUT\` and uploaded as the workflow artifact. Anyone can re-verify it offline with \`runseal verify\`; verification is free and never capped."
  echo ""
  echo "**Overall verdict: $VERDICT**"
} >> "$SUMMARY"

finish "$VERDICT"
