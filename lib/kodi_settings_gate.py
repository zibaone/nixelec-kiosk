#!/usr/bin/env python3
"""Gate des réglages Kodi déclaratifs (nixelec.kiosk).

Source de vérité : les XML du paquet Kodi assemblé, pas une map maintenue ici.
Le script lit

  <kodi>/system/settings/settings.xml
  <kodi>/system/settings/linux.xml          (obligatoire : y vivent
                                             videoplayer.useprimedecoder et
                                             videoscreen.limitguisize)
  <kodi>/addons/<id>/resources/settings.xml

et vérifie chaque couple id → valeur de `settings` (guisettings) et
`addonSettings` (addon_data/<addon>/settings.xml) :

  - l'addon est installé et l'id est déclaré ;
  - le type est inscriptible (`action`, `button`, `lsep`, `sep`, `separator`
    n'ont pas de valeur persistante) ;
  - la valeur est parseable par Kodi : booléen textuel, entier, enum dans
    0..n-1 (lvalues/values compte les entrées), slider `option="int"` dans
    `range`, texte pour le reste.

On ne compare PAS le type Nix au type Kodi : Kodi stocke du texte. `"true"`
est une valeur booléenne valide, et `appearance.icon_style` est un entier même
quand ses libellés viennent de `lvalues`.

Stdlib seulement : ce script tourne au build, il n'entre pas dans la fermeture
runtime du kiosque (`system.checks` n'est pas dans le système construit).

Sortie : 0 si tout passe, 1 si au moins une map est invalide, 2 si un fichier
de référence manque ou est illisible (le gate ne peut pas conclure).
"""

from __future__ import annotations

import argparse
import json
import re
import sys
import xml.etree.ElementTree as ET
from dataclasses import dataclass
from pathlib import Path

# Types Kodi qui n'ont pas de valeur persistante : un id qui les porte ne peut
# pas être écrit dans userdata.
NON_WRITABLE = {"action", "button", "lsep", "sep", "separator", "label"}

# Familles du contrat (docs/reglages-addons.md §5). Un type absent de toutes
# les familles est refusé : le gate ne devine pas comment Kodi le parse.
BOOL_TYPES = {"bool", "boolean", "toggle", "enable"}
INT_TYPES = {"integer", "spinner", "range"}
FLOAT_TYPES = {"number"}
STRING_TYPES = {
    "string",
    "text",
    "file",
    "folder",
    "path",
    "edit",
    "list",
    "select",
    "labelenum",
    "addon",
}
SLIDER = "slider"
ENUM = "enum"

INT_RE = re.compile(r"^[+-]?[0-9]+$")
FLOAT_RE = re.compile(r"^[+-]?([0-9]+\.?[0-9]*|\.[0-9]+)([eE][+-]?[0-9]+)?$")
BOOL_TEXT = {"true", "false", "1", "0"}


class GateError(Exception):
    """Le gate ne peut pas conclure : fichier manquant ou illisible."""


@dataclass(frozen=True)
class Decl:
    """Déclaration d'un réglage dans un XML Kodi."""

    id: str
    type: str
    element: ET.Element


@dataclass
class Declarations:
    """Les réglages typés d'un fichier, et les ids déclarés sans type."""

    typed: dict[str, Decl]
    untyped: set[str]


def _parse(path: Path) -> ET.Element:
    if not path.is_file():
        raise GateError(f"fichier requis absent : {path}")
    try:
        return ET.parse(path).getroot()
    except ET.ParseError as exc:
        raise GateError(f"XML illisible : {path} ({exc})") from exc


def _decls(root: ET.Element) -> Declarations:
    typed: dict[str, Decl] = {}
    untyped: set[str] = set()
    for element in root.iter("setting"):
        setting_id = element.get("id")
        if not setting_id:
            # Une entrée sans id (lsep, sep, action de catégorie) n'est pas un
            # réglage : elle ne peut pas être dans une map.
            continue
        type_ = (element.get("type") or "").strip().lower()
        if not type_:
            # Un réglage déclaré sans type n'a pas de valeur persistante ; un
            # fichier de plateforme peut aussi redéclarer un id pour changer
            # une visibilité sans répéter son type (videoscreen.fakefullscreen
            # dans linux.xml) : ce n'est alors pas une déclaration et la
            # première reste la référence.
            untyped.add(setting_id)
            continue
        typed[setting_id] = Decl(setting_id, type_, element)
    return Declarations(typed, untyped)


def load_core(kodi: Path) -> tuple[Declarations, dict[str, list[str]]]:
    """Fusionne settings.xml et linux.xml ; signale les conflits de type.

    linux.xml est obligatoire : sans lui, deux ids de la flotte sont déclarés
    absents à tort (`videoplayer.useprimedecoder`, `videoscreen.limitguisize`).
    """
    settings_file = kodi / "system" / "settings" / "settings.xml"
    linux_file = kodi / "system" / "settings" / "linux.xml"
    typed: dict[str, Decl] = {}
    untyped: set[str] = set()
    conflicts: dict[str, list[str]] = {}

    for path in (settings_file, linux_file):
        declarations = _decls(_parse(path))
        untyped |= declarations.untyped
        for setting_id, decl in declarations.typed.items():
            previous = typed.get(setting_id)
            if previous is not None:
                if previous.type != decl.type:
                    conflicts[setting_id] = [previous.type, decl.type]
                continue
            typed[setting_id] = decl
    return Declarations(typed, untyped), conflicts


def load_addon(kodi: Path, addon: str) -> Declarations:
    path = kodi / "addons" / addon / "resources" / "settings.xml"
    if not (kodi / "addons" / addon).is_dir():
        raise GateError(f"addon absent du paquet Kodi assemblé : {addon}")
    if not path.is_file():
        raise GateError(f"addon sans resources/settings.xml : {addon} ({path})")
    return _decls(_parse(path))


def _as_int(value: object) -> int | None:
    # bool est une sous-classe de int en Python : `true` ne doit pas passer
    # pour l'entier 1.
    if isinstance(value, bool):
        return None
    if isinstance(value, int):
        return value
    if isinstance(value, str) and INT_RE.match(value.strip()):
        return int(value.strip())
    return None


def _as_bool(value: object) -> bool | None:
    if isinstance(value, bool):
        return value
    if isinstance(value, str):
        lowered = value.strip().lower()
        if lowered in BOOL_TEXT:
            return lowered in ("true", "1")
    return None


def _as_float(value: object) -> float | None:
    if isinstance(value, bool):
        return None
    if isinstance(value, (int, float)):
        return float(value)
    if isinstance(value, str) and FLOAT_RE.match(value.strip()):
        return float(value.strip())
    return None


def _received(value: object) -> str:
    if isinstance(value, bool):
        return "un booléen"
    if isinstance(value, int):
        return f"l'entier {value}"
    if isinstance(value, str):
        shown = value if len(value) <= 60 else value[:57] + "..."
        return f"le texte «{shown}»"
    return f"une valeur {type(value).__name__}"


def _option_values(decl: Decl) -> list[int] | None:
    """Valeurs d'un `<constraints><options>` à enfants `<option>` numériques.

    `options` peut aussi être une *référence* textuelle (`shutdownstates`),
    que le gate ne sait pas résoudre : on ne valide alors rien.
    """
    options = decl.element.find("./constraints/options")
    if options is None:
        return None
    values: list[int] = []
    for option in options.findall("option"):
        parsed = _as_int((option.text or "").strip())
        if parsed is None:
            return None
        values.append(parsed)
    return values or None


def _enum_count(decl: Decl) -> int | None:
    for attribute in ("lvalues", "values"):
        raw = decl.element.get(attribute)
        if raw:
            return len([entry for entry in raw.split("|") if entry != ""])
    return None


def _check_bounds(decl: Decl, number: int | float) -> str | None:
    constraints = decl.element.find("./constraints")
    if constraints is None:
        return None
    minimum = constraints.findtext("minimum")
    maximum = constraints.findtext("maximum")
    if minimum is not None and INT_RE.match(minimum.strip()):
        if number < int(minimum.strip()):
            return f"hors bornes ({minimum.strip()}..{maximum or '∞'})"
    if maximum is not None and INT_RE.match(maximum.strip()):
        if number > int(maximum.strip()):
            return f"hors bornes ({minimum or '-∞'}..{maximum.strip()})"
    return None


def check_value(decl: Decl, value: object) -> str | None:
    """None si la valeur passe, sinon la raison (sans la valeur pour les
    types où elle n'a pas de sens)."""
    type_ = decl.type

    if type_ in NON_WRITABLE:
        return "type non inscriptible (aucune valeur persistante)"

    if type_ in BOOL_TYPES:
        if _as_bool(value) is None:
            return f"booléen attendu (true/false/1/0), reçu {_received(value)}"
        return None

    if type_ in INT_TYPES:
        number = _as_int(value)
        if number is None:
            return f"entier attendu, reçu {_received(value)}"
        options = _option_values(decl)
        if options is not None and number not in options:
            return f"entier hors des options déclarées {options}, reçu {number}"
        bounds = _check_bounds(decl, number)
        if bounds is not None:
            return bounds
        return None

    if type_ == SLIDER:
        if (decl.element.get("option") or "").strip() == "int":
            number = _as_int(value)
            if number is None:
                return f"entier attendu (slider int), reçu {_received(value)}"
            raw_range = decl.element.get("range")
            if raw_range:
                bounds = [part.strip() for part in raw_range.split(",")]
                if len(bounds) != 3 or not all(INT_RE.match(part) for part in bounds):
                    return f"range illisible «{raw_range}»"
                low, _step, high = (int(part) for part in bounds)
                if not low <= number <= high:
                    return f"hors range {low}..{high}, reçu {number}"
            return None
        number = _as_float(value)
        if number is None:
            return f"nombre attendu, reçu {_received(value)}"
        bounds = _check_bounds(decl, number)
        return bounds

    if type_ == ENUM:
        number = _as_int(value)
        if number is None:
            return f"entier attendu (enum), reçu {_received(value)}"
        count = _enum_count(decl)
        if count is None:
            return "enum sans lvalues/values : plage invérifiable"
        if not 0 <= number < count:
            return f"hors 0..{count - 1} ({count} entrées), reçu {number}"
        return None

    if type_ in FLOAT_TYPES:
        number = _as_float(value)
        if number is None:
            return f"chaîne numérique attendue, reçu {_received(value)}"
        return _check_bounds(decl, number)

    if type_ in STRING_TYPES:
        if isinstance(value, (str, int)) and not isinstance(value, bool):
            return None
        # Un booléen Nix rendu en texte n'a pas de sens pour un réglage texte.
        return f"chaîne attendue, reçu {_received(value)}"

    return f"type Kodi «{type_}» inconnu du gate"


def validate(
    host: str,
    kodi: Path,
    settings: dict[str, object],
    addon_settings: dict[str, dict[str, object]],
) -> list[str]:
    """Liste des erreurs, préfixées par hôte / addon / id / type."""
    errors: list[str] = []
    core, conflicts = load_core(kodi)

    for setting_id, value in settings.items():
        label = f"{host}: core: id «{setting_id}»"
        if setting_id in conflicts:
            left, right = conflicts[setting_id]
            errors.append(
                f"{label} : conflit de type entre settings.xml ({left}) "
                f"et linux.xml ({right})"
            )
            continue
        decl = core.typed.get(setting_id)
        if decl is None:
            if setting_id in core.untyped:
                errors.append(f"{label} : déclaré sans type (non inscriptible)")
            else:
                errors.append(f"{label} : id absent de settings.xml et linux.xml")
            continue
        reason = check_value(decl, value)
        if reason is not None:
            errors.append(f"{label} : type {decl.type} : {reason}")

    for addon, entries in addon_settings.items():
        try:
            decls = load_addon(kodi, addon)
        except GateError as exc:
            errors.append(f"{host}: addon {addon} : {exc}")
            continue
        for setting_id, value in entries.items():
            label = f"{host}: addon {addon}: id «{setting_id}»"
            decl = decls.typed.get(setting_id)
            if decl is None:
                if setting_id in decls.untyped:
                    errors.append(f"{label} : déclaré sans type (non inscriptible)")
                else:
                    errors.append(f"{label} : id absent de resources/settings.xml")
                continue
            reason = check_value(decl, value)
            if reason is not None:
                errors.append(f"{label} : type {decl.type} : {reason}")

    return errors


def load_maps(path: Path) -> tuple[dict[str, object], dict[str, dict[str, object]]]:
    try:
        raw = json.loads(path.read_text())
    except OSError as exc:
        raise GateError(f"maps illisibles : {path} ({exc})") from exc
    except json.JSONDecodeError as exc:
        raise GateError(f"maps invalides (JSON) : {path} ({exc})") from exc
    if not isinstance(raw, dict):
        raise GateError(f"maps invalides : {path} (objet attendu)")

    settings = raw.get("settings", {})
    addon_settings = raw.get("addonSettings", {})
    if not isinstance(settings, dict):
        raise GateError("maps invalides : «settings» doit être un objet")
    if not isinstance(addon_settings, dict) or not all(
        isinstance(entry, dict) for entry in addon_settings.values()
    ):
        raise GateError("maps invalides : «addonSettings» doit être addon → objet")
    return settings, addon_settings


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Vérifie les maps de réglages Kodi contre les XML du paquet assemblé."
    )
    parser.add_argument("--host", required=True, help="nom de l'hôte, pour le message")
    parser.add_argument(
        "--kodi",
        required=True,
        type=Path,
        help="racine share/kodi du paquet assemblé (system/ + addons/)",
    )
    parser.add_argument(
        "--maps",
        required=True,
        type=Path,
        help="JSON {settings: {...}, addonSettings: {addon: {...}}}",
    )
    args = parser.parse_args(argv)

    try:
        settings, addon_settings = load_maps(args.maps)
        errors = validate(args.host, args.kodi, settings, addon_settings)
    except GateError as exc:
        print(f"kodi-settings gate : {exc}", file=sys.stderr)
        return 2

    if errors:
        print(
            f"kodi-settings gate : {len(errors)} réglage(s) invalide(s) "
            f"pour l'hôte {args.host} :",
            file=sys.stderr,
        )
        for error in errors:
            print(f"  - {error}", file=sys.stderr)
        return 1

    total = len(settings) + sum(len(entries) for entries in addon_settings.values())
    print(f"kodi-settings gate : {total} réglage(s) vérifié(s) pour {args.host}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
