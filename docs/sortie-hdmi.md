# Sortie HDMI — mode, composition et limites par carte

**Portée** : la couche `nixelec-kiosk` déclare les faits
`nixelec.platform.hdmiConnector` et `nixelec.platform.videoMode` ; elle ne
compose **pas** `video=`. Le câblage appartient au consommateur (profil de
flotte ou module de compatibilité), conformément à `docs/contrat.md` : une
couche carte ne pose jamais de politique de lecteur.

## Ce que le mode fait, et ce qu'il ne fait pas

`video=${connector}:${mode}` (sans suffixe `D`) demande au noyau de placer le
connecteur dans ce mode au boot. Le noyau ajoute le mode demandé à la liste du
connecteur et le marque préféré, même s'il n'est pas dans l'EDID ; un nom de
connecteur inconnu est simplement ignoré. C'est une **préférence** : elle ne
force pas la sortie, donc un câble débranché reste visible comme tel.

Mesuré sur le kiosque : avec `video=HDMI-A-1:1920x1080@60`, Kodi logge
`GUI format 1920x1080, Display 1920x1080 @ 60.000000 Hz`. Sur un kiosque meson
mesuré, le réglage Kodi `videoscreen.resolution` ne changeait que le format du
GUI, pas le mode de sortie : c'est le mode du connecteur qui décide.

Deux confusions à éviter :

- **Le mode de sortie n'est pas la résolution du GUI.** `videoscreen.limitguisize`
  décide de la résolution de rendu : `0` = illimité, `2` = 1080/720 au-dessus de
  30 Hz, `3` = 1080, `1` = 720 (`system/settings/linux.xml` du paquet Kodi).
  Avec `limitguisize = 2` et une sortie 4K, Kodi rend le GUI en 1080 puis
  l'upscale : le scanout est 4K, l'UI ne l'est pas. Le profil de flotte HavenOS
  pose `2` par défaut ; une mesure d'UI 4K doit le passer à `0` sur l'hôte.
- **Le mode de sortie n'est pas le décodage.** Le plan vidéo peut sortir en 4K
  avec un GUI 1080 ; inversement, un GUI 4K ne prouve rien sur le VPU.

## Vérifier le mode réel sur la carte

```sh
# Modes exposés par l'EDID (le premier est le préféré) :
cat /sys/class/drm/card0-HDMI-A-1/modes

# Mode appliqué au CRTC et au plan primaire (lecture seule, Kodi garde le
# DRM master) :
modetest -M sun4i-drm -c -p

# État DRM complet (root) :
grep -A6 'connector\[0\]' /sys/kernel/debug/dri/0/state

# Ce que Kodi a choisi au démarrage :
journalctl -u kodi-gbm --no-pager | grep -m1 'GUI format'
```

`modetest` n'est pas dans le PATH des images HavenOS antérieures au
2026-11-29 ; le profil kiosque l'ajoute depuis (`pkgs.libdrm`, dont l'output
`bin` porte `modetest`, `modeprint` et `proptest`). Sur une image plus
ancienne, le binaire est dans `/nix/store/*libdrm*/bin/modetest`.

`modetest -s` (changement de mode) échoue tant que Kodi tient le DRM master :
arrêter `kodi-gbm` avant de s'en servir pour un essai manuel.

## Limites par carte

| Carte | RAM | Candidat | Raison |
|---|---|---|---|
| Orange Pi Zero 3 | 4 Go | `3840x2160@50` | scanout 4K déjà prouvé sur cette carte ; 50 Hz aligne les sources 25p sans cadence 3:2 |
| Transpeed 8K618-T | 4 Go | `3840x2160@50` | **mesuré au boot le 2026-11-29** : GUI 4K50 natif, 116 % CPU, 69,7 °C, 0 erreur EGL/DRM, 0 redémarrage ; panfrost opérationnel (Mali-G31 MC1) |
| H96 Max H618 | 2 Go | `3840x2160@30` | marge mémoire faible ; 30 Hz suffit à un GUI et laisse le plus de bande passante au plan vidéo — **non mesuré** |

`3840x2160@60` est exposé par les trois EDID mais n'est pas candidat : le
débit GPU et la thermique n'ont pas été mesurés. Le changement se fait par
carte, après mesure ; le défaut des familles reste `1920x1080@60`.

## Ce qui reste non mesuré

- **UI 4K réelle** : mesurée sur la **Transpeed** seulement (4K50 natif, 116 %
  CPU, 69,7 °C, stable au boot) ; H96 et Zero 3 non mesurées. Le fps UI à
  l'écran reste non mesurable en SSH (pas de compteur Kodi exploitable).
- **Changement de mode à chaud** : **non supporté** sur la Transpeed —
  `videoscreen.resolution` en cours de session produit des commits atomiques
  ERANGE/ENOSPC puis `eglSwapBuffers failed (EGL_BAD_ALLOC)` ; le mode 4K ne
  s'applique qu'au boot par `video=`. Le bug de fréquence 50 Hz reste ouvert.
- **4K60 et HDR** (hors périmètre : le chemin mainline ne porte pas de
  métadonnées HDR) ;
- **Interaction avec le décodage 4K** : GUI et plan vidéo se disputent la
  bande passante DRM, aucune mesure de drops dans cette configuration ;
- **Audio HDMI et CEC en 4K** : non vérifiés à ce mode.


Voir le protocole et la baseline 1080p côté flotte :
`HavenOS/docs/diagnostics/kiosque-4k-20261129.md`.
