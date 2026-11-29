# Réglages Kodi déclaratifs — contrat de la couche kiosque

Statut : décidé le 2026-11-28. Portée : `nixelec.kiosk.settings`,
`nixelec.kiosk.addonSettings`, `nixelec.kiosk.addonSettingsFile`.
La politique de flotte (quelles clés, quelles valeurs) vit dans le profil de
flotte, pas ici : ce document décrit le mécanisme et ses garanties.

## 1. Principe : enforce uniquement

Trois maps, une seule sémantique. La couche kiosque est la source de vérité
pour les clés qu'elle déclare ; une valeur posée dans l'interface Kodi est
écrasée au démarrage suivant.

| Option | Fichier écrit | Moment |
|---|---|---|
| `settings` | `guisettings.xml` | avant chaque démarrage de Kodi |
| `addonSettings` | `addon_data/<addon>/settings.xml` | avant chaque démarrage |
| `addonSettingsFile` | idem, depuis un fichier `id=valeur` | après `addonSettings`, écrase les doublons |

Kodi réécrit ses fichiers à l'arrêt : sans cette réapplication, une valeur
posée une fois à la main ne survit pas au redémarrage suivant. L'unité
`kodi-settings` est un oneshot `requiredBy kodi-gbm`.

Il n'y a **pas** de map « défauts », pas de marqueur de dernière valeur, pas
de fusion à trois voies. Un réglage qui doit rester modifiable par
l'utilisateur n'entre pas dans ces maps : il vit dans le `<default>` de
l'addon (patch de paquet) ou dans l'interface. Kodi applique déjà la bonne
précédence : une valeur explicite dans `userdata` gagne sur le défaut du
paquet.

Conséquence à assumer : une clé déclarée est réécrite à **chaque** démarrage,
pas seulement au déploiement. C'est adapté aux valeurs opérationnelles
(identifiants, filtre de capacité, chemin de téléchargement, décodage
matériel) ; ce n'est pas un mécanisme de préférence utilisateur.

## 2. Le gate : `system.checks`

La source de vérité d'un réglage est le XML du paquet installé, pas une map
maintenue dans le dépôt :

- addons : `share/kodi/addons/<id>/resources/settings.xml` ;
- core : `share/kodi/system/settings/settings.xml` **et** le fichier de
  plateforme `linux.xml`. `videoplayer.useprimedecoder` et
  `videoscreen.limitguisize` vivent dans `linux.xml` : lire `settings.xml`
  seul les déclare absents à tort.

Le module pose une dérivation dans `system.checks`. Elle dépend du paquet
Kodi assemblé (`package` + `addons`) et des maps, s'exécute au build du
toplevel, par hôte, et fait échouer le build avant tout déploiement. Le
message nomme l'hôte, l'addon, l'id et le type attendu.

Validation :

- l'addon est installé et l'id est déclaré ;
- le type est inscriptible (`action`, `lsep`, `separator` exclus) ;
- la valeur est parseable : booléen (`true`/`false`/`1`/`0`), entier (texte
  numérique), `enum` (entier dans `0..n-1` si `lvalues`), `slider
  option="int"` (dans `range`), texte/file/folder (toute chaîne) ;
- on ne compare **pas** le type Nix au type Kodi : Kodi stocke du texte. Un
  `boolean` accepte `"true"` ; un `enum` stocke un entier même quand
  `lvalues` sont des libellés (`appearance.icon_style`).

Pas de map d'exceptions en v1. Un addon qui accepte un réglage non déclaré
se patche dans son `resources/settings.xml` ; le gate le validera ensuite.

Le gate est build-time : `just gate` (éval seule) ne le voit pas. La boucle
de développement utilise la recette du profil de flotte
(`just check-settings <hôte>`), qui construit la seule dérivation de
vérification, pas le toplevel.

## 3. Canal fichier

`addonSettingsFile` lit un fichier `id=valeur` :

- une ligne par réglage, coupure au **premier** `=`, lignes vides et `#`
  ignorées ;
- un fichier absent ou illisible n'est pas fatal : les réglages de ce
  fichier ne sont pas écrits, l'unité le signale, Kodi démarre ;
- un id inconnu ou une ligne sans `=` est **ignoré avec un avertissement**,
  jamais écrit comme un id bidon ;
- `addonSettingsStrict = true` transforme ces avertissements en échec de
  l'unité. Comme `kodi-settings` est `requiredBy kodi-gbm`, cela empêche
  Kodi de démarrer : à réserver à la validation, pas à la production.

Le fichier est le canal des secrets : il est appliqué **après**
`addonSettings` et écrase les doublons.

## 4. Journal et permissions

- Quand une valeur enforce diffère de la valeur courante, l'unité écrit une
  ligne INFO `kodi-settings: forcé <addon>.<id>` (ou `<id>` pour
  `guisettings`). **Jamais la valeur** : le canal fichier porte des secrets.
- Les fichiers de réglages sont en `0600 <user>:users`. Le répertoire
  `addon_data/<addon>` reste `0755`, protégé par le parent `.kodi` en
  `0700` ; `0600` est la défense en profondeur.

## 5. Types

Table de correspondance (le validateur l'implémente, elle n'est pas une map
de données) :

| Type Kodi | Valeur acceptée |
|---|---|
| `bool`, `boolean`, `toggle`, `enable` | booléen Nix, ou texte `true`/`false`/`1`/`0` |
| `integer`, `slider` (`option="int"`), `spinner`, `range` | entier Nix, ou texte numérique ; `slider` dans `range` |
| `number` (flottant) | chaîne numérique (pas de type Nix dédié en v1) |
| `enum` | entier dans `0..n-1` (`lvalues` compte les entrées) |
| `string`, `text`, `file`, `folder`, `path`, `edit`, `list`, `labelenum`, `addon` | chaîne |
| `action`, `button`, `lsep`, `separator`, et tout type sans valeur persistante | non inscriptible |

Le fichier de plateforme peut redéclarer un id avec le même type ; en cas de
conflit de type entre `settings.xml` et `linux.xml`, le validateur échoue en
nommant l'id plutôt que de choisir silencieusement.

## 6. Tests

- Tests unitaires du validateur : fixtures **synthétiques** dans ce dépôt
  public (un `buildKodiAddon` avec bool/int/enum/slider/action) et
  `settings.xml` + `linux.xml` du paquet Kodi (publics). Les XML réels des
  addons privés ne sont **pas** copiés ici : ils se testent dans le dépôt qui
  les porte, via son devshell.
  Cas positifs : booléen, entier, enum à deux valeurs, slider à borne,
  texte. Cas négatifs : id inconnu, `"abc"` sur un entier, `"3"` sur un enum
  à deux valeurs, `action` avec un id.
- Dans `flake.nix`, un check x86 avec un fixture `buildKodiAddon` (les types
  ci-dessus) et `pkgs.kodi-gbm` pour le core : la dérivation doit passer sur
  une map valide et échouer sur les cas négatifs.
- Pas de carte : le gate est une vérification de build. La validation sur
  matériel reste celle du déploiement.

## 7. Hors portée

- Les défauts utilisateur (`addonSettingsDefaults`), le marqueur de dernière
  valeur et la politique `adopt` : rejetés le 2026-11-28. Une préférence
  utilisateur reste dans le `<default>` de l'addon ou dans l'interface.
- Les défauts par hôte : si le besoin apparaît, c'est un patch de paquet par
  hôte, pas une troisième map.
- Le déploiement de flotte et l'OTA iroh : autre chantier.

## 8. Notes de mise en œuvre (2026-11-29)

Précisions que l'implémentation a dû fixer ; elles ne changent aucune décision
ci-dessus.

- **Dérivation et nom.** Le module expose `nixelec.kiosk.settingsCheck`
  (`kodi-settings-check-<hôte>`) et la pose dans `system.checks`. Elle dépend
  du `share/kodi` assemblé et des maps sérialisées en JSON. Le validateur est
  `lib/kodi_settings_gate.py`, stdlib seulement.
- **Racine lue = celle que Kodi lit.** `package` peut n'être qu'un lanceur
  sans `share/kodi` (cas de la flotte HavenOS : `package` est un wrapper et
  les addons vivent dans le `share/kodi` publié en `kodiHome`). Le gate et le
  contrôle runtime utilisent donc `kodiHome` quand il est défini, sinon
  `<package assemblé>/share/kodi` ; les deux lisent la même racine.
- **Enums du cœur.** Kodi 21 ne déclare aucun `type="enum"` dans
  `system/settings/*.xml` : ses énumérations sont `type="integer"` avec un
  `<constraints><options>` à `<option>` enfants. Le validateur y applique le
  même contrôle 0..n-1 que pour un `enum` d'addon, plus `<minimum>` /
  `<maximum>` quand ils sont numériques. Un `options` qui est un *nom* de
  liste (`shutdownstates`) n'est pas résolu : rien n'est validé pour cet id.
- **Type inconnu = échec.** Un `type` absent de la table §5 n'est pas deviné :
  le gate échoue en le nommant. Un nouvel usage se règle en étendant la table
  (une ligne), pas en acceptant au hasard.
- **Conflit de type.** Il n'est signalé que pour un id présent dans une map :
  linux.xml redéclare des ids de `settings.xml` sans répéter leur type
  (`videoscreen.fakefullscreen`), ce n'est pas un conflit.
- **Contrôle runtime des ids.** Le canal fichier est vérifié contre
  `<kodiHome>/addons/<addon>/resources/settings.xml`. Si ce fichier est
  absent (paquet wrapper sans `share/kodi`), les ids ne sont pas vérifiés et
  l'unité le dit ; le warn+skip de la ligne malformée reste, lui, toujours
  actif.
- **Permissions.** Le 0600 couvre aussi `addon_data/skin.estuary/settings.xml`
  et le fichier écrit par la sonde `avoid_video_codecs` : même contenu
  potentiellement sensible, même règle. Il ne suffit pas de chmod au
  démarrage : Kodi réécrit `guisettings.xml` **par renommage**, donc le mode
  du nouveau fichier vient de l'umask du service. `kodi-gbm` porte
  `UMask=0077` ; sans lui le 0600 était perdu à la première sauvegarde
  (mesuré : 600 → 644 en cinq secondes sur une carte).
- **Hors gate : les ids de skin.** `homeMenu.hidden` n'écrit pas un réglage
  d'addon déclaré (Estuary n'a pas de `resources/settings.xml`) : le gate ne
  peut pas le couvrir. Un check séparé (`home-menu-ids`) compare les ids
  écrits aux `Skin.HasSetting(…)` du skin installé — la casse compte, Kodi
  fait un `find` exact.
- **Tests.** `tests/test_kodi_settings_gate.py` (unittest) tourne contre le
  vrai cœur Kodi et une fixture `buildKodiAddon` ; le flake ajoute une map
  valide de bout en bout, quatre cas négatifs (id inconnu, texte sur entier,
  enum hors plage, action avec id) et la construction de la dérivation du
  module, pour vérifier le câblage dans `system.checks`.
