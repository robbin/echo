"""Offline checks for Echo's Swift boundaries, package contract and documentation."""

import json
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import unittest
from urllib.parse import unquote, urlsplit

ROOT = Path(__file__).resolve().parents[1]
if str(ROOT) not in sys.path:
    sys.path.insert(0, str(ROOT))

from scripts.lib.coverage_check import check_coverage, discover_swift_sources

READMES = ("README.md", "README.zh-CN.md")
DOCUMENTS = (*READMES, "CONTRIBUTING.md", "SECURITY.md", "AGENTS.md", "TODO.md",
             "CHANGELOG.md", ".github/PULL_REQUEST_TEMPLATE.md")

SWIFT_TOKEN = re.compile(r'//[^\r\n]*|/\*|(#*)("""|")|[()]')
BLOCK_MARKER = re.compile(r'/\*|\*/')
SWIFT_IMPORT = re.compile(
    r"(?<![\w`])import(?:\s+|(?=`))"
    r"(?:(?:typealias|struct|class|enum|protocol|let|var|func)(?:\s+|(?=`)))?`?(\w+)"
)


def swift_code(source: str) -> str:
    """Replace comments and strings with whitespace, including nested interpolation code."""
    def skip_block(start):
        depth = 1
        for marker in BLOCK_MARKER.finditer(source, start):
            depth += 1 if marker[0] == '/*' else -1
            if not depth:
                return marker.end()
        raise ValueError('Unclosed Swift block comment')

    def skip_string(i, hashes, quote):
        end, escape = quote + hashes, '\\' + hashes
        while i < len(source):
            if source.startswith(end, i):
                return i + len(end)
            if source.startswith(escape + '(', i):
                i = scan_code(i + len(escape) + 1, interpolation=True)
            elif source.startswith(escape, i):
                i += len(escape) + 1
            elif len(quote) == 1 and source[i] in '\r\n':
                break
            else:
                i += 1
        raise ValueError('Unclosed Swift string')

    parts = []

    def scan_code(i, interpolation=False):
        depth = 1
        start = i
        while match := SWIFT_TOKEN.search(source, i):
            i = match.end()
            if match[0] in ('(', ')'):
                if interpolation:
                    depth += 1 if match[0] == '(' else -1
                    if not depth:
                        return i
                continue
            if not interpolation:
                parts.extend((source[start:match.start()], ' '))
            if match[0] == '/*':
                i = skip_block(i)
            elif match[2]:
                i = skip_string(i, *match.groups())
            start = i
        if interpolation:
            raise ValueError('Unclosed Swift string interpolation')
        parts.append(source[start:])

    scan_code(0)
    return ''.join(parts)


def extract_swift_imports(source: str) -> list[str]:
    # Match the reserved keyword itself: attributes, access and statement separators
    # precede it and need no allowlist. A backticked `import` is an identifier.
    return SWIFT_IMPORT.findall(swift_code(source))


EXPECTED_DEPS = {
    "EchoCore": set(), "EchoApp": {"EchoCore"},
    "EchoCLI": {"EchoCore"}, "EchoTests": {"EchoCore"},
}


def dependency_name(dep: dict) -> str:
    if isinstance(dep, dict) and len(dep) == 1:
        kind, args = next(iter(dep.items()))
        if (kind in ("byName", "target") and isinstance(args, list) and len(args) == 2
                and isinstance(args[0], str) and args[1] is None):
            return args[0]
    raise ValueError(f"Unknown or conditional SwiftPM dependency: {dep!r}")


def validate_manifest(manifest: dict) -> None:
    if manifest.get("dependencies") != []:
        raise ValueError("Echo must have zero external SwiftPM dependencies")
    targets = manifest["targets"]
    names = [target["name"] for target in targets]
    if sorted(names) != sorted(EXPECTED_DEPS):
        raise ValueError(f"Unexpected SwiftPM targets: {names}")
    for target in targets:
        name = target["name"]
        deps = {dependency_name(dep) for dep in target["dependencies"]}
        if deps != EXPECTED_DEPS[name]:
            raise ValueError(f"{name}: expected dependencies {EXPECTED_DEPS[name]}, got {deps}")
        # dump-package combines swiftSettings and linkerSettings under settings.
        settings = target.get("settings", [])
        if name in ("EchoCore", "EchoCLI") and any(s["tool"] == "linker" for s in settings):
            raise ValueError(f"{name}: linker settings are forbidden")
        modes = [s for s in settings if s["tool"] == "swift" and "swiftLanguageMode" in s["kind"]]
        if (len(modes) != 1 or modes[0].get("condition") is not None
                or modes[0]["kind"]["swiftLanguageMode"] != {"_0": "6"}):
            raise ValueError(f"{name}: expected unconditional Swift 6 language mode")


MD_LINK = re.compile(r'\]\(\s*(<[^>]+>|[^)\s]+)(?:\s+"[^"]*")?\s*\)')
HTML_LINK = re.compile(r'''<(?:img|a)\b[^>]*\b(?:src|href)\s*=\s*["']([^"']+)["']''', re.I)
INLINE_CODE = re.compile(r'(?<!`)(`+)(?!`).*?(?<!`)\1(?!`)', re.S)


def local_links(markdown: str) -> list[str]:
    prose = []
    closing = None
    for line in markdown.splitlines():
        if closing:
            if closing.fullmatch(line):
                closing = None
        elif opening := re.match(r'\s*(`{3,}|~{3,})', line):
            fence = opening[1]
            closing = re.compile(rf'\s*{fence[0]}{{{len(fence)},}}\s*')
        else:
            prose.append(line)
    text = INLINE_CODE.sub(' ', '\n'.join(prose))
    paths = []
    for raw in MD_LINK.findall(text) + HTML_LINK.findall(text):
        url = urlsplit(raw.strip('<>'))
        if not url.scheme and not url.netloc and url.path:
            paths.append(unquote(url.path))
    return paths


def check_document(root: Path, doc: Path) -> None:
    links = local_links(doc.read_text(encoding="utf-8"))
    if doc.name in READMES and not links:
        raise ValueError(f"Expected local links in {doc.name}")
    for link in links:
        target = (doc.parent / link).resolve()
        if not target.is_relative_to(root.resolve()):
            raise ValueError(f"{doc.name}: path outside repository: {link}")
        if not target.exists():
            raise ValueError(f"{doc.name}: missing path: {link}")


class ArchitectureTests(unittest.TestCase):
    def test_echo_core_imports_only_foundation(self):
        for path in discover_swift_sources(ROOT / "Sources/EchoCore"):
            with self.subTest(file=path.relative_to(ROOT)):
                self.assertEqual(set(extract_swift_imports(path.read_text(encoding="utf-8"))), {"Foundation"})

    def test_echo_cli_imports(self):
        for path in discover_swift_sources(ROOT / "Sources/EchoCLI"):
            with self.subTest(file=path.relative_to(ROOT)):
                modules = extract_swift_imports(path.read_text(encoding="utf-8"))
                self.assertLessEqual(set(modules), {"Foundation", "EchoCore"})

    def test_package_contract(self):
        raw = subprocess.check_output(["swift", "package", "dump-package"], cwd=ROOT, text=True, timeout=30)
        validate_manifest(json.loads(raw))

    def test_document_links(self):
        for doc in [*(ROOT / name for name in DOCUMENTS), *sorted((ROOT / "docs").glob("*.md"))]:
            with self.subTest(file=doc.relative_to(ROOT)):
                check_document(ROOT, doc)


class SwiftImportTests(unittest.TestCase):
    def test_declarations(self):
        self.assertEqual(extract_swift_imports('import Foundation'), ['Foundation'])
        self.assertEqual(extract_swift_imports('import Foundation; import AppKit'), ['Foundation', 'AppKit'])
        for source in (
            '/* note */ import AppKit', '/* a /* b */ c */ import AppKit',
            '/* a\n*/ import AppKit', 'import /* c */ AppKit', 'import struct AppKit.NSView',
            '@preconcurrency @_exported\n@_spi(Internal) public import AppKit',
            '@_implementationOnly\n@testable internal import AppKit',
            'package import AppKit', 'fileprivate import AppKit', 'private import `AppKit`',
            'import`AppKit`', 'import struct`AppKit`.NSView', 'import/**/AppKit',
        ):
            with self.subTest(source=source):
                self.assertEqual(extract_swift_imports(source), ['AppKit'])

    def test_comments_and_strings(self):
        source = r'''// import AppKit
            /* import Carbon /* import AppKit */ import AVFoundation */
            let a = "\"import AppKit\" \(f("import Carbon", (1 + 2)))"
            let b = """
            import AppKit
            """
            let c = #"import AppKit"#
            let raw = #"""
            import AppKit
            """#
            let d = ##"""
            import AppKit """# \##(f(")", /* ) */ "import Carbon"))
            """##; import Foundation
        '''
        self.assertEqual(extract_swift_imports(source), ['Foundation'])

    def test_unclosed_constructs_fail(self):
        for source in ('/* a /* b */', '"open', '"open\nimport AppKit\n"', '"""open',
                       '#"open"', '#"""open"""', r'"\(f()'):
            with self.subTest(source=source), self.assertRaises(ValueError):
                extract_swift_imports(source)


class ManifestTests(unittest.TestCase):
    def setUp(self):
        self.targets = {}
        for name in ('EchoCore', 'EchoApp', 'EchoCLI', 'EchoTests'):
            kind = 'target' if name == 'EchoCLI' else 'byName'
            self.targets[name] = {
                'name': name,
                'dependencies': [] if name == 'EchoCore' else [{kind: ['EchoCore', None]}],
                'settings': [{'tool': 'swift', 'kind': {'swiftLanguageMode': {'_0': '6'}}}],
            }
        self.manifest = {'dependencies': [], 'targets': list(self.targets.values())}

    def test_valid_graph(self):
        validate_manifest(self.manifest)

    def test_wrong_edges(self):
        for case, edges in {
            'direct cycle': {'EchoApp': 'EchoCLI', 'EchoCLI': 'EchoApp'},
            'indirect cycle': {'EchoCore': 'EchoCLI', 'EchoCLI': 'EchoApp', 'EchoApp': 'EchoCore'},
            'self': {'EchoCore': 'EchoCore'}, 'reverse': {'EchoCore': 'EchoApp'},
            'test dependency': {'EchoCLI': 'EchoTests'},
        }.items():
            with self.subTest(case=case):
                targets = [dict(t, dependencies=[{'target': [edges[n], None]}]) if n in edges else t
                           for n, t in self.targets.items()]
                with self.assertRaisesRegex(ValueError, 'expected dependencies'):
                    validate_manifest(dict(self.manifest, targets=targets))

    def test_extra_target_and_external_dependencies(self):
        with self.assertRaisesRegex(ValueError, 'external'):
            validate_manifest(dict(self.manifest, dependencies=[{'url': 'example'}]))
        self.manifest['targets'].append({'name': 'Extra'})
        with self.assertRaisesRegex(ValueError, 'targets'):
            validate_manifest(self.manifest)

    def test_unknown_dependency(self):
        for dep in ({'product': ['EchoCore', None]}, {'byName': 'EchoCore'}, {'target': []}):
            self.targets['EchoApp']['dependencies'] = [dep]
            with self.subTest(dep=dep), self.assertRaisesRegex(ValueError, 'Unknown'):
                validate_manifest(self.manifest)

    def test_linker_settings(self):
        for name in ('EchoCore', 'EchoCLI'):
            settings = self.targets[name]['settings']
            settings.append({'tool': 'linker', 'kind': {'linkedFramework': {'_0': 'AppKit'}}})
            with self.subTest(name=name), self.assertRaisesRegex(ValueError, name + ': linker'):
                validate_manifest(self.manifest)
            settings.pop()

    def test_missing_swift_6(self):
        for name, target in self.targets.items():
            mode = target['settings'].pop()
            with self.subTest(name=name), self.assertRaisesRegex(ValueError, name + '.*Swift 6'):
                validate_manifest(self.manifest)
            target['settings'].append(mode)


class DocumentTests(unittest.TestCase):
    def test_relative_links_and_code(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            doc = root / 'docs/guide.md'
            doc.parent.mkdir()
            (root / 'a b.md').touch()
            doc.write_text('''[ok](../a%20b.md?q=1#title) <img src="guide.md">
[web](https://example.org) [here](#title) `[inline](missing)` `` `[example](missing)` ``
````swift
```
[example](missing)
````
~~~
<img src="missing">
~~~''', encoding='utf-8')
            self.assertEqual(local_links(doc.read_text()), ['../a b.md', 'guide.md'])
            check_document(root, doc)

    def test_invalid_links_and_empty_readmes(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            doc = root / 'guide.md'
            doc.touch()
            check_document(root, doc)
            for link, reason in [('missing.md', 'missing path'), ('%2e%2e/', 'outside repository')]:
                doc.write_text(f'[bad]({link})')
                with self.assertRaisesRegex(ValueError, reason):
                    check_document(root, doc)
            for name in READMES:
                (root / name).touch()
                with self.assertRaisesRegex(ValueError, 'Expected local links'):
                    check_document(root, root / name)


class CoverageTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.core = self.root / 'Sources/EchoCore'
        self.nested = self.core / 'New Folder/Same.swift'
        self.nested.parent.mkdir(parents=True)
        self.top = self.core / 'Same.swift'
        self.top.touch()
        self.nested.touch()
        self.sources = [self.nested, self.top]
        self.entries = [{
            'filename': str(path),
            'summary': {metric: {'count': size, 'covered': size}
                        for metric in ('lines', 'functions', 'regions')},
        } for path, size in zip(self.sources, (100, 200))]
        self.report = {'data': [{'files': self.entries}]}

    def check(self):
        return check_coverage(self.report, self.sources, self.core)

    def test_recursive_sources_and_nul_cli(self):
        self.assertEqual(discover_swift_sources(self.core), self.sources)
        self.assertIn('2/2 files', self.check())
        cmd = [sys.executable, ROOT / 'scripts/lib/coverage_check.py']
        listing = subprocess.check_output([*cmd, '--list-nul'], cwd=self.root)
        self.assertEqual(listing, b'Sources/EchoCore/New Folder/Same.swift\0Sources/EchoCore/Same.swift\0')
        summary = self.root / 'summary.json'
        summary.write_text(json.dumps(self.report))
        result = subprocess.check_output([*cmd, '--check', summary, *listing.split(b'\0')[:-1]], cwd=self.root)
        self.assertIn(b'Coverage gates passed', result)
        incomplete = subprocess.run([*cmd, '--check', summary, self.top.relative_to(self.root)],
                                    cwd=self.root, capture_output=True)
        self.assertNotEqual(incomplete.returncode, 0)
        self.assertIn(b'source list', incomplete.stderr)

    def test_empty_sources_and_unsafe_symlinks(self):
        empty = self.root / 'empty'
        empty.mkdir()
        with self.assertRaisesRegex(ValueError, 'no Swift files'):
            discover_swift_sources(empty)
        outside = self.root / 'Outside.swift'
        outside.touch()
        for target in (outside, empty, self.nested.parent):
            link = self.core / ('Alias' if target.is_dir() else 'Alias.swift')
            link.symlink_to(target)
            with self.subTest(target=target), self.assertRaisesRegex(ValueError, 'unsafe symlink'):
                discover_swift_sources(self.core)
            link.unlink()

    def test_empty_missing_duplicate(self):
        with self.assertRaisesRegex(ValueError, 'missing coverage'):
            check_coverage({'data': []}, self.sources, self.core)
        first = self.entries.pop(0)
        with self.assertRaisesRegex(ValueError, 'New Folder/Same.swift: missing coverage'):
            self.check()
        self.entries.extend([first, first])
        with self.assertRaisesRegex(ValueError, 'New Folder/Same.swift: duplicate coverage'):
            self.check()

    def test_invalid_counts(self):
        for metric, counts in [('regions', (0, 0)), ('lines', (100, -1)), ('functions', (100, 101))]:
            count, covered = counts
            counts = self.entries[0]['summary'][metric]
            counts.update(count=count, covered=covered)
            with self.subTest(metric=metric), self.assertRaisesRegex(ValueError, f'invalid {metric}'):
                self.check()
            counts.update(count=100, covered=100)

    def test_per_file_lines_even_when_global_passes(self):
        lines = self.entries[0]['summary']['lines']
        lines['covered'] = 80
        self.assertIn('Lines: 280/300', self.check())
        lines['covered'] = 79  # Overall 279/300 = 93%.
        with self.assertRaisesRegex(ValueError, 'New Folder/Same.swift: Lines .* < 80%'):
            self.check()

    def test_global_thresholds(self):
        for metric, limit in [('lines', 90), ('functions', 88), ('regions', 85)]:
            counts = self.entries[1]['summary'][metric]
            counts['covered'] = 3 * limit - 100
            self.assertIn('Coverage gates passed', self.check())
            counts['covered'] -= 1
            with self.subTest(metric=metric), self.assertRaisesRegex(ValueError, f'below {limit}%'):
                self.check()
            counts['covered'] = 200


if __name__ == "__main__":
    unittest.main()
