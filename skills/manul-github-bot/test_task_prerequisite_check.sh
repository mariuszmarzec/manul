#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "$0")" && pwd)"
source "$SCRIPT_DIR/manul-task-prerequisites.sh"
TEST_DIR="$(mktemp -d)"
trap 'rm -rf -- "$TEST_DIR"' EXIT

mkdir -p "$TEST_DIR/gradle/wrapper"
PROMPT="$TEST_DIR/task.prompt"

write_wrapper() {
  printf 'distributionUrl=https://services.gradle.org/distributions/gradle-%s-bin.zip\n' "$1" \
    > "$TEST_DIR/gradle/wrapper/gradle-wrapper.properties"
}

printf '%s\n' 'This task requires Gradle 8.10 for all builds and tests. Do not use Gradle 9.7.' > "$PROMPT"
write_wrapper 9.7
result="$(manul_task_check_prerequisites "$PROMPT" "$TEST_DIR")"
jq -e '.ok == false and .required_gradle_version == "8.10" and .detected_gradle_version == "9.7" and .source == "gradle-wrapper.properties"' \
  <<<"$result" >/dev/null
echo "PASS: a mismatched Gradle wrapper fails an explicit exact-version requirement"

write_wrapper 8.10
result="$(manul_task_check_prerequisites "$PROMPT" "$TEST_DIR")"
jq -e '.ok == true and .required_gradle_version == "8.10" and .detected_gradle_version == "8.10"' \
  <<<"$result" >/dev/null
echo "PASS: a matching Gradle wrapper satisfies the explicit requirement"

# A negated version is not a second positive requirement.
printf '%s\n' 'This task requires Gradle 8.10. Do not use Gradle 9.7.' > "$PROMPT"
result="$(manul_task_check_prerequisites "$PROMPT" "$TEST_DIR")"
jq -e '.ok == true and .required_gradle_version == "8.10"' <<<"$result" >/dev/null
echo "PASS: a forbidden Gradle version is not mistaken for a second requirement"

printf '%s\n' 'The task must not use Gradle 9.7; Gradle 8.10 is required for all tests.' > "$PROMPT"
result="$(manul_task_check_prerequisites "$PROMPT" "$TEST_DIR")"
jq -e '.ok == true and .required_gradle_version == "8.10"' <<<"$result" >/dev/null
echo "PASS: a forbidden version before a later positive requirement is not captured"

printf '%s\n' 'The task must use Gradle 8.10, but must not use Gradle 9.7.' > "$PROMPT"
result="$(manul_task_check_prerequisites "$PROMPT" "$TEST_DIR")"
jq -e '.ok == true and .required_gradle_version == "8.10"' <<<"$result" >/dev/null
echo "PASS: an explicitly forbidden version in the same sentence is excluded"


printf '%s\n' 'Upgrade the project to Gradle 8.10 when convenient; this is not a requirement to run the current task.' > "$PROMPT"
rm -f "$TEST_DIR/gradle/wrapper/gradle-wrapper.properties"
result="$(manul_task_check_prerequisites "$PROMPT" "$TEST_DIR")"
jq -e '.ok == true and .source == "not_required" and .required_gradle_version == ""' \
  <<<"$result" >/dev/null
echo "PASS: an upgrade suggestion is not misread as a runtime prerequisite"

printf '%s\n' 'Gradle 8.10 is required for this task, and Gradle 9.7 is also mandatory.' > "$PROMPT"
result="$(manul_task_check_prerequisites "$PROMPT" "$TEST_DIR")"
jq -e '.ok == false and .source == "ambiguous_requirement"' <<<"$result" >/dev/null
echo "PASS: conflicting exact Gradle requirements fail closed"

write_wrapper 8.10
printf '%s\n' 'Gradle 8.10 is required for this task.' > "$PROMPT"
printf '%s\n' 'distributionUrl=https://example.invalid/not-a-gradle-distribution.zip' \
  > "$TEST_DIR/gradle/wrapper/gradle-wrapper.properties"
result="$(manul_task_check_prerequisites "$PROMPT" "$TEST_DIR")"
jq -e '.ok == false and .source == "gradle-wrapper.properties" and (.reason | contains("not contain a verifiable"))' \
  <<<"$result" >/dev/null
echo "PASS: an unverifiable wrapper distribution fails closed"

echo "All task prerequisite tests passed."
