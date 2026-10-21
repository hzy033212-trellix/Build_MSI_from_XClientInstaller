# Fake-MA XClient MSI: end-to-end test summary

_2026-10-19. Details, design choices and background are in [FAKE_MA_MSI.md](FAKE_MA_MSI.md)._

**Result: PASS.** The fake-MA XClient MSI installed on a Windows host with **no MA**. win_razor provisioned it
with HXSim **without replacing any binaries**, and `test_sysinfo.py::test_os_version` passed. The fake registry
key was removed at the end, so normal side-loading policy setup tests can keep running on this host.

## What the passing run did (`e2e\run_fake_ma_e2e.ps1`, logs in `e2e\logs\20261019_181048\`)

1. **Pre-flight:** confirmed there was no MA, no Agent registry key and no XClient installed.
2. **Fake key:** added `HKLM\SOFTWARE\WOW6432Node\McAfee\Agent` with `AgentVersion=5.8.2` and a `FakeForXClient`
   marker value.
3. **Stub policy:** copied win_razor's stub policy, which has self-protection off, into
   `%ProgramData%\Trellix\XClient\`.
4. **Install:** `msiexec /i` returned 0, so the MSI's Agent check passed without MA. XClient `SERVICE` started.
5. **win_razor tests** (with `XCLIENT_VERSION=50.4.0.127`):
   - HXSim provisioning passed: fresh certificates, enrollment, intel key, IOC feed and alerting going live.
   - `test_os_version` passed.

   Both took 2:41. `SERVICE` and `Eventor` were running afterwards.
6. **Cleanup:**
   1. Stopped HXSim.
   2. Uninstalled XClient (exit code 0) while the key still existed.
   3. Deleted the stub policy.
   4. Removed the key.

   I then checked separately that the key and `C:\Program Files\Trellix\XClient` are both gone.

Three earlier runs failed before this one passed. Cleanup worked every time, including on those failures.

## The fake-MA MSI

`build\RelWithDebInfo-fakema\output\xclient_fakema_50.4.0.127_x64.msi`

- **Payload:** `compare_msi.ps1` shows it matches Jenkins 127 in **912 of 914 files**. The two exceptions:
  - `mxAgent.dll`: the only shipped file that contains the fake MA.
  - `xc-utility.exe`: test-signed, as in any local build.
- **Version:** 50.4.0.127, so win_razor's version checks and HXSim source lookups work unchanged.
- **Source commit:** the fake build (`C:\razor-ci\xclient_fake_ma`) and Jenkins 127's XClient binaries (b1040) both
  come from XClient commit `afeab15`. The fake MSI only works when these commits match.

## What had to be fixed

| Problem | Cause | Fix |
|---|---|---|
| Install failed (1603): `xclientppl` service wouldn't start | Replacing all XClient binaries made `xclientppl.exe` test-signed, and Windows refused it as a protected (PPL) service (Code Integrity event 3004) | Replace only `mxAgent.dll`; everything else stays production-signed |
| Eventor not running right after install | Eventor starts only once a policy enables it | Check `SERVICE` after install; Eventor is up after HXSim provisioning |
| Writing the stub policy was denied | Self-protection is on by default, and without MA win_razor has no way to turn it off | Copy in a stub policy with protection off before installing |
| win_razor's normal setup would install real MA | Its `side_loading_setup` requires `cmdagent.exe` | Run win_razor's tests through a small pytest plugin (`-p fake_ma_plugin --confcutdir=tests`); win_razor itself is not modified |
| Version came out as 9999 | CMake re-reads `properties.xml` during the build step | Keep the build number patched through configure and build |
| `-Pull` refused after a build | CMake rewrites `win/xc-utility/xc-utility.rc` in the source tree | `build_msi.ps1` restores that file after each build and before pulling |

## How to use it

- **Build** the fake-MA MSI for the latest Orbit build: `build_fakema_latest.cmd`. It patches the Orbit msi instead of rebuilding it; see README. This run used
  `build_msi.cmd -Pull -Clean -XClientBinaries C:\razor-ci\xclient_fake_ma\build\install -BuildNumber 127`
- **Test** it on a host without MA, from an Administrator prompt with `ARTIFACTORY_USER` and `ARTIFACTORY_TOKEN` set:
  `powershell -ExecutionPolicy Bypass -File e2e\run_fake_ma_e2e.ps1`
  Exit code 0 = pass, 1 = fail, 2 = pre-flight refused (nothing changed).
- **Remove a leftover key** by hand:
  `powershell -ExecutionPolicy Bypass -File e2e\fake_ma_key.ps1 -Disable`
  It only ever removes the marked fake key, never a real MA key.

## Files added or changed

| File | What |
|---|---|
| `build_msi.ps1` | New `-XClientBinaries` and `-BuildNumber` options; restores the generated `xc-utility.rc` |
| `e2e\run_fake_ma_e2e.ps1` | End-to-end runner with pre-flight checks and cleanup that always runs |
| `e2e\fake_ma_key.ps1` | Adds or removes the marked fake Agent key |
| `e2e\fake_ma_plugin.py` | pytest plugin that stands in for win_razor's root conftest (no MA install, no binary swap) |
| `FAKE_MA_MSI.md`, `README.md`, `.gitignore` | Docs and ignores (`e2e/logs/`, build logs) |

## Not verified

- I didn't rebuild a normal (non-fake) MSI after changing `build_msi.ps1`. Those code paths changed only slightly,
  but one normal build would confirm them.
- The run left git-ignored downloads under `win_razor\install\` (tools, HXSim, OpenSSL), the same as a normal
  win_razor run.
