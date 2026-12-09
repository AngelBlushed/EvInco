# EvInco

**Un second compte Windows, cloisonné, pour y faire tourner ce en quoi vous n'avez pas confiance.**

Un seul fichier. Deux clics. Aucune dépendance.

EvInco crée un compte Windows **standard** — sans droits d'administrateur — et
ferme son accès aux dossiers que vous choisissez. Ce compte ne peut alors lire
ni vos fichiers, ni vos mots de passe enregistrés, ni vos sessions Steam ou
Discord. Si un programme lancé depuis ce compte se révèle malveillant, il ne
trouve rien à voler.

---

## Utilisation

1. Double-cliquez sur **`EvIncoInstaller.bat`**
2. Cliquez sur **Installer**

---

## Ce que l'outil met en place

| | |
|---|---|
| **Compte** | Utilisateur standard, hors du groupe Administrateurs |
| **Dossiers** | Un **refus explicite** par dossier coché. Le compte reçoit « Accès refusé », sans bouton « Continuer » exploitable |
| **Steam** | L'installation existante est partagée avec le compte cloisonné : même bibliothèque des deux côtés, aucune copie des jeux. Les identifiants restent protégés (voir plus bas) |
| **Discord** | Posé à la première ouverture de la session, dans le bon profil |
| **Zen Browser** | Téléchargé depuis le dépôt officiel, ou réutilisé s'il est déjà présent |
| **Dossier de partage** | `C:\Partage`, la seule passerelle entre les deux comptes : un dossier où vous déposez (lecture seule pour lui), un autre où il dépose |
| **Bureau public** | Ses raccourcis passent sur votre bureau, donc disparaissent du bac à sable sans que vous perdiez quoi que ce soit |

Les trois applications viennent de leurs **sources officielles** : Valve,
discord.com, et le dépôt GitHub de Zen.

---

## Le verrou du mot de passe

**L'installation est bloquée si votre compte n'a pas de mot de passe**, et ce
contrôle a lieu *avant* toute demande d'élévation.

La raison tient en une phrase : depuis un compte standard, une demande
d'élévation réclame les identifiants d'un administrateur. Si le vôtre n'a pas
de mot de passe, il suffit de le sélectionner et d'appuyer sur Entrée — et tout
le cloisonnement tombe en un clic.

Pour le définir : `Ctrl+Alt+Suppr` → *Modifier un mot de passe* → ancien vide,
nouveau deux fois. Puis *Revérifier*.

> **N'utilisez pas la ligne de commande pour ça.** Une réinitialisation par un
> administrateur peut rendre illisibles vos mots de passe enregistrés dans le
> navigateur et vos clés Wi-Fi : ils sont chiffrés avec une clé dérivée de
> l'ancien mot de passe. Le changement via `Ctrl+Alt+Suppr` les re-chiffre
> proprement.

---

## Dossiers non proposés

`Windows`, `Program Files`, `Program Files (x86)`, `ProgramData`, `Users` et les
dossiers système ne sont jamais proposés : un programme doit être lisible pour
s'exécuter, les fermer rendrait le compte inutilisable.

En revanche, EvInco détecte les sous-dossiers de `Program Files` **ouverts en
écriture à un groupe large** — `Utilisateurs`, `Utilisateurs authentifiés` ou
`Tout le monde` — et les propose cochés, avec la mention « recommandé ». La
détection se fait par SID, donc indépendamment de la langue de Windows. Ce sont les plus dangereux : un programme du bac à sable peut y
remplacer un exécutable que vous lancerez ensuite avec vos droits
d'administrateur, et contourner tout le cloisonnement sans jamais croiser un UAC.

---

## Steam, la seule exception

Steam reste à son emplacement standard et le compte cloisonné y reçoit une
**autorisation explicite**, sur le dossier et sur chaque bibliothèque déclarée
dans `libraryfolders.vdf`. Les deux comptes voient donc la même installation,
sans dupliquer un seul jeu — et cette autorisation l'emporte sur le refus posé
sur un disque entier, ce qui laisse passer une bibliothèque sur `D:` sans
rouvrir le reste du disque.

Mais le dossier Steam contient aussi `config\loginusers.vdf` et
`config\config.vdf` : les jetons de session, qui suffisent à entrer sur un
compte **sans mot de passe ni double authentification**. EvInco repose donc un
**refus explicite** sur `config\` et `userdata\`.

Un refus explicite l'emporte sur une autorisation. Résultat : les jeux sont
partagés, les identifiants ne le sont pas.

Une bibliothèque ajoutée après l'installation devra être autorisée de la même
façon — EvInco le signale dans son journal.

## Le dossier de partage

EvInco crée `C:\Partage` avec deux sous-dossiers, et **deux sens séparés** :

- `Vers-<compte>` — vous y déposez, le compte cloisonné peut seulement **lire**
- `Depuis-<compte>` — il y dépose, vous y lisez

La séparation n'est pas cosmétique. Si le compte cloisonné pouvait écrire là où
*vous* déposez, il y laisserait un exécutable piégé que vous lanceriez ensuite
avec vos droits d'administrateur — et tout le cloisonnement tomberait. D'où la
seule règle à retenir, rappelée dans le `A-LIRE.txt` du dossier : **ne lancez
jamais un exécutable depuis `Depuis-<compte>`** avec votre session.

L'héritage de `C:\` est coupé sur ces dossiers : ils ne dépendent que des
permissions qu'EvInco y pose.

À la désinstallation, un dossier vide est supprimé ; un dossier qui contient
encore vos fichiers est conservé, et seul l'accès du compte cloisonné est retiré.

## Tout annuler

Le bouton **Tout désinstaller** retire les refus posés, remet les raccourcis du
bureau public à leur place et supprime les tâches planifiées. Il demande ensuite
si le compte doit être supprimé ou conservé.

L'outil ne défait **que ce qu'il a lui-même fait** : la liste exacte est tenue
dans `C:\ProgramData\EvInco\installation.json`.

---

## Limites connues

- Le profil d'un compte supprimé peut rester sur le disque ; Windows ne le
  nettoie pas systématiquement.
- Un installeur qui se met à jour peut recréer son raccourci sur le bureau
  public ; il réapparaîtra alors dans le bac à sable.
- La séparation protège vos **fichiers**. Elle ne protège pas des services
  réseau qui écoutent sur la machine : les permissions de fichiers ne
  s'appliquent pas aux ports.
- Fermer une très grosse arborescence (une bibliothèque Steam, par exemple)
  prend plusieurs minutes : Windows recopie le refus sur chaque fichier. Le nom
  du dossier en cours est affiché pendant l'opération.
- Le compte créé n'a pas de mot de passe, volontairement : il ne contient rien
  à protéger, et Windows interdit déjà aux comptes sans mot de passe toute
  connexion venant du réseau.

---

## Pourquoi un seul `.bat`

Le fichier est un **polyglotte** : `cmd` lit l'en-tête, PowerShell lit le reste.
Le bloc `<# : … #>` est une redirection ignorée côté batch et un commentaire
côté PowerShell.

Le `.bat` est sans BOM pour que `cmd` l'avale, et se recopie en UTF-8 **avec**
BOM dans `%TEMP%` pour que PowerShell 5.1 lise correctement les accents.

Pourquoi pas un `.ps1` ? Parce que la politique d'exécution de Windows vaut
`Restricted` par défaut : un `.ps1` double-cliqué ne démarre pas, avec un
message qui n'explique rien.

---

## Prérequis

Windows 10 ou 11, PowerShell 5.1 (présent d'origine), un compte administrateur
avec un mot de passe. Rien d'autre à installer.

---

## Licence

MIT — voir [LICENSE](LICENSE).
