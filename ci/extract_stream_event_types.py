#!/usr/bin/env python3
"""Extracts the canonical `StreamEventType` union from HappyClaw server's
`shared/stream-event.ts` and emits `Fixtures/server/stream-event-types.json`
verbatim (RFC-0001 W7 / R0-4.8).

Usage:
    python3 ci/extract_stream_event_types.py <path/to/shared/stream-event.ts> <commit-sha> [branch]
    python3 ci/extract_stream_event_types.py --self-test
"""

from __future__ import annotations

import json
import re
import sys
from pathlib import Path


def extract_event_types(ts_source: str) -> list[str]:
    """Strip TS block/line comments first so semicolons in doc comments cannot
    truncate the union, then extract every string literal member in order."""
    no_block = re.sub(r"/\*.*?\*/", "", ts_source, flags=re.S)
    no_comments = re.sub(r"//[^\n]*", "", no_block)
    match = re.search(r"export\s+type\s+StreamEventType\s*=(.*?);", no_comments, flags=re.S)
    if not match:
        raise ValueError("Could not find `export type StreamEventType = ...;`")
    types = re.findall(r"\|\s*['\"]([a-z0-9_]+)['\"]", match.group(1))
    if not types:
        raise ValueError("Extracted zero StreamEventType values")
    return types


def build_fixture(ts_source: str, commit_sha: str, branch: str = "main") -> dict[str, object]:
    event_types = extract_event_types(ts_source)
    return {
        "_source": (
            f"flipped0119/happyclaw {branch} ({commit_sha}) shared/stream-event.ts "
            "StreamEventType union; extracted verbatim via ci/extract_stream_event_types.py"
        ),
        "commit": commit_sha,
        "extractedBy": (
            f"python3 ci/extract_stream_event_types.py <happyclaw>/shared/stream-event.ts "
            f"{commit_sha} {branch}"
        ),
        "eventTypes": event_types,
    }


def run_self_test() -> None:
    sample = """
    export type StreamEventType =
      | 'text_delta'
      /** Closed; contains semicolon inside doc comment. */
      | 'thinking_end'
      // inline comment | 'not_an_event'
      | 'usage_progress';
    export type Other = | 'ignored_type';
    """
    assert extract_event_types(sample) == ["text_delta", "thinking_end", "usage_progress"]
    payload = build_fixture(sample, "7edbd6a1", "main")
    assert payload["commit"] == "7edbd6a1"
    assert payload["eventTypes"] == ["text_delta", "thinking_end", "usage_progress"]
    print("extract_stream_event_types self-test: passed")


def main(argv: list[str]) -> int:
    if len(argv) == 2 and argv[1] == "--self-test":
        run_self_test()
        return 0
    if len(argv) < 3:
        print(
            "Usage: python3 ci/extract_stream_event_types.py "
            "<path/to/shared/stream-event.ts> <commit-sha> [branch]",
            file=sys.stderr,
        )
        return 2
    source_path = Path(argv[1])
    commit_sha = argv[2]
    branch = argv[3] if len(argv) >= 4 else "main"
    payload = build_fixture(source_path.read_text(encoding="utf-8"), commit_sha, branch)
    print(json.dumps(payload, indent=2, ensure_ascii=False))
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
