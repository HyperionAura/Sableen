"""Check local links, anchors and screenshot galleries in both languages."""

from html.parser import HTMLParser
from pathlib import Path
import re
import unittest
from urllib.parse import unquote, urlsplit


ROOT = Path(__file__).resolve().parents[2]
READMES = ('README.md', 'README_EN.md')
GUIDES = ('docs/development.md', 'docs/development.en.md')


class Document(HTMLParser):
    def __init__(self, path):
        super().__init__()
        self.path = path
        self.images = []
        text = path.read_text(encoding='utf-8')
        self.links = re.findall(r'\]\(([^)\s]+)\)', text)
        self.feed(text)
        self.close()

    def handle_starttag(self, tag, attrs):
        attributes = dict(attrs)
        if tag == 'img':
            self.images.append(attributes)
        elif tag == 'a' and 'href' in attributes:
            self.links.append(attributes['href'])

    def local_targets(self):
        for link in self.links + [image['src'] for image in self.images]:
            url = urlsplit(link)
            if url.scheme or url.netloc:
                continue
            path = self.path.parent / unquote(url.path) if url.path else self.path
            yield link, path, unquote(url.fragment)


class ReadmeTest(unittest.TestCase):
    def test_both_languages_link_the_same_device_evidence(self):
        def evidence(name):
            return {
                path.resolve().relative_to(ROOT)
                for _, path, _ in Document(ROOT / name).local_targets()
                if path.suffix in {'.webp', '.svg', '.csv'}
            }

        for zh, en in (READMES, GUIDES):
            with self.subTest(source=zh):
                self.assertSetEqual(evidence(zh), evidence(en))

    def test_both_languages_show_the_same_screenshots(self):
        galleries = []
        for name in READMES:
            gallery = []
            page = Document(ROOT / name)
            for image in page.images:
                src = image['src']
                with self.subTest(readme=name, image=src):
                    self.assertTrue(image.get('alt', '').strip())
                    self.assertTrue((ROOT / src).is_file())
                    if not src.startswith('docs/screenshots/'):
                        continue
                    gallery.append((src, int(image['width'])))
                    self.assertGreater(gallery[-1][1], 0)
                    if src.startswith('docs/screenshots/android-'):
                        self.assertIn(src, page.links, 'Missing link to the full-size screenshot')
            self.assertTrue(gallery)
            self.assertEqual(len({src for src, _ in gallery}), len(gallery))
            galleries.append(gallery)
        self.assertEqual(*galleries)

    def test_local_links_and_documentation_headings(self):
        screenshots = set()
        for name in READMES + GUIDES:
            for link, path, fragment in Document(ROOT / name).local_targets():
                with self.subTest(readme=name, link=link):
                    self.assertTrue(path.exists())
                    if path.suffix == '.webp':
                        screenshots.add(path.resolve())
                    if not fragment or path.suffix != '.md':
                        continue
                    headings = re.findall(
                        r'^#{1,6}\s+(.+)$', path.read_text(encoding='utf-8'), re.MULTILINE
                    )
                    anchors = {re.sub(r'[^\w -]', '', h.lower()).replace(' ', '-') for h in headings}
                    self.assertIn(fragment, anchors)
        # Detect truncated conversions and Git LFS pointer files, including
        # screenshots that appear only as links in the device results.
        for path in screenshots:
            with self.subTest(image=path.name):
                with path.open('rb') as stream:
                    header = stream.read(12)
                self.assertEqual(header[:4], b'RIFF')
                self.assertEqual(header[8:12], b'WEBP')
                self.assertEqual(int.from_bytes(header[4:8], 'little') + 8, path.stat().st_size)
