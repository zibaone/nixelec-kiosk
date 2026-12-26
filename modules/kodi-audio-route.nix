# Choix de la sortie audio d'après l'ELD du HDMI.
#
# Un téléviseur annonce au moins un format audio (`sad_count > 0`) dans l'ELD ;
# un moniteur sans haut-parleurs n'en annonce aucun (mesuré sur un HP E23 G4).
# Le kiosque pointe alors Kodi sur `ALSA:<hdmiDevice>` ou
# `ALSA:<analogDevice>`, avant chaque démarrage et à chaque hotplug DRM.
#
# Module séparé pour deux raisons : le script et ses unités tiennent ensemble,
# et `services.udev.extraRules` est une option `lines` — deux définitions dans
# le même module seraient un conflit d'attribut, alors que deux modules
# fusionnent.
{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.nixelec.kiosk;

  audioRoute = pkgs.writeShellApplication {
    name = "kodi-audio-route";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.gnugrep
      pkgs.gnused
      pkgs.gawk
      pkgs.xmlstarlet
      pkgs.curl
    ];
    text = builtins.readFile ./kodi-audio-route.sh;
  };

  environment = {
    KIOSK_SETTINGS = "${cfg.home}/.kodi/userdata/guisettings.xml";
    KIOSK_HDMI_DEVICE = cfg.audio.hdmiDevice;
    KIOSK_ANALOG_DEVICE = cfg.audio.analogDevice;
    KIOSK_WEB_USER = cfg.webServer.username;
    KIOSK_WEB_PORT = toString cfg.webServer.port;
    KIOSK_ELD_CARD = if cfg.audio.eldCard == null then "" else toString cfg.audio.eldCard;
  };
in
{
  config = lib.mkIf (cfg.enable && cfg.audio.autoSelect) {
    # Posée avant Kodi ; `kodi-settings` ne fige plus le périphérique quand
    # autoSelect est actif, donc cette unité a le dernier mot.
    systemd.services.kodi-audio-route = {
      description = "Pick Kodi's audio output from the HDMI sink ELD";
      after = [
        "kodi-settings.service"
        "sound.target"
      ];
      before = [ "kodi-gbm.service" ];
      requiredBy = [ "kodi-gbm.service" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        User = cfg.user;
        Group = "users";
      };
      inherit environment;
      script = "${audioRoute}/bin/kodi-audio-route boot";
    };

    # Un hotplug émet plusieurs `change` DRM d'affilée : le script est
    # idempotent, la limite systemd ne sert qu'à couper une boucle.
    systemd.services.kodi-audio-route-hotplug = {
      description = "Re-route Kodi's audio after an HDMI hotplug";
      unitConfig = {
        StartLimitIntervalSec = 60;
        StartLimitBurst = 10;
      };
      serviceConfig = {
        Type = "oneshot";
        User = cfg.user;
        Group = "users";
        TimeoutStartSec = 30;
      };
      inherit environment;
      script = "${audioRoute}/bin/kodi-audio-route live";
    };

    services.udev.extraRules = ''
      ACTION=="change", SUBSYSTEM=="drm", ENV{HOTPLUG}=="1", TAG+="systemd", ENV{SYSTEMD_WANTS}+="kodi-audio-route-hotplug.service"
    '';
  };
}
