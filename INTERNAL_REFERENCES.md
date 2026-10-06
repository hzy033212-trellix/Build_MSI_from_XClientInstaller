# Internal Trellix System References

_Audit of this repo's committed files (2026-10-06). The repo contains **no credentials, tokens,
passwords or certificate files**, only names and URLs._

## URLs and hosts

- `https://artifactory.eng.fireeye.com/Unified-Build/conan/conan_config_trellix_unified_v2.2.zip`
  is the Conan config download (`README.md`). It is the only actual internal URL in the repo.

## Artifactory / Conan

- Remotes `unified-conan-dev-local` and `unified-conan-prod-local` (`README.md`, `FINDINGS.md`).
- Conan user/channel `UnifiedAgent/production` / `develop` (`build_msi.ps1`, `README.md`, `FINDINGS.md`).
- Internal package names (`FINDINGS.md`):
  - XClientBinaries, Audits, UnifiedEdr, HostRemediation, ProcessTracker, LogonTracker, EventStreamer
  - pydex, sfPKI, UnifiedSigning, CppRuntime, MPT-Runtime, MPT-Build
  - `edr-unified-client-*.json`
- Login template `<user.name>@trellix.com` (`README.md`).

## CI / build infrastructure

- **Orbit**, the internal CI pipeline: `orbit/Windows_Build.groovy`, `ORBIT_JOB_TYPE=BuildAndPackage`
  (`FINDINGS.md`, `README.md`, `build_msi.ps1`).
- Orbit build analysis `win_x64_build_550996_analysis.md`, build 50.3.0.1501 (`FINDINGS.md`).

## Signing

- Test signing certificate name `CN=Trellix Test Enterprise` and file name `TrellixTestEnterprise.pfx`.
  Only the names appear; the file itself is not in the repo (`README.md`, `FINDINGS.md`).
- `AgentSigning.cmake` module from UnifiedSigning v251021, and how production signing is restricted to Orbit (`FINDINGS.md`).
- **EpoSign 4.6**, the ePO package signing tool (`FINDINGS.md`).

## Products and packaging

- ePO package name `Trellix_Windows_ePO_EDRF_client_installer_<ver>.zip` and its files
  `PkgCatalog.xml`, `XClientDet.mcs`, `XClientInst.mcs` (`FINDINGS.md`).
- Trellix Agent version requirement ≥ 5.8.2 (`README.md`, `FINDINGS.md`).

## Not in the repo

- No passwords or tokens. Artifactory login is stored only in the local Conan setup.
- No `.pfx` or other certificate files.
- No `github.trellix.com` links.

## If this repo is made public

The repo is private, so this is low risk. Before making it public, remove or generalize the Artifactory
URL and the descriptions of how signing works first.
