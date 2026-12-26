#!/usr/bin/env bash
# Tests shell de modules/kodi-audio-route.sh, sans Nix ni matériel.
#
# Chaque cas pose ses propres fixtures ELD dans un répertoire temporaire et
# relit la valeur écrite dans guisettings.xml (ou le payload JSON-RPC capturé
# par le faux `curl`). Les erreurs XML/curl sont aussi vérifiées : l'unité doit
# échouer au lieu de laisser Kodi sur une ancienne sortie.

set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
SCRIPT=${KIOSK_AUDIO_ROUTE:-$ROOT/modules/kodi-audio-route.sh}
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

BASH_BIN=$(command -v bash)
mkdir -p "$TMP/bin"
cat >"$TMP/bin/curl" <<EOF
#!$BASH_BIN
# Bouchon : capture --data sans aucun accès réseau.
while (( \$# )); do
  case \$1 in
    --data)
      printf '%s' "\$2" > "\${KIOSK_TEST_CURL_DATA:?}"
      shift 2
      ;;
    *) shift ;;
  esac
done
EOF
chmod +x "$TMP/bin/curl"
export PATH="$TMP/bin:$PATH"

bash -n "$SCRIPT"
echo "PASS bash -n"

pass=0
fail=0

settings="$TMP/guisettings.xml"
eld_glob="$TMP/card*/eld#*"

write_settings() {
  cat >"$settings" <<'XML'
<?xml version="1.0" encoding="UTF-8" standalone="yes" ?>
<settings version="2">
  <setting id="services.webserverpassword" default="true">secret</setting>
</settings>
XML
}

write_eld() {
  local card=$1 file=$2 content=$3
  mkdir -p "$TMP/$card"
  printf '%s\n' "$content" >"$TMP/$card/$file"
}

reset_fixtures() {
  rm -rf "$TMP"/card* "$settings" "$TMP"/rpc.json
  write_settings
}

expect_device() {
  local name=$1 expected=$2 mode=$3
  shift 3
  local out rc=0
  out=$(env KIOSK_SETTINGS="$settings" \
    KIOSK_HDMI_DEVICE="${KIOSK_HDMI_DEVICE:-default}" \
    KIOSK_ANALOG_DEVICE="${KIOSK_ANALOG_DEVICE:-default}" \
    KIOSK_ELD_CARD="${KIOSK_ELD_CARD:-}" \
    KIOSK_ELD_GLOB="$eld_glob" \
    "$@" bash "$SCRIPT" "$mode" 2>&1) || rc=$?
  if (( rc != 0 )); then
    echo "FAIL $name: code $rc : $out" >&2
    fail=$((fail + 1))
    return
  fi
  local count actual
  count=$(xmlstarlet sel -t -v "count(//setting[@id='audiooutput.audiodevice']/@default)" "$settings")
  actual=$(xmlstarlet sel -t -v "//setting[@id='audiooutput.audiodevice']" "$settings")
  if [[ $count == 0 && $actual == "$expected" ]]; then
    echo "PASS $name -> $actual"
    pass=$((pass + 1))
  else
    echo "FAIL $name: attendu «$expected» sans @default, obtenu «$actual» (default=$count)" >&2
    fail=$((fail + 1))
  fi
}

expect_failure() {
  local name=$1
  shift
  local out rc=0
  out=$(env KIOSK_SETTINGS="$settings" \
    KIOSK_HDMI_DEVICE="${KIOSK_HDMI_DEVICE:-default}" \
    KIOSK_ANALOG_DEVICE="${KIOSK_ANALOG_DEVICE:-default}" \
    KIOSK_ELD_CARD="${KIOSK_ELD_CARD:-}" \
    KIOSK_TEST_XMLSTARLET="${KIOSK_TEST_XMLSTARLET:-}" \
    KIOSK_ELD_GLOB="$eld_glob" \
    "$@" bash "$SCRIPT" boot 2>&1) || rc=$?
  if (( rc != 0 )); then
    echo "PASS $name (échec attendu : $out)"
    pass=$((pass + 1))
  else
    echo "FAIL $name: l'unité a réussi alors qu'elle devait échouer" >&2
    fail=$((fail + 1))
  fi
}

# 1. Noyau 7.3+ : monitor_present et eld_valid absents, eld_version >= 0x2.
reset_fixtures
write_eld card1 'eld#0.0' $'eld_version\t[0x2] CEA-861D or below\nsad_count\t6'
expect_device "eld-deux-champs-absents" 'ALSA:default|HDMI' boot

# 2. eld_valid=0 refusé, y compris sans monitor_present (repli strict).
reset_fixtures
write_eld card1 'eld#0.0' $'eld_valid\t0\neld_version\t[0x2] CEA-861D or below\nsad_count\t6'
expect_device "eld-valid-0-seul" 'ALSA:default|Analog' boot

reset_fixtures
write_eld card1 'eld#0.0' $'monitor_present\t1\neld_valid\t0\nsad_count\t6'
expect_device "eld-valid-0-avec-monitor" 'ALSA:default|Analog' boot

# 3. monitor_present=0 et sad_count=0.
reset_fixtures
write_eld card1 'eld#0.0' $'monitor_present\t0\neld_valid\t1\nsad_count\t6'
expect_device "monitor-present-0" 'ALSA:default|Analog' boot

reset_fixtures
write_eld card1 'eld#0.0' $'monitor_present\t1\neld_valid\t1\nsad_count\t0'
expect_device "sad-count-0" 'ALSA:default|Analog' boot

reset_fixtures
write_eld card1 'eld#0.0' $'eld_version\t[0x2] CEA-861D or below\nsad_count\t0'
expect_device "noyau73-sad-count-0" 'ALSA:default|Analog' boot

# 4. Version ELD invalide et champ malformé : jamais traités comme « absents ».
reset_fixtures
write_eld card1 'eld#0.0' $'eld_version\t[0x1] CEA-861\nsad_count\t6'
expect_device "eld-version-1" 'ALSA:default|Analog' boot

reset_fixtures
write_eld card1 'eld#0.0' $'eld_valid\tmaybe\neld_version\t[0x2] CEA-861D or below\nsad_count\t6'
expect_device "eld-champ-malforme" 'ALSA:default|Analog' boot

# 5. ELD valide multi-cartes : rattachement au PCM HDMI configuré.
reset_fixtures
write_eld card0 'eld#0.0' $'monitor_present\t0\neld_valid\t0\nsad_count\t0'
write_eld card1 'eld#0.0' $'monitor_present\t1\neld_valid\t1\nsad_count\t6'
KIOSK_HDMI_DEVICE='hw:1,0' expect_device "multi-cartes-hw1" 'ALSA:hw:1,0|HDMI' boot
KIOSK_ELD_CARD=1 expect_device "multi-cartes-default-eldcard1" 'ALSA:default|HDMI' boot

# 6. Inverser les cartes : hw:1,0 ni KIOSK_ELD_CARD=1 ne doivent lire
# l'ELD valide de card0 ; le repli analogique utilise analogDevice.
reset_fixtures
write_eld card0 'eld#0.0' $'monitor_present\t1\neld_valid\t1\nsad_count\t6'
write_eld card1 'eld#0.0' $'monitor_present\t1\neld_valid\t0\nsad_count\t0'
KIOSK_HDMI_DEVICE='hw:1,0' expect_device "multi-cartes-hw1-invalide" 'ALSA:default|Analog' boot
KIOSK_ELD_CARD=1 expect_device "multi-cartes-eldcard1-invalide" 'ALSA:default|Analog' boot

# 7. XML manquant / invalide / échec d'écriture : l'unité doit échouer.
reset_fixtures
write_eld card1 'eld#0.0' $'eld_version\t[0x2] CEA-861D or below\nsad_count\t6'
rm -f "$settings"
expect_failure "xml-manquant"

printf '<settings><broken>' >"$settings"
expect_failure "xml-invalide"

reset_fixtures
write_eld card1 'eld#0.0' $'eld_version\t[0x2] CEA-861D or below\nsad_count\t6'
real_xmlstarlet=$(command -v xmlstarlet)
cat >"$TMP/bin/xmlstarlet" <<EOF
#!$BASH_BIN
# Simule un échec d'écriture xmlstarlet (disque plein, permission refusée).
if [[ \${1:-} == ed ]]; then
  echo "xmlstarlet simulé en échec" >&2
  exit 5
fi
exec "\$KIOSK_TEST_XMLSTARLET" "\$@"
EOF
chmod +x "$TMP/bin/xmlstarlet"
KIOSK_TEST_XMLSTARLET="$real_xmlstarlet" expect_failure "xmlstarlet-echec"
rm -f "$TMP/bin/xmlstarlet"

# 8. XML sans audiooutput.audiodevice : création explicite du setting.
reset_fixtures
write_eld card1 'eld#0.0' $'eld_version\t[0x2] CEA-861D or below\nsad_count\t6'
expect_device "xml-setting-absent-cree" 'ALSA:default|HDMI' boot
count=$(xmlstarlet sel -t -v "count(//setting[@id='audiooutput.audiodevice'])" "$settings")
if [[ $count == 1 ]]; then
  echo "PASS xml-setting-cree-une-seule-fois"
  pass=$((pass + 1))
else
  echo "FAIL xml-setting-cree-une-seule-fois: count=$count" >&2
  fail=$((fail + 1))
fi

# 9. Valeur ALSA avec « " » et « \ » : JSON-RPC sérialisé proprement.
reset_fixtures
write_eld card1 'eld#0.0' $'eld_version\t[0x2] CEA-861D or below\nsad_count\t6'
KIOSK_HDMI_DEVICE='hdmi"dev\1' \
KIOSK_TEST_CURL_DATA="$TMP/rpc.json" \
expect_device "alsa-caracteres-speciaux" 'ALSA:hdmi"dev\1|HDMI' live

python3 - "$TMP/rpc.json" <<'PY'
import json, sys
raw = open(sys.argv[1]).read()
obj = json.loads(raw)
assert obj["method"] == "Settings.SetSettingValue", obj
assert obj["params"]["setting"] == "audiooutput.audiodevice", obj
assert obj["params"]["value"] == 'ALSA:hdmi"dev\\1|HDMI', obj
assert '\\"' in raw and '\\\\' in raw, raw
print("PASS json-rpc-echappe")
PY

# 10. Échec curl en mode live : l'unité doit échouer.
cat >"$TMP/bin/curl" <<EOF
#!$BASH_BIN
echo "curl simulé en échec" >&2
exit 7
EOF
chmod +x "$TMP/bin/curl"
if env KIOSK_SETTINGS="$settings" KIOSK_HDMI_DEVICE=default \
  KIOSK_ANALOG_DEVICE=default KIOSK_ELD_GLOB="$eld_glob" \
  bash "$SCRIPT" live >/dev/null 2>&1; then
  echo "FAIL curl-echec-doitchouer" >&2
  fail=$((fail + 1))
else
  echo "PASS curl-echec-doitchouer"
  pass=$((pass + 1))
fi

echo "TOTAL: pass=$pass fail=$fail"
(( fail == 0 ))
