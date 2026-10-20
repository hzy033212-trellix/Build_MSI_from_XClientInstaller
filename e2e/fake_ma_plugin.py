"""pytest plugin: run win_razor tests against an already-installed fake-MA XClient, with no MA.

run_fake_ma_e2e.ps1 loads it from win_razor's root with ``-p fake_ma_plugin --confcutdir=tests``.
--confcutdir keeps win_razor's root conftest.py from loading: its side_loading_setup installs MA
and the real msi, and its verify_xclient_install_running() needs cmdagent.exe. This plugin
stands in for that conftest with the parts these tests need (host tools, the mmsutil/AacUtil
downloads) and a side_loading_setup that installs nothing and only checks the host.
"""
import logging
import shutil
import tempfile
from pathlib import Path

import pytest

from tests.test_xclient.provisioned_xclient import _protected_path_exists, ma_installed, xclient_processes
from tests.util import artifactory, paths
from tests.util.host_setup import ensure_openssl, ensure_whoami
from tests.util.node_setup import ensure_node
from tests.util.paths import create_required_dirs

logger = logging.getLogger("tests")


def pytest_sessionstart(session):
    """Root conftest's setup minus ensure_installers' MA, msi and local_policy_config downloads."""
    create_required_dirs()
    ensure_node()
    ensure_whoami()
    ensure_openssl()
    _ensure_tools()


def _ensure_tools():
    """mmsutil.exe (service stop/start) and AacUtil.exe from Artifactory, as ensure_installers does."""
    missing = {artifact: dest for artifact, dest in artifactory.TOOLS.items() if not dest.is_file()}
    if not missing:
        return
    auth = artifactory._auth()
    assert auth, "Set ARTIFACTORY_USER and ARTIFACTORY_TOKEN to download {}".format(list(missing.values()))
    paths.INSTALL_DIR.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory() as scratch:
        for artifact, dest in missing.items():
            artifactory._download(artifact, Path(scratch) / dest.name, auth)
            shutil.move(str(Path(scratch) / dest.name), str(dest))
            logger.info("Staged %s", dest)


@pytest.fixture(scope="session")
def side_loading_setup():
    """The fake-MA msi is already installed by run_fake_ma_e2e.ps1; prove it runs without MA."""
    assert not ma_installed(), "MA is installed ({}); this run must show XClient works without it".format(
        paths.MCAFEE_AGENT_EXE)
    assert _protected_path_exists(paths.XCLIENT_EXE), "XClient is not installed: {}".format(paths.XCLIENT_EXE)
    # Eventor starts once a policy enables it: the stub policy HXSim provisioning drops.
    modes = set(xclient_processes().values())
    assert "SERVICE" in modes, "XClient SERVICE not running (running: {})".format(modes)
    logger.info("Fake-MA XClient installed and running without MA")
