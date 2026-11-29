#!/usr/bin/env python3
"""Tests du gate des réglages Kodi (stdlib seulement).

L'arbre Kodi assemblé est passé par l'environnement : `KODI_ASSEMBLED` pointe
sur un `kodi.withPackages` qui contient le cœur (`system/settings/*.xml`) et
la fixture `plugin.fixture.settings`. Aucun XML d'addon privé ici : ils se
testent dans le dépôt qui les porte.

Lancement : python3 tests/test_kodi_settings_gate.py
"""

import importlib.util
import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
# Le check Nix ne copie que ce fichier : le chemin du validateur vient de
# l'environnement, le repli ne sert qu'au lancement depuis le dépôt.
GATE = Path(os.environ.get("KIOSK_GATE") or (HERE.parent / "lib" / "kodi_settings_gate.py"))
KODI = Path(os.environ.get("KODI_ASSEMBLED", ""))


def load_gate():
    spec = importlib.util.spec_from_file_location("kodi_settings_gate", GATE)
    module = importlib.util.module_from_spec(spec)
    sys.modules["kodi_settings_gate"] = module
    spec.loader.exec_module(module)
    return module


gate = load_gate()

FIXTURE = "plugin.fixture.settings"

# Les huit ids de la flotte au 2026-11-28, valeurs réelles du profil HavenOS.
FLEET_SETTINGS = {
    "audiooutput.volumesteps": 20,
    "lookandfeel.font": "Arial",
    "locale.temperatureunit": "c",
    "locale.use24hourclock": "24hours",
    "services.devicename": "Salon",
    "videoplayer.useprimedecoder": "true",
    "videoscreen.limitguisize": 2,
    "powermanagement.displaysoff": 10,
}


class MissingFixture(unittest.TestCase):
    def setUp(self):
        if not KODI.is_dir():
            self.skipTest("KODI_ASSEMBLED absent : test lancé hors du check Nix")


class FleetValues(MissingFixture):
    """Ce que la flotte écrit aujourd'hui doit passer tel quel."""

    def test_eight_fleet_ids_accepted(self):
        errors = gate.validate("n150-kodi", KODI, FLEET_SETTINGS, {})
        self.assertEqual(errors, [])

    def test_prime_decoder_textual_boolean(self):
        for value in ("true", "false", "1", "0", True, False):
            errors = gate.validate(
                "h", KODI, {"videoplayer.useprimedecoder": value}, {}
            )
            self.assertEqual(errors, [], f"valeur {value!r} refusée")

    def test_limitgui_size_is_linux_xml_integer_with_options(self):
        # 6 ids dans settings.xml, 2 dans linux.xml : si linux.xml n'était pas
        # lu, cet id serait déclaré absent.
        errors = gate.validate("h", KODI, {"videoscreen.limitguisize": 2}, {})
        self.assertEqual(errors, [])
        errors = gate.validate("h", KODI, {"videoscreen.limitguisize": 9}, {})
        self.assertEqual(len(errors), 1)
        self.assertIn("hors des options", errors[0])

    def test_core_known_ids(self):
        for setting_id in FLEET_SETTINGS:
            errors = gate.validate("h", KODI, {setting_id: FLEET_SETTINGS[setting_id]}, {})
            self.assertEqual(errors, [], setting_id)


class NegativeCases(MissingFixture):
    def assert_rejected(self, settings, addon_settings, expected):
        errors = gate.validate("n150-kodi", KODI, settings, addon_settings)
        self.assertTrue(errors, f"{settings}/{addon_settings} accepté")
        joined = "\n".join(errors)
        self.assertIn(expected, joined)
        return joined

    def test_unknown_core_id(self):
        joined = self.assert_rejected({"kodi.does.not.exist": "1"}, {}, "id absent")
        self.assertIn("n150-kodi", joined)
        self.assertIn("kodi.does.not.exist", joined)

    def test_unknown_addon(self):
        joined = self.assert_rejected({}, {"plugin.video.absent": {"x": "y"}}, "addon")
        self.assertIn("plugin.video.absent", joined)

    def test_text_on_integer(self):
        joined = self.assert_rejected({"audiooutput.volumesteps": "abc"}, {}, "entier attendu")
        self.assertIn("audiooutput.volumesteps", joined)

    def test_enum_out_of_range(self):
        # deux entrées (lvalues="10|11") : 3 est hors 0..1
        joined = self.assert_rejected(
            {}, {FIXTURE: {"fixture.enum": 3}}, "hors 0..1"
        )
        self.assertIn("fixture.enum", joined)

    def test_enum_values_attribute(self):
        errors = gate.validate("h", KODI, {}, {FIXTURE: {"fixture.values_enum": "1"}})
        self.assertEqual(errors, [])
        errors = gate.validate("h", KODI, {}, {FIXTURE: {"fixture.values_enum": 2}})
        self.assertEqual(len(errors), 1)
        self.assertIn("hors 0..1", errors[0])

    def test_action_with_id(self):
        joined = self.assert_rejected(
            {}, {FIXTURE: {"fixture.action": "true"}}, "non inscriptible"
        )
        self.assertIn("fixture.action", joined)

    def test_typeless_id(self):
        self.assert_rejected({}, {FIXTURE: {"fixture.untyped": "x"}}, "sans type")

    def test_unknown_type(self):
        self.assert_rejected(
            {}, {FIXTURE: {"fixture.unknown_type": "#fff"}}, "inconnu du gate"
        )

    def test_bool_garbage(self):
        self.assert_rejected({}, {FIXTURE: {"fixture.bool": "yes"}}, "booléen attendu")

    def test_slider_out_of_range(self):
        self.assert_rejected(
            {}, {FIXTURE: {"fixture.slider": 11}}, "hors range 0..10"
        )

    def test_slider_not_integer(self):
        self.assert_rejected(
            {}, {FIXTURE: {"fixture.slider": "4.5"}}, "entier attendu"
        )

    def test_integer_bounds(self):
        self.assert_rejected({}, {FIXTURE: {"fixture.int": 101}}, "hors bornes")

    def test_text_receives_bool(self):
        self.assert_rejected(
            {}, {FIXTURE: {"fixture.text": True}}, "chaîne attendue"
        )

    def test_missing_linux_xml_is_a_hard_error(self):
        with tempfile.TemporaryDirectory() as tmp:
            kodi = Path(tmp) / "kodi"
            (kodi / "system" / "settings").mkdir(parents=True)
            (kodi / "system" / "settings" / "settings.xml").write_text(
                "<settings/>", encoding="utf-8"
            )
            with self.assertRaises(gate.GateError) as caught:
                gate.validate("h", kodi, {"videoplayer.useprimedecoder": "true"}, {})
            self.assertIn("linux.xml", str(caught.exception))


class Conflict(MissingFixture):
    def test_conflicting_types_rejected(self):
        with tempfile.TemporaryDirectory() as tmp:
            kodi = Path(tmp) / "kodi"
            settings_dir = kodi / "system" / "settings"
            settings_dir.mkdir(parents=True)
            (settings_dir / "settings.xml").write_text(
                '<settings><setting id="x.y" type="string" /></settings>', encoding="utf-8"
            )
            (settings_dir / "linux.xml").write_text(
                '<settings><setting id="x.y" type="integer" /></settings>', encoding="utf-8"
            )
            errors = gate.validate("h", kodi, {"x.y": "1"}, {})
            self.assertEqual(len(errors), 1)
            self.assertIn("conflit de type", errors[0])
            self.assertIn("x.y", errors[0])

    def test_platform_redeclaration_without_type_is_not_a_conflict(self):
        with tempfile.TemporaryDirectory() as tmp:
            kodi = Path(tmp) / "kodi"
            settings_dir = kodi / "system" / "settings"
            settings_dir.mkdir(parents=True)
            (settings_dir / "settings.xml").write_text(
                '<settings><setting id="x.y" type="boolean" /></settings>', encoding="utf-8"
            )
            (settings_dir / "linux.xml").write_text(
                '<settings><setting id="x.y" visible="false" /></settings>', encoding="utf-8"
            )
            errors = gate.validate("h", kodi, {"x.y": "true"}, {})
            self.assertEqual(errors, [])


class CommandLine(MissingFixture):
    def run_cli(self, maps, *extra):
        with tempfile.TemporaryDirectory() as tmp:
            maps_path = Path(tmp) / "maps.json"
            maps_path.write_text(json.dumps(maps), encoding="utf-8")
            return subprocess.run(
                [
                    sys.executable,
                    str(GATE),
                    "--host",
                    "kiosk-check",
                    "--kodi",
                    str(KODI),
                    "--maps",
                    str(maps_path),
                    *extra,
                ],
                capture_output=True,
                text=True,
                check=False,
            )

    def test_valid_map_exits_zero(self):
        result = self.run_cli(
            {
                "settings": FLEET_SETTINGS,
                "addonSettings": {FIXTURE: {"fixture.bool": True, "fixture.enum": 1}},
            }
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("kiosk-check", result.stdout)

    def test_invalid_map_names_host_addon_id_and_type(self):
        result = self.run_cli(
            {"settings": {}, "addonSettings": {FIXTURE: {"fixture.enum": 7}}}
        )
        self.assertEqual(result.returncode, 1)
        self.assertIn("kiosk-check", result.stderr)
        self.assertIn(FIXTURE, result.stderr)
        self.assertIn("fixture.enum", result.stderr)
        self.assertIn("enum", result.stderr)
        self.assertIn("0..1", result.stderr)


if __name__ == "__main__":
    unittest.main(verbosity=2)
