"""Summarize XCTest even when the simulator fills the log with system diagnostics."""
import json
from pathlib import Path
import re
import subprocess
import sys

log = Path(sys.argv[1]).read_text(encoding="utf-8", errors="replace").splitlines()
failed = "--failed" in sys.argv[2:]


def emit(message, level="notice"):
    line = " ".join(str(message).split())[:850]
    print("::" + level + "::" + line.replace("%", "%25"))


issues = []
bundles = list(Path("build/DerivedData/Logs/Test").glob("*.xcresult"))
for bundle in bundles:
    try:
        raw = subprocess.check_output(
            ["xcrun", "xcresulttool", "get", "test-results", "summary", "--path", str(bundle)],
            timeout=25,
        )
        report = json.loads(raw)
    except (OSError, subprocess.SubprocessError, ValueError):
        continue
    emit("XCTest summary " + " ".join(f"{key}={report.get(key)}" for key in
         ("totalTestCount", "passedTests", "failedTests", "skippedTests")))
    for failure in report.get("testFailures", []):
        issues.append(str(failure.get("testName")) + " " + str(failure.get("failureText")))

summary = [s for s in log if re.search(r"Executed \d+ tests?, with", s)]
if summary:
    emit(summary[-1])
for pattern in [r"Test Case .*testPublicFixtureStreamAndCache.* (?:passed|skipped|failed) \(",
                r"Test Suite 'LXIntegrationTests' (?:passed|failed)", r"^Fixture check "]:
    for line in [s for s in log if re.search(pattern, s)][-1:]:
        emit(line)
if failed:
    for diagnostic in list(dict.fromkeys(s for s in log if s.startswith("LX stage:")))[:5]:
        emit(diagnostic, "warning")
    for pattern in [r"\.swift:\d+(:\d+)?: (fatal )?error:|:\s+error: -\[|XCTAssert\w+ failed",
                    r"^Test Case .* failed \(|^error:|^xcodebuild: error:|^Missing compiled|^Expected |^No compatible",
                    r"timed out|encountered an error|^Testing failed:|^\*\* .* FAILED \*\*"]:
        issues.extend(s for s in log if re.search(pattern, s))
    for issue in list(dict.fromkeys(issues))[:9] or ["Build stopped before a test report was available"]:
        emit(issue, "error")
