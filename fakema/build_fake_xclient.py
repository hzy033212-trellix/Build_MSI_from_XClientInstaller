"""Build XClient against the fake MA SDK, at the commit an Orbit XClient installer build was built from.

Run with win_razor's venv Python (build_fakema_latest.ps1 does):

    <win_razor>\\venv\\Scripts\\python -I fakema\\build_fake_xclient.py --version 50.4.0.134 --win-razor <win_razor>

It reuses win_razor's tooling unmodified:
  tests/util/artifactory.py xclient_source()   XClient branch/commit behind --version (Orbit console logs)
  tools/xclient_fake_ma_build/ci_build.py      sync(), run_set_repo_options_with_bash(), tooling_hash(), build.cmd

and does what ci_build.py main() does, except staging into <win_razor>\\install\\bin: that folder makes win_razor
swap binaries, which e2e\\run_fake_ma_e2e.ps1 refuses. The work folder (FAKE_MA_WORK_DIR, default
C:\\razor-ci\\xclient_fake_ma) is shared with win_razor CI, so last_build.json is kept in ci_build.py's format and
always describes what <work>\\build holds. Its fake-MA build is <work>\\build\\install (bin\\xclient.exe, mxAgent.dll).

Prints "XCLIENT_INSTALL=<path>" as its last line. Exit code: 0 ok, otherwise build.cmd's or 1.
"""
import argparse
import json
import os
import re
import subprocess
import sys
from pathlib import Path


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--version", required=True, help="Orbit installer version, e.g. 50.4.0.134")
    parser.add_argument("--win-razor", required=True, type=Path, help="win_razor checkout")
    parser.add_argument("--force", action="store_true", help="build even if nothing changed")
    args = parser.parse_args()
    if not re.fullmatch(r"\d+\.\d+\.\d+\.\d+", args.version):
        parser.error("--version must look like 50.4.0.134")

    # win_razor reads XCLIENT_VERSION at import time.
    os.environ["XCLIENT_VERSION"] = args.version
    win_razor = args.win_razor.resolve()
    os.chdir(str(win_razor))
    sys.path.insert(0, str(win_razor / "tools" / "xclient_fake_ma_build"))
    import ci_build  # noqa: E402  (adds win_razor to sys.path and sets up its imports)
    from tests.util.artifactory import xclient_source  # noqa: E402

    work = Path(os.environ.get("FAKE_MA_WORK_DIR") or r"C:\razor-ci\xclient_fake_ma")
    work.mkdir(parents=True, exist_ok=True)
    branch, commit = xclient_source()
    print("XClient {} was built from {} {} @ {}".format(args.version, ci_build.XCLIENT_REPO, branch, commit), flush=True)
    state = {"XClient": ci_build.sync(ci_build.XCLIENT_REPO, commit, work / "XClient"),
             "ma-sdk-fake": ci_build.sync(ci_build.MA_SDK_FAKE[0], ci_build.MA_SDK_FAKE[1], work / "ma-sdk-fake"),
             "tooling": ci_build.tooling_hash()}
    install = work / "build" / "install"

    record = work / "last_build.json"
    last = json.loads(record.read_text()) if record.is_file() else {}
    if not args.force and last == state and (install / "bin" / "xclient.exe").is_file():
        print("Fake-MA XClient for {} is already built in {}".format(state["XClient"][:12], install), flush=True)
    else:
        # The build is about to change <work>\build: drop the record first so a failed build can't look current.
        if record.is_file():
            record.unlink()
        ci_build.run_set_repo_options_with_bash(work / "XClient")
        rc = subprocess.call(["cmd", "/c", str(ci_build.HERE / "build.cmd"),
                              "-XClientSource", str(work / "XClient"),
                              "-FakeSdkSource", str(work / "ma-sdk-fake"),
                              "-BuildDir", str(work / "build")])
        if rc != 0:
            print("build.cmd failed with exit code {}; logs in {}".format(rc, ci_build.HERE / "logs"), flush=True)
            return rc
        record.write_text(json.dumps(state, indent=2))

    if not (install / "bin" / "mxAgent.dll").is_file():
        print("No bin\\mxAgent.dll in {}".format(install), flush=True)
        return 1
    print("XCLIENT_INSTALL={}".format(install), flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
