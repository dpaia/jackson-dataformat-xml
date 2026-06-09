#!/usr/bin/env bash
set -euo pipefail

PROJECT_ROOT="${EE_BENCH_PROJECT_ROOT:-/evaluation-project}"
EVAL_DIR="/ee-bench/eval"
SUBMISSION_DIR="/ee-bench/submission"
export ARTIFACTS_DIR="/tmp/test-results"
mkdir -p "$ARTIFACTS_DIR"

TIMESTAMP=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
OVERALL_START=$SECONDS
_elapsed() { echo $(( SECONDS - ${1:-$OVERALL_START} )); }

MVN="mvn -B -Dstyle.color=never -Dspotless.check.skip=true -Dspring-javaformat.skip=true"

# --- Expected lists (rendered from metadata at eval time) ---
cat > /tmp/_expected.json << 'EXPECTED_EOF'
{"fail_to_pass": {{ instance.expected.fail_to_pass | tojson }}, "pass_to_pass": {{ instance.expected.pass_to_pass | tojson }}}
EXPECTED_EOF

# --- Derive targeted surefire -Dtest selection (simple class names) and -pl modules.
#     Expected names are "<module>:<fully.qualified.ClassName>"; surefire -Dtest
#     matches simple class names, while the parser/emitter match the FQCN from
#     the XML classname attribute. "src" is the single-module pseudo-prefix. ---
python3 - << 'PY'
import json
d = json.load(open("/tmp/_expected.json"))
names = list(d.get("fail_to_pass", [])) + list(d.get("pass_to_pass", []))
classes, mods = [], []
for n in names:
    mod = None
    if ":" in n:
        mod, n = n.split(":", 1)
    n = n.split("#", 1)[0]                 # drop any #method
    simple = n.split(".")[-1]
    if simple and simple not in classes:
        classes.append(simple)
    if mod and mod != "src" and mod not in mods:
        mods.append(mod)
open("/tmp/_test_classes", "w").write(",".join(classes))
open("/tmp/_pl_modules", "w").write(",".join(mods))
PY
TEST_CLASSES="$(cat /tmp/_test_classes 2>/dev/null || true)"
PL_MODULES="$(cat /tmp/_pl_modules 2>/dev/null || true)"
PL_ARG=""; [ -n "$PL_MODULES" ] && PL_ARG="-pl $PL_MODULES -am"
DTEST_ARG=""; [ -n "$TEST_CLASSES" ] && DTEST_ARG="-Dtest=$TEST_CLASSES -DfailIfNoTests=false -Dsurefire.failIfNoSpecifiedTests=false"

# --- _run_tests: run maven tests with an isolated ARTIFACTS_DIR ---
# Usage: _run_tests <label>
_run_tests() {
  local label="$1"
  local orig_artifacts="$ARTIFACTS_DIR"
  export ARTIFACTS_DIR="$orig_artifacts/$label"
  mkdir -p "$ARTIFACTS_DIR"

  set +e
  $MVN test $DTEST_ARG $PL_ARG -Dmaven.test.failure.ignore=true \
    > "/tmp/${label}_stdout.log" 2> "/tmp/${label}_stderr.log"
  set -e

  # Collect surefire reports (multi-module safe) for the parser.
  find "$PROJECT_ROOT" -path "*/target/surefire-reports/TEST-*.xml" -exec cp {} "$ARTIFACTS_DIR/" \; 2>/dev/null || true

  python3 "$EVAL_DIR/scripts/ee_bench_parser_junit.py" "$ARTIFACTS_DIR" > "/tmp/${label}_parser.json" 2>/dev/null || echo '{}' > "/tmp/${label}_parser.json"

  export ARTIFACTS_DIR="$orig_artifacts"
}

cd "$PROJECT_ROOT"

# --- Reset to base commit (only if EE_BENCH_RESET is set) ---
if [ -n "${EE_BENCH_RESET:-}" ]; then
  git reset --hard "{{ instance.base_commit }}" 2>/dev/null
  git clean -fdx 2>/dev/null
fi

# ============================================================
# Criterion: compilation (clean base, before test_patch)
# ============================================================
COMPILE_START=$SECONDS
COMPILE_STATUS="pass"
$MVN clean test-compile -DskipTests > /tmp/compile_stdout.log 2> /tmp/compile_stderr.log || {
  COMPILE_STATUS="fail"
}
# Maven sometimes returns 0 with "COMPILATION ERROR" in output; double-check.
if grep -q "COMPILATION ERROR" /tmp/compile_stdout.log /tmp/compile_stderr.log 2>/dev/null; then
  COMPILE_STATUS="fail"
fi
COMPILE_DURATION=$(_elapsed $COMPILE_START)

# ============================================================
# Baseline tests (clean base, before test_patch)
# ============================================================
HAS_TEST_PATCH="false"
if [ -f "$EVAL_DIR/test_patch.diff" ]; then
  HAS_TEST_PATCH="true"
fi

BASELINE_DURATION=0
if [ "$COMPILE_STATUS" = "pass" ]; then
  BASELINE_START=$SECONDS
  _run_tests baseline
  BASELINE_DURATION=$(_elapsed $BASELINE_START)
fi

# ============================================================
# Apply test patch (after baseline, before gold patch)
# ============================================================
if [ "$HAS_TEST_PATCH" = "true" ]; then
  git apply -v "$EVAL_DIR/test_patch.diff" 2>/dev/null || true
fi

# ============================================================
# Criterion: patch_applied (submission patch)
# ============================================================
PATCH_START=$SECONDS
PATCH_STATUS="pass"
PATCH_OUTPUT=""
if [ -f "$SUBMISSION_DIR/patch.diff" ]; then
  PATCH_OUTPUT=$(git apply -v "$SUBMISSION_DIR/patch.diff" 2>&1) || {
    PATCH_STATUS="fail"
    echo "WARN: git apply failed for submission patch" >&2
  }
else
  PATCH_STATUS="skipped"
fi
PATCH_DURATION=$(_elapsed $PATCH_START)

# ============================================================
# Rebuild after submission patch
# ============================================================
REBUILD_STATUS="skipped"
if [ "$PATCH_STATUS" = "pass" ]; then
  $MVN clean test-compile -DskipTests > /tmp/rebuild_stdout.log 2> /tmp/rebuild_stderr.log || {
    REBUILD_STATUS="fail"
  }
  if [ "$REBUILD_STATUS" != "fail" ] && ! grep -q "COMPILATION ERROR" /tmp/rebuild_stdout.log /tmp/rebuild_stderr.log 2>/dev/null; then
    REBUILD_STATUS="pass"
    COMPILE_STATUS="pass"
  else
    REBUILD_STATUS="fail"
  fi
fi

# ============================================================
# Run eval tests (only if rebuild/compilation OK and patch not failed)
# ============================================================
TEST_DURATION=0
if [ "$REBUILD_STATUS" = "pass" ] || ([ "$COMPILE_STATUS" = "pass" ] && [ "$PATCH_STATUS" != "fail" ]); then
  TEST_START=$SECONDS
  _run_tests eval
  TEST_DURATION=$(_elapsed $TEST_START)
fi

OVERALL_DURATION=$(_elapsed $OVERALL_START)

# --- Write temp files for safe passing to Python emitter ---
echo "$PATCH_OUTPUT" > /tmp/_patch_output.txt
cat /tmp/compile_stdout.log /tmp/compile_stderr.log > /tmp/_compile_output.txt 2>/dev/null || true

# ============================================================
# Emit EE-bench JSON v2.0
# ============================================================
export PATCH_STATUS PATCH_DURATION COMPILE_STATUS COMPILE_DURATION
export TEST_DURATION BASELINE_DURATION OVERALL_DURATION TIMESTAMP
export HAS_TEST_PATCH

python3 "$EVAL_DIR/scripts/ee_bench_eval.py"
