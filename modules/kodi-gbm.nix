# =============================================================================
# Kiosque Kodi GBM — couche neutre : aucun nom de SoC, aucun pilote en dur.
#
# Ce module décrit l'appliance, pas la carte :
#   - Kodi en DRM direct (GBM), sans compositeur ni X11 ;
#   - utilisateur, HOME, PipeWire, réglages Kodi appliqués avant chaque départ ;
#   - CEC : unités, re-probe et reprise après hotplug, sur un pilote et un
#     connecteur fournis par la carte (`nixelec.platform`) ;
#   - watchdog matériel, plafonné par ce que la carte publie.
#
# Deux contrats, un seul vocabulaire matériel :
#   nixelec.platform.*  faits publiés par la couche carte (cecDriver,
#                       hdmiConnector, videoMode, watchdog, kodiPackage) ;
#   nixelec.kiosk.*     options consommées par l'hôte et le profil de flotte.
# Le câblage de l'un vers l'autre n'est PAS ici : voir docs/contrat.md.
#
# Le paquet Kodi n'a pas de valeur par défaut, volontairement. Sur un SBC,
# `pkgs.kodi-gbm` n'embarque pas le décodeur de `nix-v4l2-request` :
# `CDVDVideoCodecDRMPRIME::Create()` renvoie nullptr, Kodi décode en CPU et ne
# le dit pas. Une erreur d'évaluation explicite vaut mieux qu'un kiosque qui
# semble marcher en brûlant son CPU.
#
# Le rendu, lui, ne demande aucun réglage : voir docs/contrat.md §Rendu.
# =============================================================================
{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.nixelec.kiosk;

  # Kodi stocke le niveau en entier : 0 basic, 1 standard, 2 advanced, 3 expert.
  levelNumber =
    {
      basic = 0;
      standard = 1;
      advanced = 2;
      expert = 3;
    }
    .${cfg.settingsLevel};
  platform = config.nixelec.platform;

  # Estuary stores these booleans in addon_data/skin.estuary/settings.xml.
  # Les ids sont ceux qu'Estuary interroge (`Skin.HasSetting(HomeMenuNo…)`) :
  # Kodi 21 fait un `find` exact sur la map des skin settings, donc une casse
  # différente charge une entrée que personne ne relit — le masquage ne fait
  # rien, sans erreur. Le check `home-menu-ids` du flake compare cette table
  # aux `Skin.HasSetting()` du skin installé.
  homeMenuSettings = {
    movies = "HomeMenuNoMovieButton";
    tvshows = "HomeMenuNoTVShowButton";
    music = "HomeMenuNoMusicButton";
    musicvideos = "HomeMenuNoMusicVideoButton";
    livetv = "HomeMenuNoTVButton";
    radio = "HomeMenuNoRadioButton";
    games = "HomeMenuNoGamesButton";
    programs = "HomeMenuNoProgramsButton";
    pictures = "HomeMenuNoPicturesButton";
    videos = "HomeMenuNoVideosButton";
    favourites = "HomeMenuNoFavButton";
    weather = "HomeMenuNoWeatherButton";
  };

  # Kodi CEC adapter values: 13011 follows the TV, 36028 keeps the appliance
  # running.
  cecStandbyValues = {
    default = "13011";
    ignore = "36028";
  };
  cecStandbyValue = cecStandbyValues.${cfg.cec.standbyPcOnTvStandby};

  # `addons = null` must leave the package untouched so the default store
  # paths and the published cache stay valid.
  kodiPackage = if cfg.addons == null then cfg.package else cfg.package.withPackages cfg.addons;

  # Nom d'hôte dans les messages du gate : un check est construit par hôte, un
  # échec doit dire lequel.
  hostLabel = if config.networking.hostName == "" then "kiosk" else config.networking.hostName;

  # Maps sérialisées pour le validateur. Le canal fichier n'y entre pas : il
  # porte les secrets, le gate ne lit que `settings` et `addonSettings`.
  settingsMaps = pkgs.writeText "kodi-settings-maps-${hostLabel}.json" (
    builtins.toJSON {
      settings = cfg.settings;
      addonSettings = cfg.addonSettings;
    }
  );

  # Racine `share/kodi` que Kodi lit vraiment. `package` peut n'être qu'un
  # lanceur sans `share/kodi` — c'est le cas de la flotte HavenOS : `package`
  # est le wrapper `kodi` et les addons vivent dans le `share/kodi` que Kodi
  # reçoit par `KODI_HOME` (publié ici en `kodiHome`). Le gate et le contrôle
  # runtime des ids lisent donc la même racine.
  kodiShareHome = if cfg.kodiHome != null then cfg.kodiHome else "${kodiPackage}/share/kodi";

  # Gate build-time : lit les XML du paquet assemblé (cœur + addons) et refuse
  # un id inconnu, un type non inscriptible ou une valeur que Kodi ne saurait
  # pas parser. Posé dans `system.checks`, donc construit avec le toplevel :
  # un id faux arrête le build avant tout déploiement. `just gate` (éval seule)
  # ne le voit pas ; `just check-settings <hôte>` construit cette dérivation.
  settingsCheck =
    pkgs.runCommand "kodi-settings-check-${hostLabel}"
      {
        nativeBuildInputs = [ pkgs.python3 ];
      }
      ''
        python3 ${../lib/kodi_settings_gate.py} \
          --host ${lib.escapeShellArg hostLabel} \
          --kodi ${kodiShareHome} \
          --maps ${settingsMaps}
        touch $out
      '';

  # Which windowing a Kodi package can serve is not published: `kodi`,
  # `kodi-gbm` and `kodi-wayland` all carry `name = "kodi-<version>"`, and the
  # selected platform list only lives in the derivation's `preConfigure`
  # (`-DCORE_PLATFORM_NAME=…`), not in an attribute. What is readable at eval
  # time is the dependency set: a build made with `waylandSupport = true`
  # pulls `wayland` into `buildInputs`, a GBM build does not. A package that
  # exposes no `buildInputs` at all (buildEnv wrapper, prebuilt tarball)
  # proves nothing either way and is left unchecked — the same choice as
  # `secondsOf` below, rather than a guess in either direction.
  lacksWayland =
    pkg: pkg ? buildInputs && !(lib.any (dep: lib.getName dep == "wayland") pkg.buildInputs);

  # systemd accepts any time span ("15s", "1min", "500ms"). Only the plain
  # seconds form can be checked against the hardware cap published by the
  # platform; anything else is left unchecked rather than mis-parsed.
  secondsOf =
    value:
    let
      m = builtins.match "([0-9]+)s" value;
    in
    if m == null then null else lib.toInt (lib.head m);

  exceedsWatchdogCap =
    value:
    let
      seconds = secondsOf value;
    in
    platform.watchdog.maxTimeout != null && seconds != null && seconds > platform.watchdog.maxTimeout;

  # `nixelec.kiosk.settings` → une affectation shell par réglage. Booléens
  # rendus `true`/`false` (ce que Kodi écrit), le reste tel quel.
  settingValue =
    value: if builtins.isBool value then (if value then "true" else "false") else toString value;

  settingsAssignments = lib.concatStrings (
    lib.mapAttrsToList (
      id: value:
      "        setSetting ${lib.escapeShellArg id} ${lib.escapeShellArg (settingValue value)}\n"
    ) cfg.settings
  );

  # Réglages d'addons : littéraux (`addonSettings`) et bloc lu à l'exécution
  # dans un fichier `id=valeur` (`addonSettingsFile`, typiquement un secret
  # provisionné). Un fichier absent n'empêche pas Kodi de démarrer : ses
  # réglages ne sont pas écrits et l'unité le dit.
  addonNames = lib.unique (
    builtins.attrNames cfg.addonSettings ++ builtins.attrNames cfg.addonSettingsFile
  );

  addonSettingsScript = lib.concatMapStrings (
    addon:
    let
      literals = cfg.addonSettings.${addon} or { };
      settingsFile = cfg.addonSettingsFile.${addon} or null;
      literalLines = lib.concatStrings (
        lib.mapAttrsToList (
          id: value:
          "        setSettingIn \"$addon_file\" ${lib.escapeShellArg id} ${lib.escapeShellArg (settingValue value)} ${lib.escapeShellArg "${addon}.${id}"}\n"
        ) literals
      );
      fileLines =
        if settingsFile == null then
          ""
        else
          ''
            if [ -r ${lib.escapeShellArg settingsFile} ]; then
              while IFS= read -r line || [ -n "$line" ]; do
                case $line in
                  "" | "#"*) continue ;;
                esac
                # Ligne sans « = » : jamais écrite comme un id bidon.
                case $line in
                  *=*) ;;
                  *)
                    echo "kodi-settings: ${addon}: ligne sans « = » ignorée" >&2
                    kodi_settings_skipped=$((kodi_settings_skipped + 1))
                    continue
                    ;;
                esac
                id=''${line%%=*}
                # Id absent de l'XML installé : ignoré, avec avertissement.
                # Le canal fichier porte les secrets ; le journal ne dit
                # que l'id, jamais la valeur.
                if [ -f "$addon_settings_xml" ] && ! ${pkgs.gnugrep}/bin/grep -Fq "id=\"$id\"" "$addon_settings_xml"; then
                  echo "kodi-settings: ${addon}: id inconnu «$id» ignoré" >&2
                  kodi_settings_skipped=$((kodi_settings_skipped + 1))
                  continue
                fi
                setSettingIn "$addon_file" "$id" "''${line#*=}" "${addon}.$id"
              done < ${lib.escapeShellArg settingsFile}
            else
              echo "kodi-settings: ${settingsFile} absent — réglages de ${addon} non écrits" >&2
            fi
          '';
    in
    ''
              # ${addon}
              addon_file="${cfg.home}/.kodi/userdata/addon_data/${addon}/settings.xml"
              addon_settings_xml="${kodiShareHome}/addons/${addon}/resources/settings.xml"
              ${pkgs.coreutils}/bin/install -d -o ${cfg.user} -g users -m 0755 "$(${pkgs.coreutils}/bin/dirname "$addon_file")"
              if [ ! -s "$addon_file" ]; then
                ${pkgs.coreutils}/bin/printf '%s\n' \
                  '<?xml version="1.0" encoding="UTF-8" standalone="yes" ?>' \
                  '<settings version="2">' \
                  '</settings>' > "$addon_file"
                ${pkgs.coreutils}/bin/chown ${cfg.user}:users "$addon_file"
                ${pkgs.coreutils}/bin/chmod 0600 "$addon_file"
              fi
              if [ ! -f "$addon_settings_xml" ]; then
                echo "kodi-settings: ${addon}: resources/settings.xml introuvable, ids du canal fichier non vérifiés" >&2
              fi
      ${literalLines}${fileLines}
              # 0600 : le canal fichier porte des secrets, et addon_data reste
              # protégé par .kodi en 0700. Le répertoire reste 0755 pour que
              # l'addon puisse y écrire ses propres fichiers.
              ${pkgs.coreutils}/bin/chown ${cfg.user}:users "$addon_file"
              ${pkgs.coreutils}/bin/chmod 0600 "$addon_file"
    ''
  ) addonNames;

  # Les sources vidéo sont un fichier de *premier* démarrage : Kodi réécrit
  # `sources.xml` à l'arrêt, et l'écraser perdrait les sources ajoutées depuis
  # l'interface. On ne le pose donc que s'il est absent.
  xmlEscape = lib.replaceStrings [ "&" "<" ">" "\"" "'" ] [ "&amp;" "&lt;" "&gt;" "&quot;" "&apos;" ];

  # `kodiHome` est nullOr : les règles d'icônes ne sont générées que si
  # l'utilisateur a fourni le vrai share/kodi (assertion plus bas).
  kodiHome = if cfg.kodiHome == null then "" else cfg.kodiHome;

  sourcesXml = pkgs.writeText "kodi-sources.xml" ''
    <?xml version="1.0" encoding="UTF-8" standalone="yes" ?>
    <sources>
        <programs>
            <default pathversion="1"></default>
        </programs>
        <video>
            <default pathversion="1"></default>
    ${lib.concatStrings (
      lib.mapAttrsToList (name: path: ''
        <source>
            <name>${xmlEscape name}</name>
            <path pathversion="1">${xmlEscape path}</path>
            <allowsharing>true</allowsharing>
        </source>
      '') cfg.sources
    )}
        </video>
        <music>
            <default pathversion="1"></default>
        </music>
        <pictures>
            <default pathversion="1"></default>
        </pictures>
        <files>
            <default pathversion="1"></default>
        </files>
    </sources>
  '';

  sourcesScript = lib.optionalString (cfg.sources != { }) ''
    sources_file="${cfg.home}/.kodi/userdata/sources.xml"
    if [ ! -f "$sources_file" ]; then
      ${pkgs.coreutils}/bin/install -m 0644 ${sourcesXml} "$sources_file"
    fi
  '';

  # Sonde V4L2 : demander au décodeur ce qu'il expose réellement, au lieu de
  # faire confiance à la liste déclarée par la famille. Les codecs absents sont
  # écrits dans le réglage que lit la retouche sendtokodi (repli : liste
  # déclarée au build). Une sonde en échec n'écrit rien et le dit.
  probeScript = lib.optionalString cfg.video.probeV4L2 ''
    probe_settings="${cfg.home}/.kodi/userdata/addon_data/${cfg.video.probeAddon}/settings.xml"
    if formats=$(${pkgs.v4l-utils}/bin/v4l2-ctl -d "${cfg.video.probeDevice}" --list-formats-out 2>/dev/null) \
       && [ -n "$formats" ]; then
      # Fourcc stateless (S264, VP9F…) et stateful (H264, VP90…) : cedrus
      # expose les premiers, les pilotes stateful les seconds.
      missing=""
      found=0
      for pair in "av01:AV1F|AV10" "vp9:VP9F|VP90" "vp8:VP8F|VP80" \
                  "hevc:S265|HEVC" "avc1:S264|H264"; do
        codec=''${pair%%:*}
        fourcc=''${pair#*:}
        if printf '%s' "$formats" | ${pkgs.gnugrep}/bin/grep -qE "$fourcc"; then
          found=$((found + 1))
        else
          missing="$missing,$codec"
        fi
      done
      avoid=''${missing#,}
      [ -z "$avoid" ] && avoid=none
      if [ "$found" -eq 0 ]; then
        echo "kodi-gbm: sonde V4L2 sans format reconnu, liste déclarée conservée"
      else
        echo "kodi-gbm: sonde V4L2 -> codecs non exposés : $avoid"
        # Contrôle runtime : l'id doit exister dans l'addon installé, et la
        # valeur doit être `none` ou une liste de codecs. Un id inconnu ne
        # serait qu'un fichier que Kodi ignore ; on le dit et on n'écrit rien.
        probe_addon_settings="${kodiShareHome}/addons/${cfg.video.probeAddon}/resources/settings.xml"
        probe_ok=1
        if ! printf '%s' "$avoid" | ${pkgs.gnugrep}/bin/grep -Eq '^(none|[a-z0-9]+(,[a-z0-9]+)*)$'; then
          echo "kodi-gbm: sonde V4L2 : valeur « $avoid » invalide, réglage non écrit" >&2
          probe_ok=0
        elif [ -f "$probe_addon_settings" ] && ! ${pkgs.gnugrep}/bin/grep -Fq 'id="avoid_video_codecs"' "$probe_addon_settings"; then
          echo "kodi-gbm: ${cfg.video.probeAddon} ne déclare pas avoid_video_codecs, sonde non écrite" >&2
          probe_ok=0
        fi
        if [ "$probe_ok" -eq 1 ]; then
          ${pkgs.coreutils}/bin/mkdir -p "$(${pkgs.coreutils}/bin/dirname "$probe_settings")"
          if [ ! -f "$probe_settings" ]; then
            printf '%s\n' '<settings version="2">' \
              "  <setting id=\"avoid_video_codecs\">$avoid</setting>" \
              '</settings>' > "$probe_settings"
          elif ${pkgs.gnugrep}/bin/grep -q 'id="avoid_video_codecs"' "$probe_settings"; then
            ${pkgs.gnused}/bin/sed -i -E 's#(<setting id="avoid_video_codecs"[^>]*>)[^<]*#\1'"$avoid"'#' "$probe_settings"
          else
            ${pkgs.gnused}/bin/sed -i "s#</settings>#  <setting id=\"avoid_video_codecs\">$avoid</setting>\n</settings>#" "$probe_settings"
          fi
          ${pkgs.coreutils}/bin/chmod 0600 "$probe_settings"
        fi
      fi
    else
      echo "kodi-gbm: sonde V4L2 indisponible, liste déclarée conservée"
    fi
  '';
in
{
  imports = [
    ./platform.nix
    ./kodi-audio-route.nix
  ];

  options.nixelec.kiosk = {
    enable = lib.mkEnableOption "Kodi GBM kiosk, without a compositor";

    package = lib.mkOption {
      type = lib.types.package;
      # Deliberately no default: see the header and docs/contrat.md §Le paquet.
      description = ''
        Kodi package to launch. Required as soon as the kiosk is enabled — the
        module refuses to guess, because the wrong package decodes in software
        without any error (no `v4l2-request` → `CDVDVideoCodecDRMPRIME::Create()`
        returns nullptr).

        Supply the `nix-v4l2-request` build on a stateless-VPU SoC
        (`packages.<system>.kodi-kiosk`) and `pkgs.kodi-gbm` on x86 (VA-API).
        A card can publish its own choice as `nixelec.platform.kodiPackage`.
      '';
    };

    windowing = lib.mkOption {
      type = lib.types.enum [
        "gbm"
        "wayland"
      ];
      default = "gbm";
      description = ''
        Windowing backend handed to Kodi as `--windowing=`. It must match the
        selected `package`: `--windowing` picks a platform compiled into the
        binary, so a GBM build asked for `wayland` fails at startup, and a
        Wayland build asked for `gbm` does the same.

        The default stays `gbm` — direct DRM, no compositor — because that is
        what the fleet runs. `wayland` is for the case where a compositor is
        put back in front of Kodi, with a package built for it (`kodi-wayland`
        in nixpkgs, `kodi-kiosk-wayland` in `nix-v4l2-request`).
      '';
    };

    user = lib.mkOption {
      type = lib.types.str;
      default = "kodi";
      description = "User that runs Kodi.";
    };

    home = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/kodi";
      description = "Kodi user home directory.";
    };

    extraGroups = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [
        "video"
        "audio"
        "input"
        "render"
        "tty"
      ];
      description = "Additional groups for the Kodi user.";
    };

    extraKernelParams = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = ''
        Extra kernel parameters for the kiosk. Only defined when non-empty: an
        unconditional empty list at normal priority would drop the `mkDefault`
        parameters of the card layer (`console=`, `cma=`…).
      '';
    };

    addons = lib.mkOption {
      type = lib.types.nullOr (lib.types.functionTo (lib.types.listOf lib.types.package));
      default = null;
      description = ''
        Function that receives the Kodi package set and returns extra add-ons,
        for example `kodi: with kodi; [ inputstream-adaptive ]`.
        When null, `package` is used unchanged.
      '';
    };

    settingsCheck = lib.mkOption {
      type = lib.types.package;
      readOnly = true;
      description = ''
        Dérivation qui vérifie `settings` et `addonSettings` contre les XML du
        paquet Kodi assemblé (`resources/settings.xml` des addons,
        `system/settings/settings.xml` et `linux.xml`). Elle est posée dans
        {option}`system.checks` : un id inconnu, un type non inscriptible ou
        une valeur non parseable fait échouer le build du toplevel, avant tout
        déploiement.

        `just gate` (éval seule) ne la voit pas ; la boucle de développement
        construit cette seule dérivation (`just check-settings <hôte>` dans le
        profil de flotte), pas le toplevel.
      '';
    };

    autoEnableAddons = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = ''
        Add-on IDs to enable at boot through the local Kodi JSON-RPC socket.
        Kodi leaves add-ons installed by Nix disabled until an install event
        occurs, so the generic workaround is an explicit SetAddonEnabled call.
      '';
    };

    disabledAddons = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = ''
        Add-on IDs to disable at boot through the local Kodi JSON-RPC socket.
        Use it when the package set ships an add-on enabled but the appliance
        must not run it (for example, a service add-on superseded by a native
        systemd unit).
      '';
    };

    kodiHome = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = ''
        Absolute path of the running Kodi's `KODI_HOME`, used to detect a
        stale process after a switch: when Kodi still runs from the previous
        generation, the activation unit restarts it once. Set it when
        `package` is a wrapper whose store path does not change between
        generations; `null` disables the reconciliation.
      '';
    };

    sources = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = { };
      example = lib.literalExpression ''{ "Téléchargements" = "/var/lib/kodi/Downloads"; }'';
      description = ''
        Video sources written to `userdata/sources.xml` on first start, as
        name → path. Kodi only lists folders declared as sources; a download
        directory that exists on disk stays invisible in the Videos menu
        otherwise. The file is created only when it is absent: Kodi rewrites
        it at shutdown, and overwriting it would drop the sources added from
        the interface.
      '';
    };

    downloadDir = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = ''
        Directory created for downloads, owned by the kiosk user. The add-on
        that consumes it (for example sendtokodi) still needs its own setting
        and symlink: this option only owns the generic directory.
      '';
    };

    addonIcons = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = lib.literalExpression ''[ "plugin.video.xtream" ]'';
      description = ''
        Add-on IDs whose `resources/media/icon_3d.png` is linked into
        `/run/kodi-addon-icons` at boot and on every switch. Requires
        `kodiHome` (the real Kodi `share/kodi`), because `package` may be a
        wrapper without `share/kodi`.
      '';
    };

    keymaps = lib.mkOption {
      type = lib.types.attrsOf lib.types.path;
      default = { };
      example = lib.literalExpression "{ remote = ./kodi-keymaps/remote.xml; }";
      description = ''
        Keymap files linked into `userdata/keymaps/<name>.xml` at boot and on
        every switch. Kodi reads them at startup; the links are reapplied so a
        switch takes effect without touching the user data.
      '';
    };

    widevine = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Link the nixpkgs Widevine CDM at the historical Linux path
        (`userdata/cdm/libwidevinecdm.so`). The link is bootstrapping only
        (`L`, not `L+`): inputstreamhelper replaces it with its own version
        once an add-on asks for it. The unfree predicate for `widevine-cdm`
        stays in the consuming configuration.
      '';
    };

    audio = {
      hdmiPcm = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        example = "hw:1,0";
        description = ''
          ALSA PCM of the HDMI output, when that card exposes no mixer and ACP
          builds no profile for it.

          Without this, PipeWire publishes no HDMI sink: Kodi enumerates none,
          silently falls back to the analog output, and the television stays
          mute while the whole chain looks healthy. Setting it exposes the raw
          PCM as a PipeWire sink named `alsa_output.hdmi` and points Kodi at it.
        '';
      };

      analogDevice = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        example = "default";
        description = ''
          ALSA device of the analog jack (headphone / AV out), used **only when
          {option}`audio.hdmiPcm` is null` — HDMI wins otherwise.

          Kodi is then pointed at `ALSA:<device>` directly, without PipeWire:
          on the H616/H618 boxes the HDMI sound card does not exist yet, so the
          `PIPEWIRE:alsa_output.hdmi` sink the kiosk would otherwise select
          points at nothing and *every* output stays silent, including the
          analog one. `"default"` follows the first ALSA card, which is the
          SoC codec (`sun4i-codec` on sunxi).

          Leave null on a board without an analog output: Kodi then keeps its
          own default device.
        '';
      };

      autoSelect = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = ''
          Point Kodi at the HDMI output when the connected sink advertises
          audio, and at the analog jack otherwise.

          The decision reads the kernel ELD (`/proc/asound/card*/eld#*`): a
          television publishes at least one short audio descriptor
          (`sad_count > 0`), a monitor without speakers publishes none. It runs
          before Kodi starts, and again on every DRM hotplug through udev,
          where Kodi's sink is switched live over JSON-RPC (measured: no
          restart needed).

          Requires {option}`audio.analogDevice`. PipeWire is disabled: it would
          hold the SoC codec and answer the ALSA `default` PCM itself, making
          the choice inoperative.
        '';
      };

      hdmiDevice = lib.mkOption {
        type = lib.types.str;
        default = "default";
        description = ''
          ALSA PCM used when the HDMI sink advertises audio. Kodi is then
          pointed at `ALSA:<value>`; route `default` to the HDMI card with the
          host's `alsaDefaultPcm` (H616/H618: `hw:1,0`).
        '';
      };
    };

    settingsLevel = lib.mkOption {
      type = lib.types.enum [
        "basic"
        "standard"
        "advanced"
        "expert"
      ];
      default = "expert";
      description = ''
        Niveau de réglages exposé dans l'interface. Kodi démarre en « standard »
        et masque alors la moitié des réglages utiles (cache vidéo, accélération
        matérielle, débogage) : sur un kiosque, personne n'ouvrira l'interface
        pour les débloquer, donc le niveau se pose en configuration.
      '';
    };

    settings = lib.mkOption {
      type = lib.types.attrsOf (
        lib.types.oneOf [
          lib.types.bool
          lib.types.int
          lib.types.str
        ]
      );
      default = { };
      example = lib.literalExpression ''
        {
          "audiooutput.volumesteps" = 20;
          "lookandfeel.font" = "Arial";
          "locale.use24hourclock" = "24hours";
        }
      '';
      description = ''
        Réglages de `guisettings.xml`, par identifiant Kodi
        (`<setting id="…">valeur</setting>`), reposés avant chaque démarrage.

        Kodi réécrit `guisettings.xml` à l'arrêt : une valeur posée une fois à
        la main est perdue au redémarrage suivant, d'où cette unité. Un
        `<setting>` absent du fichier est créé (fichier neuf ou écrit par une
        version plus ancienne) ; `default="true"` est retiré, sinon Kodi
        ignorerait le texte et reprendrait la valeur compilée.

        Les valeurs sont celles du fichier, pas celles de l'interface : pour
        `lookandfeel.font`, c'est l'`id` du `fontset` du skin (`Arial`, pas
        « Arial based ») ; pour `locale.use24hourclock`, `24hours` ; pour
        `locale.temperatureunit`, `c`. Un identifiant que Kodi ne connaît pas
        est refusé au build par {option}`nixelec.kiosk.settingsCheck` (type
        attendu dans le message), jamais écrit à l'aveugle.
      '';
    };

    addonSettings = lib.mkOption {
      type = lib.types.attrsOf (
        lib.types.attrsOf (
          lib.types.oneOf [
            lib.types.bool
            lib.types.int
            lib.types.str
          ]
        )
      );
      default = { };
      example = lib.literalExpression ''
        {
          "plugin.video.xtream" = {
            "xtream.ip" = "tv.example.net";
            "xtream.username" = "meh";
          };
        }
      '';
      description = ''
        Réglages d'addons écrits dans `userdata/addon_data/<addon>/settings.xml`
        avant chaque démarrage, par couple addon → (id Kodi → valeur).

        Même format que `guisettings.xml` (`<setting id="…">valeur</setting>`,
        `version="2"` sous Kodi 21) et même contrainte : Kodi réécrit le
        fichier, donc une valeur posée à la main ne survit pas. Le fichier et
        son répertoire sont créés s'ils manquent, `default="true"` est retiré.

        Les ids sont ceux du `resources/settings.xml` de l'addon (par exemple
        `xtream.ip`, `xtream.username`, `xtream.password` pour
        `plugin.video.xtream`), vérifiés au build par
        {option}`nixelec.kiosk.settingsCheck`. Poser un réglage ici en fait la
        source de vérité : une modification faite dans l'interface Kodi est
        écrasée au démarrage suivant.
      '';
    };

    addonSettingsFile = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = { };
      example = lib.literalExpression ''
        { "plugin.video.xtream" = "/run/havenos/xtream-credentials"; }
      '';
      description = ''
        Réglages d'addons lus à l'exécution dans un fichier, au format
        `id=valeur` : une ligne par réglage, coupure au **premier** `=`
        (une valeur peut donc en contenir), lignes vides et lignes commençant
        par `#` ignorées.

        Typiquement un secret provisionné, déchiffré dans `/run/havenos` avant
        le démarrage : mettre les quatre valeurs dans le même fichier évite
        d'éparpiller un identifiant en clair dans la configuration.

        Un fichier illisible n'est **pas** fatal : les réglages de ce fichier
        ne sont pas écrits, l'unité le signale, Kodi démarre. Un id inconnu de
        l'addon ou une ligne sans `=` est ignoré avec un avertissement, jamais
        écrit comme un id bidon. Ces réglages sont posés après
        `addonSettings`, qu'ils écrasent en cas de doublon.
      '';
    };

    addonSettingsStrict = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Transforme les avertissements du canal fichier (`addonSettingsFile`)
        en échec de l'unité `kodi-settings` : id inconnu de l'addon, ligne
        sans `=`. Comme `kodi-gbm` requiert cette unité, Kodi ne démarre pas.

        À réserver à la validation : un secret périmé ou un id retiré d'un
        addon rend alors le kiosque indisponible au lieu de démarrer avec les
        réglages littéraux seuls.
      '';
    };

    video = {
      cacheMiB = lib.mkOption {
        type = lib.types.ints.positive;
        default = 128;
        description = ''
          Taille du cache vidéo en mémoire (Mo), exposée par Kodi sous
          `filecache.memorysize`. Le défaut de Kodi est 20 Mo, insuffisant sur
          une carte dont la lecture SD bloque : mesuré sur la N5, 41 % d'un cœur
          en `iowait` pendant une lecture locale de 1080p.

          Zéro forcerait la mise en cache sur disque, ce que la documentation de
          Kodi déconseille explicitement sur SD et eMMC — le type l'interdit.
        '';
      };

      primeDecoder = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = ''
          Active le décodeur DRM PRIME de Kodi (`videoplayer.useprimedecoder`).

          Sur un SoC à VPU stateless, c'est **ce réglage** — et non la seule
          présence du paquet Kodi patché — qui envoie le décodage au matériel :
          `CDVDVideoCodecDRMPRIME::Create()` renvoie nullptr quand il est faux,
          Kodi décode alors en CPU et ne le dit pas. Le paquet `kodi-kiosk` de
          `nix-v4l2-request` compile le défaut à `true`, mais Kodi réécrit
          `guisettings.xml` à l'arrêt : l'unité `kodi-settings` réapplique donc
          la valeur avant chaque démarrage.

          Désactivé par défaut, parce que le chemin matériel a un coût mesuré
          sur la N5 (meson GXL) : +330 Mio de slab noyau en 45 min de lecture
          continue, là où le décodage logiciel ne fuit pas (HavenOS, HANDOFF
          §C1 bis). À activer par hôte, pas pour la flotte.
        '';
      };

      probeV4L2 = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = ''
          Probe the V4L2 decoder before Kodi starts and write the codecs it
          does not expose to the add-on's `avoid_video_codecs` setting. A
          failed probe leaves the declared list untouched and says so.
        '';
      };

      probeDevice = lib.mkOption {
        type = lib.types.str;
        default = "/dev/video0";
        description = "V4L2 device probed when `probeV4L2` is enabled.";
      };

      probeAddon = lib.mkOption {
        type = lib.types.str;
        default = "plugin.video.sendtokodi";
        description = "Add-on whose `avoid_video_codecs` setting receives the probe result.";
      };

      disableAsyncFence = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = ''
          Set `KODI_GBM_DISABLE_ASYNC_FENCE=1` for Kodi. The upstream
          asynchronous-EGL-fence path leaks one fd per non-duplicable fence on
          panfrost; the `nix-v4l2-request` patch reads this variable and falls
          back to blocking commits (Kodi 20 behaviour).
        '';
      };
    };

    webServer = {
      enable = lib.mkEnableOption "Kodi web server (HTTP Basic, LAN)";

      passwordFile = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = ''
          Runtime path to a file containing the Kodi web server password.
          Required when the web server is enabled; the file is read by a
          root oneshot and never copied into the Nix store.
        '';
      };

      username = lib.mkOption {
        type = lib.types.str;
        default = "kodi";
        description = "Kodi web server username.";
      };

      port = lib.mkOption {
        type = lib.types.port;
        default = 8080;
        description = "Kodi web server TCP port.";
      };
    };

    uiSounds = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Disable Kodi UI sounds (guisoundmode=0, empty soundskin).";
    };

    cpuGovernor = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = "schedutil";
      description = ''
        CPU frequency governor applied at boot. A mains-powered appliance does
        not need `ondemand`: schedutil reacts on scheduler load instead of
        polling, so a scene does not start on a late frequency ramp. The value
        is skipped when the platform does not offer it; `null` leaves the
        kernel default alone.
      '';
    };

    watchdog = {
      enable = lib.mkEnableOption "systemd hardware watchdog (hang recovery)";

      runtimeTime = lib.mkOption {
        type = lib.types.str;
        default = "15s";
        description = ''
          Runtime watchdog timeout. Kept below the hardware maximum, which the
          platform publishes as `nixelec.platform.watchdog.maxTimeout` when it
          is known: the evaluation fails instead of letting the kernel cap the
          value with a warning nobody reads.
        '';
      };

      rebootTime = lib.mkOption {
        type = lib.types.str;
        default = "15s";
        description = "Watchdog timeout for the reboot and shutdown sequence.";
      };
    };

    homeMenu.hidden = lib.mkOption {
      type = lib.types.listOf (lib.types.enum (builtins.attrNames homeMenuSettings));
      default = [ ];
      description = "Estuary home menu items to hide.";
    };

    cec = {
      enable = lib.mkEnableOption "HDMI-CEC support for the Kodi appliance";

      driver = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        example = "cec-driver";
        description = ''
          Kernel CEC module to load for this platform, usually copied from
          `nixelec.platform.cecDriver`. `null` keeps the CEC units that need a
          kernel device disabled; `cec.enable` alone still works when Kodi
          drives a USB libCEC adapter.
        '';
      };

      device = lib.mkOption {
        type = lib.types.str;
        default = "/dev/cec0";
        description = "CEC device used by the helper services.";
      };

      connector = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        example = "card0-HDMI-A-1";
        description = ''
          DRM connector checked before restarting Kodi after a hotplug, as it
          appears under `/sys/class/drm/` (with the card prefix). Composed by
          the wiring from `nixelec.platform.hdmiConnector`.

          `null` means "no connector to watch": hotplug recovery cannot be
          enabled without it, and the evaluation says so.
        '';
      };

      standbyPcOnTvStandby = lib.mkOption {
        type = lib.types.enum [
          "default"
          "ignore"
        ];
        default = "ignore";
        description = ''
          Kodi CEC policy when the TV goes to standby. `ignore` keeps the
          appliance running; `default` leaves Kodi's default behaviour.
        '';
      };

      manageAdapterSettings = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Create or update the Kodi CEC adapter settings before Kodi starts.";
      };

      reprobeOnBoot = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Reload the CEC module at boot when the CEC physical address is invalid.";
      };

      hotplugRecovery = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = ''
          Restart Kodi after an HDMI hotplug when the CEC physical address is
          invalid. This is a workaround for a kernel-level CEC issue; enable it
          only when the TV actually loses CEC after standby, and only on a
          platform that publishes both a CEC driver and a connector.
        '';
      };
    };
  };

  config = lib.mkIf cfg.enable {
    # Gate des réglages : construit avec le toplevel (dépendance de build),
    # donc un id faux arrête le déploiement ; il ne laisse aucune trace dans
    # le système construit.
    nixelec.kiosk.settingsCheck = settingsCheck;
    system.checks = [ settingsCheck ];

    assertions = [
      {
        assertion =
          !cfg.webServer.enable || (cfg.webServer.passwordFile != null && cfg.webServer.passwordFile != "");
        message = "nixelec.kiosk.webServer.passwordFile must be set when the web server is enabled.";
      }
      {
        assertion = !cfg.audio.autoSelect || cfg.audio.analogDevice != null;
        message = ''
          nixelec.kiosk.audio.autoSelect needs nixelec.kiosk.audio.analogDevice:
          it is the fallback when the HDMI sink advertises no audio.
        '';
      }
      {
        assertion = !cfg.cec.enable || !cfg.cec.reprobeOnBoot || cfg.cec.driver != null;
        message = ''
          nixelec.kiosk.cec.reprobeOnBoot needs a kernel CEC driver: set
          nixelec.kiosk.cec.driver (usually from nixelec.platform.cecDriver), or
          disable reprobeOnBoot.
        '';
      }
      {
        assertion =
          !cfg.cec.enable
          || !cfg.cec.hotplugRecovery
          || (cfg.cec.driver != null && cfg.cec.connector != null);
        message = ''
          nixelec.kiosk.cec.hotplugRecovery needs both a kernel CEC driver and
          the DRM connector to watch: set nixelec.kiosk.cec.driver and
          nixelec.kiosk.cec.connector (from nixelec.platform.cecDriver and
          nixelec.platform.hdmiConnector), or disable hotplugRecovery.
        '';
      }
      {
        assertion =
          !cfg.watchdog.enable
          || !(exceedsWatchdogCap cfg.watchdog.runtimeTime || exceedsWatchdogCap cfg.watchdog.rebootTime);
        message = ''
          nixelec.kiosk.watchdog: timeout above the hardware cap published by
          the platform (nixelec.platform.watchdog.maxTimeout = ${toString platform.watchdog.maxTimeout} s).
          Lower runtimeTime/rebootTime, or fix the cap if the platform value is
          wrong.
        '';
      }
      {
        assertion = cfg.windowing != "wayland" || !lacksWayland cfg.package;
        message = ''
          nixelec.kiosk.windowing = "wayland" but the selected Kodi package has
          no Wayland platform: its buildInputs do not pull `wayland`, so it was
          built for GBM and `--windowing=wayland` will fail at startup.

          Pick a package built with waylandSupport = true (`pkgs.kodi-wayland`,
          or `kodi-kiosk-wayland` from nix-v4l2-request), or leave
          nixelec.kiosk.windowing at its default "gbm".
        '';
      }
      {
        assertion = cfg.addonIcons == [ ] || cfg.kodiHome != null;
        message = ''
          nixelec.kiosk.addonIcons needs nixelec.kiosk.kodiHome: the icon
          links are built from the real Kodi `share/kodi`, and `package` may
          be a wrapper (a launcher) without that directory.
        '';
      }
    ];

    # Hardware watchdog: PID 1 pings it, so a hard hang restarts the appliance
    # instead of leaving it frozen until a power cycle. Only enabled where the
    # platform publishes a proven watchdog — see nixelec.platform.watchdog.
    systemd.settings.Manager = lib.mkIf cfg.watchdog.enable {
      RuntimeWatchdogSec = cfg.watchdog.runtimeTime;
      RebootWatchdogSec = cfg.watchdog.rebootTime;
    };

    # The governor is written directly instead of going through
    # `powerManagement.cpuFreqGovernor`: that option also loads
    # `cpufreq_<governor>` as a module, and schedutil can be built into the
    # kernel — `modprobe cpufreq_schedutil` then fails, which would leave
    # `systemd-modules-load` failed. The guard makes the unit a no-op on a
    # platform that does not offer the requested governor.
    systemd.services.cpu-governor = lib.mkIf (cfg.cpuGovernor != null) {
      description = "Set the CPU frequency governor to ${cfg.cpuGovernor}";
      wantedBy = [ "multi-user.target" ];
      after = [ "systemd-modules-load.service" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      script = ''
        applied=0
        for policy in /sys/devices/system/cpu/cpufreq/policy*; do
          [ -r "$policy/scaling_available_governors" ] || continue
          read -r available < "$policy/scaling_available_governors" || continue
          case " $available " in
            *" ${cfg.cpuGovernor} "*) ;;
            *) continue ;;
          esac
          echo "${cfg.cpuGovernor}" > "$policy/scaling_governor" || continue
          applied=$((applied + 1))
        done
        echo "cpu-governor: ${cfg.cpuGovernor} applied to $applied policy(ies)"
      '';
    };

    systemd.services.kodi-gbm = {
      description = "Kodi (direct GBM, no compositor)";
      wantedBy = [ "multi-user.target" ];
      after = [
        "systemd-user-sessions.service"
        "sound.target"
      ];
      conflicts = [ "getty@tty1.service" ];
      # Restarting a `Restart = "always"` service during `switch` can fail and
      # makes `nixos-rebuild switch` return 4. A changed Kodi unit takes
      # effect on the next boot instead.
      restartIfChanged = false;
      serviceConfig = {
        User = cfg.user;
        Group = "users";
        # Kodi réécrit guisettings.xml par renommage d'un fichier temporaire :
        # le mode du nouveau fichier vient de l'umask, pas de l'ancien. Sans
        # cette ligne, le 0600 posé par `kodi-settings` est perdu dès la
        # première sauvegarde (mesuré sur H96 #2 : 600 → 644 en 5 s).
        UMask = "0077";
        PAMName = "login";
        # Les greffons vivent dans /nix/store (lecture seule) : Python ne peut
        # pas écrire `__pycache__` à côté d'eux et recompile toute la chaîne
        # d'imports à chaque invocation. Mesuré sur la N5 : 8–11 s par
        # lancement de greffon, contre 2,2 s avec un cache chaud — assez pour
        # geler l'interface à chaque changement de chaîne.
        Environment = [
          "PYTHONPYCACHEPREFIX=${cfg.home}/.cache/kodi-pycache"
        ]
        ++ lib.optional cfg.video.disableAsyncFence "KODI_GBM_DISABLE_ASYNC_FENCE=1";
        TTYPath = "/dev/tty1";
        TTYReset = "yes";
        TTYVHangup = "yes";
        StandardInput = "tty";
        # The VT stays allocated (StandardInput=tty + TTYPath), but Kodi's own
        # output no longer paints the TV: with `journal+console` and the kernel
        # default `loglevel=7`, every restart showed a screenful of logs in the
        # ~40 s before Kodi takes DRM master.
        StandardOutput = "journal";
        StandardError = "journal";
        ExecStart = "${kodiPackage}/bin/kodi --standalone --windowing=${cfg.windowing}";
        # A restart hands the HDMI PCM from the previous PipeWire instance to
        # the new one, and the sunxi codec refuses a second simultaneous
        # stream: the newcomer got EBUSY and Kodi started without audio
        # ("Only one simultaneous stream supported!", then
        # "pipewire: 'hw:1': playback open failed: Device or resource busy").
        # Wait (bounded) for the playback devices to be released before Kodi
        # takes over. Nothing holds them at boot, so this costs nothing there.
        ExecStartPre = "${pkgs.writeShellScript "wait-hdmi-pcm" ''
          for _ in ${pkgs.coreutils}/bin/seq 1 40; do
            if ! ${pkgs.psmisc}/bin/fuser /dev/snd/pcmC*D*p >/dev/null 2>&1; then
              exit 0
            fi
            ${pkgs.coreutils}/bin/sleep 0.25
          done
          echo "playback devices still busy after 10 s, starting Kodi anyway" >&2
        ''}";
        Restart = "always";
        # SIGTERM (128+15) is how hdmi-cec-hotplug stops Kodi on purpose.
        # Without this, systemd logs "Failed with result 'exit-code'" on
        # every restart.
        SuccessExitStatus = [ 143 ];
      };

      # Sources vidéo et sonde V4L2 : au démarrage de *Kodi*, pas au boot, pour
      # que le réglage sendtokodi soit réaligné après chaque redémarrage (Kodi
      # réécrit userdata à l'arrêt). Le script tourne en tant que `cfg.user`.
      preStart = ''
        ${sourcesScript}
        ${probeScript}
      '';
    };

    # Kodi rewrites guisettings.xml on shutdown, so the managed settings
    # must be applied before every start, not shipped as a static file.
    # Toujours actif : le niveau de réglages et le cache vidéo sont posés dans
    # tous les cas, et sans cette unité Kodi repartirait sur ses défauts à chaque
    # démarrage (il réécrit guisettings.xml à l'arrêt).
    systemd.services.kodi-settings = {
      description = "Apply Kodi settings before Kodi starts";
      after = [ "local-fs.target" ];
      before = [ "kodi-gbm.service" ];
      requiredBy = [ "kodi-gbm.service" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      script = ''
                set -euo pipefail

                # Compteur des réglages ignorés (id inconnu, ligne sans « = ») :
                # `addonSettingsStrict` en fait un échec de l'unité, donc un
                # kiosque qui ne démarre pas. Le canal fichier porte des
                # secrets : les messages ne citent jamais la valeur.
                kodi_settings_skipped=0

                settings="${cfg.home}/.kodi/userdata/guisettings.xml"
                skin_settings="${cfg.home}/.kodi/userdata/addon_data/skin.estuary/settings.xml"
                ${lib.optionalString cfg.webServer.enable ''
                  password_file="${cfg.webServer.passwordFile}"
                  # Le secret peut manquer au premier boot : carte fraîche, clé
                  # d'hôte régénérée donc agenix indéchiffrable, ou fichier pas
                  # encore provisionné. Un kiosque sans serveur web reste un
                  # kiosque ; un kiosque qui ne démarre pas est une télévision
                  # noire — et `kodi-gbm` est en `Requires=` sur cette unité.
                  # On dégrade, on le dit, Kodi démarre.
                  if [ -s "$password_file" ]; then
                    password="$(${pkgs.coreutils}/bin/cat "$password_file")"
                  fi
                  if [ -n "''${password:-}" ]; then
                    webserver=1
                  else
                    webserver=0
                    echo "kodi-settings: $password_file absent ou vide — serveur web désactivé" >&2
                  fi
                ''}

                ${pkgs.coreutils}/bin/install -d -o ${cfg.user} -g users -m 0700 "${cfg.home}/.kodi/userdata"
                # `install -d` n'applique -o/-g qu'au dernier répertoire : sans la
                # ligne sur `addon_data` seul, il est créé root:root et Kodi (uid
                # kodi) ne peut plus écrire dans addon_data/<addon> — les greffons
                # échouent en « Permission denied » au premier accès.
                ${pkgs.coreutils}/bin/install -d -o ${cfg.user} -g users -m 0755 "${cfg.home}/.kodi/userdata/addon_data"
                ${pkgs.coreutils}/bin/install -d -o ${cfg.user} -g users -m 0755 "${cfg.home}/.kodi/userdata/addon_data/skin.estuary"
                # Cache de bytecode des greffons (PYTHONPYCACHEPREFIX de l'unité
                # kodi-gbm) : Kodi doit pouvoir y écrire, sinon Python recompile à
                # chaque invocation.
                ${pkgs.coreutils}/bin/install -d -o ${cfg.user} -g users -m 0700 "${cfg.home}/.cache/kodi-pycache"
                # `-s` et non `-e` : un reboot ou une coupure pendant que Kodi
                # écrit guisettings.xml le laisse **vide** (0 octet). xmlstarlet
                # refuse alors le fichier (« Document is empty »), l'unité tombe,
                # et comme `kodi-gbm` est en `Requires=` dessus, l'écran reste
                # noir avec une seule unité en échec pour tout indice. Un fichier
                # vide est traité comme un fichier neuf : le gabarit complet
                # ci-dessous contient déjà tous les `<setting>` que les `-u`
                # chercheront ensuite (sur un squelette minimal, `-u` ne crée
                # rien et ignore silencieusement).
                if [ ! -s "$settings" ]; then
                  ${pkgs.coreutils}/bin/printf '%s\n' \
                    '<?xml version="1.0" encoding="UTF-8" standalone="yes" ?>' \
                    '<settings version="2">' \
                    '    <setting id="services.webserver" default="true">false</setting>' \
                    '    <setting id="services.esallinterfaces" default="true">false</setting>' \
                    '    <setting id="services.webserverauthentication" default="true">true</setting>' \
                    '    <setting id="services.webserverusername" default="true">kodi</setting>' \
                    '    <setting id="services.webserverpassword" default="true" />' \
                    '    <setting id="filecache.memorysize" default="true">${toString cfg.video.cacheMiB}</setting>' \
                    '    <setting id="videoplayer.useprimedecoder">${
                      if cfg.video.primeDecoder then "true" else "false"
                    }</setting>' \
                    '    <setting id="services.webserverport" default="true">8080</setting>' \
                    '    <setting id="services.webserverssl" default="true">false</setting>' \
                    '    <setting id="services.zeroconf" default="true">true</setting>' \
                    '    <setting id="audiooutput.guisoundmode" default="true">1</setting>' \
                    '    <setting id="lookandfeel.soundskin" default="true">resource.uisounds.kodi</setting>' \
                    '</settings>' > "$settings"
                fi

                # Kodi marks default values with default="true" and ignores the text
                # in that case; non-default values must drop the attribute.
                #
                # UI sounds: guisoundmode=0 disables them; soundskin must be empty,
                # not "OFF" (Kodi logs "Unknown sounds addon 'OFF'").
                args=(
                  # Cache vidéo : toujours posé, c'est un réglage d'appliance.
                  -u "//setting[@id='filecache.memorysize']" -v "${toString cfg.video.cacheMiB}"
                  -d "//setting[@id='filecache.memorysize']/@default"
                  # Décodage matériel : le défaut compilé du paquet `kodi-kiosk` est
                  # `true`, et Kodi réécrit `guisettings.xml` à l'arrêt. On écrit donc
                  # toujours la valeur explicite, et **jamais** `default="true"` —
                  # Kodi ignorerait le texte et reprendrait le défaut.
                  -u "//setting[@id='videoplayer.useprimedecoder']" -v ${
                    if cfg.video.primeDecoder then "true" else "false"
                  }
                  -d "//setting[@id='videoplayer.useprimedecoder']/@default"
                  ${lib.optionalString cfg.uiSounds ''
                    -u "//setting[@id='audiooutput.guisoundmode']" -v 0
                    -u "//setting[@id='lookandfeel.soundskin']" -v ""
                    -d "//setting[@id='audiooutput.guisoundmode']/@default"
                    -d "//setting[@id='lookandfeel.soundskin']/@default"
                  ''}
                )
                ${lib.optionalString (cfg.audio.hdmiPcm != null && !cfg.audio.autoSelect) ''
                  # Sink brut exposé par le kiosque : on le nomme explicitement, sinon
                  # Kodi choisit « Default » et suit le sink par défaut de PipeWire.
                  args+=(
                    -u "//setting[@id='audiooutput.audiodevice']" -v "PIPEWIRE:alsa_output.hdmi"
                    -d "//setting[@id='audiooutput.audiodevice']/@default"
                  )
                ''}
                ${lib.optionalString
                  (cfg.audio.hdmiPcm == null && cfg.audio.analogDevice != null && !cfg.audio.autoSelect)
                  ''
                    # Pas de carte son HDMI sur cette carte : on sort en ALSA direct
                    # sur le codec analogique. Laisser le `PIPEWIRE:alsa_output.hdmi`
                    # hérité d'une génération précédente rendrait *toutes* les
                    # sorties muettes (le sink n'existe pas).
                    args+=(
                      -u "//setting[@id='audiooutput.audiodevice']" -v "ALSA:${cfg.audio.analogDevice}"
                      -d "//setting[@id='audiooutput.audiodevice']/@default"
                    )
                  ''
                }
                ${lib.optionalString cfg.webServer.enable ''
                  if [ "''${webserver:-0}" = 1 ]; then
                    args+=(
                      -u "//setting[@id='services.webserver']" -v true
                      -u "//setting[@id='services.esallinterfaces']" -v true
                      -u "//setting[@id='services.webserverauthentication']" -v true
                      -u "//setting[@id='services.webserverusername']" -v "${cfg.webServer.username}"
                      -u "//setting[@id='services.webserverpassword']" -v "$password"
                      -u "//setting[@id='services.webserverport']" -v "${toString cfg.webServer.port}"
                      -u "//setting[@id='services.webserverssl']" -v false
                      -u "//setting[@id='services.zeroconf']" -v true
                      -d "//setting[@id='services.webserver']/@default"
                      -d "//setting[@id='services.esallinterfaces']/@default"
                      -d "//setting[@id='services.webserverpassword']/@default"
                    )
                  else
                    args+=(
                      -u "//setting[@id='services.webserver']" -v false
                      -d "//setting[@id='services.webserver']/@default"
                    )
                  fi
                ''}
                if [ "''${#args[@]}" -gt 0 ]; then
                  ${pkgs.xmlstarlet}/bin/xmlstarlet ed -L "''${args[@]}" "$settings"
                fi

                # Réglages déclaratifs : id → valeur, repris de `nixelec.kiosk.settings`
                # (guisettings.xml) puis `addonSettings`/`addonSecrets`
                # (addon_data/<addon>/settings.xml). Même format dans les deux cas
                # (`<setting id="…">valeur</setting>`, `version="2"`) et même piège :
                # `xmlstarlet -u` sur un nœud absent ne fait rien et ne le signale pas,
                # donc le `<setting>` est créé à la main. `default="true"` est retiré,
                # sinon Kodi ignore le texte et reprend sa valeur compilée.
                setSettingIn() {
                  file=$1
                  id=$2
                  value=$3
                  # Libellé du journal : `<addon>.<id>` pour un addon, `<id>`
                  # pour guisettings. La valeur n'est jamais citée — le canal
                  # fichier porte des secrets.
                  label=''${4:-$2}
                  # XPath avec la valeur entre guillemets : un id nu serait lu comme un
                  # nom d'élément et xmlstarlet ne trouverait rien.
                  path="//setting[@id=\"$id\"]"
                  # Valeur courante : si elle diffère, on force (et on le dit).
                  # `|| true` : un fichier illisible doit tomber plus bas, sur la
                  # commande d'écriture, pas dans cette comparaison.
                  current=$(${pkgs.xmlstarlet}/bin/xmlstarlet sel -t -v "string($path)" "$file" 2>/dev/null || true)
                  if [ "$current" != "$value" ]; then
                    echo "kodi-settings: forcé $label"
                  fi
                  if [ "$(${pkgs.xmlstarlet}/bin/xmlstarlet sel -t -v "count($path)" "$file")" = "0" ]; then
                    # Création **sans** valeur : `--subnode … -v` perd les `&` du texte
                    # (« p&ss » ressort « pss »), alors que `--update -v` les échappe
                    # correctement. L'élément est donc créé vide, puis écrit par le
                    # chemin commun — sinon un mot de passe contenant `&` serait
                    # silencieusement faux.
                    ${pkgs.xmlstarlet}/bin/xmlstarlet ed -L \
                      -s /settings -t elem -n setting \
                      -i "/settings/setting[last()]" -t attr -n id -v "$id" "$file"
                  fi
                  ${pkgs.xmlstarlet}/bin/xmlstarlet ed -L \
                    -u "$path" -v "$value" \
                    -d "$path/@default" "$file"
                }

                setSetting() { setSettingIn "$settings" "$@"; }

        ${settingsAssignments}

                # `<settinglevel>` vit sous `/settings/general`, pas à la racine : un XPath
                # absolu sur `/settings/settinglevel` ne trouve rien, et xmlstarlet ne
                # signale pas l'échec — le réglage restait à 2 en silence. On vise donc
                # `//settinglevel`, et on crée la branche `general` si le fichier est neuf.
                level=${toString levelNumber}
                if [ "$(${pkgs.xmlstarlet}/bin/xmlstarlet sel -t -v "count(//settinglevel)" "$settings")" = "0" ]; then
                  ${pkgs.xmlstarlet}/bin/xmlstarlet ed -L \
                    -s /settings -t elem -n general \
                    -s "/settings/general" -t elem -n settinglevel -v "$level" "$settings"
                else
                  ${pkgs.xmlstarlet}/bin/xmlstarlet ed -L -u "//settinglevel" -v "$level" "$settings"
                fi

                ${pkgs.coreutils}/bin/chown ${cfg.user}:users "$settings"
                ${pkgs.coreutils}/bin/chmod 0600 "$settings"

                ${lib.optionalString (cfg.homeMenu.hidden != [ ]) ''
                  if [ ! -e "$skin_settings" ]; then
                    ${pkgs.coreutils}/bin/printf '%s\n' \
                      '<?xml version="1.0" encoding="UTF-8" standalone="yes" ?>' \
                      '<settings>' \
                      '</settings>' > "$skin_settings"
                  fi
                  ${lib.concatStrings (
                    map (item: ''
                      id="${homeMenuSettings.${item}}"
                      xpath="//setting[@id=\"''${id}\"]"
                      if [ "$(${pkgs.xmlstarlet}/bin/xmlstarlet sel -t -v "count(''${xpath})" "$skin_settings")" = "0" ]; then
                        ${pkgs.xmlstarlet}/bin/xmlstarlet ed -L \
                          -s /settings -t elem -n setting -v true \
                          -i "/settings/setting[last()]" -t attr -n id -v "$id" \
                          -i "/settings/setting[last()]" -t attr -n type -v bool \
                          "$skin_settings"
                      else
                        ${pkgs.xmlstarlet}/bin/xmlstarlet ed -L -u "''${xpath}" -v true "$skin_settings"
                      fi
                    '') cfg.homeMenu.hidden
                  )}
                  ${pkgs.coreutils}/bin/chown ${cfg.user}:users "$skin_settings"
                  ${pkgs.coreutils}/bin/chmod 0600 "$skin_settings"
                ''}

        ${addonSettingsScript}

                # Bilan du canal fichier : les réglages ignorés sont nommés un
                # par un ci-dessus. En strict, l'unité échoue — et comme
                # `kodi-gbm` la requiert, Kodi ne démarre pas : c'est une
                # validation, pas un mode de production.
                if [ "$kodi_settings_skipped" -gt 0 ]; then
                  echo "kodi-settings: $kodi_settings_skipped réglage(s) ignoré(s) — voir ci-dessus" >&2
        ${lib.optionalString cfg.addonSettingsStrict ''
          echo "kodi-settings: addonSettingsStrict = true — unité en échec" >&2
          exit 1
        ''}
                fi
      '';
    };

    # Sortie audio choisie d'après l'ELD du HDMI : voir ./kodi-audio-route.nix
    # (module séparé, pour que `services.udev.extraRules` fusionne avec la
    # règle CEC au lieu d'entrer en conflit d'attribut).

    # Kodi leaves add-ons installed by Nix disabled: there was no install
    # event, so an explicit SetAddonEnabled call is needed. Keep the unit
    # independent from the Kodi restart cycle (no `PartOf=`): on a switch the
    # restart would kill the activation and the switch can return 4.
    systemd.services.kodi-addons = lib.mkIf (cfg.autoEnableAddons != [ ] || cfg.disabledAddons != [ ]) {
      description = "Enable or disable Kodi add-ons installed by Nix";
      wantedBy = [ "multi-user.target" ];
      after = [ "kodi-gbm.service" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        # The wait loop below lasts up to 180 s (Kodi may be restarting,
        # especially during a switch): systemd's default 90 s would cut it.
        TimeoutStartSec = 240;
      };
      script = ''
        set -u

        # Kodi does not terminate its JSON-RPC responses with a newline, so
        # `read -t` always times out and leaves the bytes in the variable.
        # Accumulate short reads until the response id appears.
        rpc() {
          (
            resp=""
            chunk=""
            exec {fd}<>/dev/tcp/127.0.0.1/9090 || exit 1
            printf '%s' "$1" >&"$fd"
            for _ in $(${pkgs.coreutils}/bin/seq 1 25); do
              IFS= read -r -t 0.4 chunk <&"$fd" || true
              resp="$resp''${chunk:-}"
              chunk=""
              case "$resp" in
                *"\"id\":$2,"*) break ;;
              esac
            done
            exec {fd}<&-
            printf '%s' "$resp"
          ) 2>/dev/null
        }

        # Kodi only opens the socket once the interface is up.
        #
        # Leave early when Kodi is gone for good: without an HDMI screen,
        # `kodi-gbm` fails five times then `start-limit-hit`. Waiting 180 s
        # would hold `multi-user.target` for four minutes and every
        # `WantedBy=multi-user` unit would look stuck. The unit exits in
        # success: there is nothing to enable, that is not a failure.
        waitRpc() {
          for _ in $(${pkgs.coreutils}/bin/seq 1 90); do
            if rpc '{"jsonrpc":"2.0","id":0,"method":"JSONRPC.Ping"}' 0 | ${pkgs.gnugrep}/bin/grep -q pong; then
              return 0
            fi
            if ${config.systemd.package}/bin/systemctl is-failed --quiet kodi-gbm.service; then
              return 2
            fi
            ${pkgs.coreutils}/bin/sleep 2
          done
          return 1
        }

        rc=0
        waitRpc || rc=$?
        case "$rc" in
          0) ;;
          2)
            echo "kodi-gbm en échec (pas d'écran ?) : add-ons non activés" >&2
            exit 0
            ;;
          *)
            echo "JSON-RPC indisponible après 180 s" >&2
            exit 1
            ;;
        esac

        ${lib.optionalString (cfg.kodiHome != null) ''
          # Un `switch` ne redémarre pas Kodi (restartIfChanged=false), donc le
          # processus peut encore tourner sur l'ancien paquet. On compare le
          # KODI_HOME du processus à celui de la génération courante ; la
          # valeur est interpolée plus bas, donc un changement d'env Kodi
          # change cette unité — que switch-to-configuration redémarre — et on
          # relance Kodi une seule fois. Au boot les deux valeurs sont égales :
          # no-op.
          targetKodiHome=${cfg.kodiHome}
          mainPid=$(${config.systemd.package}/bin/systemctl show -p MainPID --value kodi-gbm 2>/dev/null || echo 0)
          runningKodiHome=""
          if [ -n "$mainPid" ] && [ "$mainPid" != 0 ]; then
            runningKodiHome=$(${pkgs.coreutils}/bin/tr '\0' '\n' < "/proc/$mainPid/environ" 2>/dev/null \
              | ${pkgs.gnused}/bin/sed -n 's/^KODI_HOME=//p' || true)
          fi
          if [ -n "$runningKodiHome" ] && [ "$runningKodiHome" != "$targetKodiHome" ]; then
            echo "Kodi tourne sur $runningKodiHome (cible $targetKodiHome) : redémarrage" >&2
            ${config.systemd.package}/bin/systemctl restart kodi-gbm || true
            if ! waitRpc; then
              echo "JSON-RPC indisponible après redémarrage de Kodi" >&2
              exit 1
            fi
          fi
        ''}

        ${lib.optionalString (cfg.autoEnableAddons != [ ]) ''
          id=1
          for a in ${lib.escapeShellArgs cfg.autoEnableAddons}; do
            id=$((id + 1))
            # One attempt is not enough: right after Kodi starts, the RPC call
            # can time out. Three spaced attempts.
            out=""
            for _ in 1 2 3; do
              # The script is generated with `set -e` by NixOS: without the
              # `|| out=`, a failed RPC kills the unit and the following add-ons
              # are never enabled.
              out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":$id,\"method\":\"Addons.SetAddonEnabled\",\"params\":{\"addonid\":\"$a\",\"enabled\":true}}" "$id") || out=""
              case "$out" in
                *'"result":"OK"'*) break ;;
              esac
              ${pkgs.coreutils}/bin/sleep 2
            done
            case "$out" in
              *'"result":"OK"'*) echo "enabled: $a" ;;
              *) echo "failed: $a -> $out" >&2 ;;
            esac
          done
        ''}

        ${lib.optionalString (cfg.disabledAddons != [ ]) ''
          id=100
          for a in ${lib.escapeShellArgs cfg.disabledAddons}; do
            [ -n "$a" ] || continue
            id=$((id + 1))
            out=""
            for _ in 1 2 3; do
              out=$(rpc "{\"jsonrpc\":\"2.0\",\"id\":$id,\"method\":\"Addons.SetAddonEnabled\",\"params\":{\"addonid\":\"$a\",\"enabled\":false}}" "$id") || out=""
              case "$out" in
                *'"result":"OK"'*) break ;;
              esac
              ${pkgs.coreutils}/bin/sleep 2
            done
            case "$out" in
              *'"result":"OK"'*) echo "disabled: $a" ;;
              *) echo "failed (disable): $a -> $out" >&2 ;;
            esac
          done
        ''}
      '';
    };

    # Kodi en GBM/libinput perd ses périphériques d'entrée à la reprise et ne
    # les rouvre pas : la télécommande ne répond plus. Mesuré le 2026-11-28 sur
    # H96 : plus aucun fd /dev/input/event* dans le process Kodi après le
    # réveil, présent de nouveau après `systemctl restart kodi-gbm`. C'est une
    # limite connue de Kodi standalone/GBM ; le remède documenté en amont
    # (kodi-standalone-service) est de redémarrer Kodi au réveil. On le fait
    # dans une unité transitoire : la transaction de veille ne doit jamais
    # attendre un job (même piège que le rechargement WiFi).
    powerManagement.resumeCommands = lib.mkAfter ''
      ${config.systemd.package}/bin/systemd-run --no-block --collect \
        --unit=kodi-restart-on-resume --property=RuntimeMaxSec=120 \
        ${pkgs.bash}/bin/bash -c '${config.systemd.package}/bin/systemctl is-active --quiet kodi-gbm && ${config.systemd.package}/bin/systemctl restart kodi-gbm || true'
    '';

    users.users.${cfg.user} = {
      isNormalUser = true;
      home = cfg.home;
      createHome = true;
      extraGroups = cfg.extraGroups;
    };

    hardware.graphics.enable = lib.mkDefault true;

    security.rtkit.enable = true;
    # `LimitRTPRIO = 95` alone is not enough when the kernel is built with
    # CONFIG_RT_GROUP_SCHED=y and keeps the default RT throttling: rtkit sets
    # RLIMIT_RTPRIO=0 and relies on CAP_SYS_NICE, and sched_setscheduler then
    # returns EPERM even for root. Disabling the throttle lets rtkit grant
    # RT, so PipeWire's data-loop becomes SCHED_RR/20.
    boot.kernel.sysctl."kernel.sched_rt_runtime_us" = -1;
    systemd.services.rtkit-daemon.serviceConfig.LimitRTPRIO = 95;

    # Ce `serviceConfig` fait générer un drop-in « asDropin » dans
    # /etc/systemd/system/rtkit-daemon.service.d/overrides.conf, en **lien** vers
    # le fichier d'unité du store. Le générateur d'etc ne dépend pas de ce
    # fichier (`nix-store -q --references <etc>` ne le contient pas) : un
    # `nix-collect-garbage` supprime la cible, le lien devient mort, et
    # `systemctl daemon-reload` — que lance `switch-to-configuration` — échoue
    # sur « Failed to open unit file …/overrides.conf: No such file or
    # directory ». Mesuré sur la Zero 3 le 2026-11-11 : plus aucune bascule de
    # génération possible, il fallait passer par `switch-to-configuration boot`
    # puis redémarrer. Forcer la dépendance met l'unité dans le closure du
    # système : le lien survit au GC et la bascule refonctionne.
    system.extraDependencies = [ config.systemd.units."rtkit-daemon.service".unit ];
    services.pipewire = {
      # L'auto-sélection parle ALSA en direct : PipeWire garderait le codec et
      # répondrait lui-même au PCM `default`, donc le choix serait inopérant
      # (mesuré sur la H96 le 2026-11-19). `mkDefault` laisse l'hôte forcer.
      enable = lib.mkDefault (!cfg.audio.autoSelect);
      alsa.enable = true;
      pulse.enable = true;
    };

    # WirePlumber 0.5 creates every sink at `device.routes.default-sink-volume`
    # = 0.064 linear, i.e. 40 % as `wpctl get-volume` prints it (cubic) —
    # 0.064 = 0.40³ ≈ −24 dB. Kodi never touches that: its own "100 %" is the
    # volume of its *stream*, not of the sink, so the kiosk played 24 dB below
    # the source with the on-screen volume bar at full. When the HDMI codec
    # exposes no mixer (`route.hw-volume=false`, the sink carries
    # `softVolumes`), this software volume is the one and only attenuation in
    # the chain.
    services.pipewire.wireplumber.extraConfig."51-default-sink-volume" = {
      "wireplumber.settings"."device.routes.default-sink-volume" = 1.0;
    };

    # Carte HDMI sans aucun contrôle de mixer : ACP ne peut pas construire de
    # profil, donc PipeWire ne publie **aucun** sink pour elle. Kodi n'énumère
    # alors rien et retombe sur l'analogique — la TV reste muette alors que le
    # PCM HDMI fonctionne (vérifié avec `ffmpeg -f alsa hw:1,0`, stéréo 48 kHz).
    # On expose le PCM brut comme sink et on le passe par défaut.
    # Passer par `environment.etc` est refusé par NixOS (« Using
    # environment.etc."pipewire<...>" directly is no longer supported ») : le
    # module expose `configPackages`, dont les `share/pipewire/pipewire.conf.d`
    # sont agrégés. Un paquet suffit, sans dépendre du format de `extraConfig`.
    services.pipewire.configPackages = lib.mkIf (cfg.audio.hdmiPcm != null) [
      (pkgs.runCommand "pipewire-hdmi-pcm.conf" { } ''
        mkdir -p $out/share/pipewire/pipewire.conf.d
        cat > $out/share/pipewire/pipewire.conf.d/50-hdmi-pcm.conf <<'CONF'
        context.objects = [
          { factory = adapter
            args = {
              factory.name     = api.alsa.pcm.sink
              node.name        = "alsa_output.hdmi"
              node.description = "HDMI"
              media.class      = "Audio/Sink"
              api.alsa.path    = "${cfg.audio.hdmiPcm}"
              audio.channels   = 2
              audio.rate       = 48000
            }
          }
        ]
        CONF
      '')
    ];

    services.pipewire.wireplumber.extraConfig."52-hdmi-default" = lib.mkIf (cfg.audio.hdmiPcm != null) {
      "wireplumber.settings"."default.configured.audio.sink" = {
        name = "alsa_output.hdmi";
      };
    };

    services.xserver.enable = lib.mkDefault false;
    documentation.enable = lib.mkDefault false;
    nix.registry = lib.mkForce { };

    # Only defined when the host asks for extras: an empty definition at
    # normal priority would erase the card layer's `mkDefault` parameters.
    boot.kernelParams = lib.mkIf (cfg.extraKernelParams != [ ]) cfg.extraKernelParams;

    # The appliance's only display is the TV, and the VT behind Kodi is what
    # shows during a kiosk restart. A card layer may keep 7 for UART bring-up,
    # so the kiosk overrides it at priority 50: it beats that `mkDefault`
    # without blocking a consumer's own plain definition.
    boot.consoleLogLevel = lib.mkOverride 50 3;

    # `boot.kernelModules` both loads the module at boot and, on a pruned
    # module tree, puts it back in the allowlist. No driver name is written
    # here: the platform publishes it.
    boot.kernelModules = lib.optional (cfg.cec.enable && cfg.cec.driver != null) cfg.cec.driver;

    # At cold boot, some CEC controllers keep an invalid
    # physical address (f.f.f.f) when the first EDID read fails. Reloading the
    # module after the device appears makes it pick up the connector address.
    systemd.services.hdmi-cec-reprobe =
      lib.mkIf (cfg.cec.enable && cfg.cec.reprobeOnBoot && cfg.cec.driver != null)
        {
          description = "Re-probe ${cfg.cec.driver} to pick up the HDMI physical address";
          wantedBy = [ "multi-user.target" ];
          after = [ "kodi-settings.service" ];
          before = [ "kodi-gbm.service" ];
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
          };
          script = ''
            ${pkgs.kmod}/bin/modprobe ${cfg.cec.driver} 2>/dev/null || true
            for _ in $(${pkgs.coreutils}/bin/seq 1 50); do
              [ -e ${cfg.cec.device} ] && break
              ${pkgs.coreutils}/bin/sleep 0.2
            done
            if [ ! -e ${cfg.cec.device} ]; then
              echo "CEC device ${cfg.cec.device} absent, nothing to re-probe"
              exit 0
            fi
            phys=$(${pkgs.v4l-utils}/bin/cec-ctl -d ${cfg.cec.device} -S 2>/dev/null \
              | ${pkgs.gnugrep}/bin/grep -m1 "Physical Address" \
              | ${pkgs.gnused}/bin/sed "s/.*: *//")
            echo "CEC physical address before: $phys"
            if [ "$phys" = "f.f.f.f" ]; then
              ${pkgs.kmod}/bin/modprobe -r ${cfg.cec.driver} 2>/dev/null || true
              ${pkgs.kmod}/bin/modprobe ${cfg.cec.driver} 2>/dev/null || true
              ${pkgs.coreutils}/bin/sleep 1
              phys=$(${pkgs.v4l-utils}/bin/cec-ctl -d ${cfg.cec.device} -S 2>/dev/null \
                | ${pkgs.gnugrep}/bin/grep -m1 "Physical Address" \
                | ${pkgs.gnused}/bin/sed "s/.*: *//")
              echo "CEC physical address after: $phys"
            fi
            printf '%s\n' "$phys" > /run/cec-phys-addr
          '';
        };

    # A CEC controller invalidates its address on HPD loss. A
    # Kodi modeset re-reads the EDID and re-arms the notifier, so restart Kodi
    # only when no logical address is claimed and the sink is connected. A real
    # hotplug burst can also leave the controller unable to claim a logical
    # address: the physical address comes back, but `polling for LA` keeps
    # failing (tx_status 0x0030 = CEC_TX_STATUS_ERROR|MAX_RETRIES), so CEC stays
    # dead until the module is reloaded. Hence the restart is verified against
    # the logical address mask, with one module reload as a fallback.
    systemd.services.hdmi-cec-hotplug = lib.mkIf (cfg.cec.enable && cfg.cec.hotplugRecovery) {
      description = "Restore the CEC physical address after an HDMI hotplug";
      unitConfig = {
        # This unit is triggered by udev on every DRM `change` event, and a
        # single HDMI hotplug burst emits several in a row (5 events in 1.2 s
        # measured on one board). With 3 starts / 300 s the service hit
        # start-limit-hit exactly when it was needed (29 occurrences in an
        # audit). The script is idempotent and already rate-limits its own
        # Kodi restart with /run/hdmi-cec-hotplug.stamp, so the systemd limit
        # only has to stop a runaway trigger loop.
        StartLimitIntervalSec = 60;
        StartLimitBurst = 10;
      };
      serviceConfig = {
        Type = "oneshot";
        # Worst case: 3 s settle + 80 s Kodi window + 8 s re-probe settle
        # + 80 s second Kodi window + module reload + 80 s window + 8 s
        # settle. Retrying through a Kodi restart (instead of a cec-ctl
        # claim) added a full 80 s window, so the cap moved from 300 s to
        # 420 s: a cap that expires mid-recovery leaves CEC dead silently.
        TimeoutStartSec = 420;
      };
      script = ''
        stamp=/run/hdmi-cec-hotplug.stamp

        cec_ctl() {
          ${pkgs.v4l-utils}/bin/cec-ctl -d ${cfg.cec.device} -S 2>/dev/null
        }

        cec_la_mask() {
          cec_ctl \
            | ${pkgs.gnugrep}/bin/grep -i -m1 "Logical Address Mask" \
            | ${pkgs.gnugrep}/bin/grep -o -m1 "0x[0-9a-fA-F]*" || true
        }

        # The "Reply Vendor ID" capability line has no value, hence the colon.
        cec_vendor() {
          cec_ctl \
            | ${pkgs.gnugrep}/bin/grep -i -m1 "Vendor ID *:" \
            | ${pkgs.gnugrep}/bin/grep -o -m1 "0x[0-9a-fA-F]*" || true
        }

        # A logical address is not the goal: the TV remote only comes back
        # when *libCEC* owns it. libCEC (Kodi) declares the Pulse-Eight vendor
        # ID on the adapter, while `cec-ctl --playback` declares 0x000c03
        # (HDMI). Measured once: mask 0x0010 owned by cec-ctl, cec-ctl -S
        # showing PA + LA + TV, recovery reporting success — and the remote
        # dead until Kodi was restarted. Hence the mask is always read
        # together with its owner.
        cec_owned_by_libcec() {
          [ "$(cec_vendor)" = "0x001582" ]
        }

        # 0x0000 means the adapter claimed no logical address at all, and
        # 0x8000 is LA 15 ("unregistered"): broadcast-only, not addressable,
        # and most TVs ignore it. Neither counts as a usable claim — accepting
        # 0x8000 was a false positive at cold boot.
        cec_has_la() {
          mask=$(cec_la_mask)
          [ -n "$mask" ] || return 1
          [ $(( mask & 0x7fff )) -ne 0 ]
        }

        # Give Kodi modeset up to 80 s to claim a logical address. Kodi only
        # configures CEC ~30 s after it starts, and the first poll can fail
        # (tx_status 0x0030) while the controller is still settling: the window
        # must cover that attempt, otherwise the check runs too early.
        wait_la() {
          for _ in $(${pkgs.coreutils}/bin/seq 1 40); do
            ${pkgs.coreutils}/bin/sleep 2
            if cec_has_la; then
              return 0
            fi
          done
          return 1
        }

        claim_via_kodi() {
          echo "restarting Kodi so libCEC claims the logical address itself"
          ${config.systemd.package}/bin/systemctl --no-block restart kodi-gbm.service
          wait_la && cec_owned_by_libcec
        }

        # A kernel that re-probes the EDID after a failed read resets the CEC
        # controller on each attempt: a logical address read inside that
        # window is a false positive, the last re-probe erases it right after
        # the service reported success. Wait out the window, then verify, and
        # restart Kodi once more if the address is gone.
        #
        # The retry must be a Kodi restart, never `cec-ctl --playback`:
        # cec-ctl puts an address on the wire but leaves libCEC without one,
        # and libCEC does not retry on its own — CEC then looks healthy while
        # the TV remote does nothing.
        settle_and_verify() {
          ${pkgs.coreutils}/bin/sleep 8
          if cec_has_la && cec_owned_by_libcec; then
            return 0
          fi
          echo "CEC logical address lost during the kernel EDID re-probe window (mask $(cec_la_mask), vendor $(cec_vendor))"
          claim_via_kodi
        }

        ${pkgs.coreutils}/bin/sleep 3
        ${config.systemd.package}/bin/systemctl is-active --quiet kodi-gbm.service || exit 0
        [ -e ${cfg.cec.device} ] || exit 0
        [ "$(${pkgs.coreutils}/bin/cat /sys/class/drm/${cfg.cec.connector}/status)" = "connected" ] || exit 0

        if cec_has_la && settle_and_verify; then
          echo "CEC logical address present, nothing to recover"
          ${pkgs.coreutils}/bin/rm -f "$stamp"
          exit 0
        fi

        phys=$(cec_ctl \
          | ${pkgs.gnugrep}/bin/grep -m1 "Physical Address" \
          | ${pkgs.gnused}/bin/sed "s/.*: *//")
        echo "CEC after hotplug: physical address $phys, logical address mask $(cec_la_mask)"

        if [ "$phys" = "f.f.f.f" ]; then
          if [ -e "$stamp" ] && [ $(( $(${pkgs.coreutils}/bin/date +%s) - $(${pkgs.coreutils}/bin/stat -c %Y "$stamp") )) -lt 300 ]; then
            echo "CEC recovery already attempted recently, skip"
            exit 0
          fi
          # The kernel re-probes the EDID after an HPD burst, and the physical
          # address sometimes comes back on its own a few seconds later. A
          # restart costs the viewer the programme in progress, so give the
          # kernel up to 15 s before paying that price: the restart stays
          # necessary most of the time, but it must not fire while the address
          # is on its way back.
          tries=0
          while [ "$tries" -lt 15 ]; do
            tries=$((tries + 1))
            ${pkgs.coreutils}/bin/sleep 1
            phys=$(cec_ctl \
              | ${pkgs.gnugrep}/bin/grep -m1 "Physical Address" \
              | ${pkgs.gnused}/bin/sed "s/.*: *//")
            if [ "$phys" != "f.f.f.f" ] && cec_has_la && cec_owned_by_libcec; then
              echo "CEC physical address back on its own after $tries s ($phys), Kodi left running"
              ${pkgs.coreutils}/bin/rm -f "$stamp"
              exit 0
            fi
          done
          ${pkgs.coreutils}/bin/touch "$stamp"
          echo "CEC physical address invalid after hotplug, restarting Kodi"
          ${config.systemd.package}/bin/systemctl --no-block restart kodi-gbm.service
          if wait_la && settle_and_verify; then
            echo "CEC logical address claimed by libCEC after the Kodi restart (mask $(cec_la_mask))"
            ${pkgs.coreutils}/bin/rm -f "$stamp"
            exit 0
          fi
          echo "CEC logical address still missing after the Kodi restart (mask $(cec_la_mask), vendor $(cec_vendor))"
        fi

        # The rung that used to claim the address with `cec-ctl --playback` is
        # gone: it put a mask on the wire but left libCEC without an address,
        # so the service reported success while the TV remote stayed dead. A
        # libCEC-owned address only comes back from a Kodi restart, which
        # `settle_and_verify` already performs; when that fails the module
        # reload below is the remaining rung.

        # An HPD impulse can transiently clear the logical address while the
        # physical address stays valid (measured on the N5: PA 2.0.0.0,
        # mask 0x0000 followed by a clean 0x0002 with no intervention). Give
        # libCEC up to 15 s to re-claim it before paying for a Kodi stop and
        # a module reload, so a TV waking up does not cut the programme.
        tries=0
        while [ "$tries" -lt 15 ]; do
          tries=$((tries + 1))
          ${pkgs.coreutils}/bin/sleep 1
          if cec_has_la && cec_owned_by_libcec; then
            echo "CEC logical address back on its own after $tries s (mask $(cec_la_mask)), Kodi left running"
            ${pkgs.coreutils}/bin/rm -f "$stamp"
            exit 0
          fi
        done

        # After an HDMI HPD burst the controller can stay in
        # CEC_STAT_ERROR_INIT, so restarting Kodi is not enough. Reloading the
        # module re-initialises the block and lets Kodi claim the address again.
        #
        # KNOWN HAZARD: unloading the module while Kodi still holds the CEC
        # device is a use-after-free in cec_devnode_release and costs a power
        # cycle. Stop the kiosk first and wait for kodi.bin to leave — the
        # module must not disappear under a live file descriptor.
        echo "Reloading ${cfg.cec.driver} to re-initialise the CEC controller"
        ${config.systemd.package}/bin/systemctl stop kodi-gbm.service || true
        tries=0
        while [ "$tries" -lt 40 ] && ${pkgs.procps}/bin/pgrep -x kodi.bin >/dev/null 2>&1; do
          tries=$((tries + 1))
          ${pkgs.coreutils}/bin/sleep 0.25
        done
        if ${pkgs.procps}/bin/pgrep -x kodi.bin >/dev/null 2>&1; then
          echo "kodi.bin still running after 10 s, reloading ${cfg.cec.driver} anyway" >&2
        fi
        ${pkgs.kmod}/bin/modprobe -r ${cfg.cec.driver} 2>/dev/null || true
        ${pkgs.kmod}/bin/modprobe ${cfg.cec.driver} 2>/dev/null || true
        for _ in $(${pkgs.coreutils}/bin/seq 1 50); do
          if [ -e ${cfg.cec.device} ]; then
            break
          fi
          ${pkgs.coreutils}/bin/sleep 0.2
        done
        ${config.systemd.package}/bin/systemctl --no-block restart kodi-gbm.service
        if wait_la && settle_and_verify; then
          echo "CEC logical address claimed after the module reload"
          ${pkgs.coreutils}/bin/rm -f "$stamp"
        else
          echo "CEC recovery failed: physical address $phys, logical address mask $(cec_la_mask)" >&2
          exit 1
        fi
      '';
    };

    services.udev.extraRules = lib.mkIf (cfg.cec.enable && cfg.cec.hotplugRecovery) ''
      ACTION=="change", SUBSYSTEM=="drm", ENV{HOTPLUG}=="1", TAG+="systemd", ENV{SYSTEMD_WANTS}+="hdmi-cec-hotplug.service"
    '';

    # Kodi defaults to following the TV into standby. An always-on appliance
    # must ignore that command; the adapter file is created or updated before
    # every Kodi start.
    systemd.services.kodi-cec-defaults = lib.mkIf (cfg.cec.enable && cfg.cec.manageAdapterSettings) {
      description = "Set the Kodi CEC adapter defaults";
      wantedBy = [ "multi-user.target" ];
      after = [
        "kodi-settings.service"
        "hdmi-cec-reprobe.service"
      ];
      before = [ "kodi-gbm.service" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      script = ''
        dir="${cfg.home}/.kodi/userdata/peripheral_data"
        file="$dir/cec_CEC_Adapter.xml"
        ${pkgs.coreutils}/bin/install -d -o ${cfg.user} -g users -m 0755 "$dir"
        # `-s` et non `-f` : Kodi crée parfois le fichier vide quand il n'arrive
        # pas à lire les réglages de l'adaptateur. Avec `-f`, le gabarit n'était
        # jamais réinstallé et le CEC restait muet alors que l'unité réussissait.
        if [ ! -s "$file" ]; then
          ${pkgs.coreutils}/bin/install -o ${cfg.user} -g users -m 0644 \
            ${./kodi-cec-adapter.xml} "$file"
        fi
        # L'adresse physique CEC est celle du port HDMI occupé. Le noyau ne
        # l'expose pas dans sysfs sur cette plateforme ; hdmi-cec-reprobe l'a
        # déjà lue via cec-ctl et déposée dans /run/cec-phys-addr. Repli direct
        # seulement si Kodi ne tourne pas (au boot, cette unité passe avant lui)
        # pour ne pas perturber sa revendication d'adresse logique.
        if [ -s /run/cec-phys-addr ]; then
          phys=$(${pkgs.coreutils}/bin/cat /run/cec-phys-addr)
        elif [ -e ${cfg.cec.device} ] && ! ${pkgs.procps}/bin/pgrep -x kodi.bin >/dev/null 2>&1; then
          phys=$(${pkgs.v4l-utils}/bin/cec-ctl -d ${cfg.cec.device} -S 2>/dev/null \
            | ${pkgs.gnugrep}/bin/grep -m1 "Physical Address" \
            | ${pkgs.gnused}/bin/sed "s/.*: *//")
        else
          phys=""
        fi
        if [ -n "$phys" ] && [ "$phys" != "f.f.f.f" ]; then
          pa=$(${pkgs.coreutils}/bin/printf '%s' "$phys" | ${pkgs.coreutils}/bin/tr -d '.')
          port=$(${pkgs.coreutils}/bin/printf '%.1s' "$pa")
          case "$port" in
            1|2|3|4)
              ${pkgs.gnused}/bin/sed -i \
                "s|\\(id=\"physical_address\" value=\"\\)[0-9a-fA-F]*\"|\\1$pa\"|" "$file"
              ${pkgs.gnused}/bin/sed -i \
                "s|\\(id=\"cec_hdmi_port\" value=\"\\)[0-9]*\"|\\1$port\"|" "$file"
              ;;
          esac
        fi
        ${pkgs.gnused}/bin/sed -i \
          's|\(id="standby_pc_on_tv_standby" value="\)[0-9]*"|\1${cecStandbyValue}"|' "$file"
        ${pkgs.coreutils}/bin/chown ${cfg.user}:users "$file"
        ${pkgs.coreutils}/bin/chmod 0644 "$file"
      '';
    };

    # Répertoires et liens qui appartiennent au kiosque, pas à une carte :
    # cache Mesa/pycache, téléchargements, icônes d'addons, keymaps, CDM.
    systemd.tmpfiles.rules = [
      "d ${cfg.home} 0700 ${cfg.user} users -"
      "d ${cfg.home}/.kodi 0755 ${cfg.user} users -"
      "d /var/lib/pipewire 0700 ${cfg.user} users -"
      "d ${cfg.home}/.cache 0700 ${cfg.user} users -"
    ]
    ++ lib.optionals (cfg.downloadDir != null) [
      "d ${cfg.downloadDir} 0755 ${cfg.user} users -"
    ]
    ++ lib.optionals (cfg.addonIcons != [ ]) [
      "d /run/kodi-addon-icons 0775 ${cfg.user} users -"
    ]
    ++ map (
      ns:
      "L+ /run/kodi-addon-icons/${ns}.png - - - - ${kodiHome}/addons/${ns}/resources/media/icon_3d.png"
    ) cfg.addonIcons
    ++ lib.optionals (cfg.keymaps != { }) [
      "d ${cfg.home}/.kodi/userdata/keymaps 0755 ${cfg.user} users -"
    ]
    ++ lib.mapAttrsToList (
      name: path: "L+ ${cfg.home}/.kodi/userdata/keymaps/${name}.xml - - - - ${path}"
    ) cfg.keymaps
    ++ lib.optionals cfg.widevine [
      "d ${cfg.home}/.kodi/cdm 0755 ${cfg.user} users -"
      "L ${cfg.home}/.kodi/cdm/libwidevinecdm.so - - - - ${pkgs.widevine-cdm}/share/google/chrome/WidevineCdm/_platform_specific/${
        if pkgs.stdenv.hostPlatform.isAarch64 then "linux_arm64" else "linux_x64"
      }/libwidevinecdm.so"
    ];

    networking.useNetworkd = lib.mkDefault true;
    networking.useDHCP = lib.mkDefault false;
    systemd.network.wait-online = {
      # Either the wired or the wireless link is enough: the appliance may
      # boot with only one of them connected.
      anyInterface = true;
      timeout = 60;
    };
    systemd.network.networks."10-lan" = {
      # `en*` couvre les noms prédictibles (end0, enP4p65s0…). Les cartes
      # sunxi/meson pilotées par un MAC hors arbre (sunxi-gmac, vendor meson)
      # gardent un `eth0` classique : sans `eth*`, aucun bail DHCP n'est tenté.
      matchConfig.Name = "en* eth*";
      networkConfig.DHCP = "ipv4";
      # Le filaire passe devant le WiFi quand les deux sont présents : sans
      # métrique distincte, les deux liens obtiennent 1024 et la carte se
      # retrouve avec deux routes par défaut équivalentes sur le même
      # sous-réseau. Mesuré sur la Zero 3 : ARP pour l'adresse WiFi en
      # INCOMPLETE alors que l'adresse filaire répondait, donc SSH qui échoue
      # par intermittence selon l'interface qui répond.
      dhcpV4Config.RouteMetric = 100;
    };
    systemd.network.networks."10-wlan" = {
      matchConfig.Name = "wl*";
      networkConfig.DHCP = "ipv4";
      linkConfig.RequiredForOnline = "routable";
      dhcpV4Config.RouteMetric = 600;
    };

    services.avahi = {
      enable = lib.mkDefault true;
      nssmdns4 = true;
      publish = {
        enable = true;
        addresses = true;
      };
    };

    # Avahi owns mDNS here; resolved's mDNS stack only triggers the
    # "Detected another mDNS stack" warning and is redundant.
    services.resolved.settings.Resolve.MulticastDNS = lib.mkDefault false;

    environment.defaultPackages = lib.mkForce (
      with pkgs;
      [
        bashInteractive
        coreutils
        iproute2
        kmod
        less
        nano
        procps
        util-linux
      ]
    );
  };
}
