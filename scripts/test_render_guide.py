#!/usr/bin/env python3
"""Checks of scripts/render-guide.py, Python 3 standard library only. scripts/lint.sh runs them.
Usage: python3 scripts/test_render_guide.py [-v]"""

import contextlib
import importlib.util
import io
import os
import re
import sys
import tempfile
import unittest

sys.dont_write_bytecode = True
HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
_spec = importlib.util.spec_from_file_location("render_guide", os.path.join(HERE, "render-guide.py"))
rg = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(rg)


def doc(body, before="", after=""):
    """A README with the guide's frame around body, which starts on line 7. Line 3 names the image and the version
    that render() passes, as the real README must (FlashDrive-<version>.dmg, "version <version>")."""
    return ("# Thing\n\nIntro text. FlashDrive-1.2.3.dmg is version 1.2.3.\n" + before
            + "\n## What you need\n\n" + body
            + "\n\n## Other\n\nMore.\n\n## Build from source\n\nDeveloper part.\n" + after)


BODY_LINE = 7


def render(body, root=ROOT, **kw):
    return rg.render(doc(body, **kw), "1.2.3", root)


def main_part(page):
    return page.split("<main>", 1)[1].split("</main>", 1)[0]


class Constructs(unittest.TestCase):
    def test_nested_lists_with_continuation_paragraphs(self):
        page = render("- **First.** Text\n  goes on:\n  1. `one`\n  2. two\n\n  A continuation.\n"
                      "- Second.\n\n"
                      "1. Step one.\n"
                      "2. Step two: two points.\n"
                      "   - \"A quote in an item.\"\n"
                      "   - 'Another.'\n\n"
                      "   Click it.\n"
                      "3. Step three.")
        body = main_part(page)
        self.assertIn("<ul>\n<li><p><strong>First.</strong> Text\ngoes on:</p>\n<ol>\n<li><code>one</code></li>\n"
                      "<li>two</li>\n</ol>\n<p>A continuation.</p></li>\n<li>Second.</li>\n</ul>", body)
        self.assertIn("<li><p>Step two: two points.</p>\n<ul>\n<li>\"A quote in an item.\"</li>\n"
                      "<li>'Another.'</li>\n</ul>\n<p>Click it.</p></li>\n<li>Step three.</li>\n</ol>", body)

    def test_ordered_list_start(self):
        self.assertIn('<ol start="3">\n<li>three</li>', render("3. three\n4. four"))

    def test_table(self):
        body = main_part(render("| What | Where |\n|---|---|\n| Logs, *all* | `~/Library/Logs/x/` (`a.json`) |\n"
                                "| A & B | \"C\" |"))
        self.assertIn("<table>\n<thead><tr><th>What</th><th>Where</th></tr></thead>\n<tbody>\n"
                      "<tr><td>Logs, <em>all</em></td><td><code>~/Library/Logs/x/</code> (<code>a.json</code>)"
                      "</td></tr>\n<tr><td>A &amp; B</td><td>\"C\"</td></tr>\n</tbody></table>", body)

    def test_code_spans_and_fenced_blocks(self):
        body = main_part(render("Run `a **b** <c> & https://x.example/d` now.\n\n"
                                "```sh\nV=$(curl -fsS https://x.example/v | awk '{print $2}')\n"
                                "grep \" x\\$\" y && echo **ok** <z>\n# a comment\n```"))
        self.assertIn("<code>a **b** &lt;c&gt; &amp; https://x.example/d</code> now.", body)
        self.assertIn("<pre><code>V=$(curl -fsS https://x.example/v | awk '{print $2}')\n"
                      "grep \" x\\$\" y &amp;&amp; echo **ok** &lt;z&gt;\n# a comment</code></pre>", body)
        self.assertNotIn('href="https://x.example', body)

    def test_bold_and_italic_also_across_lines(self):
        body = main_part(render("A **bold** and *italic* word, **Upload,\nthen quit**, and *the\nmenu*."))
        self.assertIn("A <strong>bold</strong> and <em>italic</em> word, <strong>Upload,\nthen quit</strong>, "
                      "and <em>the\nmenu</em>.", body)

    def test_text_is_escaped(self):
        self.assertIn("<p>APIs &amp; Services → Library, a &lt; b, \"quoted\" and ⌘⇧G.</p>",
                      render("APIs & Services → Library, a < b, \"quoted\" and ⌘⇧G."))

    def test_headings_have_anchors_and_contents(self):
        page = render("Text.\n\n### 1. First step\n\nA.\n\n#### If it fails\n\nB.")
        body = main_part(page)
        self.assertIn('<h1 id="thing"><a href="#thing">Thing</a></h1>', body)
        self.assertIn('<h2 id="what-you-need"><a href="#what-you-need">What you need</a></h2>', body)
        self.assertIn('<h3 id="1-first-step"><a href="#1-first-step">1. First step</a></h3>', body)
        self.assertIn('<h4 id="if-it-fails"><a href="#if-it-fails">If it fails</a></h4>', body)
        nav = body.split("<nav>", 1)[1].split("</nav>", 1)[0]
        self.assertIn('<li><a href="#what-you-need">What you need</a>\n<ul>\n'
                      '<li><a href="#1-first-step">1. First step</a></li>\n</ul></li>', nav)
        self.assertIn('<li><a href="#other">Other</a>', nav)
        self.assertNotIn("if-it-fails", nav)
        # The note and the contents come right after the title.
        self.assertLess(body.index('class="note"'), body.index("<nav>"))
        self.assertLess(body.index("<nav>"), body.index("Intro text."))

    def test_kept_part_only(self):
        page = render("Text.")
        self.assertIn("Intro text.", page)
        self.assertIn("More.", page)
        self.assertNotIn("Build from source", page)
        self.assertNotIn("Developer part.", page)

    def test_note_names_the_version_the_readme_and_the_repository(self):
        note = re.search(r'<p class="note">(.*?)</p>', render("Text.")).group(1)
        self.assertEqual(note, "This guide belongs to FlashDrive 1.2.3. It is made from the project's README. "
                               "The documents it names, such as docs/SETUP.md and README.md, are in the project's "
                               "repository; the person who gave you the app can share them.")

    def test_self_contained(self):
        page = render("A [link](https://example.org/x) and https://example.org/y.")
        self.assertNotRegex(page, r"(?i)<script|<link|<img|\ssrc=|@import|url\(|@font-face")
        self.assertIn("prefers-color-scheme: dark", page)
        self.assertIn("@media print", page)
        self.assertIn('<meta name="color-scheme" content="light dark">', page)

    def test_same_input_same_bytes(self):
        self.assertEqual(render("Text **b**."), render("Text **b**."))


class Links(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        os.makedirs(os.path.join(self.tmp.name, "docs"))
        with open(os.path.join(self.tmp.name, "docs", "SETUP.md"), "w") as f:
            f.write("# Setup\n")

    def tearDown(self):
        self.tmp.cleanup()

    def test_web_links_stay_clickable_also_bare_addresses(self):
        body = main_part(render("See [Google's help page](https://support.example.com/a?b=1&c=2), or open\n"
                                "https://console.example.com/auth/overview/personal. Also (https://x.example/p)."))
        self.assertIn('<a href="https://support.example.com/a?b=1&amp;c=2">Google\'s help page</a>', body)
        self.assertIn('<a class="bare" href="https://console.example.com/auth/overview/personal">'
                      'https://console.example.com/auth/overview/personal</a>.', body)
        self.assertIn('(<a class="bare" href="https://x.example/p">https://x.example/p</a>).', body)

    def test_links_to_kept_headings_work_in_the_page(self):
        body = main_part(render("Go to [Other](#other) or [what you need](#what-you-need)."))
        self.assertIn('<a href="#other">Other</a>', body)
        self.assertIn('id="other"', body)
        self.assertIn('<a href="#what-you-need">what you need</a>', body)

    def test_links_to_headings_outside_name_the_readme(self):
        body = main_part(render("As in [Build from source](#build-from-source)."))
        self.assertIn("As in “Build from source” in README.md.", body)
        self.assertNotIn('href="#build-from-source"', body)

    def test_links_to_repository_files_are_plain_text(self):
        body = main_part(render("See [`docs/SETUP.md`](docs/SETUP.md), Part 3, or the\n"
                                "[Releases page](../../releases/latest).", root=self.tmp.name))
        self.assertIn("See <code>docs/SETUP.md</code>, Part 3, or the\nReleases page.", body)
        self.assertNotIn("href=\"docs", body)
        self.assertNotIn("releases/latest", body)

    def test_every_link_on_the_page_opens_for_a_reader(self):
        page = render("[a](#other), [b](https://example.org), [c](#build-from-source), https://example.org/d")
        for href in re.findall(r'href="([^"]*)"', page):
            self.assertTrue(href.startswith(("#", "https://")), href)


class LoudFailure(unittest.TestCase):
    def assertFails(self, body, line_offset, words, **kw):
        with self.assertRaises(rg.GuideError) as caught:
            render(body, **kw)
        self.assertEqual(caught.exception.line, BODY_LINE + line_offset, str(caught.exception))
        self.assertIn(words, str(caught.exception))
        self.assertTrue(str(caught.exception).startswith(f"README.md:{BODY_LINE + line_offset}: "))

    def test_unhandled_blocks(self):
        self.assertFails("Text.\n\n> A quote.", 2, "quote block")
        self.assertFails("- Item:\n\n  > quoted", 2, "quote block")
        self.assertFails("<div>x</div>", 0, "raw HTML")
        self.assertFails("* star item", 0, "'*' or '+'")
        self.assertFails("Text.\n\n    indented code", 2, "indented line")
        self.assertFails("Text.\n\n---", 2, "horizontal rule")
        self.assertFails("Title\n===", 1, "setext")
        self.assertFails("~~~\ncode\n~~~", 0, "'~~~' fence")
        self.assertFails("```sh\nnever closed", 0, "never closed")
        self.assertFails("- item\n\n  ### heading in item", 2, "heading inside a list")
        self.assertFails("Text\n##### Five", 1, "block starts inside a paragraph")
        self.assertFails("Text.\n\n##### Five", 2, "only headings")

    def test_lists_and_tables(self):
        self.assertFails("- item\nlazy line", 1, "lazy continuation")
        self.assertFails("1. item\n  two spaces only", 1, "indented by 3 spaces")
        self.assertFails("-  two spaces", 0, "exactly one space")
        self.assertFails("| a | b |\n|---|---|\n| 1 |", 2, "1 cells, the header 2")
        self.assertFails("| a | b |\n| x | y |", 1, "'|---|' cells")
        self.assertFails("| a | b |\n|:---|---|\n| 1 | 2 |", 1, "alignment")

    def test_markers_that_would_be_left(self):
        self.assertFails("Line one.\nA **bold that never ends.", 1, "unmatched '*'")
        self.assertFails("A * star.", 0, "unmatched '*'")
        self.assertFails("One.\nAn `open code span.", 1, "never closed")
        self.assertFails("Two ``ticks``.", 0, "more than one backtick")
        self.assertFails("A [reference][ref] link.", 0, "starts no [label](target)")
        self.assertFails("A bare [ bracket.", 0, "starts no [label](target)")
        self.assertFails("An ![image](x.png).", 0, "image")
        self.assertFails("Some _underscored_ words.", 0, "underscore emphasis")
        self.assertFails("A \\*escaped\\* star.", 0, "backslash escape")
        self.assertFails("An &amp; entity.", 0, "HTML entity")
        self.assertFails("A <b>tag</b>.", 0, "raw HTML")
        self.assertFails("A hard break  \nhere.", 0, "hard line break")

    def test_links_that_cannot_work(self):
        self.assertFails("One.\nSee [nowhere](#no-such-heading).", 1, "no heading of the README")
        self.assertFails("See [the file](docs/NOPE.md).", 0, "no file of the repository")
        self.assertFails("Mail [me](mailto:someone@example.com).", 0, "only https:// and http://")

    def test_the_command_exits_non_zero_names_the_line_and_writes_nothing(self):
        with tempfile.TemporaryDirectory() as tmp:
            readme = os.path.join(tmp, "README.md")
            output = os.path.join(tmp, "guide.html")
            with open(readme, "w", encoding="utf-8") as f:
                f.write(doc("Text.\n\n> A quote."))
            err = io.StringIO()
            with contextlib.redirect_stderr(err):
                status = rg.main(["--version", "1.2.3", "--readme", readme, "--output", output])
            self.assertEqual(status, 1)
            self.assertIn(f"error: README.md:{BODY_LINE + 2}: a quote block ('>') is not handled", err.getvalue())
            self.assertEqual(os.listdir(tmp), ["README.md"])

    def test_the_last_check_on_the_page(self):
        with self.assertRaises(rg.GuideError):
            rg.check_page("<html><body><p>left **over**</p></body></html>")
        with self.assertRaises(rg.GuideError):
            rg.check_page("<html><body><p>a\n# heading</p></body></html>")
        with self.assertRaises(rg.GuideError):
            rg.check_page("<html><body><p>a\n| cell |</p></body></html>")
        with self.assertRaises(rg.GuideError):
            rg.check_page('<html><body><a href="docs/SETUP.md">x</a></body></html>')
        with self.assertRaises(rg.GuideError):
            rg.check_page("<html><body><script>x()</script></body></html>")
        rg.check_page("<html><body><pre><code>**kept** `in code`\n# comment</code></pre></body></html>")

    def test_a_bad_version(self):
        with self.assertRaises(rg.GuideError):
            rg.render(doc("Text."), "1.2.3; rm", ROOT)


class Strict(unittest.TestCase):
    """Inputs that once came out as silent garbage (review w77, S6 a to i), and the version check (S5)."""

    assertFails = LoudFailure.assertFails

    def test_a_link_in_a_heading(self):
        self.assertFails("Text.\n\n### See [x](https://e.org)", 2, "a link in a heading")

    def test_b_bold_italic_with_three_stars(self):
        self.assertFails("Some ***bold italic*** words.", 0, "'***'")

    def test_c_a_section_before_what_you_need(self):
        with self.assertRaises(rg.GuideError) as caught:
            render("Text.", before="\n## Early\n\nWords.\n")
        self.assertTrue(str(caught.exception).startswith("README.md:5: "), str(caught.exception))
        self.assertIn("before '## What you need'", str(caught.exception))

    def test_d_a_heading_with_closing_hashes(self):
        self.assertFails("Text.\n\n### Closed ###", 2, "closing '#'")

    def test_e_strikethrough(self):
        self.assertFails("One.\nIt was ~~gone~~ here.", 1, "'~~'")

    def test_f_a_bare_address_with_a_parenthesis(self):
        self.assertFails("See https://en.wikipedia.org/wiki/Foo_(bar) now.", 0, "'(' right after a bare address")

    def test_g_an_ordered_item_other_than_1_inside_a_paragraph(self):
        self.assertFails("A paragraph goes on\n2. Then more.", 1, "cannot interrupt a paragraph")

    def test_h_a_nul_or_other_control_character(self):
        self.assertFails("A NUL \x00 here.", 0, "control character")
        self.assertFails("One.\nTwo \x000\x00 nul.", 1, "control character")

    def test_i_the_version_must_match_in_full(self):
        with self.assertRaises(rg.GuideError) as caught:
            rg.render(doc("Text."), "1.2.3\n", ROOT)
        self.assertIn("is not like 1.2.3", str(caught.exception))

    def test_the_page_check_wants_balanced_tags(self):
        with self.assertRaises(rg.GuideError) as caught:
            rg.check_page("<html><body><p><strong>a <em>b</strong> c</em></p></body></html>")
        self.assertIn("</strong>", str(caught.exception))
        with self.assertRaises(rg.GuideError):
            rg.check_page("<html><body><p>never closed</body></html>")
        with self.assertRaises(rg.GuideError):
            rg.check_page("<html><body><p>a</p></p></body></html>")

    def test_the_page_check_wants_no_link_inside_a_link(self):
        with self.assertRaises(rg.GuideError) as caught:
            rg.check_page('<html><body><h3><a href="#s">See <a href="https://e.org">x</a></a></h3></body></html>')
        self.assertIn("link inside a link", str(caught.exception))

    def test_s5_the_image_named_in_the_readme_has_the_apps_version(self):
        self.assertFails("Or get `FlashDrive-1.2.2.dmg` here.", 0, "FlashDrive-1.2.2.dmg")
        with self.assertRaises(rg.GuideError) as caught:
            rg.render(doc("Text."), "1.2.4", ROOT)
        self.assertTrue(str(caught.exception).startswith("README.md:3: "), str(caught.exception))
        self.assertIn("FlashDrive-1.2.3.dmg", str(caught.exception))
        self.assertIn("1.2.4", str(caught.exception))

    def test_s5_the_readme_says_version_and_the_apps_version(self):
        text = doc("Text.").replace("is version 1.2.3.", "is the one.")
        with self.assertRaises(rg.GuideError) as caught:
            rg.render(text, "1.2.3", ROOT)
        self.assertIn("'version 1.2.3'", str(caught.exception))
        text = doc("Text.").replace("is version 1.2.3.", "is version 1.2.30.")
        with self.assertRaises(rg.GuideError) as caught:
            rg.render(text, "1.2.3", ROOT)
        self.assertTrue(str(caught.exception).startswith("README.md:3: "), str(caught.exception))


class SecondReview(unittest.TestCase):
    """Review w80: overlapping emphasis names its line (F5), a single-tilde strikethrough stops (F6), and a line
    wrap between 'version' and the number is still 'version <version>' (N-a)."""

    assertFails = LoudFailure.assertFails

    def test_f5_overlapping_emphasis_names_its_line(self):
        self.assertFails("One.\nThen **a *b** c* here.", 1, "emphasis does not nest")
        self.assertFails("One.\nTwo.\nThen *a **b* c** here.", 2, "emphasis does not nest")
        # The line is still right after a code span and a link that hold a line break.
        self.assertFails("One `co\nde` and [a\nlink](https://e.org) then **a *b**\nc* end.", 2,
                         "emphasis does not nest")

    def test_f5_emphasis_that_nests_still_renders(self):
        body = main_part(render("Some **bold *and italic* words** and *italic **and bold** words*."))
        self.assertIn("<strong>bold <em>and italic</em> words</strong>", body)
        self.assertIn("<em>italic <strong>and bold</strong> words</em>", body)

    def test_f6_a_single_tilde_strikethrough(self):
        self.assertFails("One.\nIt was ~gone~ here.", 1, "strikethrough ('~')")
        self.assertFails("a~b~c", 0, "strikethrough ('~')")
        self.assertFails("One.\nIt was ~gone\nfor good~ here.", 1, "strikethrough ('~')")

    def test_f6_ordinary_tildes_still_pass(self):
        body = main_part(render("It takes ~5 minutes, or ~10 at most. A ~ alone.\n\n"
                                "Put it in `~/bin` or `~/.local/bin`; `~` is your home folder.\n\n"
                                "See https://e.org/~a/b~c and [this page](https://e.org/~x~y)."))
        self.assertIn("It takes ~5 minutes, or ~10 at most. A ~ alone.", body)
        self.assertIn("<code>~/bin</code> or <code>~/.local/bin</code>; <code>~</code> is your home folder.", body)
        self.assertIn('<a class="bare" href="https://e.org/~a/b~c">https://e.org/~a/b~c</a>', body)
        self.assertIn('<a href="https://e.org/~x~y">this page</a>', body)

    def test_n_a_a_line_wrap_between_version_and_the_number(self):
        rg.render(doc("Text.").replace("is version 1.2.3.", "is version\n1.2.3."), "1.2.3", ROOT)
        rg.render(doc("- It is version\n  1.2.3.").replace("is version 1.2.3.", "is the one."), "1.2.3", ROOT)
        # A blank line between them is two paragraphs, which do not say it.
        with self.assertRaises(rg.GuideError) as caught:
            rg.render(doc("Text.").replace("is version 1.2.3.", "is version\n\n1.2.3 here."), "1.2.3", ROOT)
        self.assertIn("never says 'version 1.2.3'", str(caught.exception))


def project_version():
    """MARKETING_VERSION in project.yml: the version of the app, and so of the disk image."""
    with open(os.path.join(ROOT, "project.yml"), encoding="utf-8") as f:
        return re.search(r'^\s*MARKETING_VERSION:\s*"?([^"\s]+)"?\s*$', f.read(), re.M).group(1)


class TheRealReadme(unittest.TestCase):
    """The README in the repository renders, and the guide has what a person with only the disk image needs."""

    @classmethod
    def setUpClass(cls):
        with open(os.path.join(ROOT, "README.md"), encoding="utf-8") as f:
            cls.readme = f.read()
        cls.page = rg.render(cls.readme, project_version(), ROOT)

    def test_the_readme_names_the_apps_version(self):
        """Raising MARKETING_VERSION without the README's 'FlashDrive-<version>.dmg' fails lint, not the release."""
        with self.assertRaises(rg.GuideError) as caught:
            rg.render(self.readme, "99.0.0", ROOT)
        dmg_line = next(i + 1 for i, t in enumerate(self.readme.split("\n"))
                        if f"FlashDrive-{project_version()}.dmg" in t)
        self.assertTrue(str(caught.exception).startswith(f"README.md:{dmg_line}: "), str(caught.exception))

    def test_kept_sections_are_all_there_and_the_developer_part_is_not(self):
        for heading in re.findall(r"^## (.+)$", self.readme.split("\n## Build from source\n")[0], re.M):
            self.assertIn(f'id="{rg.slug(heading)}"', self.page, heading)
        self.assertNotIn('id="build-from-source"', self.page)
        self.assertNotIn('id="repository-layout"', self.page)

    def test_what_a_recipient_needs(self):
        for words in ("Read Me First.html", "Put rclone on your Mac", "Make your own Google sign-in details",
                      "Add your Google Drive", "console.cloud.google.com/auth/overview/personal"):
            self.assertIn(words, self.page)

    def test_no_local_path(self):
        self.assertNotIn("/Users/", self.page)
        self.assertNotIn(os.path.expanduser("~"), self.page)


if __name__ == "__main__":
    unittest.main()
