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

Build an MSI whose `mxAgent.dll` comes from an XClient build linked against the fake MA SDK (win_razor's
`tools\xclient_fake_ma_build`), versioned to match the real build it pairs with:
```cmd
build_msi.cmd -Pull -Clean -XClientBinaries C:\razor-ci\xclient_fake_ma\build\install -BuildNumber 127
```
Output: `build\RelWithDebInfo-fakema\output\xclient_fakema_50.4.0.127_x64.msi`. Only the binaries that link the fake
are replaced; everything else stays production-signed. The fake build's XClient commit must match the
`XClientBinaries` package's.

Test it on a host **without MA** (Administrator prompt, `ARTIFACTORY_USER`/`ARTIFACTORY_TOKEN` set):
```cmd
powershell -ExecutionPolicy Bypass -File e2e\run_fake_ma_e2e.ps1
```
It adds the fake Agent registry key, installs the msi, provisions HXSim through win_razor (no binary swap), runs
`test_sysinfo.py::test_os_version`, then always uninstalls and removes the key. Exit code: 0 pass, 1 fail, 2 refused.
To remove a leftover key by hand: `powershell -ExecutionPolicy Bypass -File e2e\fake_ma_key.ps1 -Disable`. It only
removes the marked fake key, never a real MA key.

Details, design choices and problems solved: [FAKE_MA_MSI.md](FAKE_MA_MSI.md).

## Notes

- The MSI is signed with the **test certificate** (`CN=Trellix Test Enterprise`). It installs only on machines
  that trust the Trellix test certs. Production-signed MSIs come from the Orbit pipeline.
- The version (e.g. `50.4.0.9999`) comes from `properties.xml` in the source tree.
- CMake writes `package\win\PkgCatalog.xml`, `XClientDet.mcs` and `XClientInst.mcs` into the **source**
  tree. That is upstream behavior; the script copies them to `output\`.

See [FINDINGS.md](FINDINGS.md) for build-system analysis, problems found and fixes, and verified results.
