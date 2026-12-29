"""Check public lab endpoints without printing them or passing them in argv."""
import os
import re
import sys
import urllib.parse


def valid(url, tunnel):
    if tunnel and not (re.fullmatch(r"[1-9][0-9]{0,4}", tunnel) and int(tunnel) <= 65535):
        return False
    if not url:
        return True
    if not re.fullmatch(r"[a-zA-Z0-9:/._~\[\]-]{1,2048}", url):
        return False
    try:
        parts = urllib.parse.urlsplit(url)
        port = parts.port
    except ValueError:
        return False
    host = parts.hostname
    if not host or parts.netloc.endswith(":") or port == 0 or parts.path not in ("", "/"):
        return False
    if host != "::1" and (len(host) > 253 or not all(
            re.fullmatch(r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?", label)
            for label in host.split("."))):
        return False
    authority = "[::1]" if host == "::1" else host
    if parts.netloc.lower() != authority + (f":{port}" if port is not None else ""):
        return False
    if parts.scheme == "https":
        return True
    return parts.scheme == "http" and parts.hostname in ("localhost", "127.0.0.1", "::1")


if __name__ == "__main__":
    sys.exit(0 if valid(os.environ.get("MATRIX_URL", ""), os.environ.get("MATRIX_TUNNEL", "")) else 1)
