# La mise en production

Ce guide s'adresse à l'administrateur de FIDFH, pas à un DevOps : tout le
déploiement se fait d'un seul geste par l'infrastructure (scripts et machines),
et il ne reste que cinq gestes humains, listés plus bas.

## Ce qui se passe (sans vous)

La production est déployée en **un seul lancement** sur l'hôte Proxmox :
les neuf machines de test sont détruites, les neuf machines de production sont
créées en parallèle (Debian 13, disque chiffré, ~10 min chacune), chaque pile
est installée et contrôlée de bout en bout, les noms publics
(`id`, `extranet`, `formations`, `chat`, `visio`, `sfu`, `vpn` en
`fidfh.org`) sont publiés dans la zone Cloudflare, puis le trafic du public
bascule des machines de test vers la production. Comptez **une à deux
heures** ; un journal par machine reste sur l'hôte
(`/root/fidfh/logs/<machine>-prod.log`), et la dernière ligne de chacun dit
« ROLE … : OK ».

À la fin, l'infrastructure annonce que la production est servie. Rien n'est
encore utilisable : personne ne peut se connecter — c'est normal, il manque
vos comptes et vos récepteurs d'alertes. Les cinq gestes ci-dessous y pourvoient,
dans cet ordre.

Avant toute chose, clonez ce dépôt sur votre poste (ou mettez-le à jour) :
les gestes se lancent depuis son dossier, dans Git Bash.

Ils rejoignent l'hôte par SSH avec votre clé : `~/.ssh/fidfh_ed25519` par
défaut, ou celle que vous nommez dans `FIDFH_CLE_SSH` — dans les deux cas une
clé autorisée pour `bastien` sur l'hôte.

## Le premier geste : la feuille des identifiants

Chaque machine et chaque pile a tiré ses secrets au hasard. Cette commande les
affiche une fois, pour que vous les rangiez dans votre gestionnaire de mots de
passe :

```bash
bash scripts/prod-depuis-le-poste.sh identifiants
```

Elle refuse tant que la production n'est pas déployée. L'écran porte des
valeurs sensibles : ne pas l'enregistrer, ne pas le coller dans une
conversation. On y trouve, par machine, la phrase de passe LUKS de secours et
le mot de passe console de `bastien` ; par pile, ses comptes
d'administration : les deux Keycloak (administrateur du realm `master`, et le
compte d'amorçage `bastien` du realm), le « Administrator » de chaque site
Frappe, l'utilisateur 1 de chaque Drupal, l'administrateur de Grafana.

Les comptes d'amorçage `bastien` des deux Keycloak existent pour casser le
cercle : sans eux, personne ne peut se connecter. Celui de Keycloak Public
change son mot de passe à sa première connexion (à la console, par le VPN) ;
celui de Keycloak Interne garde celui de la feuille : la commande de la
machine « vpn » s'en est servie pour amorcer NetBird, et il reste
l'administrateur du domaine NetBird. Votre **vrai** compte (avec votre
adresse) et ceux de vos clients se créent ensuite dans la console de
Keycloak Public — par le VPN —, jamais par l'infrastructure.

## Le deuxième geste : la double authentification de l'interface Proxmox

Dans un navigateur : `https://213.246.57.151:8006`, utilisateur
`bastien@pam`, mot de passe lu sur l'hôte dans `/root/fidfh/secrets.txt`
(à lire en SSH, à garder dans votre gestionnaire ; le fichier ne sert plus
une fois la double authentification en place — dites-le à l'infrastructure,
qui l'efface). Listes des utilisateurs → **TFA** → ajouter **TOTP** (scanner le QR
avec l'application d'authentification) et les clés de récupération.

## Le troisième geste : NetBird, le VPN de l'administration

L'infrastructure a fait la première connexion au tableau de bord NetBird : au
déploiement de la machine « vpn », elle s'y connecte avec le compte d'amorçage
`bastien`, sans navigateur — ce qui crée le domaine NetBird, en fait son
administrateur, et pose les clés de mise en route, les réseaux, les politiques
et la résolution des noms internes. Il ne reste qu'à inscrire vos appareils.
La commande affiche la clé d'inscription « fidfh » (valable 30 jours) et la
marche :

   ```bash
   bash scripts/prod-depuis-le-poste.sh netbird
   ```

Installer le client NetBird (`netbird.io/downloads`) sur votre PC et votre
téléphone, « Login with setup key », coller la clé. Vos appareils atteignent
alors les noms internes (`suite`, `messagerie`, `intranet`, `monitoring`) et
l'hôte Proxmox (SSH et console), et vous accédez aux consoles des deux Keycloak
(réservées au VPN).

Le compte `bastien` reste l'administrateur du domaine NetBird (tableau de bord
`https://vpn.fidfh.org`, mot de passe de la feuille des identifiants). Votre
vrai compte se crée ensuite dans la console de Keycloak Public — par le VPN —,
jamais par l'infrastructure. Pour remplacer la clé d'inscription avant son
terme : c'est à demander à l'infrastructure (une clé ne se lit qu'à sa
création).

## Le quatrième geste : les alertes (e-mail et Discord)

```bash
bash scripts/prod-depuis-le-poste.sh alertes
```

Elle demande en saisie masquée le serveur SMTP de o2switch (`nom-serveur.o2switch.net`,
port 465 par défaut), l'adresse et le mot de passe du compte d'envoi,
l'expéditeur et le destinataire des alertes, puis l'adresse du webhook Discord
(Paramètres du serveur → Intégrations → Webhooks). Elle pose tout sur l'hôte,
relance la pile de supervision, et envoie une **alerte d'essai** : cherchez
l'e-mail dans votre boîte et la notification dans le salon Discord, dans la
minute. Rien reçu : dites-le à l'infrastructure, qui relira les journaux.

## Le cinquième geste : rotation du jeton Cloudflare (en toute fin)

Le jeton Cloudflare en place a servi pendant toute la construction. Quand la
production tourne et que rien n'est à reprendre :

```bash
bash scripts/prod-depuis-le-poste.sh cloudflare
```

Créez d'abord un nouveau jeton dans le tableau de bord Cloudflare (« My
profile → API tokens », portée « Zone : DNS : Edit » sur `fidfh.org`), collez-le
en saisie masquée : l'ancien est gardé à part sur l'hôte, le nouveau est posé,
la zone est relue, et les deux piles qui en font des certificats (l'inverseur
de la DMZ et le VPN) sont relancées. Puis **révoquez l'ancien jeton** dans le
tableau de bord Cloudflare : c'est lui qui clôt le chantier.

## Et après ?

Les comptes de vos clients ne se préparent pas à l'avance : chaque personne se
crée son compte au premier passage, par Keycloak, sur le site où vous l'avez
attendue (elle appartient alors au groupe qui ouvre ce site — les groupes se
gèrent dans la console de Keycloak Public). Les sauvegardes tournent seules
(02h30, sept jours gardés). Un changement de réglage passe par le dépôt et une
relance de la commande de la machine concernée : rien ne se corrige à la main.
