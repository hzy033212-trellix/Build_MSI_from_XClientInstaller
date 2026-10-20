# Building an XClient .msi with the fake MA SDK — findings

_2026-10-19. Sources: `Desktop\win_razor` (commit `18114ed`), `src\XClientInstaller` (`develop` @ `9c8a80c`),
the fake-MA CI build in `C:\razor-ci\xclient_fake_ma`._

## 1. How win_razor does it today

win_razor never builds a fake-MA MSI. It **installs the real product, then swaps in the fake-MA binaries**.

**a. Building XClient against the fake SDK** (`tools\xclient_fake_ma_build`, driven in CI by `ci_build.py`)

1. `ci_build.py` clones and updates two sources in `C:\razor-ci\xclient_fake_ma`:
   - **XClient**, at the commit the target msi was built from (read from the msi's Artifactory build log)
   - **`ma-sdk-fake`** (`zhengyu-huang/ma-sdk-fake`, `main`)

   It rebuilds only when one of those commits or the tooling changes.
2. `conan install` of XClient (`UnifiedAgent/production`, profile `Windows-x86_64-RelWithDebInfo`).
3. **The fake replaces MA:**
   1. Build and run the fake's self-tests (`xml_selftest`, `abi_driver`, `capture_driver`).
   2. `conan remove ma-sdk/v500-fe4@UnifiedPackages/production -f`.
   3. `conan create` the fake under **the same reference**, so it shadows the vendor SDK in the local Conan cache.
   4. Run `conan install` again and check that `conanbuildinfo.txt` `[rootpath_ma-sdk]` points to the fake.

   XClient's source is not changed.
4. `conan build --configure`, then `conan build --build`.
5. Verify the result:
   - `xclient.exe` exists.
   - `mxAgent.dll`, which links `ma-sdk` statically, contains the fake's `ma_stub.log` marker.
   - No MSBuild failure markers.
6. Copy `build\install\bin` to `<install_dir>\bin`.

**b. Deploying it on the test host** (`conftest.py` `side_loading_setup`, `hxsim_ioc.py` `prepare_ioc_environment`)

1. Install the **real MA** (`FramePkg_UPD.exe /install=agent /Silent`), then the **real XClient msi** (`msiexec /i ... /qn`).
2. Import a policy with `local_policy_config.exe`.
3. Turn off self-protection through MA policy (`mxa/process/protection_enabled=false`).
4. `swap_in_dev_binaries`:
   1. Stop XClient.
   2. Move every installed `.dll`/`.exe` that has a same-name file in the fake build into a backup folder, and copy
      the fake one in. Overwriting in place is denied, but move-then-copy works.
   3. Roll back if `xclient.exe`, `mxCore.dll` or `mxAgent.dll` didn't get replaced.
   4. Start XClient again.
5. Drop `ma_stub_policy.xml` into `%ProgramData%\Trellix\XClient\` and restart. From then on XClient reads policy from
   that file and reports to hxsim.

## 2. Can the MSI be built with the fake binaries? **Yes.**

Evidence from the sources:

| Fact | Where | Meaning |
|---|---|---|
| The MSI's XClient payload is just the `XClientBinaries` package's `install\` tree, copied to `build\x64\xclient\`; `install\plugin` is also copied to `x64\plugin\` | `conanfile.py` `imports()` lines 90–92 | Swap that folder before `cmake --build` and WiX packages whatever is there |
| The fake build's `build\install\` has **the same layout** as the `XClientBinaries` package (`bin`, `include`, `lib`, `plugin`, `share`, `swidtag`, `test`, `script-generator-50.4.0.tgz`) | compared file lists | It can be dropped in as is |
| The only files missing from the fake build are `bin\local_policy_config\*` (11 files) | same comparison | Those aren't in the MSI (`installer.wxs` doesn't reference them), so nothing is lost |
| Fake binaries are signed with `CN=Trellix Test Enterprise` | `Get-AuthenticodeSignature` | Fine for `xclient.exe`'s process, but **not** for the PPL service: Code Integrity rejects a test-signed `xclientppl.exe` (see section 5) |
| Of the shipped binaries, only `mxAgent.dll` contains the fake (`ma_stub.log` marker); `xclientppl.exe` imports only `mxCore.dll` | marker scan, `dumpbin /dependents` | Replacing just `mxAgent.dll` is enough, and keeps every other file production-signed |
| `XCLIENT_BUILD_FILES` env var only **removes** the component build requirements | `conanfile.py:42` | It doesn't take a path. You'd have to stage the whole `x64\` tree by hand, so swapping after `conan install` is simpler. |

**Implemented flow** (`build_msi.ps1 -XClientBinaries <fake build\install> -BuildNumber <n>`):

1. `conan install --update` as usual. This stages the real payload, the CRT, MPT runtime, plugins and so on.
2. Copy over only the fake build's binaries that contain `ma_stub.log` **and** exist at the same path in the staged
   payload (`x64\xclient\...`, and `x64\plugin\...` for plugin files). In practice that's `mxAgent.dll` (plus unit
   tests and `local_policy_config.exe`, which the MSI doesn't ship). The build stops if no `mxAgent.dll` was replaced.
3. Temporarily set the 4th version field in `properties.xml` to `<n>`, so the MSI matches a real build number (here
   `127`). CMake re-reads that file during the build too, so it stays patched through configure and build and is
   restored afterwards.
4. Configure and build in `build\<BuildType>-fakema\`. The output is named `xclient_fakema_<ver>_x64.msi`.

Compared with Orbit's `xclient_50.4.0.127_x64.msi`, `compare_msi.ps1` shows **912 of 914 payload files identical**.
The two that differ are `mxAgent.dll` (fake MA, test-signed) and `xc-utility.exe` (test-signed, as in any local
build). The version, `Registry` and `Upgrade` tables match.

## 3. Blocker: the MSI requires a Trellix Agent

`Action.RunProductPreChecks` (`win\actions\custom_action.cc:973`, `product_prechecks.cc`) **aborts the install**
unless `HKLM\SOFTWARE\WOW6432Node\McAfee\Agent` exists **and** `AgentVersion` ≥ 5.8.2. It runs on install,
uninstall, upgrade and repair. There's no MSI property to skip it.

None of the other custom actions needs MA. The ePO registry values under `Application Plugins\XCLIENT_1000` are
only writes.

Options:

| Option | How | Trade-off |
|---|---|---|
| A. Keep real MA installed (win_razor's model) | Install `FramePkg_UPD.exe`, then the fake-MA msi | No code changes; the fake-MA `mxAgent.dll` ignores the real MA. Removes the binary swap and the self-protection step, but MA is still on the host. |
| B. Fake the registry key on the test host | `reg add HKLM\SOFTWARE\WOW6432Node\McAfee\Agent /v AgentVersion /d 5.8.2 /f /reg:64` before `msiexec` | No MA, no product changes. It's a host hack, and other Trellix tools may think an agent is present. |
| C. Patch the precheck at build time | Build `actions.dll` with `ProductPreChecks` skipping the agent checks (patch a copy of the source, or use a CMake define) | A truly MA-free MSI; changes installer code, so it diverges from Orbit's build |

With any option, policy still has to come from `%ProgramData%\Trellix\XClient\ma_stub_policy.xml`. The MSI doesn't
ship it, so the test setup still drops it after install, as win_razor does.

## 4. Caveats

- **Version alignment.** The fake build must come from the same XClient commit as the `XClientBinaries` package
  the MSI uses, or the XClient binaries won't match the plugins and other components. `ci_build.py` already pins the
  XClient commit to the target msi's build.
- **Conan cache sharing.** The fake replaces `ma-sdk` in the user's whole Conan cache. `build_msi.ps1` doesn't use
  `ma-sdk` directly, but any real XClient build on this account will link the fake until
  `conan remove "ma-sdk/v500-fe4@UnifiedPackages/production" -f`.
- **Upgrades.** The fake MSI has the same UpgradeCode as real builds. Installing it over a real XClient upgrades or
  downgrades it according to the version numbers.
- **Never ship it.** It's test-signed and has no real MA. Keep it out of ePO and Artifactory uploads.

## 5. Option B implemented: end-to-end test (2026-10-19)

`e2e\run_fake_ma_e2e.ps1` (run as Administrator; needs `ARTIFACTORY_USER`/`ARTIFACTORY_TOKEN`):

1. **Pre-flight** (if it fails, nothing is changed): no MA (`cmdagent.exe` or a real Agent key), no XClient, no
   `win_razor\install\bin` (which would make win_razor swap binaries).
2. `e2e\fake_ma_key.ps1 -Enable` adds `HKLM\SOFTWARE\WOW6432Node\McAfee\Agent` with `AgentVersion=5.8.2` and a
   `FakeForXClient=1` marker. The tool never touches a key without the marker, so a real MA key is safe.
3. Seed win_razor's key-less `install\ma_stub_policy.xml` into `%ProgramData%\Trellix\XClient\` **before**
   installing, then run `msiexec /i` on the fake-MA msi.
4. Run win_razor's own tests through `e2e\fake_ma_plugin.py` (`-p fake_ma_plugin --confcutdir=tests`, with
   `XCLIENT_VERSION` set to the msi's version):
   - `tests/test_ioc_alerts/setup_hxsim.py`: HXSim provisioning with **no binary swap**
   - `tests/test_audits/test_sysinfo.py::test_os_version`
5. **Always**, pass or fail:
   1. Stop HXSim and remove its ready marker.
   2. `msiexec /x` the XClient. This has to happen while the key still exists, because the precheck also runs on
      uninstall.
   3. Delete the stub policy and `ma_stub.log`.
   4. `fake_ma_key.ps1 -Disable`.
   5. Verify there's no Agent key and no XClient left.

**Result: PASS.**
- The msi installed (exit code 0) on a host with no MA.
- HXSim provisioning (fresh PKI, enrollment, intel key, IOC feed, alerting live) and `test_os_version` both passed
  in 2:41.
- Cleanup restored the host: no Agent key, no XClient.

Logs are in `e2e\logs\<timestamp>\` (`run.log`, `install.log`, `junit.xml`, `pytest.log`).

Problems found along the way:

| Problem | Cause | Fix |
|---|---|---|
| msiexec 1603: `StartXcPpl` failed, `StartServiceW` error 1067 | The first version swapped the whole XClient payload; Code Integrity (event 3004) refused the test-signed `xclientppl.exe` in the PPL service | Replace only the fake-MA binaries (`mxAgent.dll`); `xclientppl.exe` stays production PPL-signed |
| Eventor not running right after install | Eventor starts only once a policy enables it (with real MA, that's `local_policy_config`) | After install, check `SERVICE` only; Eventor is up after HXSim provisioning |
| HXSim provisioning: `PermissionError` writing `ma_stub_policy.xml` | Self-protection is on by default; win_razor normally turns it off through **MA** policy before the swap, and without MA that route doesn't exist | Seed the stub policy (which has `mxa/process/protection_enabled=false`) before the install |
| Version came out as 9999 though `-BuildNumber 127` was given | CMake re-runs inside `cmake --build` and re-reads `properties.xml`, which had already been restored | Keep it patched through configure and build |
| `-Pull` refused after a build: `win/xc-utility/xc-utility.rc` modified | Upstream `configure_file` writes it into the source tree (line endings only) | `build_msi.ps1` restores that generated file after each build and before pulling |
