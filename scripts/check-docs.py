#!/usr/bin/env python3
"""
Automated documentation quality, consistency, security, and readability guardrail.
Run locally via `make docs-check` or in CI via `.github/workflows/arc-ci-verify.yml`.
"""
from __future__ import annotations

import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parents[1]
LINK_RE = re.compile(r"\[[^\]]*\]\(([^)#\s]+)")
FILE_URI_RE = re.compile(r"file://")
SECRET_RE = re.compile(r"(gh[op]_[A-Za-z0-9_]{16,}|github_pat_[A-Za-z0-9_]{20,})")
TABLE_PIPE_RE = re.compile(r"(?<!\\)\|")

MAX_PROSE_LEN = 340


def check_docs() -> int:
    md_files = [ROOT / "README.md", *sorted((ROOT / "docs").glob("*.md"))]
    errors: list[str] = []
    checked_links = 0
    file_uri_count = 0

    for md in md_files:
        rel = md.relative_to(ROOT)
        text = md.read_text(encoding="utf-8")
        lines = text.splitlines()

        # 1. Zero file:// URIs and zero leaked GitHub tokens
        file_hits = FILE_URI_RE.findall(text)
        if file_hits:
            file_uri_count += len(file_hits)
            errors.append(f"{rel}: found {len(file_hits)} forbidden file:// URI(s)")
        if SECRET_RE.search(text):
            errors.append(f"{rel}: found potential GitHub token pattern")

        # 2. Markdown relative links and images resolve cleanly
        for m in LINK_RE.finditer(text):
            target = m.group(1)
            if target.startswith(("http://", "https://", "mailto:", "#")):
                continue
            checked_links += 1
            if not (md.parent / target).resolve().exists():
                errors.append(f"{rel}: broken relative link -> {target}")

        # 3. Structural Markdown & readability checks (code fences, tables, line length)
        in_code = False
        expected_cols: int | None = None
        for idx, raw in enumerate(lines, 1):
            stripped = raw.strip()
            if stripped.startswith("```"):
                in_code = not in_code
                expected_cols = None
                continue
            if in_code:
                continue

            if stripped.startswith("|") and stripped.endswith("|"):
                cols = len(TABLE_PIPE_RE.findall(stripped)) - 1
                if expected_cols is None:
                    expected_cols = cols
                elif cols != expected_cols:
                    errors.append(f"{rel}:{idx}: table column mismatch ({cols} != {expected_cols})")
                continue

            expected_cols = None
            if stripped.startswith(("![", "http://", "https://")):
                continue
            if len(raw) > MAX_PROSE_LEN:
                errors.append(f"{rel}:{idx}: prose line too long ({len(raw)} > {MAX_PROSE_LEN} chars)")

        if in_code:
            errors.append(f"{rel}: unclosed fenced code block")

    # 4. Slide & capture artifact count consistency
    slide_pngs = sorted((ROOT / "docs" / "diagrams").glob("slide-*.png"))
    capture_pngs = sorted((ROOT / "docs" / "captures").glob("*.png"))

    diag_script = ROOT / "scripts" / "build-handover-diagrams.py"
    if diag_script.exists():
        diag_text = diag_script.read_text(encoding="utf-8")
        if re.search(r"Fig\.\s*\d+\s*/\s*6\b", diag_text):
            errors.append("scripts/build-handover-diagrams.py: stale 'Fig. N / 6' badge found")

    readme_text = (ROOT / "README.md").read_text(encoding="utf-8")
    if f"슬라이드 {len(slide_pngs)}종" not in readme_text:
        errors.append(f"README.md: expected '슬라이드 {len(slide_pngs)}종' matching {len(slide_pngs)} slides")

    handover_text = (ROOT / "docs" / "00-handover-guide.md").read_text(encoding="utf-8")
    if f"**{len(slide_pngs)}장**" not in handover_text:
        errors.append(f"docs/00-handover-guide.md: expected '**{len(slide_pngs)}장**' matching {len(slide_pngs)} slides")
    if f"{len(capture_pngs)}종" not in handover_text:
        errors.append(f"docs/00-handover-guide.md: expected '{len(capture_pngs)}종' matching {len(capture_pngs)} captures")

    evidence_text = (ROOT / "docs" / "04-verification-evidence.md").read_text(encoding="utf-8")
    if f"총 {len(capture_pngs)}종" not in evidence_text:
        errors.append(f"docs/04-verification-evidence.md: expected '총 {len(capture_pngs)}종' matching {len(capture_pngs)} captures")

    print(
        f"checked_files={len(md_files)} checked_links={checked_links} "
        f"slides={len(slide_pngs)} captures={len(capture_pngs)} "
        f"file_uri_count={file_uri_count} errors={len(errors)}"
    )
    if errors:
        for err in errors:
            print(f"ERROR: {err}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(check_docs())
