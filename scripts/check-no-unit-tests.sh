#!/usr/bin/env bash
# Fail if any first-party unit test file, inline unit test, or test-runner config exists.
# Standing policy: NO-UNIT-TESTS (see AGENTS.md).
#
# Usage:
#   bash scripts/check-no-unit-tests.sh                 # Strict mode: fail on any unit test in repo
#   bash scripts/check-no-unit-tests.sh --diff-only     # Freeze/ratchet mode: fail only on new/added tests vs base ref + working tree
#   bash scripts/check-no-unit-tests.sh --diff-only <ref>
set -euo pipefail

mode="strict"
base_ref=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --diff-only)
      mode="diff"
      if [[ $# -gt 1 && "${2:-}" != --* ]]; then
        base_ref="$2"
        shift
      fi
      ;;
    -h|--help)
      sed -n '2,9p' "$0"
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      exit 2
      ;;
  esac
  shift
done

repo_root="$(git rev-parse --show-toplevel)"
cd "$repo_root"

# Built-in vendor/generated exclusions plus optional .no-unit-tests.ignore (one ERE per line)
exclude_regex='^(vendor|third_party|node_modules|target|dist|build|\.next|\.git|protocol-snapshots)/|^scripts/check-no-unit-tests\.sh$'
if [[ -f ".no-unit-tests.ignore" ]]; then
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%%#*}"
    line="$(printf '%s' "$line" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
    [[ -n "$line" ]] && exclude_regex="${exclude_regex}|${line}"
  done < ".no-unit-tests.ignore"
fi

# 1. Forbidden unit-test filenames & directories across Go, Python, JS/TS, Rust, Kotlin/Java, Move, Shell, SQL
path_pattern='(^|/)([^/]*_test\.go|test_[^/]*\.py|[^/]*_test\.py|conftest\.py|pytest\.ini|\.coveragerc|[^/]*\.(test|spec)\.(js|jsx|ts|tsx|mjs|cjs|mts|cts)|__tests__/.*|__mocks__/.*|(jest|vitest)\.(config|setup)\.[^/]+|setupTests\.[^/]+|tests/.*\.(rs|py|move)|[^/]*_test\.rs|test_[^/]*\.rs|src/test/.*|[^/]*(Test|Tests|Spec|IT)\.(kt|kts|java)|[^/]*_tests?\.move|[^/]*\.bats|(test_[^/]*|[^/]*_test|selftest-[^/]*)\.sh|[^/]*_test\.sql)$'

# 2. Inline unit-test patterns inside normal source files (portable POSIX ERE)
rust_inline='^[[:space:]]*#\[[[:space:]]*(cfg\([[:space:]]*test[[:space:]]*\)|([A-Za-z0-9_]+::)*test([[:space:]]*\(|[[:space:]]*\])|([A-Za-z0-9_]+::)*rstest([[:space:]]*\(|[[:space:]]*\]))'
move_inline='^[[:space:]]*#\[[[:space:]]*(test|test_only|expected_failure)([[:space:]]*\(|[[:space:]]*\])'
jvm_inline='^[[:space:]]*(@Test([^A-Za-z0-9_]|$)|import[[:space:]]+(org\.junit|io\.kotest|io\.mockk|org\.mockito|kotlin\.test)([^A-Za-z0-9_]|$))'
py_inline='^[[:space:]]*(import[[:space:]]+(pytest|unittest)|from[[:space:]]+(pytest|unittest))([^A-Za-z0-9_]|$)'

# 3. Test-runner manifest patterns
cargo_manifest='^[[:space:]]*(\[dev-dependencies\]|\[\[test\]\])'
pkg_manifest='"(test|test:unit|test:watch|test:coverage|jest|vitest|@vitest/[^"]+|@testing-library/[^"]+|ts-jest|mongodb-memory-server|msw|supertest|mocha|ava)"[[:space:]]*:'
pom_manifest='<scope>[[:space:]]*test[[:space:]]*</scope>'
gradle_manifest='^[[:space:]]*testImplementation([^A-Za-z0-9_]|$)'

tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT
violations_file="$tmp_dir/violations.txt"
: > "$violations_file"

pattern_for_file() {
  case "$1" in
    build.gradle|*/build.gradle|build.gradle.kts|*/build.gradle.kts) printf '%s' "$gradle_manifest" ;;
    *.rs) printf '%s' "$rust_inline" ;;
    *.move) printf '%s' "$move_inline" ;;
    *.kt|*.kts|*.java) printf '%s' "$jvm_inline" ;;
    *.py) printf '%s' "$py_inline" ;;
    Cargo.toml|*/Cargo.toml) printf '%s' "$cargo_manifest" ;;
    package.json|*/package.json) printf '%s' "$pkg_manifest" ;;
    pom.xml|*/pom.xml) printf '%s' "$pom_manifest" ;;
    *) return 1 ;;
  esac
}

scan_group() {
  local label="$1"
  local list_file="$2"
  local key="$3"
  local regex="$4"
  local pat="$5"
  local ext_list="$tmp_dir/${label}_${key}.list"
  local existing_list="$tmp_dir/${label}_${key}.existing"

  grep -E "$regex" "$list_file" > "$ext_list" || true
  [[ -s "$ext_list" ]] || return 0

  : > "$existing_list"
  while IFS= read -r f; do
    [[ -f "$f" ]] && printf '%s\0' "$f" >> "$existing_list"
  done < "$ext_list"
  [[ -s "$existing_list" ]] || return 0

  xargs -0 grep -nHE "$pat" < "$existing_list" 2>/dev/null \
    | sed "s|^|inline/manifest ($label): |" >> "$violations_file" || true
}

scan_file_list_content() {
  local label="$1"
  local list_file="$2"
  scan_group "$label" "$list_file" "rs" '\.rs$' "$rust_inline"
  scan_group "$label" "$list_file" "move" '\.move$' "$move_inline"
  scan_group "$label" "$list_file" "jvm" '\.(kt|kts|java)$' "$jvm_inline"
  scan_group "$label" "$list_file" "py" '\.py$' "$py_inline"
  scan_group "$label" "$list_file" "cargo" '(^|/)Cargo\.toml$' "$cargo_manifest"
  scan_group "$label" "$list_file" "pkg" '(^|/)package\.json$' "$pkg_manifest"
  scan_group "$label" "$list_file" "pom" '(^|/)pom\.xml$' "$pom_manifest"
  scan_group "$label" "$list_file" "gradle" '(^|/)build\.gradle(\.kts)?$' "$gradle_manifest"
}

check_diff_added_content() {
  local f="$1"
  local diff_target="$2"
  local pat=""
  pat="$(pattern_for_file "$f")" || return 0
  local added=""
  if [[ -n "$diff_target" ]]; then
    added="$(git diff -U0 "$diff_target" -- "$f" 2>/dev/null | grep -E '^\+[^+]' | sed 's/^+//' || true)"
  else
    added="$(git diff -U0 HEAD -- "$f" 2>/dev/null | grep -E '^\+[^+]' | sed 's/^+//' || true)"
  fi
  [[ -n "$added" ]] || return 0
  printf '%s\n' "$added" | grep -nE "$pat" | head -n 3 | sed "s|^|added inline/manifest test: ${f}:|" >> "$violations_file" || true
}

if [[ "$mode" == "strict" ]]; then
  git ls-files | grep -vE "$exclude_regex" > "$tmp_dir/tracked.all" || true
  git ls-files --others --exclude-standard | grep -vE "$exclude_regex" > "$tmp_dir/untracked.all" || true

  grep -E "$path_pattern" "$tmp_dir/tracked.all" | sed 's|^|path (tracked): |' >> "$violations_file" || true
  grep -E "$path_pattern" "$tmp_dir/untracked.all" | sed 's|^|path (untracked): |' >> "$violations_file" || true

  grep -vE "$path_pattern" "$tmp_dir/tracked.all" > "$tmp_dir/tracked.src" || true
  grep -vE "$path_pattern" "$tmp_dir/untracked.all" > "$tmp_dir/untracked.src" || true

  scan_file_list_content "tracked" "$tmp_dir/tracked.src"
  scan_file_list_content "untracked" "$tmp_dir/untracked.src"
else
  if [[ -z "$base_ref" ]]; then
    for candidate in origin/main origin/master origin/develop main master develop; do
      if git rev-parse --verify --quiet "$candidate" >/dev/null 2>&1; then
        base_ref="$candidate"
        break
      fi
    done
  fi
  merge_base=""
  if [[ -n "$base_ref" ]]; then
    merge_base="$(git merge-base "$base_ref" HEAD 2>/dev/null || true)"
  fi

  if [[ -n "$merge_base" ]]; then
    git diff --name-only --diff-filter=AMR "$merge_base" | grep -vE "$exclude_regex" > "$tmp_dir/diff.all" || true
    git diff --name-only --diff-filter=AR "$merge_base" | grep -vE "$exclude_regex" > "$tmp_dir/diff.added" || true
  else
    git diff --name-only --diff-filter=AMR HEAD | grep -vE "$exclude_regex" > "$tmp_dir/diff.all" || true
    git diff --name-only --diff-filter=AR HEAD | grep -vE "$exclude_regex" > "$tmp_dir/diff.added" || true
  fi
  git ls-files --others --exclude-standard | grep -vE "$exclude_regex" > "$tmp_dir/untracked.all" || true

  # Newly added/renamed tracked files: full path + content check
  if [[ -s "$tmp_dir/diff.added" ]]; then
    grep -E "$path_pattern" "$tmp_dir/diff.added" | sed 's|^|new test path: |' >> "$violations_file" || true
    grep -vE "$path_pattern" "$tmp_dir/diff.added" > "$tmp_dir/diff.added.src" || true
    scan_file_list_content "new" "$tmp_dir/diff.added.src"
  fi

  # Modified existing tracked files: check only added lines for inline/manifest tests
  if [[ -s "$tmp_dir/diff.all" ]]; then
    while IFS= read -r f; do
      [[ -n "$f" ]] || continue
      if [[ -s "$tmp_dir/diff.added" ]] && grep -qxF "$f" "$tmp_dir/diff.added"; then
        continue
      fi
      check_diff_added_content "$f" "$merge_base"
    done < "$tmp_dir/diff.all"
  fi

  # Untracked files: always full path + content check
  if [[ -s "$tmp_dir/untracked.all" ]]; then
    grep -E "$path_pattern" "$tmp_dir/untracked.all" | sed 's|^|untracked test path: |' >> "$violations_file" || true
    grep -vE "$path_pattern" "$tmp_dir/untracked.all" > "$tmp_dir/untracked.src" || true
    scan_file_list_content "untracked" "$tmp_dir/untracked.src"
  fi
fi

if [[ -s "$violations_file" ]]; then
  total="$(wc -l < "$violations_file" | tr -d ' ')"
  {
    echo "Unit tests are not allowed in this repository (mode: $mode, violations: $total)."
    head -n 60 "$violations_file"
    if [[ "$total" -gt 60 ]]; then
      echo "... and $((total - 60)) more violations."
    fi
    echo "Delete them and verify against the real stack instead (see AGENTS.md)."
  } >&2
  exit 1
fi
