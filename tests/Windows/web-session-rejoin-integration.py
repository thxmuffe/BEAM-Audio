"""Real Windows DeviceWeb and Chromium: saved Session is current at startup.
No public Reception, audio or user identity is used.
"""
import importlib.util
import os
from pathlib import Path
import secrets
import subprocess
import tempfile
import time

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("shared_web", HERE / "shared-web-integration.py")
web = importlib.util.module_from_spec(spec)
spec.loader.exec_module(web)

with tempfile.TemporaryDirectory(ignore_cleanup_errors=True, prefix="ba-web-rejoin-") as temporary:
    directory = Path(temporary)
    seed = secrets.token_hex(32)
    device = web.Device(directory, seed, core_ebin=web.CORE / "builds/intermediates/control/default/lib/ba_device/ebin",
                        assets=web.PRODUCT / "builds/WebApp")
    try:
        created = device.req("create_session", name="Gossip 1", receptions=["ws://127.0.0.1:19999/reception"])
        session = created["session"]["session"]
        first = device.req("snapshot")
        invitation = first["contacts"]["sessions"][session]["link"]
        assert invitation.startswith("beamaudio://s/")
        time.sleep(.5)  # Allow the normal settings writer to persist the invitation.
    finally:
        device.close()
    device = web.Device(directory, seed, core_ebin=web.CORE / "builds/intermediates/control/default/lib/ba_device/ebin",
                        assets=web.PRODUCT / "builds/WebApp")
    try:
        # Verify the real HTTP endpoint before opening the real frontend.
        restored = device.req("snapshot")
        assert restored["device"] == first["device"]
        assert restored["session"]["session"] == session
        subprocess.run(["node", str(web.PRODUCT / "src/Apps/WebApp/tests/device-view-browser.mjs")],
            check=True, env=dict(os.environ, BA_TEST_DEVICE_URL=device.url, BA_TEST_EXPECT_SESSION=session), timeout=45)
        print("PASS: restart restores the saved Session as current, keeping Device identity and invitation", flush=True)
    finally:
        device.close()

    # The invitation in user settings is sufficient even without a return checkpoint.
    # Each Session keeps its return checkpoint in its own state folder.
    checkpoints = list(directory.glob("sessions/*/session_connection.term"))
    assert checkpoints, "no saved return checkpoint"
    for checkpoint in checkpoints: checkpoint.unlink()
    device = web.Device(directory, seed,
                        core_ebin=web.CORE / "builds/intermediates/control/default/lib/ba_device/ebin",
                        assets=web.PRODUCT / "builds/WebApp")
    try:
        # open_sessions: the core rejoins by the saved invitation at start.
        assert device.req("snapshot")["session"]["session"] == session
        subprocess.run(["node", str(web.PRODUCT / "src/Apps/WebApp/tests/device-view-browser.mjs")],
            check=True, env=dict(os.environ, BA_TEST_DEVICE_URL=device.url, BA_TEST_EXPECT_SESSION=session), timeout=45)
        print("PASS: user-settings invitation alone restores the previous Session as current", flush=True)
    finally:
        device.close()

    # Joining the compact invitation also works from an idle tab.
    joining = directory / "joining"
    joining.mkdir()
    (joining / "device.config").write_text(
        '{runtime,#{clock_reference => system}}.\n',
        encoding="utf-8")
    device = web.Device(joining, secrets.token_hex(32),
                        core_ebin=web.CORE / "builds/intermediates/control/default/lib/ba_device/ebin",
                        assets=web.PRODUCT / "builds/WebApp")
    try:
        joined = device.req("join_session", invitation=invitation)
        assert joined["session"]["session"] == session
        assert device.req("snapshot")["contacts"]["sessions"][session]["link"] == invitation
        print("PASS: compact invitation joins through real HTTP from an idle tab", flush=True)
    finally:
        device.close()
