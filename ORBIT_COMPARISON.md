# Orbit CI vs. local build — step comparison

_Compared 2026-10-19: Orbit Jenkins log `127.1.txt` (build 50.4.0.127, branch `develop`, commit `9c8a80c`,
`ORBIT_JOB_TYPE=BuildAndPackage`) vs. `build_msi.ps1` / [README.md](README.md). The log is kept locally in
the repo root but is git-ignored._

## Steps that match
- **Conan profile and channel:** both run `conan install -pr Windows-x86_64-RelWithDebInfo <source> UnifiedAgent/production --json conan_install.json`.
- **Build folder:** both build out-of-source, in a separate `build\` folder.
- **CMake settings:** both use the VS 17 2022 generator, `-A x64 -T v143`, `-DCONAN_EXPORTED=1` and `-Wno-dev`.
- **MSI build:** both compile with WiX candle/light and write `install\xclient_<ver>_x64.msi`.
- **ePO files:** both pick up `PkgCatalog.xml`, `XClientDet.McS` and `XClientInst.McS` from `source\package\win\`.

## Steps that differ

| # | Step | Orbit log | This repo |
|---|---|---|---|
| 1 | Conan config | `conan config install https://artifactory.trellix.com/artifactory/EDRF-tools-local/conan_config_trellix_unified_v2.3.zip` is run every build | README says to install **v2.2** once from `artifactory.eng.fireeye.com`, which is an older version on a different host |
| 2 | Conan login | `conan user <svc> -p -r unified-conan-dev-local` is run every build | Done by hand once (README prerequisite only) |
| 3 | How CMake is run | `conan build <source>`, which fills in the CMake arguments from the conanfile | Calls `cmake` directly, because `conan build` fails outside Orbit ([FINDINGS.md](FINDINGS.md) #2) |
| 4 | CMake options | Set by the conanfile: `OPTION_PRODSIGNING=ON` and the conanfile's own `CONAN_*` flags (`/MP4`, `CMAKE_INSTALL_PREFIX=build\package`, C++20 flags) | `-DOPTION_PRODSIGNING=OFF`, with `OPTION_DEBUG` and `OPTION_PRODUCTION` passed by hand. The other conanfile CMake flags are not passed. |
| 5 | Number of build passes | **Two** `conan build` runs (log lines 3643 and 6733) | **One** `cmake --build` run |
| 6 | Version | `50.4.0.127`: Orbit sets `MAJOR_VERSION`, `MINOR_VERSION`, `REVISION_VERSION` and `BUILD_NUMBER_VERSION` in the environment | `50.4.0.9999`, taken from `properties.xml`. The script has no option to set a build number. |
| 7 | Signing `actions.dll` and `xc-utility.exe` | Signed **between the two passes** by the Orbit signing service: sha2 with `Musarubra_792C9`, then `ppl_sign` with `Trellix_5DA0F` | CMake signs them during the build with the test cert |
| 8 | Signing the MSI | Production sha2 signature (`Musarubra_792C9`) applied by Orbit after the build | Signed during the build with `CN=Trellix Test Enterprise` |
| 9 | Checking the result | No signature check; only `dir` | Checks the signature with `Get-AuthenticodeSignature` and writes a SHA-256 file. Orbit does neither. |

## Steps that are missing from this repo

1. **Fresh source checkout:** Orbit clones `XClientInstaller@develop` into a clean `source\` folder. The script uses whatever folder you give it.
2. **Debug symbols zip:** `7z a XClientDebugSymbols_WIN_50.4.0.127.zip symbols`.
3. **Build artifacts zip:** `7z a BuildArtifacts_50.4.0.127.zip` of `build\bin\`.
4. **ePO staging:** Orbit creates `source\ePO_Package\` and copies the three ePO files and the MSI into it. The script copies them to `output\`, which is close but not the same layout.
5. **EpoSign 4.6, encrypt `XClientDet.mcs`:** Orbit zips the folder, sends it to the signing service, then unzips the result.
6. **EpoSign 4.6, encrypt `XClientInst.mcs`:** same zip, send, unzip round trip.
7. **EpoSign 4.6, autopackage:** run with `PkgCatalog.xml` and `licenseType:LICENSED`, which produces a signed catalog. The plain `PkgCatalog.xml` is then deleted.
8. **Final ePO package:** `7z a Trellix_Windows_ePO_EDRF_client_installer_50.4.0.127.zip`. This is the ePO-ready deliverable, and the repo doesn't produce it.
9. **Bill of materials and upstream links:** Orbit records a BOM and links the component builds (XCAudits, EventStreamer, LogonTracker, ProcessTracker, XClient, EDR-UC, PyDex). This is CI bookkeeping only.
10. **Upload and publish:** Orbit uploads to `XClientInstaller-local/WIN_50.4.0/b127.1/` in Artifactory and publishes build info. It also posts GitHub commit status and Radar step updates.

## What this means in practice
- Differences 5–8 (two passes, build number, PPL and production signing) and missing steps 5–8 (EpoSign) can only
  happen on Orbit, because they need the internal signing services.
- Two gaps could be closed locally:
  - Update the README's conan config prerequisite to the v2.3 URL on `artifactory.trellix.com`.
  - Add an optional `-BuildNumber` parameter that sets the four `*_VERSION` environment variables, so local MSIs
    aren't always `.9999`.
- The symbols and `bin` zips (missing steps 2–3) would also be easy to add.

## MSI comparison results (`compare_msi.ps1`, 2026-10-19)

Reference: Orbit `xclient_50.4.0.127_x64.msi`. Candidate: local `xclient_50.4.0.9999_x64.msi`.

**Run 1, old local MSI (built 2026-10-06 from a Conan cache filled that day): 688 of 914 payload files differed.**
The local MSI had older component builds under the same `v50.4.0` tag (UnifiedEdr b90 vs b311, XClient core
26.09.02 vs 26.09.24, PyDEX b7 vs b16, …). The cause was a stale cache; `conan install` now runs with `--update`.

**Run 2, after a `-Clean` rebuild with `--update`: 909 files are identical; 5 differ.**

| File | Why it differs | Effect |
|---|---|---|
| `xc-utility.exe` | Test signature + version 9999 vs production/PPL signature + version 127 | Expected (Orbit-only signing) |
| `mfesetup.exe` (26.11.0.4 vs 26.11.0.17) | Comes from `win/removal-tool/` in the **source tree**; the local XClientInstaller copy predates commit `9c8a80c` "ES-27137: Update removal tools" | Real difference: refresh the source |
| `FireEyeAgentCleanupToolCmd.exe` (0.9.9.12729 vs 0.9.9.29269) | Same cause as `mfesetup.exe` | Real difference: refresh the source |
| `licenses.txt`, `Trellix-XClient.man` | Content is identical; only line endings differ (Orbit's git checkout gives CRLF, the local copy has LF) | None |

The MSI table differences are only the version, ProductCode and PackageCode, the version-stamped registry values
(`Version` and the uninstall log name in `UninstallString`), and the matching file and hash rows. The installer
logic is identical: `CustomAction`, `InstallExecuteSequence` and UpgradeCode all match.

**Run 3: `build_msi.ps1 -Pull -Clean` from a fresh git clone (`develop` @ `9c8a80c`, same commit as Orbit 127):
913 of 914 payload files are identical.** The only payload difference is `xc-utility.exe` (test signature and version 9999 vs
production/PPL signature and version 127). The table differences are only the version, the product and package
codes, and the version-stamped rows: the `File` row for `xc-utility.exe`, the `Version` registry values,
`UninstallString` and `Upgrade`. The git checkout also fixed the line endings, so `licenses.txt` and
`Trellix-XClient.man` now match byte for byte.
