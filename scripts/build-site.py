#!/usr/bin/env python3
"""Build the web page: copy site/ and put the latest releases from CHANGELOG.md into it.

usage: scripts/build-site.py <output dir>      e.g. build/site
Preview: python3 -m http.server -d build/site
"""
import datetime
import html
import pathlib
import re
import shutil
import sys

RELEASES = 3
MARKER = "<!-- changelog: filled in by scripts/build-site.py -->"


def inline(text):
    text = html.escape(text, quote=False)
    text = re.sub(r"`([^`]+)`", r"<code>\1</code>", text)
    text = re.sub(r"\*\*(.+?)\*\*", r"<strong>\1</strong>", text)
    return re.sub(r"\[([^\]]+)\]\((https?://[^)\s\"]+)\)", r'<a href="\2">\1</a>', text)


def blocks(body):
    """Headings, bullets and paragraphs, with their wrapped lines joined."""
    kind, lines = None, []
    for line in body.splitlines() + [""]:
        starts = "h" if line.startswith("### ") else "li" if line.startswith("- ") else None
        if starts or not line.strip():
            if lines:
                yield kind, " ".join(lines)
            kind, lines = starts, [line.split(" ", 1)[1].strip()] if starts else []
        else:
            kind = kind or "p"
            lines.append(line.strip())


def release_html(version, date, body):
    day = datetime.date.fromisoformat(date)
    out = [f'<article class="release"><h3>{version}</h3>'
           f'<time datetime="{date}">{day.day} {day:%B %Y}</time><div>']
    in_list = False
    for kind, text in blocks(body):
        if in_list != (kind == "li"):
            out.append("</ul>" if in_list else "<ul>")
            in_list = not in_list
        tag = "h4" if kind == "h" else kind
        out.append(f"<{tag}>{inline(text)}</{tag}>")
    if in_list:
        out.append("</ul>")
    return "\n".join(out + ["</div></article>"])


def main():
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    root = pathlib.Path(__file__).resolve().parent.parent
    out = pathlib.Path(sys.argv[1])
    changelog = (root / "CHANGELOG.md").read_text(encoding="utf-8")
    changelog = re.sub(r"^\[[^\]]+\]: .*$", "", changelog, flags=re.M)
    found = re.findall(r"^## \[(\d[^\]]*)\] - (\d{4}-\d\d-\d\d)\n(.*?)(?=^## |\Z)", changelog, re.M | re.S)
    if not found:
        sys.exit("no releases found in CHANGELOG.md")
    shutil.copytree(root / "site", out, dirs_exist_ok=True)
    page = (out / "index.html").read_text(encoding="utf-8")
    if page.count(MARKER) != 1:
        sys.exit(f"site/index.html must contain once: {MARKER}")
    releases = "\n".join(release_html(*r) for r in found[:RELEASES])
    (out / "index.html").write_text(page.replace(MARKER, releases), encoding="utf-8")


main()
