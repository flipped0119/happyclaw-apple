#!/usr/bin/env python3
"""Sanitize macOS/Simulator .ips crash reports before uploading as public CI artifacts.

Redacts host home paths, /Users/<username> segments (both raw and JSON-escaped),
and local hostnames while preserving crash signatures, exception details, and stack frames.
"""

from __future__ import annotations

import os
import re
import socket
import subprocess
import sys
from pathlib import Path


def _collect_host_tokens() -> list[str]:
    candidates: set[str] = set()

    def _add(raw: str | None) -> None:
        if not raw:
            return
        val = raw.strip()
        if len(val) >= 3 and val.lower() not in {"localhost", "mac", "local"}:
            candidates.add(val)
            short = val.split(".", 1)[0].strip()
            if len(short) >= 3 and short.lower() not in {"localhost", "mac", "local"}:
                candidates.add(short)

    _add(socket.gethostname())
    for key in ("ComputerName", "LocalHostName", "HostName"):
        try:
            proc = subprocess.run(
                ["scutil", "--get", key],
                capture_output=True,
                text=True,
                timeout=2,
                check=False,
            )
            if proc.returncode == 0:
                _add(proc.stdout)
        except OSError:
            pass

    for extra in os.environ.get("SANITIZE_EXTRA_HOSTS", "").splitlines():
        _add(extra)

    return sorted(candidates, key=len, reverse=True)


def sanitize_text(text: str, home: str | None = None, host_tokens: list[str] | None = None) -> str:
    result = text

    resolved_home = home if home is not None else os.environ.get("HOME", "")
    if resolved_home and resolved_home != "/":
        trimmed = resolved_home.rstrip("/")
        result = result.replace(trimmed, "<REDACTED_HOME>")
        escaped = trimmed.replace("/", r"\/")
        result = result.replace(escaped, "<REDACTED_HOME>")

    result = re.sub(r"(?<!\w)/Users/[^/\s\"\\]+", "/Users/<REDACTED>", result)
    result = re.sub(r"(?<!\w)\\/Users\\/[^/\s\"\\]+", r"\/Users\/<REDACTED>", result)

    tokens = host_tokens if host_tokens is not None else _collect_host_tokens()
    for token in tokens:
        pattern = re.compile(r"(?<![A-Za-z0-9_])" + re.escape(token) + r"(?![A-Za-z0-9_])", re.IGNORECASE)
        result = pattern.sub("<REDACTED_HOST>", result)

    return result


def main(argv: list[str]) -> int:
    if len(argv) != 3:
        sys.stderr.write("Usage: sanitize_crash_report.py <input.ips> <output.ips>\n")
        return 2
    src = Path(argv[1])
    dst = Path(argv[2])
    raw = src.read_text(encoding="utf-8", errors="replace")
    sanitized = sanitize_text(raw)
    dst.parent.mkdir(parents=True, exist_ok=True)
    dst.write_text(sanitized, encoding="utf-8")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
