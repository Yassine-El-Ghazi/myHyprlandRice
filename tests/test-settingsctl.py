#!/usr/bin/env python3
"""Regression tests for the local, schema-constrained settings editor."""

from __future__ import annotations

import json
import os
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path


REPO_ROOT = Path(__file__).resolve().parents[1]
SETTINGSCTL = REPO_ROOT / "dotfiles/.config/myhypr/bin/settingsctl"


class SettingsCtlTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temporary = tempfile.TemporaryDirectory(prefix="myhypr-settingsctl-")
        self.root = Path(self.temporary.name) / "home"
        self.outside = Path(self.temporary.name) / "outside"
        self.root.mkdir()
        self.outside.mkdir()
        (self.root / "settings").mkdir()
        (self.root / "link").symlink_to(self.outside, target_is_directory=True)

        self.choice = self.root / "settings/choice"
        self.replace = self.root / "settings/replace.conf"
        self.replace.write_text("value = before\n# marker\nvalue = old\n", encoding="utf-8")
        self.variant_selector = self.root / "settings/variant.conf"
        self.variant_selector.write_text("source = variants/direct.conf\n", encoding="utf-8")
        self.variants = self.root / "variants"
        self.variants.mkdir()
        (self.variants / "direct.conf").write_text("direct\n", encoding="utf-8")
        (self.root / "linked-target.conf").write_text("linked\n", encoding="utf-8")
        (self.variants / "linked.conf").symlink_to(self.root / "linked-target.conf")
        (self.variants / "outside.conf").symlink_to(self.outside / "outside.conf")
        (self.variants / "dangling.conf").symlink_to(self.root / "missing.conf")
        self.schema = Path(self.temporary.name) / "schema.json"
        self.schema.write_text(
            json.dumps(
                [
                    {
                        "group": "Tests",
                        "settings": [
                            {
                                "id": "choice",
                                "file": str(self.choice),
                                "type": "choose",
                                "options": ["one", "two"],
                                "default": "one",
                            },
                            {
                                "id": "replace",
                                "file": str(self.replace),
                                "type": "textfield",
                                "mode": "replace",
                                "match": "value = .*",
                                "checkpoint": "# marker",
                                "default": "missing",
                            },
                            {
                                "id": "variant",
                                "file": str(self.variant_selector),
                                "folder": str(self.variants),
                                "type": "files",
                                "mode": "replace",
                                "match": "source = variants/.*",
                                "default": "direct.conf",
                            },
                            {
                                "id": "outside",
                                "file": str(self.outside / "escaped"),
                                "default": "safe",
                            },
                            {
                                "id": "symlink_escape",
                                "file": str(self.root / "link/escaped"),
                                "default": "safe",
                            },
                        ],
                    }
                ]
            ),
            encoding="utf-8",
        )
        self.environment = os.environ.copy()
        self.environment.update(
            {
                "HOME": str(self.root),
                "MYHYPR_SETTINGS_ROOT": str(self.root),
                "MYHYPR_SETTINGS_SCHEMA": str(self.schema),
            }
        )

    def tearDown(self) -> None:
        self.temporary.cleanup()

    def run_ctl(self, *arguments: str, success: bool = True) -> subprocess.CompletedProcess[str]:
        result = subprocess.run(
            [str(SETTINGSCTL), *arguments],
            check=False,
            capture_output=True,
            text=True,
            env=self.environment,
        )
        if success and result.returncode != 0:
            self.fail(f"settingsctl failed: {result.stderr}")
        if not success and result.returncode == 0:
            self.fail("settingsctl unexpectedly accepted an invalid operation")
        return result

    def test_overwrite_is_atomic_and_preserves_mode(self) -> None:
        self.assertEqual(self.run_ctl("get", "choice").stdout, "one")
        self.run_ctl("set", "choice", "two")
        self.assertEqual(self.choice.read_text(encoding="utf-8"), "two\n")
        self.assertEqual(stat.S_IMODE(self.choice.stat().st_mode), 0o600)

        self.choice.chmod(0o640)
        self.run_ctl("set", "choice", "one")
        self.assertEqual(stat.S_IMODE(self.choice.stat().st_mode), 0o640)
        self.assertFalse(list(self.choice.parent.glob(".choice.*")))

    def shipped_setting(self, name: str) -> Path:
        schema = REPO_ROOT / "dotfiles/.config/myhypr/settings-schema.json"
        self.environment["MYHYPR_SETTINGS_SCHEMA"] = str(schema)
        relative = Path(".config/myhypr/settings") / name
        target = self.root / relative
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes((REPO_ROOT / "defaults" / relative).read_bytes())
        return target

    def test_rofi_border_round_trip(self) -> None:
        border = self.shipped_setting("rofi-border.rasi")
        border.chmod(0o640)
        for value in "0123450":
            with self.subTest(value=value):
                self.run_ctl("set", "rofi_bordersize", value)
                self.assertEqual(self.run_ctl("get", "rofi_bordersize").stdout, value)
                self.assertEqual(border.read_bytes(), f"* {{ border-width: {value}px; }}\n".encode())
                self.assertEqual(stat.S_IMODE(border.stat().st_mode), 0o640)

    def test_rofi_border_preserves_other_declarations_and_spacing(self) -> None:
        border = self.shipped_setting("rofi-border.rasi")
        # A failed read must be distinguishable even when saving the shipped default.
        groups = json.loads(Path(self.environment["MYHYPR_SETTINGS_SCHEMA"]).read_text(encoding="utf-8"))
        setting = next(s for g in groups for s in g["settings"] if s["id"] == "rofi_bordersize")
        setting["default"] = "1"
        self.schema.write_text(json.dumps(groups), encoding="utf-8")
        self.environment["MYHYPR_SETTINGS_SCHEMA"] = str(self.schema)

        for rule in (
            b"  * { border-width: 4px; }  \n",
            b"*{border-width:4px;}",
            b"* { padding: 1px; border-width: 4px; margin: 8px; }\r\n",
            b"/* border-width: 5px; */\nwindow { border-width: 0px; }\n*\t{ border-width :\t4px ; }\n",
        ):
            with self.subTest(rule=rule):
                border.write_bytes(rule)
                self.assertEqual(self.run_ctl("get", "rofi_bordersize").stdout, "4")
                for value in ("2", "2", "5"):
                    self.run_ctl("set", "rofi_bordersize", value)
                    self.assertEqual(border.read_bytes(), rule.replace(b"4px", value.encode() + b"px"))
                    self.assertEqual(self.run_ctl("get", "rofi_bordersize").stdout, value)

    def test_existing_rofi_border_is_read_only_and_rejects_invalid_updates(self) -> None:
        border = self.shipped_setting("rofi-border.rasi")
        original = b"* { border-width: 4px; }\n"
        border.write_bytes(original)
        before = border.stat()
        self.assertEqual(self.run_ctl("get", "rofi_bordersize").stdout, "4")
        for value in ("-1", "6", "2px", "3\n4"):
            self.run_ctl("set", "rofi_bordersize", value, success=False)
        self.assertEqual(border.read_bytes(), original)
        self.assertEqual(border.stat().st_ino, before.st_ino)
        self.assertEqual(border.stat().st_mtime_ns, before.st_mtime_ns)

    def test_missing_or_malformed_rofi_border_uses_default(self) -> None:
        border = self.shipped_setting("rofi-border.rasi")
        border.unlink()
        self.assertEqual(self.run_ctl("get", "rofi_bordersize").stdout, "2")
        self.run_ctl("set", "rofi_bordersize", "3", success=False)
        self.assertFalse(border.exists())
        for content in (
            b"* { border-width: badpx; }\n",
            b"/* border-width: 5px */\n",
            b"* { other-border-width: 4px; }\n",
            b"* { border-width: 4px; \n",
        ):
            border.write_bytes(content)
            self.assertEqual(self.run_ctl("get", "rofi_bordersize").stdout, "2")
            self.run_ctl("set", "rofi_bordersize", "3", success=False)
            self.assertEqual(border.read_bytes(), content)

        border.write_bytes(b"* { border-width: 6px; }\n")
        self.assertEqual(self.run_ctl("get", "rofi_bordersize").stdout, "2")
        self.run_ctl("set", "rofi_bordersize", "3")
        self.assertEqual(self.run_ctl("get", "rofi_bordersize").stdout, "3")

    def test_rofi_font_round_trip(self) -> None:
        font = self.shipped_setting("rofi-font.rasi")
        self.run_ctl("set", "rofi_font", "Sans 12")
        self.assertEqual(self.run_ctl("get", "rofi_font").stdout, "Sans 12")
        self.assertEqual(font.read_bytes(), b'configuration { font: "Sans 12"; }\n')

    def test_replace_honors_checkpoint(self) -> None:
        self.assertEqual(self.run_ctl("get", "replace").stdout, "old")
        self.run_ctl("set", "replace", "new value")
        self.assertEqual(
            self.replace.read_text(encoding="utf-8"),
            "value = before\n# marker\nvalue = new value\n",
        )
        self.assertEqual(self.run_ctl("get", "replace").stdout, "new value")

    def test_invalid_choice_and_multiline_values_are_rejected(self) -> None:
        self.run_ctl("set", "choice", "three", success=False)
        self.run_ctl("set", "choice", "one\ntwo", success=False)
        self.assertFalse(self.choice.exists())

    def test_dynamic_choices_include_safe_file_symlinks(self) -> None:
        self.assertEqual(
            self.run_ctl("choices", "variant").stdout,
            "direct.conf\nlinked.conf\n",
        )
        self.run_ctl("set", "variant", "linked.conf")
        self.assertEqual(self.run_ctl("get", "variant").stdout, "linked.conf")
        self.assertEqual(
            self.variant_selector.read_text(encoding="utf-8"),
            "source = variants/linked.conf\n",
        )
        self.run_ctl("set", "variant", "outside.conf", success=False)

    def test_direct_and_symlink_path_escapes_are_rejected(self) -> None:
        self.run_ctl("set", "outside", "unsafe", success=False)
        self.run_ctl("set", "symlink_escape", "unsafe", success=False)
        self.assertFalse((self.outside / "escaped").exists())


if __name__ == "__main__":
    unittest.main(verbosity=2)
