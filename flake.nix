{
  description = "nixelec-kiosk — couche kiosque NixOS neutre (Kodi GBM, CEC, réglages)";

  # Seul input : nixpkgs. Cette couche ne connaît ni SoC, ni carte, ni flake
  # média. Le paquet Kodi est une option obligatoire, fournie par la carte ou
  # par le profil de flotte — voir modules/kodi-gbm.nix et docs/contrat.md.
  inputs.nixpkgs.url = "github:NixOS/nixpkgs/cd4ea8d57de16f4810bc5f14207bac45fbf19f67";

  outputs =
    { self, nixpkgs }:
    let
      # Le module s'évalue sur les deux architectures ; les vérifications ne
      # sont construites que sur x86_64, faute de builder ARM ici.
      checksSystems = [ "x86_64-linux" ];

      pkgsFor = system: nixpkgs.legacyPackages.${system};
    in
    {
      nixosModules = {
        default = self.nixosModules.kodi-gbm;

        # Kiosque complet : options nixelec.kiosk.* et service Kodi GBM.
        kodi-gbm = ./modules/kodi-gbm.nix;

        # Contrat seul : déclare nixelec.platform.* (les faits de la carte),
        # sans service. Une couche carte peut l'importer pour publier ses
        # faits même sur une image sans kiosque.
        platform = ./modules/platform.nix;
      };

      checks = nixpkgs.lib.genAttrs checksSystems (
        system:
        let
          pkgs = pkgsFor system;

          # Fixture publique du gate : un vrai `buildKodiAddon` (bool, int,
          # enum, slider, action, type inconnu) assemblé avec le paquet Kodi,
          # pour que le validateur lise les mêmes chemins qu'en production.
          fixtureAddon = pkgs.kodi-gbm.packages.buildKodiAddon {
            pname = "plugin.fixture.settings";
            namespace = "plugin.fixture.settings";
            version = "1.0.0";
            src = ./tests/fixtures;
          };

          kodiWithFixture = pkgs.kodi-gbm.withPackages (_: [ fixtureAddon ]);

          gate = ./lib/kodi_settings_gate.py;

          # Map valide, mêmes ids que la flotte plus les types de la fixture.
          fixtureMaps = pkgs.writeText "fixture-maps.json" (
            builtins.toJSON {
              settings = {
                "audiooutput.volumesteps" = 20;
                "lookandfeel.font" = "Arial";
                "videoplayer.useprimedecoder" = "true";
                "videoscreen.limitguisize" = 2;
              };
              addonSettings."plugin.fixture.settings" = {
                "fixture.bool" = true;
                "fixture.int" = 12;
                "fixture.enum" = 1;
                "fixture.slider" = 5;
                "fixture.text" = "hello";
              };
            }
          );

          # Cas négatifs, de bout en bout dans le binaire : la map doit échouer
          # en nommant hôte / addon / id / type.
          negativeMaps = {
            unknown-id = {
              settings."kodi.not.a.setting" = 1;
              addonSettings = { };
              expect = "kodi.not.a.setting";
            };
            text-on-integer = {
              settings."audiooutput.volumesteps" = "abc";
              addonSettings = { };
              expect = "entier attendu";
            };
            enum-out-of-range = {
              settings = { };
              addonSettings."plugin.fixture.settings"."fixture.enum" = 3;
              expect = "hors 0..1";
            };
            action-with-id = {
              settings = { };
              addonSettings."plugin.fixture.settings"."fixture.action" = true;
              expect = "non inscriptible";
            };
          };

          # Une configuration NixOS réelle, avec le fixture : c'est la
          # dérivation que le module pose dans system.checks qui est
          # construite, pas une copie de sa logique.
          settingsConfig = nixpkgs.lib.nixosSystem {
            inherit system;
            modules = [
              self.nixosModules.kodi-gbm
              {
                networking.hostName = "kiosk-check";
                system.stateVersion = "26.05";
                boot.loader.grub.enable = false;
                fileSystems."/".device = "/dev/null";
                fileSystems."/".fsType = "ext4";
                nixelec.kiosk = {
                  enable = true;
                  # Forme de la flotte : `package` est un lanceur sans
                  # share/kodi, le paquet assemblé est publié par kodiHome.
                  # Sans ça, un gate qui lit package/share/kodi passerait ici
                  # et échouerait sur un vrai hôte.
                  package = pkgs.writeShellScriptBin "kodi" ''
                    exec ${kodiWithFixture}/bin/kodi "$@"
                  '';
                  kodiHome = "${kodiWithFixture}/share/kodi";
                  settings = {
                    "audiooutput.volumesteps" = 20;
                    "lookandfeel.font" = "Arial";
                    "videoplayer.useprimedecoder" = "true";
                    "videoscreen.limitguisize" = 2;
                  };
                  addonSettings."plugin.fixture.settings" = {
                    "fixture.bool" = true;
                    "fixture.enum" = 1;
                  };
                };
              }
            ];
          };

          # Une configuration NixOS réelle, montée depuis l'exemple : le
          # forçage du drvPath évalue tout le système (unités CEC et réglages
          # compris) sans rien construire.
          exampleConfig = nixpkgs.lib.nixosSystem {
            inherit system;
            modules = [
              self.nixosModules.kodi-gbm
              ./examples/kiosk-gbm.nix
              {
                system.stateVersion = "26.05";
                boot.loader.grub.enable = false;
                # Le check n'a pas de disque : NixOS exige une racine déclarée
                # pour évaluer le toplevel.
                fileSystems."/" = {
                  device = "/dev/null";
                  fsType = "ext4";
                };
              }
            ];
          };

          # Configuration qui masque les douze entrées : sert à vérifier que
          # les ids écrits sont bien ceux qu'Estuary interroge.
          homeMenuConfig = nixpkgs.lib.nixosSystem {
            inherit system;
            modules = [
              self.nixosModules.kodi-gbm
              {
                networking.hostName = "kiosk-check";
                system.stateVersion = "26.05";
                boot.loader.grub.enable = false;
                fileSystems."/".device = "/dev/null";
                fileSystems."/".fsType = "ext4";
                nixelec.kiosk = {
                  enable = true;
                  package = pkgs.kodi-gbm;
                  homeMenu.hidden = [
                    "movies"
                    "tvshows"
                    "music"
                    "musicvideos"
                    "livetv"
                    "radio"
                    "games"
                    "programs"
                    "pictures"
                    "videos"
                    "favourites"
                    "weather"
                  ];
                };
              }
            ];
          };

          # Cas négatifs : une dérivation par cas, pour que `nix flake check -L`
          # nomme le cas fautif.
          settingsNegative = nixpkgs.lib.mapAttrs' (
            name: case:
            nixpkgs.lib.nameValuePair "settings-negative-${name}" (
              pkgs.runCommand "check-settings-negative-${name}" { nativeBuildInputs = [ pkgs.python3 ]; } ''
                maps=${
                  pkgs.writeText "bad-${name}.json" (
                    builtins.toJSON {
                      inherit (case) settings addonSettings;
                    }
                  )
                }
                if output=$(python3 ${gate} \
                  --host kiosk-check \
                  --kodi ${kodiWithFixture}/share/kodi \
                  --maps "$maps" 2>&1); then
                  echo "le gate a accepté une map invalide (${name}) :" >&2
                  echo "$output" >&2
                  exit 1
                fi
                case "$output" in
                  *"kiosk-check"*) ;;
                  *)
                    echo "le message ne nomme pas l'hôte : $output" >&2
                    exit 1
                    ;;
                esac
                case "$output" in
                  *"${case.expect}"*) ;;
                  *)
                    echo "message inattendu pour ${name} (attendu «${case.expect}») :" >&2
                    echo "$output" >&2
                    exit 1
                    ;;
                esac
                touch $out
              ''
            )
          ) negativeMaps;
        in
        {
          formatting = pkgs.runCommand "check-nixfmt" { nativeBuildInputs = [ pkgs.nixfmt ]; } ''
            nixfmt --check ${self}/flake.nix ${self}/modules/*.nix ${self}/examples/*.nix
            touch $out
          '';

          kiosk-eval =
            pkgs.runCommand "check-kiosk-eval"
              {
                drv = builtins.unsafeDiscardStringContext exampleConfig.config.system.build.toplevel.drvPath;
              }
              ''
                test -n "$drv"
                touch $out
              '';

          # Suite shell du routage audio/ELD : fixtures multi-cartes, repli
          # strict ELD, XML manquant/invalide/en échec d'écriture, JSON-RPC
          # échappé. Exécutée par `nix flake check`, sans matériel ni NixOS.
          audio-route =
            pkgs.runCommand "check-kodi-audio-route"
              {
                nativeBuildInputs = [
                  pkgs.bash
                  pkgs.coreutils
                  pkgs.gawk
                  pkgs.gnused
                  pkgs.xmlstarlet
                  pkgs.curl
                  pkgs.python3
                ];
                KIOSK_AUDIO_ROUTE = "${self}/modules/kodi-audio-route.sh";
              }
              ''
                set -euo pipefail
                bash ${./tests/test_kodi_audio_route.sh} 2>&1 | tee $out
              '';

          # CEC : les trois unités existent, et le module noyau chargé est
          # celui que l'exemple publie comme fait — jamais un nom en dur ici.
          cec-wiring =
            let
              cfg = exampleConfig.config;
            in
            pkgs.runCommand "check-cec-wiring"
              {
                reprobe = builtins.toJSON (builtins.hasAttr "hdmi-cec-reprobe" cfg.systemd.services);
                defaults = builtins.toJSON (builtins.hasAttr "kodi-cec-defaults" cfg.systemd.services);
                kodiUnit = builtins.toJSON (builtins.hasAttr "kodi-gbm" cfg.systemd.services);
                expected = cfg.nixelec.platform.cecDriver;
                modules = builtins.toJSON cfg.boot.kernelModules;
              }
              ''
                set -euo pipefail
                test "$reprobe" = "true"
                test "$defaults" = "true"
                test "$kodiUnit" = "true"
                case "$expected" in
                  "") echo "cecDriver vide alors que cec.enable est vrai" >&2; exit 1 ;;
                esac
                echo "$modules" | grep -q "\"$expected\""
                touch $out
              '';

          # `switch` ne doit pas redémarrer Kodi : un restart d'une unité
          # `Restart = always` peut échouer et fait sortir switch en 4.
          restart-policy =
            let
              kodi = exampleConfig.config.systemd.services.kodi-gbm;
            in
            pkgs.runCommand "check-restart-policy"
              {
                restartIfChanged = builtins.toJSON kodi.restartIfChanged;
                restart = builtins.toJSON kodi.serviceConfig.Restart;
              }
              ''
                set -euo pipefail
                test "$restartIfChanged" = "false"
                test "$restart" = '"always"'
                touch $out
              '';

          # Les ids de skin écrits par homeMenu.hidden doivent être ceux
          # qu'Estuary interroge. Kodi 21 fait un `find` exact sur la map des
          # skin settings : une casse différente est un no-op silencieux (le
          # défaut historique : `homemenunopicturesbutton` vs
          # `HomeMenuNoPicturesButton`).
          home-menu-ids =
            pkgs.runCommand "check-home-menu-ids"
              {
                script = pkgs.writeText "kodi-settings-script" homeMenuConfig.config.systemd.services.kodi-settings.script;
                skin = "${kodiWithFixture}/share/kodi/addons/skin.estuary/xml/SkinSettings.xml";
                expected = toString (builtins.length homeMenuConfig.config.nixelec.kiosk.homeMenu.hidden);
              }
              ''
                set -euo pipefail
                ids=$(grep -o 'HomeMenuNo[A-Za-z]*' "$script" | sort -u)
                count=$(printf '%s\n' "$ids" | wc -l)
                if [ "$count" -ne "$expected" ]; then
                  echo "homeMenu.hidden : $count id(s) écrit(s), $expected attendu(s) :" >&2
                  printf '%s\n' "$ids" >&2
                  exit 1
                fi
                for id in $ids; do
                  if ! grep -q "Skin.HasSetting($id)" "$skin"; then
                    echo "$id est écrit par homeMenu.hidden mais Estuary ne le lit pas (Skin.HasSetting absent)" >&2
                    exit 1
                  fi
                done
                echo "homeMenu.hidden : $count id(s) alignés sur Estuary"
                touch $out
              '';

          # Map valide de bout en bout dans le binaire.
          settings-valid = pkgs.runCommand "check-settings-valid" { nativeBuildInputs = [ pkgs.python3 ]; } ''
            python3 ${gate} \
              --host kiosk-check \
              --kodi ${kodiWithFixture}/share/kodi \
              --maps ${fixtureMaps}
            touch $out
          '';

          # La dérivation posée par le module dans system.checks, construite
          # pour de vrai : c'est elle qui fait échouer le build du toplevel.
          settings-gate =
            pkgs.runCommand "check-settings-gate"
              {
                nativeBuildInputs = [ settingsConfig.config.nixelec.kiosk.settingsCheck ];
                checks = builtins.toJSON (map (d: d.name) settingsConfig.config.system.checks);
              }
              ''
                set -euo pipefail
                case "$checks" in
                  *kodi-settings-check-kiosk-check*) ;;
                  *)
                    echo "system.checks ne porte pas kodi-settings-check-kiosk-check : $checks" >&2
                    exit 1
                    ;;
                esac
                touch $out
              '';

          # Tests unitaires du validateur (stdlib), contre le vrai cœur Kodi et
          # la fixture : mêmes fichiers que la production.
          settings-unit =
            pkgs.runCommand "check-settings-unit"
              {
                nativeBuildInputs = [ pkgs.python3 ];
                KODI_ASSEMBLED = "${kodiWithFixture}/share/kodi";
                KIOSK_GATE = ./lib/kodi_settings_gate.py;
              }
              ''
                python3 ${./tests/test_kodi_settings_gate.py}
                touch $out
              '';
        }
        // settingsNegative
      );

      formatter = nixpkgs.lib.genAttrs checksSystems (system: (pkgsFor system).nixfmt);
    };
}
