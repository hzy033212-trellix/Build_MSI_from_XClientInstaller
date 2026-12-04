# Build_MSI_from_XClientInstaller

Scripts that build the XClient Windows `.msi` from an XClientInstaller source tree, out-of-source,
with all build files, outputs and logs kept under this repo's `build\` folder.

## Quick start

From any Command Prompt (no VS prompt needed; the script loads the VS environment itself):
```cmd
cd C:\path\to\Build_MSI_from_XClientInstaller
build_msi.cmd -Pull -Clean
```
`-Pull` clones XClientInstaller `develop` into `src\XClientInstaller` (first run) or fast-forwards it to the
latest `origin/develop`. `-Clean` gives a fresh full run, including the dependency download (`conan install`).
That makes it slower than the ~3-minute build alone.

**When it finishes** it prints `SUCCESS`, the MSI path, its SHA-256 and the elapsed time. Files are in `build\RelWithDebInfo\`:
- `output\xclient_<ver>_x64.msi` is the installer (~69 MB), next to its `.sha256` and the three ePO files.
- `logs\` holds the full transcript plus one log per step (`conan_install`, `cmake_configure`, `cmake_build`).

**Check the signature** (expect `Valid` and `CN=Trellix Test Enterprise`):
```cmd
powershell "Get-AuthenticodeSignature build\RelWithDebInfo\output\xclient_50.4.0.9999_x64.msi | fl Status,SignerCertificate"
```

**Compare with the latest Orbit build** (needs `ARTIFACTORY_USER` / `ARTIFACTORY_TOKEN`):
```cmd
powershell -ExecutionPolicy Bypass -File compare_msi.ps1
```
It downloads the newest `xclient_<a.b.c>.<build>_x64.msi` for the candidate's release from
`XClientInstaller-local/WIN_<a.b.c>/` into `reference\`. It skips builds with no msi, and uses the same lookup as
win_razor. Then it diffs signatures, MSI tables and every payload file into `compare\`. A `.cab` that differs is
expanded and its files compared; if they all match it is reported as `SIGNATURE_ONLY`. Expect only `xc-utility.exe`
(test-signed), `vscorell.cab` as `SIGNATURE_ONLY` (signed at build time since ES-40158) and the version/code rows
to differ. Pin a build with `-ReferenceVersion 50.4.0.127`, or pass a local
file with `-Reference <msi>`. `-Candidate <msi>` picks a different local MSI, e.g. the fake-MA one.

**Install on a test machine** (needs Trellix Agent ≥ 5.8.2 and the Trellix test certificates installed, then a reboot):
```cmd
msiexec /i xclient_50.4.0.9999_x64.msi /l*v install.log
```

**Useful options:** `-BuildType Debug` for a debug MSI; `-SkipConanInstall` to reuse downloaded dependencies for a faster rebuild.

**If it fails,** it prints `BUILD FAILED` with the step name and a log path, and exits with code 1.

## Prerequisites

- Visual Studio 2022 with the C++ workload (v143) and a Windows 10/11 SDK
- CMake ≥ 3.19.6 on `PATH`
- Conan 1.x (default `C:\venv3\Scripts\conan.exe`), with the Trellix config installed and logged in:
  ```cmd
  conan config install https://artifactory.eng.fireeye.com/Unified-Build/conan/conan_config_trellix_unified_v2.2.zip
  conan user -p -r unified-conan-dev-local <user.name>@trellix.com
  ```

The script loads the VS x64 environment itself, so any prompt works.

## Usage

```cmd
build_msi.cmd -Pull -Clean
build_msi.cmd -SourcePath C:\Users\<you>\Desktop\XClientInstaller-develop
```
or from PowerShell:
```powershell
.\build_msi.ps1 -Pull
.\build_msi.ps1 -SourcePath ..\XClientInstaller-develop
```

| Parameter | Default | Description |
|---|---|---|
| `-SourcePath` | `.\src\XClientInstaller` | XClientInstaller folder (contains `conanfile.py`) |
| `-Pull` | off | Clone `-SourcePath` if missing, else fetch and fast-forward it to `origin/<Branch>`. Stops if tracked files have local changes or the folder isn't a git checkout. |
| `-RepoUrl` | `https://github.trellix.com/unified-agent/XClientInstaller.git` | Repo to clone (HTTPS; SSH isn't set up on this machine) |
| `-Branch` | `develop` | Branch to clone/pull |
| `-BuildType` | `RelWithDebInfo` | `RelWithDebInfo` or `Debug` |
| `-Channel` | `UnifiedAgent/production` | Conan user/channel (v50.4.0 deps are not on `develop`) |
| `-BuildRoot` | `.\build` | Root build folder |
| `-Clean` | off | Delete the build folder for this build type first |
| `-SkipConanInstall` | off | Reuse previously installed dependencies |
| `-ConanExe` | `C:\venv3\Scripts\conan.exe` | Path to conan.exe |

## Output layout

```
build\<BuildType>\
  output\    xclient_<ver>_x64.msi, .sha256, PkgCatalog.xml, XClientDet.mcs, XClientInst.mcs
  logs\      build_msi_<timestamp>.log (full transcript), conan_install.log,
             cmake_configure.log, cmake_build.log
  install\   MSI as produced by WiX
  bin\       xc-utility.exe, actions.dll, PDBs, installer.wixpdb
  x64\ symbols\ ...   staged payload from conan install
```

## What it does

0. With `-Pull`: `git clone` / `git fetch` + `git merge --ff-only origin/<Branch>` in the source folder, and prints
   the commit it builds
1. Finds VS 2022 via `vswhere` and loads `vcvars64.bat`
2. `conan install --update -pr Windows-x86_64-<BuildType> <source> <channel>` (`--update` re-checks Artifactory so a stale
   local cache can't ship older component binaries under the same `v50.4.0` tag)
3. `cmake` configure with `OPTION_PRODSIGNING=OFF`. Production signing only works on Orbit, which is why
   `conan build` is not used.
4. `cmake --build . --config <BuildType>` (builds xc-utility, actions.dll, runs WiX candle/light, signs)
5. Verifies the Authenticode signature, copies the MSI + SHA-256 + ePO inputs to `output\`

## Fake-MA MSI and end-to-end test

Make an MSI that is the latest Orbit build with its `mxAgent.dll` swapped for one linked against the fake MA SDK.
It installs and runs without Trellix Agent. The Orbit job (`orbit/Windows_Test.groovy`) runs exactly this and uploads
the output. You need `ARTIFACTORY_USER`/`ARTIFACTORY_TOKEN`, read access to XClient and ma-sdk-fake on
github.trellix.com (`GH_USER`/`GH_TOKEN` or git's own credentials), a logged-in Conan, VS 2022 with MSVC 14.35,
Windows SDK 10.0.22621 and the WDK:
```cmd
build_fakema_latest.cmd -WorkDir C:\fm
```
1. It finds the latest working Orbit installer build of 50.4.0. That is the highest `b<build>.<n>` in
   `XClientInstaller-local/WIN_50.4.0` that has its msi. Its console log names the XCBins build it packaged, and
   that build's log names the XClient commit (`lib\Artifactory.ps1`).
2. It builds XClient against the fake MA SDK at that commit (`fakema\Build-FakeXClient.ps1`). That script
   downloads CMake 3.25.3, Strawberry Perl and Node 0.12.18 into `<WorkDir>\tools` if needed, uses its own Conan
   home in `<WorkDir>\conan` (the fake replaces `ma-sdk` in the cache) and runs `fakema\build\build.cmd`
   (xclient_win_razor's `tools\fakema\build`). Logs: `fakema\build\logs`.
3. It downloads that Orbit msi and runs `fakema\patch_msi.ps1`. That script replaces
   `mxAgent.dll` in the embedded cabinet with WiX DTF, gives the MSI a new PackageCode and signs it with the test
   certificate. Output: `build\RelWithDebInfo-fakema\output\xclient_fakema_<version>_x64.msi`.
4. It compares the result with the Orbit msi and fails unless `mxAgent.dll` is the only payload file that differs.
5. It writes `source.json` next to the msi: the Orbit msi, XCBins build, XClient and ma-sdk-fake commits.

Options:
- `-Version 50.4.0.292` pins a build.
- `-Release 50.5.0` picks the latest build of another release.
- `-WorkDir <short path>` is the fake XClient build folder (default `C:\fm`).
- `-MaSdkFakeRepo <url>` / `-MaSdkFakeRef <branch or commit>` choose the fake MA SDK.

Exit code is 0 on success, 1 on failure. 

The MSI is patched rather than rebuilt from XClientInstaller source. Its Conan dependencies (`XClientBinaries`,
`Audits`, `UnifiedEdr`, ...) are published under one tag per release, so a local build takes whatever was published
last, not the builds Orbit packaged. On 2026-10-20 that was XCBins b1455, while Orbit 134 shipped b1040, and 54
files differed. `build_msi.ps1 -XClientBinaries` still works, but it only matches Orbit right after an Orbit build.

Test it on a host **without MA** (Administrator prompt, `ARTIFACTORY_USER`/`ARTIFACTORY_TOKEN` set):
```cmd
powershell -ExecutionPolicy Bypass -File e2e\run_fake_ma_e2e.ps1
```
It adds the fake Agent registry key, installs the msi, provisions HXSim through win_razor (no binary swap), runs
`test_sysinfo.py::test_os_version`, then always uninstalls and removes the key. Exit code: 0 pass, 1 fail, 2 refused.
To remove a leftover key by hand: `powershell -ExecutionPolicy Bypass -File e2e\fake_ma_key.ps1 -Disable`. It only
removes the marked fake key, never a real MA key.

Details, design choices and problems solved: [FAKE_MA_MSI.md](FAKE_MA_MSI.md).

### All tests, in the Orbit job (`RUN_TESTS`)

`xclient_win_razor/` is a vendored copy of github.com/hzy033212-trellix/xclient_win_razor (commit `c451de4`, plain
copy) with one addition, `run_tests.ps1 -IgnoreMA` (commit `bfce7fb`): Orbit agents come with an ePO-managed Trellix
Agent, which the fake-MA XClient never uses, so it is left installed and untouched.

With the job parameter **RUN_TESTS** (default off), after the MSI is built and checked,
`orbit/run_xclient_tests.ps1` runs `xclient_win_razor\setup.ps1 -TestsOnly` (Python, Git, venv under `E:\nwr`)
and `run_tests.ps1 -Msi <the new msi> -IgnoreMA -Tests <TESTS>` on the agent, about 75 minutes for all tests.
Test failures make the build UNSTABLE; the MSI is uploaded either way and the zip gets `test_logs/` (junit.xml,
pytest.log, install logs, audit results). **TESTS** selects tests, e.g.
`tests/test_ioc_alerts/test_ioc_process.py` for a quick check.

The same on any host (Administrator, `ARTIFACTORY_USER`/`ARTIFACTORY_TOKEN` set):
`powershell -ExecutionPolicy Bypass -File orbit\run_xclient_tests.ps1 -OutDir <folder with the msi>`. It passes
`-IgnoreMA` only when a real MA is installed; without one, `run_tests.ps1` adds its fake MA key as usual.

To take it out again: leave RUN_TESTS off, or revert the commits that add it (`git revert` the RUN_TESTS commit,
`bfce7fb` and `c451de4`).

The **RUN_AGENT_PROBE** parameter (default off) runs `orbit/agent_probe.ps1` first: a read-only report of the agent
(admin rights, session, OS, signing options, test roots, MA and other security software, pending reboot, disk,
network), shipped as `agent_probe.txt` in the zip.

## Notes

- The MSI is signed with the **test certificate** (`CN=Trellix Test Enterprise`). It installs only on machines
  that trust the Trellix test certs. Production-signed MSIs come from the Orbit pipeline.
- The version (e.g. `50.4.0.9999`) comes from `properties.xml` in the source tree.
- CMake writes `package\win\PkgCatalog.xml`, `XClientDet.mcs` and `XClientInst.mcs` into the **source**
  tree. That is upstream behavior; the script copies them to `output\`.

See [FINDINGS.md](FINDINGS.md) for build-system analysis, problems found and fixes, and verified results.
