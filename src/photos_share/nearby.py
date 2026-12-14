"""Whether a viewer is on the Mac's own network (so originals stream fine) or away from it.

- This Mac itself, or a private address (192.168.x, 10.x…): on the same network.
- A Tailscale address (the private link): Tailscale knows how it reaches that device. A direct
  connection to a private address means the same network; one to a public address, or
  through Tailscale's relays, means away.
- Anything else (the public Funnel link): away.

`tailscale serve` passes the viewer's address on in X-Forwarded-For, which uvicorn trusts
from this Mac and puts in request.client.
"""

from __future__ import annotations

import ipaddress
import threading
import time

TAILNET = (ipaddress.ip_network("100.64.0.0/10"), ipaddress.ip_network("fd7a:115c:a1e0::/48"))
CHECK_EVERY = 30  # seconds between `tailscale status` reads

_lock = threading.Lock()
_peers: dict[str, bool] = {}     # tailnet address → reached over the local network
_read_at = 0.0


def _ip(text: str):
    try:
        return ipaddress.ip_address(text.split("%", 1)[0])
    except ValueError:
        return None


def _endpoint_host(addr: str) -> str:
    """"192.168.1.20:41641" or "[fe80::1]:41641" → the address part."""
    if addr.startswith("["):
        return addr[1:addr.find("]")]
    return addr.rsplit(":", 1)[0] if addr.count(":") == 1 else addr


def peers_from_status(status: dict) -> dict[str, bool]:
    """From `tailscale status --json`: each device's tailnet addresses → whether Tailscale
    reaches it directly at a private address. This Mac's own addresses count as near."""
    out: dict[str, bool] = {}
    for ip in (status.get("Self") or {}).get("TailscaleIPs") or []:
        out[ip] = True
    for peer in (status.get("Peer") or {}).values():
        host = _ip(_endpoint_host(peer.get("CurAddr") or ""))
        near = bool(host and (host.is_private or host.is_link_local) and not _in_tailnet(host))
        for ip in peer.get("TailscaleIPs") or []:
            out[ip] = near
    return out


def _in_tailnet(ip) -> bool:
    return any(ip in net for net in TAILNET if ip.version == net.version)


def _tailscale_peers() -> dict[str, bool]:
    global _peers, _read_at
    with _lock:
        if time.monotonic() - _read_at < CHECK_EVERY:
            return _peers
        _read_at = time.monotonic()
        from .share import _status, tailscale_clis
        for cli in tailscale_clis():
            st, _ = _status(cli)
            if st is not None:
                _peers = peers_from_status(st)
                break
        return _peers


def is_near(client_host: str | None, peers=_tailscale_peers) -> bool:
    ip = _ip(client_host or "")
    if ip is None:
        return False
    if ip.is_loopback:
        return True
    if _in_tailnet(ip):
        return peers().get(str(ip), False)
    return ip.is_private or ip.is_link_local
