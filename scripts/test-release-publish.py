#!/usr/bin/env python3
"""Exercise the actual workflow publisher without making GitHub requests."""
import json
import os
from pathlib import Path
import subprocess
import tempfile

repo = Path(__file__).resolve().parents[1]
publisher = subprocess.check_output(
    ["ruby", "-ryaml", "-e", 'print YAML.load_file(ARGV[0]).fetch("jobs").fetch("release").fetch("steps").last.fetch("run")',
     str(repo / ".github/workflows/fork-release.yml")], text=True,
)
fake_gh = '''#!/usr/bin/env python3
import json, os, sys
with open(os.environ["TEST_CALLS"], "a") as f:
    f.write(json.dumps(sys.argv[1:]) + "\\n")
command = sys.argv[1:3]
if command == ["release", "view"]:
    state = os.environ["TEST_DRAFT"]
    if state == "missing": sys.exit(1)
    print(state)
elif command == ["release", "list"]:
    if os.environ.get("TEST_LIST_FAILURE"): sys.exit(1)
    print(os.environ.get("TEST_TAGS", ""))
elif command == ["release", "upload"] and os.environ.get("TEST_UPLOAD_FAILURE"):
    sys.exit(1)
'''


def run_case(draft, tags="", upload_failure=False, list_failure=False):
    with tempfile.TemporaryDirectory(prefix="voiceink-publish-test-") as temp:
        root = Path(temp)
        executable = root / "gh"
        executable.write_text(fake_gh)
        executable.chmod(0o700)
        work = root / "work with spaces"
        work.mkdir()
        calls = root / "calls"
        env = dict(os.environ, PATH=str(root) + os.pathsep + os.environ["PATH"],
                   GH_TOKEN="test", GH_REPO="example/test", VERSION="1.2.3", FILENAME="VoiceInk.dmg",
                   GITHUB_SHA="a" * 40, GITHUB_RUN_NUMBER="4", RUNNER_TEMP=str(work),
                   GITHUB_STEP_SUMMARY=str(root / "summary"), TEST_CALLS=str(calls),
                   TEST_DRAFT=draft, TEST_TAGS=tags)
        if upload_failure:
            env["TEST_UPLOAD_FAILURE"] = "1"
        if list_failure:
            env["TEST_LIST_FAILURE"] = "1"
        result = subprocess.run(["bash", "-c", publisher], env=env, capture_output=True, text=True)
        commands = [json.loads(line) for line in calls.read_text().splitlines()]
        return result.returncode, commands


code, commands = run_case("missing")
assert code == 0
create = next(c for c in commands if c[:2] == ["release", "create"])
assert "--draft" in create and create[create.index("--target") + 1] == "a" * 40
upload = next(c for c in commands if c[:2] == ["release", "upload"])
assert any(a.endswith("/appcast.xml") for a in upload), "The release must include its signed update feed"
assert commands[-1] == ["release", "edit", "fork-v1.2.3-4", "--draft=false", "--latest=true"]

code, commands = run_case("false", "fork-v1.2.3-7")
assert code == 0 and [c[:2] for c in commands] == [["release", "view"]]

code, commands = run_case("true", "fork-v1.2.3-7")
assert code == 0 and "--latest=false" in commands[-1]
assert not any(c[:2] == ["release", "create"] for c in commands)

code, commands = run_case("true", upload_failure=True)
assert code != 0 and not any(c[:2] == ["release", "edit"] for c in commands)

code, commands = run_case("true", list_failure=True)
assert code != 0 and not any(c[:2] in [["release", "upload"], ["release", "edit"]] for c in commands)
print("5 workflow publication checks passed")
