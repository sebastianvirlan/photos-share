"""Small video copies: which viewers get them, making them, and the space they take."""

import gzip
import os
import stat
import time

import pytest
from starlette.requests import Request

from photos_share import media, nearby
from photos_share.library import Asset
from photos_share.server import viewer_is_near


def movie(codec="hvc1", duration=10.0) -> Asset:
    exif = {"codec": codec, "duration": duration} if codec or duration else None
    return Asset(uuid="V", date="2024-01-01T00:00:00+00:00", width=3840, height=2160,
                 is_movie=True, is_screenshot=False, original="o.mov", edited=None, live=None,
                 filename="IMG.MOV", exif=exif)


@pytest.fixture
def src(tmp_path):
    """A 'video' of 25 MB: 20 Mbit/s over 10 seconds."""
    p = tmp_path / "v.mov"
    with open(p, "wb") as f:
        f.truncate(25_000_000)
    return p


# ---- who gets the copy -------------------------------------------------------------------

def test_away_gets_a_copy_of_a_heavy_video(src):
    assert media.video_mbps(movie(), src) == pytest.approx(20)
    assert media.needs_copy(movie(), src, near=False, hevc_ok=True)
    assert not media.needs_copy(movie(duration=60), src, near=False, hevc_ok=True)   # 3.3 Mbit/s


def test_on_the_same_network_the_original_is_sent(src):
    assert not media.needs_copy(movie(), src, near=True, hevc_ok=True)


def test_hevc_is_converted_for_browsers_that_cant_play_it(src):
    assert media.needs_copy(movie(duration=60), src, near=True, hevc_ok=False)
    assert not media.needs_copy(movie(codec="avc1", duration=60), src, near=True, hevc_ok=False)


def test_no_recorded_length_goes_by_size(src, tmp_path):
    unknown = movie(codec=None, duration=None)
    assert not media.needs_copy(unknown, src, near=False, hevc_ok=True)       # 25 MB
    big = tmp_path / "big.mov"
    with open(big, "wb") as f:
        f.truncate(40_000_000)
    assert media.needs_copy(unknown, big, near=False, hevc_ok=True)


# ---- home or away ------------------------------------------------------------------------

STATUS = {
    "Self": {"TailscaleIPs": ["100.64.0.1"]},
    "Peer": {
        "a": {"TailscaleIPs": ["100.64.0.2", "fd7a:115c:a1e0::2"], "CurAddr": "192.168.1.20:41641"},
        "b": {"TailscaleIPs": ["100.64.0.3"], "CurAddr": "81.2.69.160:41641"},
        "c": {"TailscaleIPs": ["100.64.0.4"], "CurAddr": "", "Relay": "lhr"},
        "d": {"TailscaleIPs": ["100.64.0.5"], "CurAddr": "[fe80::1]:41641"},
    },
}


def test_tailscale_peers():
    assert nearby.peers_from_status(STATUS) == {
        "100.64.0.1": True, "100.64.0.2": True, "fd7a:115c:a1e0::2": True,
        "100.64.0.3": False, "100.64.0.4": False, "100.64.0.5": True}


@pytest.mark.parametrize("host,near", [
    ("127.0.0.1", True), ("::1", True), ("192.168.1.9", True), ("10.0.0.4", True),
    ("100.64.0.2", True),                         # tailnet, direct over the home network
    ("100.64.0.3", False), ("100.64.0.4", False),  # tailnet, over the internet / relayed
    ("100.64.0.99", False),                       # a device Tailscale didn't list
    ("81.2.69.160", False), ("testclient", False), (None, False),
])
def test_is_near(host, near):
    assert nearby.is_near(host, peers=lambda: nearby.peers_from_status(STATUS)) is near


def request(host, headers=()):
    return Request({"type": "http", "client": (host, 1234) if host else None,
                    "headers": [(k.encode(), v.encode()) for k, v in headers]})


def test_a_proxy_that_hides_the_viewer_means_away():
    assert viewer_is_near(request("127.0.0.1"))
    assert not viewer_is_near(request("127.0.0.1", [("x-forwarded-host", "mac.tail1.ts.net")]))
    assert not viewer_is_near(request("127.0.0.1", [("host", "mac.tail1.ts.net")]))


# ---- making copies -----------------------------------------------------------------------

@pytest.fixture
def fake_tool(tmp_path):
    """Stands in for photos-share-video: copies the file, slowly enough to see 'preparing'."""
    tool = tmp_path / "photos-share-video"
    tool.write_text('#!/bin/sh\nsleep 0.3\ncp "$1" "$2"\n')
    tool.chmod(tool.stat().st_mode | stat.S_IEXEC)
    return str(tool)


def test_server_sends_the_copy_when_needed(make_client, fake_id, fake_tool, monkeypatch):
    monkeypatch.setenv("PS_VIDEO_TOOL", fake_tool)
    wanted = []
    monkeypatch.setattr(media, "needs_copy", lambda a, s, near, hevc_ok: wanted.append(hevc_ok) or True)
    client, _ = make_client(video="convert")
    url = f"/{{}}/{fake_id}/MV?hevc=0"
    assert client.get(url.format("video")).status_code == 202          # being made
    for _ in range(50):
        status = client.get(url.format("video-status")).json()
        if status["state"] != "preparing":
            break
        time.sleep(0.1)
    assert status == {"state": "ready", "copy": True} and wanted[0] is False
    r = client.get(url.format("video"), headers={"Range": "bytes=0-99"})
    assert r.status_code == 206 and len(r.content) == 100
    # "Play original" skips the copy.
    assert client.get(f"/video-status/{fake_id}/MV?original=1").json() == {"state": "ready", "copy": False}


def test_without_the_tool_videos_are_sent_as_they_are(make_client, fake_id, monkeypatch):
    monkeypatch.setenv("PS_VIDEO_TOOL", "/nonexistent")
    monkeypatch.setattr(media, "needs_copy", lambda *a: True)
    client, _ = make_client(video="convert")
    assert client.get(f"/video-status/{fake_id}/MV").json() == {"state": "ready", "copy": False}
    assert client.get(f"/video/{fake_id}/MV").status_code == 200


def test_original_mode_never_converts(client, fake_id, monkeypatch):
    monkeypatch.setattr(media, "needs_copy", lambda *a: True)
    assert client.get(f"/video-status/{fake_id}/MV").json() == {"state": "ready", "copy": False}


def test_copies_stay_within_the_limit(cache_root):
    folder = cache_root / "lib1" / "video"
    folder.mkdir(parents=True)
    now = time.time()
    for i, name in enumerate(["old.small.mp4", "mid.small.mp4", "new.small.mp4"]):
        (folder / name).write_bytes(b"x" * 100)
        os.utime(folder / name, (now - 100 + i, now - 100 + i))
    (folder / "legacy.mp4").write_bytes(b"x" * 1000)        # avconvert's full-size copies
    (folder / "busy.tmp.mp4").write_bytes(b"x")             # being made right now
    media.trim_copies(250)
    assert sorted(p.name for p in folder.iterdir()) == ["busy.tmp.mp4", "mid.small.mp4", "new.small.mp4"]


def test_tool_from_the_environment(fake_tool, monkeypatch):
    monkeypatch.setenv("PS_VIDEO_TOOL", fake_tool)
    assert media.video_tool() == fake_tool
    monkeypatch.setenv("PS_VIDEO_TOOL", "/nonexistent")
    assert media.video_tool() is None


# ---- the photo list ----------------------------------------------------------------------

def test_library_list_is_compressed(client, fake_id):
    r = client.get(f"/api/libraries/{fake_id}", headers={"Accept-Encoding": "gzip"})
    assert r.headers["content-encoding"] == "gzip" and r.json()["assets"]
    plain = client.get(f"/api/libraries/{fake_id}", headers={"Accept-Encoding": "identity"})
    assert "content-encoding" not in plain.headers and plain.json() == r.json()
    assert len(gzip.compress(plain.content)) > 0
