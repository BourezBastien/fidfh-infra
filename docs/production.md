# La mise en production

Ce guide s'adresse à l'administrateur de FIDFH, pas à un DevOps : tout le
déploiement se fait d'un seul geste par l'infrastructure (scripts et machines),
et il ne reste que quatre gestes humains, listés plus bas.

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
vos comptes et vos récepteurs d'alertes. Les gestes ci-dessous y pourvoient,
dans cet ordre.

Avant toute chose, clonez ce dépôt sur votre poste (ou mettez-le à jour) :
les gestes se lancent depuis son dossier, dans Git Bash.

Ils rejoignent l'hôte par SSH avec votre clé : `~/.ssh/fidfh_ed25519` par
défaut, ou celle que vous nommez dans `FIDFH_CLE_SSH` — dans les deux cas une
clé autorisée pour `bastien` sur l'hôte, et depuis votre adresse fixe ou par
le VPN : le pare-feu de l'hôte n'ouvre SSH qu'à ces deux sources.

## Les identifiants

Chaque machine et chaque pile a tiré ses secrets au hasard. Ils ont été remis
une seule fois, à la mise en service (12 décembre 2026), et rangés par
l'administrateur dans son gestionnaire de mots de passe ; l'infrastructure
n'en garde plus de feuille, ni sur le poste ni sur l'hôte. Un identifiant
égaré se lit sur sa machine, clé par clé, par SSH (le `.env` de sa pile, en
root) — jamais un `.env` en entier.

Les comptes d'amorçage `bastien` des deux Keycloak existent pour casser le
cercle : sans eux, personne ne peut se connecter. Celui de Keycloak Public
change son mot de passe à sa première connexion ; celui de Keycloak Interne
garde le sien : la commande de la machine « vpn » s'en est servie pour amorcer
NetBird, et il reste administrateur du domaine NetBird. Votre **vrai** compte
(avec votre adresse) et ceux de vos clients se créent ensuite dans la console
de Keycloak Public — par le VPN ou depuis votre adresse fixe —, jamais par
l'infrastructure. Sur Keycloak Interne, l'inscription libre est fermée pour de
bon : un compte y naît de l'administrateur.

## Le premier geste : la double authentification de l'interface Proxmox

Dans un navigateur : `https://213.246.57.151:8006` (depuis votre adresse fixe,
ou par le VPN), utilisateur `bastien@pam`, mot de passe dans votre gestionnaire
de mots de passe (remis à la mise en service ; l'hôte n'en garde plus de
copie). Listes des utilisateurs → **TFA** → ajouter **TOTP** (scanner le QR
avec l'application d'authentification) et les clés de récupération.

## Le deuxième geste : NetBird, le VPN de l'administration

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
l'hôte Proxmox (SSH et console), et vous accédez aux consoles des deux
Keycloak (réservées au VPN et à votre adresse fixe). L'inscription par clé se
fait de n'importe où : `vpn.fidfh.org` ne laisse ouvertes au public que les
routes qui inscrivent un appareil et tiennent son tunnel. Tout le reste — le
tableau de bord, son API, les consoles — ne répond qu'à votre adresse fixe et
aux appareils du VPN ; d'ailleurs, `https://vpn.fidfh.org/` répond 404.

Le compte `bastien` reste l'administrateur du domaine NetBird (tableau de bord
`https://vpn.fidfh.org`, mot de passe dans votre gestionnaire de mots de
passe). Votre vrai compte se crée ensuite dans la console de Keycloak
Public — par le VPN ou depuis votre adresse fixe —, jamais par
l'infrastructure. Pour remplacer la clé d'inscription avant son terme : c'est
à demander à l'infrastructure (une clé ne se lit qu'à sa création). Dès que
vos appareils sont inscrits : demandez aussi son retrait — une clé d'inscription
qui ne sert plus n'a pas à rester valable.

## Le troisième geste : les alertes (e-mail et Discord)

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

## Le quatrième geste : rotation du jeton Cloudflare (en toute fin)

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
