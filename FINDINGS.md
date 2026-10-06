# Findings — Building the XClient .msi from XClientInstaller

_Collected 2026-10-06 while analysing XClientInstaller-develop (conanfile.py v50.4.0), building the MSI
locally, and writing/testing `build_msi.ps1`. Usage is in [README.md](README.md)._

## 1. How the MSI is built

**Conan → CMake → WiX 3.11 (`candle` + `light`) → signed `.msi`**

1. **`conan install`** (`conanfile.py`)
   - Downloads build requirements: XClientBinaries, Audits, UnifiedEdr, HostRemediation, ProcessTracker,
     LogonTracker, EventStreamer, pydex, sfPKI, UnifiedSigning, CppRuntime, MPT-Runtime, MPT-Build,
     WiX v3.11.2, tinyxml2-static, CMakeTools.
   - `imports()` stages the payload in the build folder: `x64\xclient\`, `x64\plugin\`,
     `x64\{Audits,ProcessTracker,LogonTracker,HostRemediation,UnifiedEdr,ExtendedForensics}\`,
     `x64\crt\` (VC runtime), `x64\vscore\` (MPT-Runtime), PDBs → `symbols\`.
   - Setting `XCLIENT_BUILD_FILES` skips the component downloads (manually staged payload).
2. **`conan build`** → CMake with toolset v143, serial build. Sets `OPTION_DEBUG` (Debug build type),
   `OPTION_PRODUCTION` (channel is `production`), `OPTION_PRODSIGNING` (production channel or Orbit).
3. **Top-level `CMakeLists.txt`** reads the EDR content version from `edr-unified-client-*.json`, then `add_subdirectory(win)`.
4. **`win/CMakeLists.txt`**
   - Version from the four values in `properties.xml` locally (currently `50.4.0.9999`), or from
     `MAJOR_VERSION`/`MINOR_VERSION`/`REVISION_VERSION`/`BUILD_NUMBER_VERSION` on Orbit.
   - Builds `xc-utility.exe` and `actions.dll` (custom actions, `win/actions`).
   - `candle` compiles `installer.wxs` (+ `ui.wxi`, `CRuntime.wxi`) with `-arch x64 -fips`;
     `light` links `install\xclient_<ver>_x64.msi` with `-loc resource.xml`.
   - Signs the MSI via `sign_project_extrafile()` (skipped on Orbit).
   - Writes `package\win\PkgCatalog.xml`, `XClientDet.mcs`, `XClientInst.mcs` **into the source tree**.

MSI name: `xclient_<ver>_x64.msi`, or `xclient_dbg_<ver>_x64.msi` for Debug.

## 2. CI flow (`orbit/Windows_Build.groovy`)

`ORBIT_JOB_TYPE=BuildAndPackage`, channel `production`:
1. `conan install`
2. `conan build` pass 1: `bin\xc-utility.exe` doesn't exist yet, so only `xc-utility` and `actions` are built.
3. Sign `actions.dll` and `xc-utility.exe` (sha2 + ppl_sign) outside CMake.
4. `conan build` pass 2 creates the MSI.
5. Sign the MSI (sha2).
6. Bundle the MSI + PkgCatalog.xml + XClientDet.McS + XClientInst.McS and sign with EpoSign 4.6 →
   `Trellix_Windows_ePO_EDRF_client_installer_<ver>.zip`.

A production-signed MSI can only come from this pipeline.

## 3. Problems found and how they were solved

| # | Problem | Cause | Fix |
|---|---|---|---|
| 1 | `conan install ... UnifiedAgent/develop` fails: "Recipe not found" | `XClientBinaries/v50.4.0` exists only as `@UnifiedAgent/production` on Artifactory (checked 2026-10-06) | Use `UnifiedAgent/production` (script default) |
| 2 | `conan build` fails at configure: `AgentSigning: Cannot production sign outside of Orbit` | On the production channel `conanfile.py` forces `OPTION_PRODSIGNING=ON`; `AgentSigning.cmake` (UnifiedSigning v251021) aborts unless `ORBIT_JOB_TYPE` is set | Skip `conan build`; run CMake directly with `-DOPTION_PRODSIGNING=OFF`, which signs with the bundled test cert `TrellixTestEnterprise.pfx` |
| 3 | `cmake --build . --config Release` fails with MSB8013 | The generated projects only have `RelWithDebInfo`/`Debug` configurations | Use `--config RelWithDebInfo` (or `Debug`) to match the Conan profile |
| 4 | Build output mixed into XClientInstaller-develop | `conan install`/`build` was run from the repo root (in-source) | Build in a separate folder; the script uses `build\<BuildType>` in this repo |
| 5 | Script's out-of-source build failed: `Error: could not load cache` | Leftover `CMakeCache.txt` in the source folder made CMake reconfigure the source folder as a build tree | Pass `-S <source> -B <build>` explicitly; the script also warns when it finds the leftover cache |
| 6 | `build_msi.ps1` failed on PowerShell 5.1: empty `$PSScriptRoot` | `$PSScriptRoot` isn't available in parameter defaults there | Compute the default `BuildRoot` in the script body from `$MyInvocation` |
| 7 | (Correction) `win\xc-utility\` initially looked empty and was reported as a blocker | Misleading initial listing | Not a blocker: it configures and builds `xc-utility.exe` fine |

## 4. Verified results

- **Manual build** (in-source, 2026-10-06): `xclient_50.4.0.9999_x64.msi`, ~69 MB, ~3 min build,
  0 errors / 10 warnings, signature Valid (`CN=Trellix Test Enterprise`).
- **Script build:** run 1 completed `conan install` and then hit problem #5; run 2 (`-SkipConanInstall`)
  succeeded in 2:53: `xclient_50.4.0.9999_x64.msi`, 69.3 MB, signature Valid,
  SHA-256 `216C1A21DDCAD2354B711C25FA25BD50CF17D8175B37F4FE9567AB18780FA152`.
  Every step has passed, but not yet in one uninterrupted run; one full run with `-Clean` would confirm it end to end.
- **Error path:** `build_msi.cmd -SourcePath C:\Windows` fails cleanly ("conanfile.py not found") with exit code 1.
- **Build warnings** that also appear in the normal build: LNK4075 (`/INCREMENTAL` vs `/LTCG`), LNK4099 (missing PDBs
  for `accesslib.lib`/`mfevtpa_static.lib`), WiX ICE03 (string overflow, `Action.RemoveMalwareProtection`), ICE68
  (`Action.UninstallXcManifest` elevated but not deferred).

## 5. Host readiness (this machine, 2026-10-06)

| Item | Found | Status |
|---|---|---|
| OS | Windows 11 Pro 10.0.28000 x64 | ✅ |
| Visual Studio 2022 | Professional 17.5.33530.505, MSVC 14.35.32215, `vcvars64.bat` present | ✅ |
| Windows SDK | 10.0.22000.0, 10.0.22621.0 | ✅ |
| CMake | 3.25.3 (same as CI) | ✅ |
| Python / Conan | Python 3.11.2, Conan 1.65.0 (system and `C:\venv3`) | ✅ |
| Conan profiles | `Windows-x86_64-RelWithDebInfo` / `-Debug` (VS 17, v143, MD, C++20) | ✅ |
| Artifactory | Logged in to `unified-conan-dev-local` and `-prod-local`; server responds | ✅ |
| WiX 3.11.2 | Pulled by Conan; no local install needed | ✅ |
| Disk / RAM | ~35 GB free on C:, 8 GB RAM | ✅ |
| Ant / Java 8 | Not installed (only needed for `build.xml` targets / local ePO packaging) | ⚠️ optional |
| git identity | `user.name` / `user.email` not configured | ⚠️ needed to commit |

## 6. Things to keep in mind

- **Test-signed MSI:** it installs only on machines that trust the Trellix test certificates.
- **Installing for testing** needs Trellix Agent (README says ≥ 5.0.6; CMake `MA_MINIMUM_VERSION` is 5.8.2)
  and the Trellix certs installed followed by a reboot: `msiexec /i xclient_<ver>_x64.msi /l*v install.log`.
- **Versions:** the Conan package version (`v50.4.0`) is separate from the MSI version (`properties.xml`; build 9999 locally,
  the real build number on Orbit).
- **Source tree is modified:** CMake writes the three ePO files into `package\win\` of the source; the script copies them to `output\`.
- **ePO package locally:** copy `install\` to `<XClientInstaller>\build`, then `ant create_epo_package` (needs Ant + Java 8).
- **Cleaning the earlier in-source build** in XClientInstaller-develop: delete `CMakeCache.txt`, `CMakeFiles\`, `x64\`, `bin\`,
  `install\`, `*.vcxproj*`, `*.sln`, `conan.lock`, `conanbuildinfo.*`, `conaninfo.txt`, `conanmanifest.txt`,
  `conan_imports_manifest.txt`, `graph_info.json`, `activate.*`, `deactivate.*`, `environment.*.env`. **Keep `conanfile.py`.**

## 7. Related documents (in XClientInstaller-develop\Orbit_Build)

- `build_msi_guide.md`: walkthrough of the build system and host readiness
- `build_msi_steps.md`: manual step-by-step build instructions
- `win_x64_build_550996_analysis.md`: analysis of a successful Orbit CI build (50.3.0.1501)
