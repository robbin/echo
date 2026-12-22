"""Architecture boundary, zero-dependency, and README link checks for Echo."""

import json
from pathlib import Path
import re
import subprocess
import unittest

ROOT = Path(__file__).resolve().parents[1]
ECHO_CORE = ROOT / "Sources" / "EchoCore"

# Match real Swift import declarations only (never prose words inside multiline prompts).
SWIFT_IMPORT_RE = re.compile(
    r"^\s*(?:@preconcurrency\s+)?(?:(?:public|internal|package|fileprivate|private)\s+)?import\s+"
    r"(?:(?:typealias|struct|class|enum|protocol|let|var|func)\s+)?([A-Za-z_][A-Za-z0-9_]*)\b"
)
MD_LINK_RE = re.compile(r"!?\[[^\]]*\]\(([^)\s]+)\)")
HTML_SRC_HREF_RE = re.compile(r"""<(?:img|a)\b[^>]*\b(?:src|href)=["']([^"']+)["']""", re.IGNORECASE)


def extract_swift_imports(source: str) -> list[str]:
    """Return imported top-level module names from real Swift code outside comments/strings."""
    imports: list[str] = []
    in_block_comment = 0
    in_multiline_string = False
    for raw_line in source.splitlines():
        line = raw_line
        if in_multiline_string:
            if '"""' in line:
                in_multiline_string = False
            continue
        if in_block_comment > 0:
            in_block_comment += line.count("/*") - line.count("*/")
            continue
        stripped = line.lstrip()
        if stripped.startswith("//"):
            continue
        if stripped.startswith("/*"):
            in_block_comment += stripped.count("/*") - stripped.count("*/")
            continue
        if '"""' in line and line.count('"""') % 2 == 1:
            in_multiline_string = True
            continue
        match = SWIFT_IMPORT_RE.match(line)
        if match:
            imports.append(match.group(1))
    return imports


def local_links(markdown: str) -> list[str]:
    targets = MD_LINK_RE.findall(markdown) + HTML_SRC_HREF_RE.findall(markdown)
    result: list[str] = []
    for raw in targets:
        if raw.startswith(("http://", "https://", "mailto:", "#")):
            continue
        path = raw.split("#", 1)[0].split("?", 1)[0].strip()
        if path:
            result.append(path)
    return result


class ArchitectureTests(unittest.TestCase):
    def test_echo_core_imports_only_foundation(self):
        swift_files = sorted(ECHO_CORE.glob("*.swift"))
        self.assertGreater(len(swift_files), 0, "Expected Swift files in Sources/EchoCore")
        for path in swift_files:
            modules = extract_swift_imports(path.read_text(encoding="utf-8"))
            self.assertEqual(
                set(modules),
                {"Foundation"},
                f"{path.name} must import only Foundation, found: {modules}",
            )

    def test_package_has_zero_external_dependencies(self):
        raw = subprocess.check_output(
            ["swift", "package", "dump-package"],
            cwd=ROOT,
            text=True,
            timeout=30,
        )
        manifest = json.loads(raw)
        self.assertEqual(
            manifest.get("dependencies", []),
            [],
            "Echo must remain zero external SwiftPM dependencies",
        )

    def test_bilingual_readme_local_links_and_images_exist(self):
        for name in ("README.md", "README.zh-CN.md"):
            readme = ROOT / name
            self.assertTrue(readme.is_file(), f"Missing {name}")
            text = readme.read_text(encoding="utf-8")
            links = local_links(text)
            self.assertGreater(len(links), 0, f"Expected local links in {name}")
            for rel in links:
                target = (ROOT / rel).resolve()
                self.assertTrue(
                    target.exists(),
                    f"{name} references missing path: {rel}",
                )


if __name__ == "__main__":
    unittest.main()
