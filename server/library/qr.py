from __future__ import annotations

import io

import qrcode
import qrcode.image.svg


def make_qr_svg(data: str) -> str:
    """Return an inline SVG string containing a QR code for *data*."""
    img = qrcode.make(data, image_factory=qrcode.image.svg.SvgPathImage)
    buf = io.BytesIO()
    img.save(buf)
    return buf.getvalue().decode()


def server_link(key: str, request=None) -> str:
    """The link the app scans to add this server: radioserver://add?local=…&remote=…&key=…

    The addresses come from ``[server] local_url`` / ``remote_url`` in
    ~/.radioserver.conf. If local_url isn't set, the address the admin page was opened
    at is used (normally the LAN address).
    """
    import configparser
    from pathlib import Path
    from urllib.parse import urlencode

    config = configparser.ConfigParser()
    config.read(Path.home() / ".radioserver.conf")
    local = config.get("server", "local_url", fallback="").strip()
    remote = config.get("server", "remote_url", fallback="").strip()
    if not local and request is not None:
        local = f"{request.scheme}://{request.get_host()}"
    params = {"key": key}
    if local:
        params["local"] = local
    if remote:
        params["remote"] = remote
    return "radioserver://add?" + urlencode(params)
