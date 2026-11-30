#!/usr/bin/env python3
"""Renders the install and setup guide in README.md as one self-contained HTML page.

The page is what the disk image carries as "Read Me First.html" (scripts/package-dmg.sh), so that a person who
has only the image can install and set up FlashDrive. README.md stays the only source of the guide's text.

Kept from the README: the title with the paragraphs under it, and every section from "## What you need" up to,
not including, "## Build from source".

Links:
  - https:// (and http://) links, and bare addresses in the text, stay clickable;
  - links to a heading inside the kept part become in-page links;
  - links to a heading outside it are rendered as plain text: “<label>” in README.md;
  - links to files of the repository (docs/..., the Releases page) are rendered as their label, as plain text.
A note at the top names the version, says that the page is made from the README, and that the documents it names
are in the project's repository.

The page has inline CSS only: no script, no remote stylesheet, font or image. It reads in light and dark
appearance and when printed.

Markdown handled (what the README uses): ATX headings (#, ##, ###, ####), paragraphs, "- " and "1. " lists,
nested, with continuation paragraphs, fenced code blocks (```), pipe tables, `code spans`, **bold**, *italic*,
[links](target) and bare https:// addresses. Anything else in the kept part (quotes with ">", raw HTML, "*" or "+"
lists, indented code, rules, setext headings, images, reference links, underscore emphasis, backslash escapes,
hard line breaks, lazy continuation lines, a heading before "## What you need", a link in a heading, closing '#'s,
'***', '~~', a '(' right after a bare address, an item other than "1." interrupting a paragraph, control
characters...) stops the script with exit status 1 and the README line it is on, and so does any Markdown marker
that would be left in the page's text, and a page whose tags do not nest or that has a link inside a link.

The version: the kept part must name the disk image 'FlashDrive-<version>.dmg', and no other, and say
'version <version>', or the script stops; scripts/test_render_guide.py checks the README against MARKETING_VERSION
in project.yml, so raising the version without the README fails scripts/lint.sh.

Python 3 standard library only.
Usage: scripts/render-guide.py --version <version> [--readme README.md] [--output <file>]   (default: stdout)
"""

import argparse
import html
import html.parser
import os
import re
import sys
import unicodedata

FIRST_SECTION = "What you need"
END_SECTION = "Build from source"

NOTE = ("This guide belongs to FlashDrive {version}. It is made from the project's README. The documents it names, "
        "such as docs/SETUP.md and README.md, are in the project's repository; the person who gave you the app "
        "can share them.")


class GuideError(Exception):
    """A construct the renderer does not handle, or text that would be broken. Names the README line (0: the
    finished page; None: the command line)."""

    def __init__(self, line, message):
        prefix = f"README.md:{line}: " if line else ("the rendered page: " if line == 0 else "")
        super().__init__(prefix + message)
        self.line = line


# ---------------------------------------------------------------- headings and anchors

def slug(text):
    """GitHub's anchor for a heading: lower case, punctuation dropped, spaces to hyphens."""
    text = re.sub(r"[`*]", "", text)
    text = re.sub(r"\[([^\]]*)\]\([^)]*\)", r"\1", text)
    text = text.strip().lower()
    kept = []
    for ch in text:
        if ch in "-_ " or unicodedata.category(ch)[0] in "LN":
            kept.append(ch)
    return "".join(kept).replace(" ", "-")


HEADING = re.compile(r"^(#{1,6})[ \t]+(.+?)[ \t]*$")


def all_anchors(lines):
    """Every heading's GitHub anchor in the whole README (outside fenced blocks), with duplicates numbered."""
    anchors = {}
    seen = {}
    in_fence = False
    for text in lines:
        if text.lstrip().startswith("```"):
            in_fence = not in_fence
            continue
        m = None if in_fence else HEADING.match(text)
        if m:
            base = slug(m.group(2))
            n = seen.get(base, 0)
            seen[base] = n + 1
            anchor = base if n == 0 else f"{base}-{n}"
            anchors[anchor] = m.group(2)
    return anchors


def kept_part(lines):
    """(line number, text) pairs of the title, its paragraphs and the sections the guide keeps."""
    if not lines or not re.match(r"^# \S", lines[0]):
        raise GuideError(1, "the README must start with its title, '# <name>'")
    try:
        start = lines.index(f"## {FIRST_SECTION}")
    except ValueError:
        raise GuideError(1, f"no section '## {FIRST_SECTION}'") from None
    try:
        end = lines.index(f"## {END_SECTION}")
    except ValueError:
        raise GuideError(1, f"no section '## {END_SECTION}'") from None
    if end < start:
        raise GuideError(end + 1, f"'## {END_SECTION}' comes before '## {FIRST_SECTION}'")
    in_fence = False
    for i in range(1, start):
        if lines[i].lstrip().startswith("```"):
            in_fence = not in_fence
        elif not in_fence and HEADING.match(lines[i]):
            raise GuideError(i + 1, f"a heading before '## {FIRST_SECTION}' is not handled: the guide keeps only "
                                    "the title's paragraphs before that section")
    return [(i + 1, lines[i]) for i in range(end)]


def check_characters(kept):
    """Stops on a NUL or another control character (a tab is checked where it matters, in the indentation)."""
    for lineno, text in kept:
        for ch in text:
            if ch != "\t" and unicodedata.category(ch) == "Cc":
                raise GuideError(lineno, f"a control character (U+{ord(ch):04X}) is not handled")


DMG_NAME = re.compile(r"FlashDrive-([0-9]+(?:\.[0-9]+)*)\.dmg")
# "version" and the number may be on two lines of one paragraph: a line wrap between them is a space in the page.
VERSION_WORDS = re.compile(r"(?<![\w-])version(?: +| *\n[ \t]*)([0-9]+(?:\.[0-9]+)*)(?![\w-])")


def check_version_named(kept, version):
    """The kept part must name the disk image of this version, 'FlashDrive-<version>.dmg', and no other, and say
    'version <version>': the guide travels inside that image and must not name another one."""
    named = False
    for lineno, text in kept:
        for m in DMG_NAME.finditer(text):
            if m.group(1) != version:
                raise GuideError(lineno, f"the README names the disk image '{m.group(0)}', but the app's version "
                                         f"is {version}: write 'FlashDrive-{version}.dmg'")
            named = True
    if not named:
        raise GuideError(1, f"the README's guide never names the disk image 'FlashDrive-{version}.dmg'")
    joined = "\n".join(text for _, text in kept)
    starts = []
    offset = 0
    for lineno, text in kept:
        starts.append((offset, lineno))
        offset += len(text) + 1
    said = [(max(lineno for start, lineno in starts if start <= m.start()), m.group(1))
            for m in VERSION_WORDS.finditer(joined)]
    if not any(v == version for _, v in said):
        if said:
            raise GuideError(said[0][0], f"the README says 'version {said[0][1]}', but the app's version is "
                                         f"{version}: the guide must say 'version {version}'")
        raise GuideError(1, f"the README's guide never says 'version {version}'")


# ---------------------------------------------------------------- blocks

LIST_ITEM = re.compile(r"^(-|\d{1,9}\.)( +)(\S.*)$")
FENCE = re.compile(r"^```([A-Za-z0-9_-]*)\s*$")


def indent_of(text):
    return len(text) - len(text.lstrip(" "))


def check_block_start(lineno, text):
    """Stops on a block construct the renderer does not handle."""
    if "\t" in text[: indent_of(text) + 1]:
        raise GuideError(lineno, "a tab in the indentation is not handled; use spaces")
    stripped = text.strip()
    if text.startswith(" "):
        raise GuideError(lineno, "an indented line that continues no list item (indented code or stray "
                                 "indentation) is not handled")
    if stripped.startswith(">"):
        raise GuideError(lineno, "a quote block ('>') is not handled")
    if stripped.startswith("<"):
        raise GuideError(lineno, "raw HTML is not handled")
    if stripped.startswith("~~~"):
        raise GuideError(lineno, "a '~~~' fence is not handled; use ```")
    if re.match(r"^([-*_])( *\1){2,}$", stripped):
        raise GuideError(lineno, "a horizontal rule is not handled")
    if re.match(r"^[*+] ", stripped):
        raise GuideError(lineno, "a list with '*' or '+' markers is not handled; use '- '")


def parse_blocks(lines, depth=0):
    """Parses (line number, text) pairs, already de-indented to their container, into blocks."""
    blocks = []
    i = 0
    n = len(lines)
    while i < n:
        lineno, text = lines[i]
        if not text.strip():
            i += 1
            continue
        check_block_start(lineno, text)
        if text.startswith("```"):
            m = FENCE.match(text)
            if not m:
                raise GuideError(lineno, "a fence must be ``` with at most a language name")
            body = []
            i += 1
            while i < n and not lines[i][1].startswith("```"):
                body.append(lines[i][1])
                i += 1
            if i == n:
                raise GuideError(lineno, "this fenced code block is never closed")
            if lines[i][1].strip() != "```":
                raise GuideError(lines[i][0], "a closing fence must be ``` alone")
            blocks.append(("code", lineno, body))
            i += 1
            continue
        if text.startswith("#"):
            m = HEADING.match(text)
            if not m or len(m.group(1)) > 4:
                raise GuideError(lineno, "only headings '# ' to '#### ' are handled")
            if depth > 0:
                raise GuideError(lineno, "a heading inside a list is not handled")
            if re.search(r"(^|[ \t])#+$", m.group(2)):
                raise GuideError(lineno, "a heading with a closing '#' sequence is not handled; leave it out")
            outside_code = re.sub(r"`[^`]*`", "", m.group(2))
            if "[" in outside_code or re.search(r"https?://", outside_code):
                raise GuideError(lineno, "a link in a heading is not handled: the heading is a link to itself")
            blocks.append(("heading", lineno, len(m.group(1)), m.group(2)))
            i += 1
            continue
        if text.startswith("|"):
            rows = []
            while i < n and lines[i][1].startswith("|"):
                rows.append(lines[i])
                i += 1
            blocks.append(parse_table(rows))
            continue
        if LIST_ITEM.match(text):
            block, i = parse_list(lines, i, depth)
            blocks.append(block)
            continue
        # A paragraph: up to a blank line, or a list item that interrupts it.
        para = []
        while i < n and lines[i][1].strip():
            lno, t = lines[i]
            item = LIST_ITEM.match(t) if para else None
            if item:
                if item.group(1) == "-" or int(item.group(1)[:-1]) == 1:
                    break
                raise GuideError(lno, "an ordered item other than '1.' cannot interrupt a paragraph (GitHub keeps "
                                      "the line in the paragraph); put a blank line before it, or reword the line")
            if para:
                if t.startswith(("```", "#", "|", ">", "<", "~~~")):
                    raise GuideError(lno, "a block starts inside a paragraph; put a blank line before it")
                if re.match(r"^ *(=+|-+) *$", t):
                    raise GuideError(lno, "a setext heading (a line of '=' or '-') is not handled")
            para.append((lno, t))
            i += 1
        blocks.append(("para", para[0][0], para))
    return blocks


def parse_list(lines, i, depth):
    first = LIST_ITEM.match(lines[i][1])
    first_line = lines[i][0]
    ordered = first.group(1) != "-"
    start = int(first.group(1)[:-1]) if ordered else 1
    items = []
    n = len(lines)
    while i < n:
        lineno, text = lines[i]
        m = LIST_ITEM.match(text)
        if not m or (m.group(1) != "-") != ordered:
            break
        if len(m.group(2)) != 1:
            raise GuideError(lineno, "a list marker must be followed by exactly one space")
        column = len(m.group(1)) + 1
        body = [(lineno, m.group(3))]
        i += 1
        while i < n:
            lno, t = lines[i]
            if not t.strip():
                # A blank line: the item goes on only if an indented line follows.
                j = i
                while j < n and not lines[j][1].strip():
                    j += 1
                if j < n and indent_of(lines[j][1]) >= column:
                    body.extend((lines[k][0], "") for k in range(i, j))
                    i = j
                    continue
                break
            if indent_of(t) >= column:
                body.append((lno, t[column:]))
                i += 1
                continue
            if LIST_ITEM.match(t) and indent_of(t) == 0:
                break
            raise GuideError(lno, f"a line inside a list item must be indented by {column} spaces "
                                  "(lazy continuation lines are not handled)")
        items.append((lineno, parse_blocks(body, depth + 1)))
        # Blank lines between sibling items.
        j = i
        while j < n and not lines[j][1].strip():
            j += 1
        if j < n and j > i and LIST_ITEM.match(lines[j][1]) and \
                (LIST_ITEM.match(lines[j][1]).group(1) != "-") == ordered:
            i = j
    return ("list", first_line, ordered, start, items), i


def split_row(lineno, text):
    if not text.rstrip().endswith("|"):
        raise GuideError(lineno, "a table row must start and end with '|'")
    if "`" in text and re.search(r"`[^`]*\|[^`]*`", text):
        raise GuideError(lineno, "a '|' inside a code span in a table is not handled")
    if "\\|" in text:
        raise GuideError(lineno, "an escaped '|' in a table is not handled")
    return [cell.strip() for cell in text.strip()[1:-1].split("|")]


def parse_table(rows):
    if len(rows) < 2:
        raise GuideError(rows[0][0], "a table needs a header row and a '|---|' row")
    header = split_row(*rows[0])
    delimiter = split_row(*rows[1])
    if not all(re.match(r"^:?-{3,}:?$", cell) for cell in delimiter) or len(delimiter) != len(header):
        raise GuideError(rows[1][0], "the second row of a table must be '|---|' cells, one per column")
    if any(cell.startswith(":") or cell.endswith(":") for cell in delimiter):
        raise GuideError(rows[1][0], "column alignment (':') in a table is not handled")
    body = []
    for lineno, text in rows[2:]:
        cells = split_row(lineno, text)
        if len(cells) != len(header):
            raise GuideError(lineno, f"this table row has {len(cells)} cells, the header {len(header)}")
        body.append((lineno, cells))
    return ("table", rows[0][0], (rows[0][0], header), body)


# ---------------------------------------------------------------- inline text

LINK = re.compile(r"\[([^\[\]]*)\]\(([^()\s]*)\)")
BARE_URL = re.compile(r"https?://[^\s<>()\[\]`*]+")


class Inline:
    """Renders one paragraph, item text, cell or heading. Its source lines are joined with newlines, so an offset
    in the joined text gives back the README line."""

    def __init__(self, renderer, pieces):
        self.renderer = renderer
        self.pieces = pieces  # [(line number, text)]
        self.text = "\n".join(t.strip() for _, t in pieces)
        self.starts = []
        offset = 0
        for lineno, t in pieces:
            self.starts.append((offset, lineno))
            offset += len(t.strip()) + 1

    def line_at(self, offset):
        line = self.pieces[0][0]
        for start, lineno in self.starts:
            if start <= offset:
                line = lineno
        return line

    def fail(self, offset, message):
        raise GuideError(self.line_at(offset), message)

    def render(self):
        for lineno, t in self.pieces:
            if t.endswith("  ") or t.endswith("\\"):
                raise GuideError(lineno, "a hard line break (two spaces or '\\' at the end) is not handled")
        return self.render_span(self.text, 0)

    def render_span(self, text, base):
        """Code spans and links become placeholders, the rest is escaped, emphasis applied, checked, restored."""
        out = []
        held = []
        held_breaks = []  # line breaks of the source each placeholder stands for
        i = 0
        while i < len(text):
            ch = text[i]
            if ch == "`":
                if text.startswith("``", i):
                    self.fail(base + i, "a code span with more than one backtick is not handled")
                end = text.find("`", i + 1)
                if end < 0:
                    self.fail(base + i, "this code span is never closed")
                code = text[i + 1:end].replace("\n", " ")
                held.append(f"<code>{html.escape(code, quote=False)}</code>")
                held_breaks.append(text.count("\n", i, end))
                out.append(f"\x00{len(held) - 1}\x00")
                i = end + 1
                continue
            if ch == "!" and text.startswith("![", i):
                self.fail(base + i, "an image is not handled")
            if ch == "[":
                m = LINK.match(text, i)
                if not m:
                    self.fail(base + i, "a '[' that starts no [label](target) link is not handled "
                                        "(reference links, nested brackets or a bare '[')")
                held.append(self.render_link(m, base))
                held_breaks.append(text.count("\n", i, m.end()))
                out.append(f"\x00{len(held) - 1}\x00")
                i = m.end()
                continue
            if ch == "]":
                self.fail(base + i, "a ']' outside a link is not handled")
            m = BARE_URL.match(text, i) if ch == "h" else None
            if m and (i == 0 or not (text[i - 1].isalnum() or text[i - 1] in "/")):
                if text.startswith("(", m.end()):
                    self.fail(base + i, "a '(' right after a bare address is not handled (GitHub keeps it in the "
                                        "address); use [label](address) without parentheses in the address")
                url = m.group(0).rstrip(".,;:!?")
                held.append(f'<a class="bare" href="{html.escape(url)}">{html.escape(url, quote=False)}</a>')
                held_breaks.append(0)
                out.append(f"\x00{len(held) - 1}\x00")
                i += len(url)
                continue
            if ch == "\\":
                self.fail(base + i, "a backslash escape is not handled")
            if ch == "<" and re.match(r"<[A-Za-z/!]", text[i:i + 2]):
                self.fail(base + i, "raw HTML is not handled")
            if ch == "&" and re.match(r"&(#\d+|#x[0-9a-fA-F]+|[A-Za-z]+);", text[i:]):
                self.fail(base + i, "an HTML entity is not handled; write the character itself")
            out.append(ch)
            i += 1
        joined = "".join(out)
        for marker, why in (("***", "'***' (bold and italic at once) is not handled; use **bold** or *italic*"),
                            ("~~", "strikethrough ('~~') is not handled")):
            if marker in joined:
                self.fail(base + self.find_plain(text, marker), why)
        strike = self.single_tilde_strike(joined)
        if strike is not None:
            self.fail(base + self.line_start(text, joined, strike, held_breaks),
                      "strikethrough ('~') is not handled: GitHub strikes through the text between this '~' and "
                      "a later one; put the '~' in `code`, or a space after it")
        # Offsets for messages: placeholders are short, so map a position back approximately through the
        # plain text, which keeps line breaks where they were.
        escaped = html.escape(joined, quote=False)
        escaped = self.emphasis(escaped, text, base)
        self.check_emphasis_nests(escaped, text, base, held_breaks)
        if re.search(r"(?<![A-Za-z0-9])_", joined):
            self.fail(base + self.find_plain(text, "_"), "underscore emphasis is not handled; use '*'")
        for marker, why in (("*", "an unmatched '*' (bold or italic)"), ("`", "a backtick"),
                            ("](", "a '](' link marker")):
            if marker in escaped:
                self.fail(base + self.find_plain(text, marker), f"{why} would be left in the page")
        for line in joined.split("\n"):
            if line.startswith(("#", "|", ">")):
                self.fail(base + text.find(line), f"a line starting with '{line[0]}' would be left in the page")
        return re.sub("\x00(\\d+)\x00", lambda m: held[int(m.group(1))], escaped)

    @staticmethod
    def line_start(text, rendered, pos, held_breaks):
        """The offset in text of the start of the line that holds rendered[pos]. rendered keeps the line breaks of
        text, except those inside a code span or link, which held_breaks counts for each placeholder."""
        before = rendered[:pos]
        breaks = before.count("\n") + sum(held_breaks[int(n)] for n in re.findall("\x00(\\d+)\x00", before))
        offset = 0
        for _ in range(breaks):
            offset = text.index("\n", offset) + 1
        return offset

    @staticmethod
    def single_tilde_strike(joined):
        """The offset of a '~' that could open a strikethrough on GitHub: it is followed by a non-space and a later
        '~' follows a non-space. Code spans and addresses are placeholders by now, so their tildes do not count."""
        for i, ch in enumerate(joined):
            if ch == "~" and i + 1 < len(joined) and not joined[i + 1].isspace():
                for j in range(i + 2, len(joined)):
                    if joined[j] == "~" and not joined[j - 1].isspace():
                        return i
        return None

    def check_emphasis_nests(self, escaped, text, base, held_breaks):
        """Stops, naming the line, when '*' and '**' overlap, as in '**a *b** c*': their tags would not nest."""
        open_tags = []
        for m in re.finditer(r"<(/?)(strong|em)>", escaped):
            if not m.group(1):
                open_tags.append(m.group(2))
            elif open_tags and open_tags[-1] == m.group(2):
                open_tags.pop()
            else:
                self.fail(base + self.line_start(text, escaped, m.start(), held_breaks),
                          f"emphasis does not nest: </{m.group(2)}> would close "
                          f"{'<' + open_tags[-1] + '>' if open_tags else 'nothing'}; close the inner '*' or '**' "
                          "before the outer one")

    @staticmethod
    def find_plain(text, marker):
        """The offset of marker in text outside code spans, or 0."""
        inside = False
        for i, ch in enumerate(text):
            if ch == "`":
                inside = not inside
            elif not inside and text.startswith(marker, i):
                return i
        return 0

    def emphasis(self, escaped, text, base):
        def strong(m):
            return f"<strong>{m.group(1)}</strong>"

        def em(m):
            return f"<em>{m.group(1)}</em>"
        escaped = re.sub(r"\*\*(?=\S)(.+?)(?<=\S)\*\*", strong, escaped, flags=re.S)
        escaped = re.sub(r"(?<![\w*])\*(?=[^\s*])([^*]+?)(?<=[^\s*])\*(?![\w*])", em, escaped, flags=re.S)
        return escaped

    def render_link(self, m, base):
        label, target = m.group(1), m.group(2)
        label_html = self.render_span(label, base + m.start() + 1)
        renderer = self.renderer
        if re.match(r"^https?://", target):
            return f'<a href="{html.escape(target)}">{label_html}</a>'
        if target.startswith("#"):
            anchor = target[1:]
            if anchor in renderer.kept_anchors:
                return f'<a href="#{html.escape(anchor)}">{label_html}</a>'
            if anchor in renderer.readme_anchors:
                return f"“{label_html}” in README.md"
            self.fail(base + m.start(), f"the link target '{target}' is no heading of the README")
        if target.startswith("../../releases"):
            return label_html
        if re.match(r"^[A-Za-z][A-Za-z0-9+.-]*:", target):
            self.fail(base + m.start(), f"a link to '{target}' is not handled (only https:// and http://)")
        path = target.split("#", 1)[0]
        if not path or not os.path.exists(os.path.join(renderer.root, path)):
            self.fail(base + m.start(), f"the link target '{target}' is no file of the repository")
        return label_html


# ---------------------------------------------------------------- the page

CSS = """
:root { color-scheme: light dark; --fg: #1d1d1f; --bg: #ffffff; --muted: #5a5a60; --line: #d2d2d7;
        --code-bg: #f2f2f5; --link: #0a5ecc; --note-bg: #fff6d6; --note-line: #e3c25a; }
@media (prefers-color-scheme: dark) {
  :root { --fg: #f2f2f5; --bg: #1c1c1e; --muted: #aeaeb4; --line: #48484e; --code-bg: #2c2c30;
          --link: #6cb2ff; --note-bg: #3a3218; --note-line: #8a7330; }
}
html { background: var(--bg); color: var(--fg); }
body { margin: 0; font: 16px/1.55 -apple-system, BlinkMacSystemFont, "Helvetica Neue", Helvetica, Arial,
       sans-serif; }
main { max-width: 46em; margin: 0 auto; padding: 2em 1.25em 4em; }
h1, h2, h3, h4 { line-height: 1.25; margin: 1.6em 0 0.5em; }
h1 { font-size: 2em; margin-top: 0.3em; }
h2 { font-size: 1.45em; border-bottom: 1px solid var(--line); padding-bottom: 0.2em; }
h3 { font-size: 1.2em; }
h4 { font-size: 1.05em; }
h1 a, h2 a, h3 a, h4 a { color: inherit; text-decoration: none; }
h1 a:hover::after, h2 a:hover::after, h3 a:hover::after, h4 a:hover::after { content: " #"; color: var(--muted); }
a { color: var(--link); }
p { margin: 0.6em 0; }
ul, ol { padding-left: 1.6em; margin: 0.6em 0; }
li { margin: 0.25em 0; }
li > p:first-child { margin-top: 0; }
li > p:last-child { margin-bottom: 0; }
code { font: 0.9em/1.4 ui-monospace, "SF Mono", Menlo, Monaco, monospace; background: var(--code-bg);
       border-radius: 4px; padding: 0.1em 0.3em; overflow-wrap: anywhere; }
pre { background: var(--code-bg); border: 1px solid var(--line); border-radius: 6px; padding: 0.8em 1em;
      overflow-x: auto; }
pre code { background: none; padding: 0; font-size: 0.85em; overflow-wrap: normal; }
table { border-collapse: collapse; margin: 0.8em 0; width: 100%; }
th, td { border: 1px solid var(--line); padding: 0.4em 0.6em; text-align: left; vertical-align: top; }
th { background: var(--code-bg); }
.note { background: var(--note-bg); border-left: 4px solid var(--note-line); padding: 0.7em 1em;
        border-radius: 4px; }
nav { border: 1px solid var(--line); border-radius: 6px; padding: 0.4em 1.2em 0.6em; margin: 1.2em 0 2em; }
nav h2 { font-size: 1.1em; border: none; margin: 0.6em 0 0.3em; }
nav ul { list-style: none; margin: 0.2em 0; padding-left: 0; }
nav ul ul { padding-left: 1.4em; }
nav li { margin: 0.1em 0; }
@media print {
  :root { --fg: #000000; --bg: #ffffff; --muted: #444444; --line: #999999; --code-bg: #f0f0f0;
          --link: #000000; --note-bg: #ffffff; --note-line: #777777; }
  body { font-size: 11pt; }
  main { max-width: none; padding: 0; }
  pre { white-space: pre-wrap; overflow-wrap: anywhere; overflow: visible; }
  pre, table, tr, .note { break-inside: avoid; }
  h1, h2, h3, h4 { break-after: avoid; }
  a[href^="http"]:not(.bare)::after { content: " (" attr(href) ")"; font-size: 0.85em; color: var(--muted); }
  nav { break-after: page; }
}
"""


class Renderer:
    def __init__(self, readme_text, version, root):
        if not re.fullmatch(r"[0-9]+(\.[0-9]+)*", version):
            raise GuideError(None, f"--version {version!r} is not like 1.2.3")
        self.version = version
        self.root = root
        lines = readme_text.split("\n")
        self.readme_anchors = all_anchors(lines)
        self.kept = kept_part(lines)
        check_characters(self.kept)
        check_version_named(self.kept, version)
        self.blocks = parse_blocks(self.kept)
        self.kept_anchors = {}
        self.toc = []
        seen = {}
        for block in self.blocks:
            if block[0] == "heading":
                base = slug(block[3])
                n = seen.get(base, 0)
                seen[base] = n + 1
                anchor = base if n == 0 else f"{base}-{n}"
                self.kept_anchors[anchor] = block[3]

    def inline(self, pieces):
        return Inline(self, pieces).render()

    def render_blocks(self, blocks, out):
        seen = {}
        for block in blocks:
            kind = block[0]
            if kind == "heading":
                _, lineno, level, text = block
                base = slug(text)
                n = seen.get(base, 0)
                seen[base] = n + 1
                anchor = base if n == 0 else f"{base}-{n}"
                body = self.inline([(lineno, text)])
                out.append(f'<h{level} id="{anchor}"><a href="#{anchor}">{body}</a></h{level}>')
                if level == 1:
                    out.append(f'<p class="note">{html.escape(NOTE.format(version=self.version), quote=False)}</p>')
                    out.append("\x00TOC\x00")
                elif level in (2, 3):
                    self.toc.append((level, anchor, body))
            elif kind == "para":
                out.append(f"<p>{self.inline(block[2])}</p>")
            elif kind == "code":
                body = "\n".join(block[2])
                out.append(f"<pre><code>{html.escape(body, quote=False)}</code></pre>")
            elif kind == "list":
                _, _, ordered, start, items = block
                tag = "ol" if ordered else "ul"
                out.append(f'<{tag} start="{start}">' if ordered and start != 1 else f"<{tag}>")
                for _, item_blocks in items:
                    inner = []
                    self.render_blocks(item_blocks, inner)
                    # A first paragraph of an item is its text, not a separate block.
                    if inner and inner[0].startswith("<p>") and len([b for b in item_blocks if b[0] == "para"]) == 1:
                        inner[0] = inner[0][3:-4]
                    out.append("<li>" + "\n".join(inner) + "</li>")
                out.append(f"</{tag}>")
            elif kind == "table":
                _, _, (hline, header), rows = block
                out.append("<table>")
                out.append("<thead><tr>" + "".join(f"<th>{self.inline([(hline, c)])}</th>" for c in header)
                           + "</tr></thead>")
                out.append("<tbody>")
                for lineno, cells in rows:
                    out.append("<tr>" + "".join(f"<td>{self.inline([(lineno, c)])}</td>" for c in cells) + "</tr>")
                out.append("</tbody></table>")
            else:  # pragma: no cover
                raise GuideError(block[1], f"unknown block {kind}")

    def toc_html(self):
        parts = ["<nav>", "<h2>Contents</h2>", "<ul>"]
        open_sub = False
        for level, anchor, body in self.toc:
            if level == 2:
                if open_sub:
                    parts.append("</ul></li>")
                    open_sub = False
                elif len(parts) > 3:
                    parts.append("</li>")
                parts.append(f'<li><a href="#{anchor}">{body}</a>')
            else:
                if not open_sub:
                    parts.append("<ul>")
                    open_sub = True
                parts.append(f'<li><a href="#{anchor}">{body}</a></li>')
        parts.append("</ul></li>" if open_sub else "</li>")
        parts.extend(["</ul>", "</nav>"])
        return "\n".join(parts)

    def render(self):
        out = []
        self.render_blocks(self.blocks, out)
        title_text = self.kept[0][1][2:].strip()
        body = "\n".join(out).replace("\x00TOC\x00", self.toc_html())
        page = "\n".join([
            "<!DOCTYPE html>",
            '<html lang="en">',
            "<head>",
            '<meta charset="utf-8">',
            '<meta name="viewport" content="width=device-width, initial-scale=1">',
            '<meta name="color-scheme" content="light dark">',
            f"<title>{html.escape(title_text, quote=False)} {self.version}: install and setup guide</title>",
            "<style>" + CSS + "</style>",
            "</head>",
            "<body>",
            "<main>",
            body,
            "</main>",
            "</body>",
            "</html>",
            "",
        ])
        check_page(page)
        return page


# ---------------------------------------------------------------- the last check, on the page itself

VOID_TAGS = ("area", "base", "br", "col", "embed", "hr", "img", "input", "link", "meta", "source", "track", "wbr")


class _Text(html.parser.HTMLParser):
    """Collects the page's text outside <code>, <pre> and <style>, and the tags it uses. Stops if a tag is closed
    out of order or never, or if a link is inside a link."""

    def __init__(self):
        super().__init__(convert_charrefs=True)
        self.depth = 0
        self.text = []
        self.tags = []
        self.open = []

    def handle_starttag(self, tag, attrs):
        self.tags.append((tag, dict(attrs)))
        if tag in ("code", "pre", "style"):
            self.depth += 1
        if tag == "a" and "a" in self.open:
            raise GuideError(0, f"a link inside a link, at <{'><'.join(self.open)}><a>")
        if tag not in VOID_TAGS:
            self.open.append(tag)

    def handle_endtag(self, tag):
        if not self.open or self.open[-1] != tag:
            raise GuideError(0, f"the page's tags do not nest: </{tag}> closes "
                                f"{'<' + self.open[-1] + '>' if self.open else 'nothing'}")
        self.open.pop()
        if tag in ("code", "pre", "style"):
            self.depth -= 1

    def close(self):
        super().close()
        if self.open:
            raise GuideError(0, f"the page's tags do not nest: <{'><'.join(self.open)}> never closed")

    def handle_data(self, data):
        if self.depth == 0:
            self.text.append(data)


def check_page(page):
    """Stops if the finished page still holds Markdown markers in its text, or anything not self-contained."""
    parser = _Text()
    parser.feed(page)
    parser.close()
    text = "".join(parser.text)
    for marker in ("**", "`", "](", "*", "[", "]"):
        if marker in text:
            at = text.index(marker)
            raise GuideError(0, f"the page's text still holds '{marker}' near: {text[max(0, at - 40):at + 40]!r}")
    for line in text.split("\n"):
        if line.lstrip().startswith(("#", "|", ">")):
            raise GuideError(0, f"a line of the page's text starts with a Markdown marker: {line.strip()!r}")
    for tag, attrs in parser.tags:
        if tag in ("script", "link", "img", "iframe", "object", "embed", "source", "video", "audio"):
            raise GuideError(0, f"the page must be self-contained, but it has a <{tag}>")
        if any(name.startswith("on") or name in ("src", "srcset") for name in attrs):
            raise GuideError(0, f"the page must be self-contained, but a <{tag}> has {sorted(attrs)}")
        href = attrs.get("href")
        if href is not None and not href.startswith(("#", "https://", "http://")):
            raise GuideError(0, f"a link on the page goes to '{href}', which a reader of the page cannot open")
    if re.search(r"@import|url\(|@font-face", page):
        raise GuideError(0, "the page's CSS must load nothing (no @import, url() or @font-face)")


def render(readme_text, version, root="."):
    return Renderer(readme_text, version, root).render()


def main(argv=None):
    parser = argparse.ArgumentParser(description="Render the README's install and setup guide as one HTML page.")
    parser.add_argument("--version", required=True, help="the app's version, as in the disk image's name")
    parser.add_argument("--readme", default=None, help="the README to read (default: README.md of the repository)")
    parser.add_argument("--output", default="-", help="the file to write (default: stdout)")
    args = parser.parse_args(argv)
    root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    readme = args.readme or os.path.join(root, "README.md")
    with open(readme, encoding="utf-8") as f:
        text = f.read()
    try:
        page = render(text, args.version, os.path.dirname(os.path.abspath(readme)))
    except GuideError as error:
        print(f"error: {error}", file=sys.stderr)
        print("render-guide.py writes no page it cannot render faithfully: change the README, or teach "
              "scripts/render-guide.py the construct and add a check to scripts/test_render_guide.py.",
              file=sys.stderr)
        return 1
    if args.output == "-":
        sys.stdout.write(page)
    else:
        partial = args.output + ".partial"
        with open(partial, "w", encoding="utf-8", newline="\n") as f:
            f.write(page)
        os.replace(partial, args.output)
    return 0


if __name__ == "__main__":
    sys.exit(main())
