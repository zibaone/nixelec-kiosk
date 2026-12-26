#!/usr/bin/env bash
# Choose Kodi's audio output from the HDMI sink's ELD.
#
# The kernel publishes one ELD per HDMI audio device under /proc/asound. A
# television advertises at least one short audio descriptor (sad_count > 0); a
# monitor without speakers advertises none (measured on an HP E23 G4). Kodi is
# pointed at ALSA:<hdmi_device> when audio is available, otherwise at
# ALSA:<analog_device>.
#
# Modes:
#   boot  write guisettings.xml only (runs before kodi-gbm)
#   live  also switch the running Kodi over JSON-RPC (udev hotplug)
#
# Values come from the environment so the script stays testable without Nix:
#   KIOSK_SETTINGS, KIOSK_HDMI_DEVICE, KIOSK_ANALOG_DEVICE,
#   KIOSK_WEB_USER, KIOSK_WEB_PORT
# Optional:
#   KIOSK_ELD_GLOB (test override, defaults to /proc/asound/card*/eld#*)
#   KIOSK_ELD_CARD (ALSA card index carrying the HDMI ELD)
#
# L'ELD est rattaché au PCM HDMI configuré : `hw:N,M` ne lit que
# /proc/asound/cardN/eld#*. Avec `default` (défaut de audio.hdmiDevice), ALSA
# résout le PCM vers la carte désignée par l'hôte (`alsaDefaultPcm` = hw:1,0
# sur H616/H618) : renseigner KIOSK_ELD_CARD=1 (option audio.eldCard) pour ne
# pas mélanger l'ELD d'une autre carte. Sans KIOSK_ELD_CARD ni `hw:N,M`, toutes
# les cartes restent parcourues (compatibilité ascendante).

set -euo pipefail

mode="${1:-boot}"
settings="${KIOSK_SETTINGS:?KIOSK_SETTINGS is required}"
hdmi_device="${KIOSK_HDMI_DEVICE:?KIOSK_HDMI_DEVICE is required}"
analog_device="${KIOSK_ANALOG_DEVICE:?KIOSK_ANALOG_DEVICE is required}"
eld_glob="${KIOSK_ELD_GLOB:-/proc/asound/card*/eld#*}"

eld_card=""
if [[ -n ${KIOSK_ELD_CARD:-} ]]; then
  [[ ${KIOSK_ELD_CARD} =~ ^[0-9]+$ ]] || {
    echo "kodi-audio-route: KIOSK_ELD_CARD invalide : ${KIOSK_ELD_CARD}" >&2
    exit 1
  }
  eld_card=$KIOSK_ELD_CARD
elif [[ $hdmi_device =~ ^hw:([0-9]+),[0-9]+$ ]]; then
  eld_card=${BASH_REMATCH[1]}
fi

hdmi_audio=0

read_eld() {
  hdmi_audio=0
  local f present valid sads ver
  # shellcheck disable=SC2086  # the glob must expand
  for f in $eld_glob; do
    [[ -r $f ]] || continue
    if [[ -n $eld_card ]]; then
      [[ $f =~ /card([0-9]+)/ ]] || continue
      (( 10#${BASH_REMATCH[1]} == 10#$eld_card )) || continue
    fi
    present=$(awk '$1 == "monitor_present" { print $2; exit }' "$f" || true)
    valid=$(awk '$1 == "eld_valid" { print $2; exit }' "$f" || true)
    sads=$(awk '$1 == "sad_count" { print $2; exit }' "$f" || true)
    ver=$(awk '$1 == "eld_version" { print $2; exit }' "$f" || true)
    ver=${ver//[\[\]]/}

    # Un champ présent mais malformé n'est pas un champ absent : on refuse
    # l'ELD au lieu de basculer sur le repli noyau 7.3+.
    [[ -z ${present:-} || ${present} == 0 || ${present} == 1 ]] || continue
    [[ -z ${valid:-} || ${valid} == 0 || ${valid} == 1 ]] || continue

    # Sur les noyaux 7.3+ (sun8i-dw-hdmi), /proc/asound/card*/eld#*
    # n'expose pas monitor_present ni eld_valid : eld_version >= 0x2 avec
    # sad_count > 0 établit que le TV annonce des formats audio HDMI.
    # Ce repli ne s'applique que si les DEUX champs sont absents : si
    # eld_valid=0 est présent (même sans monitor_present), l'ELD est invalide.
    if [[ -z ${present:-} && -z ${valid:-} ]]; then
      [[ ${ver:-} =~ ^0x[0-9a-fA-F]+$ ]] || continue
      (( ver >= 2 )) || continue
    else
      [[ ${present:-0} == 1 ]] || continue
      [[ -z ${valid:-} || ${valid} == 1 ]] || continue
    fi
    if [[ ${sads:-0} =~ ^[0-9]+$ ]] && (( sads > 0 )); then
      hdmi_audio=1
      return 0
    fi
  done
  return 0
}

json_escape() {
  local s=$1
  # Un caractère de contrôle brut rendrait le JSON-RPC invalide : on refuse
  # la valeur plutôt que de la tronquer.
  if [[ $s =~ [[:cntrl:]] ]]; then
    echo "kodi-audio-route: caractère de contrôle dans le périphérique ALSA" >&2
    exit 1
  fi
  s=${s//\\/\\\\}
  s=${s//\"/\\\"}
  printf '%s' "$s"
}

read_eld

# A hotplug event can fire before the kernel has finished reading the EDID.
if [[ $mode == live && $hdmi_audio == 0 ]]; then
  for _ in {1..20}; do
    sleep 0.25
    read_eld
    [[ $hdmi_audio == 1 ]] && break
  done
fi

if [[ $hdmi_audio == 1 ]]; then
  device="ALSA:${hdmi_device}"
  # Kodi n'accepte pas `ALSA:default` sans etiquette : sans `|...` il retombe
  # sur la premiere carte enumerée (le codec analogique, sans jack sur H96 #2).
  [[ $device != *'|'* ]] && device="${device}|HDMI"
  reason="HDMI sink advertises audio"
else
  device="ALSA:${analog_device}"
  [[ $device != *'|'* ]] && device="${device}|Analog"
  reason="HDMI sink advertises no audio, or no ELD"
fi

echo "kodi-audio-route: ${reason} -> ${device}"

# Persist for the next start: Kodi rewrites guisettings.xml on exit, so the
# setting has to be there before kodi-gbm starts, every time. En live, un
# guisettings.xml encore absent signifie que Kodi n'a pas démarré : rien à
# basculer, mais l'unité ne doit pas échouer pour autant.
if [[ ! -f $settings ]]; then
  if [[ $mode == live ]]; then
    exit 0
  fi
  echo "kodi-audio-route: $settings absent" >&2
  exit 1
fi

# `xmlstarlet -u` ne crée pas le setting s'il manque et renvoyait 0 en le
# laissant intact : on crée explicitement le nœud, puis on vérifie chaque
# écriture. Tout échec fait échouer l'unité.
count=$(xmlstarlet sel -t -v "count(//setting[@id='audiooutput.audiodevice'])" "$settings") || {
  echo "kodi-audio-route: XML illisible : $settings" >&2
  exit 1
}
if (( count == 0 )); then
  xmlstarlet ed -L \
    -s "/settings" -t elem -n setting -v "" \
    -i "//setting[last()]" -t attr -n id -v "audiooutput.audiodevice" \
    "$settings" || {
      echo "kodi-audio-route: création de audiooutput.audiodevice impossible dans $settings" >&2
      exit 1
    }
fi
xmlstarlet ed -L \
  -u "//setting[@id='audiooutput.audiodevice']" -v "$device" \
  -d "//setting[@id='audiooutput.audiodevice']/@default" \
  "$settings" || {
    echo "kodi-audio-route: écriture de audiooutput.audiodevice impossible dans $settings" >&2
    exit 1
  }

if [[ $mode != live ]]; then
  exit 0
fi

# Live switch: Kodi reopens its sink without a restart (measured 2026-12-07).
# The web server password lives in guisettings in clear (the kiosk writes it
# there from the agenix secret before Kodi starts).
password=$(sed -n 's/.*<setting id="services.webserverpassword"[^>]*>\(.*\)<\/setting>.*/\1/p' "$settings" 2>/dev/null | head -n 1 || true)
[[ -n ${password:-} ]] || exit 0

json_device=$(json_escape "$device")
curl -fsS -m 5 -u "${KIOSK_WEB_USER:-kodi}:${password}" \
  -H 'Content-Type: application/json' \
  --data "{\"jsonrpc\":\"2.0\",\"method\":\"Settings.SetSettingValue\",\"params\":{\"setting\":\"audiooutput.audiodevice\",\"value\":\"${json_device}\"},\"id\":1}" \
  "http://127.0.0.1:${KIOSK_WEB_PORT:-8080}/jsonrpc" >/dev/null || {
    echo "kodi-audio-route: bascule JSON-RPC échouée" >&2
    exit 1
  }
