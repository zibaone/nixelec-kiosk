# Contrat entre la couche carte et la couche kiosque

Deux arbres d'options, un seul sens de dépendance :

- **`nixelec.platform.*`** — les *faits*. La couche carte les publie. Ce
  fichier les déclare (`modules/platform.nix`) ; il ne les configure pas.
- **`nixelec.kiosk.*`** — les *options*. Le profil de flotte (ou le module de
  compatibilité de la carte) les pose, en recopiant les faits.

```
couche carte ──publie──▶ nixelec.platform.* ──câblage──▶ nixelec.kiosk.* ──▶ service Kodi
```

La couche carte ne pose **jamais** `nixelec.kiosk.*` : elle publierait une
politique de lecteur alors qu'elle ne connaît que du matériel, et devrait
importer la couche kiosque — la dépendance s'inverserait.

## Les faits (`nixelec.platform.*`)

| Option | Type | Défaut | Rôle |
|---|---|---|---|
| `cecDriver` | `nullOr str` | `null` | module noyau CEC (`dw-hdmi-cec`, `cec-meson-ao`…) ; `null` = pas de CEC noyau (adaptateur libCEC USB possible) |
| `hdmiConnector` | `nullOr str` | `null` | nom noyau du connecteur (`HDMI-A-1`), sans préfixe carte |
| `videoMode` | `nullOr str` | `null` | mode préféré (`1920x1080@60`, `3840x2160@50`) ; préférence, jamais de suffixe `D` — voir `docs/sortie-hdmi.md` |
| `watchdog.enable` | `bool` | `false` | watchdog matériel **prouvé** sur la carte |
| `watchdog.maxTimeout` | `nullOr int` | `null` | plafond matériel en secondes (`max_timeout`) |
| `kodiPackage` | `nullOr package` | `null` | paquet Kodi qui décode sur cette plateforme |

Tous les défauts sont nuls : la couche neutre ne doit contenir aucun à-priori
sur une famille de SoC.

## Le câblage (une seule fois, là où les deux étages sont visibles)

```nix
nixelec.kiosk = {
  enable = true;
  package = config.nixelec.platform.kodiPackage;          # ou un choix de flotte (x86)

  cec = {
    enable = true;
    driver = config.nixelec.platform.cecDriver;
    connector = "card0-${config.nixelec.platform.hdmiConnector}";
    hotplugRecovery = true;                                # exige driver ET connector
  };

  watchdog.enable = config.nixelec.platform.watchdog.enable;

  extraKernelParams = [
    "video=${config.nixelec.platform.hdmiConnector}:${config.nixelec.platform.videoMode}"
  ];
};
```

`cec.connector` attend le nom **sysfs complet** (`card0-HDMI-A-1`) ; le fait
`hdmiConnector` est le nom noyau (`HDMI-A-1`), d'où la composition. L'index de
carte vaut `0` sur toutes les cibles actuelles (un seul GPU).

### Le mode de sortie

Le même fait `videoMode` alimente `video=${hdmiConnector}:${videoMode}`. La
composition vit chez le consommateur : `nixelec.kiosk.extraKernelParams` quand
l'hôte n'a pas d'autre paramètre noyau à poser, ou directement
`boot.kernelParams` quand le profil possède déjà cette liste (cas du profil
kiosque HavenOS).

Le mode est une préférence, jamais un forçage : pas de suffixe `D`. Et il ne
règle **pas** la résolution du GUI : `videoscreen.limitguisize` reste une
décision d'hôte, sinon une sortie 4K n'affiche qu'un GUI 1080 upscalé. Limites
par carte, commandes de vérification et pièges : `docs/sortie-hdmi.md`.

## Options du kiosque (`nixelec.kiosk.*`)

| Option | Remarque |
|---|---|
| `enable` | active le service et le reste du bloc |
| `package` | **obligatoire, sans défaut** — voir §Le paquet |
| `windowing` | `"gbm"` (défaut) ou `"wayland"` — doit correspondre au paquet ; c'est `--windowing=` |
| `user`, `home`, `extraGroups` | utilisateur du kiosque, XDG, groupes DRM/audio/input |
| `addons`, `autoEnableAddons` | `withPackages` et activation JSON-RPC au boot |
| `webServer.*`, `uiSounds`, `homeMenu.hidden` | réglages appliqués avant chaque départ de Kodi |
| `settings` | `guisettings.xml`, id Kodi → valeur ; écrit à chaque démarrage (Kodi réécrit le fichier à l'arrêt) |
| `addonSettings`, `addonSettingsFile` | `addon_data/<addon>/settings.xml` ; `addonSettingsFile` lit un fichier runtime `id=valeur` (secret provisionné), absent = réglages non écrits |
| `cpuGovernor` | écrit directement dans sysfs (`null` = défaut noyau) |
| `watchdog.*` | `systemd.settings.Manager`, plafonné par `platform.watchdog.maxTimeout` |
| `cec.driver` / `cec.connector` | `nullOr str`, renseignés par le câblage |
| `cec.{reprobeOnBoot,hotplugRecovery,manageAdapterSettings,standbyPcOnTvStandby}` | reprise CEC, réglages d'adaptateur |
| `extraKernelParams` | défini **seulement si non vide** |

## Pièges mesurés

### Le paquet

`nixelec.kiosk.package` n'a pas de défaut, et l'option n'est lue que sous
`lib.mkIf cfg.enable` : un simple import du module n'échoue pas à l'éval, un
kiosque activé sans paquet échoue avec « used but not defined ».

Raison : `CDVDVideoCodecDRMPRIME::Create()` renvoie `nullptr` quand le paquet
n'a pas `v4l2-request` ; Kodi bascule en décodage CPU sans message. Un
`pkgs.kodi-gbm` implicite serait donc un défaut qui marche — et qui brûle le
processeur.

### `boot.kernelParams`

`extraKernelParams` n'est défini que s'il est non vide. Une liste vide à
priorité normale effacerait les paramètres `mkDefault` de la couche carte
(`console=ttyAML0`, `cma=256M`…), sans erreur : les listes ne se concatènent
qu'à priorité égale.

Corollaire pour la carte : poser ses paramètres de base en `mkDefault`, jamais
en `mkForce` — un `mkForce` jette les paramètres du consommateur.

### CEC : trois états, pas deux

- `cec.enable` seul : Kodi peut piloter un adaptateur libCEC USB, aucun
  module noyau n'est chargé ;
- `+ driver` : le module est chargé, mis dans l'allowlist d'un arbre élagué,
  et rechargé au boot (`reprobeOnBoot`) si l'adresse physique est `f.f.f.f` ;
- `+ driver + connector` : reprise après hotplug (udev → sondage de l'adresse
  physique jusqu'à 15 s, puis redémarrage de Kodi seulement si elle ne revient
  pas, vérifié sur l'adresse logique **et** son propriétaire libCEC). Le
  dernier barreau — rechargement du module — arrête Kodi et attend la sortie de
  `kodi.bin` avant `modprobe -r` : décharger le module sous un descripteur
  ouvert est un use-after-free dans `cec_devnode_release`.

**Depuis le noyau 7.0.14 + `cec-restore-phys-addr-hpd.patch` (2026-11-12), cet
escalier est une sécurité, plus le chemin normal.** Le driver `dw-hdmi`
repousse lui-même l'adresse physique du dernier EDID au rebranchement ; mesuré
sur la Zero 3 : `f.f.f.f` → `3.0.0.0` en 1 à 2 s, `libCEC` récupère son adresse
logique (`mask 0x0002`) et l'unité sort sur « logical address present, nothing
to recover » — Kodi n'a pas été redémarré une seule fois sur six rebranchements
consécutifs. L'escalier reste utile si le patch disparaît (montée de noyau) :
il ne coûte qu'un sondage qui sort en quelques secondes.

Les assertions refusent `reprobeOnBoot` sans `driver`, et `hotplugRecovery`
sans `driver` ni `connector`.

### Watchdog

`watchdog.runtimeTime` / `rebootTime` sont des durées systemd. Quand la carte
publie `watchdog.maxTimeout`, une valeur supérieure échoue à l'éval : au-delà
du plafond, le noyau plafonne en silence et le watchdog ne protège plus ce
qu'on croit. Les formes non numériques (`1min`, `500ms`) ne sont pas
comparées.

### Sortie audio : une seule à la fois, choisie par l'ELD

Kodi ne pilote qu'un sink à la fois. « Activer les deux » veut dire dupliquer le
flux dans PipeWire (`pw-loopback`) : deux horloges, donc un écho audible dès que
la télé et l'ampli sont branchés ensemble, et PipeWire tient le codec — c'est
pourquoi `audio.hdmiPcm` et `audio.analogDevice` sont exclusifs.

`audio.autoSelect` choisit à la place, d'après l'ELD que le noyau lit sur le
sink : un téléviseur annonce au moins un format audio (`sad_count > 0` dans
`/proc/asound/card*/eld#*`), un moniteur sans haut-parleurs n'en annonce aucun
(mesuré sur un HP E23 G4 : `speakers [0x0]`, `sad_count 0`). Le choix tombe sur
`ALSA:<hdmiDevice>` ou `ALSA:<analogDevice>`, est écrit dans `guisettings.xml`
avant `kodi-gbm`, et rejoué à chaque hotplug DRM par `udev` → JSON-RPC
(vérifié : Kodi rouvre son sink sans redémarrer).

Quand `autoSelect` est actif, PipeWire est coupé (`mkDefault`) : il répondrait
lui-même au PCM `default` et garderait `card0`, donc le choix serait sans
effet — c'est le piège mesuré sur la H96 le 2026-11-19. Sur H616/H618, le codec
analogique exige en plus le patch noyau DAPM, sinon toute écriture PCM part en
`-EIO` sans message noyau.

### Rendu

Rien à choisir ici. Panfrost (GLES 3.1) et lima (GLES 2.0) tournent tous deux
en GBM avec Mesa et en zéro-copie ; Kodi retombe seul sur son rendu GLES 2.
Le seul écart qui compte est le **paquet**, pas le GPU.

## Diagnostic runtime — contrat de statut (2026-12-20)

Ajout daté, issu de l'audit transversal. Aucun démon de supervision supplémen­
taire : un outil ponctuel et un statut exposé par le runtime suffisent.

Cinq états, du plus faible au plus fort :

| État | Signification |
|---|---|
| `absent` | aucun périphérique compatible ou pilote indisponible |
| `présent` | périphérique existant, capacités V4L2 lisibles |
| `initialisé` | FFmpeg a ouvert le décodeur et négocié les formats |
| `en_utilisation` | Kodi reçoit des frames DRM PRIME, moteur matériel actif |
| `dégradé` | échec de synchronisation, erreur d'initialisation ou repli logiciel |

Sources à croiser, sans les réduire à un booléen `hardware = true` :

| Information | Source |
|---|---|
| Paquet Kodi | store path et version |
| Version FFmpeg | binaire réellement chargé |
| Render node | sysfs DRM et FD ouvert |
| Périphérique V4L2 | media controller et liens |
| Formats OUTPUT / CAPTURE | `ENUM_FMT` |
| Décodeur choisi | logs FFmpeg / Kodi |
| Frames DRM PRIME | logs d'import et de mapping |
| Repli CPU | logs de sélection |
| Synchronisation | état des fences et erreurs |

`probeV4L2` ne teste que les formats de sortie : la présence de `S265` ne
prouve ni la négociation FFmpeg, ni l'import Kodi, ni le décodage matériel.
