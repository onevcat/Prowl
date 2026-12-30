"""The playback files start agents and act for the person, so a Release build must not have them."""

import re
import unittest
from pathlib import Path

SOURCES = Path(__file__).resolve().parent.parent / "App" / "Sources"
SUPPORT = SOURCES / "Support"
TYPES = [path.stem for path in SUPPORT.glob("*Playback.swift")] + ["PrivateAcceptanceCopy"]


def release_code(text: str) -> str:
    """The lines that a build without DEBUG compiles."""
    branches: list[bool] = []
    lines = []
    for line in text.splitlines():
        directive = line.strip()
        if directive.startswith("#if"):
            branches.append(directive != "#if DEBUG")
        elif directive.startswith("#elseif"):
            branches[-1] = True
        elif directive == "#else":
            branches[-1] = True
        elif directive == "#endif":
            branches.pop()
        elif all(branches):
            lines.append(line)
    return "\n".join(lines)


class DebugPlaybackTests(unittest.TestCase):
    def test_a_release_build_has_no_playback(self) -> None:
        self.assertIn("NewMissionPlayback", TYPES)
        names = re.compile(r"\b(" + "|".join(TYPES) + r")\b")
        for path in SOURCES.rglob("*.swift"):
            text = path.read_text(encoding="utf-8")
            if names.search(text):
                with self.subTest(path=path.relative_to(SOURCES)):
                    self.assertIsNone(names.search(re.sub(r"//.*", "", release_code(text))))

    def test_code_outside_of_debug_counts(self) -> None:
        text = "#if DEBUG\na\n#else\nb\n#endif\nc\n#if os(macOS)\nd\n#if DEBUG\ne\n#endif\n#endif"
        self.assertEqual(release_code(text), "b\nc\nd")


if __name__ == "__main__":
    unittest.main()
