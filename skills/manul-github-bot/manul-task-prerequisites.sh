#!/usr/bin/env bash
# Detect and validate exact toolchain versions explicitly required by a task.
# A mere mention of a version or an upgrade request is not a runtime gate.
manul_task_check_prerequisites() {
  python3 - "$1" "$2" <<'PY_TASK_PREREQUISITES'
import json
import re
import shutil
import subprocess
import sys
from pathlib import Path

prompt_path = Path(sys.argv[1])
project_root = Path(sys.argv[2])

def result(ok, required="", detected="", source="none", reason=""):
    print(json.dumps({
        "ok": ok,
        "required_gradle_version": required,
        "detected_gradle_version": detected,
        "source": source,
        "reason": reason,
    }, separators=(",", ":")))

try:
    prompt = prompt_path.read_text(encoding="utf-8")
except (OSError, UnicodeError) as exc:
    result(False, source="prompt", reason=f"Cannot read task prompt ({exc.__class__.__name__})")
    raise SystemExit(0)

version = r"([0-9]+(?:\.[0-9]+)+)"
patterns = [
    re.compile(r"\b(?:must|required|requires|mandatory|wymagany|wymagana|wymagane|obowiązkowy|obowiązkowa|obowiązkowe)\b(?!\s+(?:not|never)\b)[^.!?,;\n]{0,80}?\bgradle(?:\s+version)?\s*(?:v)?" + version, re.I),
    re.compile(r"\bgradle(?:\s+version)?\s*(?:v)?" + version + r"\b[^.!?,;\n]{0,80}?\b(?:is\s+)?(?:required|mandatory|must\s+be\s+used|wymagany|wymagana|wymagane)\b", re.I),
    re.compile(r"\b(?:must\s+use|(?<!not )(?<!never )use|run|build|test\s+with|użyj|uruchom)\s+(?:the\s+)?gradle\s*(?:v)?" + version, re.I),
]
required_versions = set()
for pattern in patterns:
    required_versions.update(match.group(1) for match in pattern.finditer(prompt))

if not required_versions:
    result(True, source="not_required")
    raise SystemExit(0)

if len(required_versions) != 1:
    result(False, source="ambiguous_requirement",
           reason="The task prompt contains conflicting exact Gradle version requirements: " +
                  ", ".join(sorted(required_versions)))
    raise SystemExit(0)

required = next(iter(required_versions))
wrapper = project_root / "gradle" / "wrapper" / "gradle-wrapper.properties"
detected = ""
source = ""

if wrapper.is_file():
    try:
        content = wrapper.read_text(encoding="utf-8")
    except (OSError, UnicodeError) as exc:
        result(False, required, source="gradle-wrapper.properties",
               reason=f"Cannot read Gradle wrapper properties ({exc.__class__.__name__})")
        raise SystemExit(0)
    distribution = re.search(r"(?m)^\s*distributionUrl\s*=\s*(\S+)\s*$", content)
    version_match = re.search(r"gradle-([0-9]+(?:\.[0-9]+)+)-(?:bin|all)\.zip",
                              distribution.group(1)) if distribution else None
    if not version_match:
        result(False, required, source="gradle-wrapper.properties",
               reason="Gradle wrapper distributionUrl is missing or does not contain a verifiable release version")
        raise SystemExit(0)
    detected = version_match.group(1)
    source = "gradle-wrapper.properties"
else:
    gradle = shutil.which("gradle")
    if not gradle:
        result(False, required, source="not_found",
               reason="The task requires Gradle " + required + ", but the repository has no Gradle wrapper and no Gradle executable is installed")
        raise SystemExit(0)
    try:
        completed = subprocess.run(
            [gradle, "--version"], cwd=str(project_root),
            capture_output=True, text=True, timeout=20, check=False,
        )
    except (OSError, subprocess.TimeoutExpired) as exc:
        result(False, required, source="gradle --version",
               reason=f"Could not verify the installed Gradle version ({exc.__class__.__name__})")
        raise SystemExit(0)
    version_match = re.search(r"(?m)^Gradle\s+([0-9]+(?:\.[0-9]+)+)\s*$",
                              completed.stdout + "\n" + completed.stderr)
    if completed.returncode != 0 or not version_match:
        result(False, required, source="gradle --version",
               reason="Gradle is installed, but its version could not be verified")
        raise SystemExit(0)
    detected = version_match.group(1)
    source = "gradle --version"

if detected != required:
    result(False, required, detected, source,
           f"Task explicitly requires Gradle {required}, but the project toolchain resolves to Gradle {detected}")
    raise SystemExit(0)

result(True, required, detected, source)
PY_TASK_PREREQUISITES
}
