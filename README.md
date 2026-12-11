# fidfh-infra

L'infrastructure FIDFH, en fichiers : chaque machine se déploie et se met à
jour par **une seule commande**, lancée sur l'hôte Proxmox. Rien ne se corrige à
la main : un réglage se change dans ce dépôt, et la commande le réapplique.

## Une commande par machine

Sur l'hôte Proxmox (`213.246.57.151`), en root :

```bash
# l'hôte lui-même (pare-feu, Tang, durcissement) — en premier
curl -fsSL -o /tmp/pve.sh https://raw.githubusercontent.com/BourezBastien/fidfh-infra/main/pve.sh && bash /tmp/pve.sh

# puis une ligne par machine (sans argument : les machines de test ; « prod » : la production)
curl -fsSL -o /tmp/keycloak.sh https://raw.githubusercontent.com/BourezBastien/fidfh-infra/main/keycloak.sh && bash /tmp/keycloak.sh test
```

| Commande | Machine de test | Ce qu'elle sert |
|---|---|---|
| `pve.sh` | l'hôte | pare-feu, Tang (déverrouillage des disques), durcissement |
| `keycloak.sh` | `test-keycloak` (10.30.0.102) | Keycloak Public : `test-id.fidfh.org` |
| `vpn.sh` | `test-vpn` (10.10.0.201 et 10.30.0.201) | NetBird, Keycloak Interne, résolution des noms internes |
| `proxy.sh` | `test-proxy` (10.30.0.101) | l'inverseur de la DMZ : TLS, en-têtes du visiteur |
| `sfu.sh` | `test-sfu` (10.30.0.105) | le serveur de flux (SFU) de la visio publique : `test-sfu.fidfh.org`, sans proxy (WebSockets et UDP 40000-40003) |
| `frappe.sh` | `test-frappe` (10.30.0.103) | `test-formations.fidfh.org` (LMS, paiements), `test-chat.fidfh.org` (Raven) ; et la visio en second banc sur la même VM (`test-visio.fidfh.org`, image Suite) |
| `drupal.sh` | `test-drupal` (10.30.0.104) | `test-extranet.fidfh.org` (Open Intranet) |
| `frappe-int.sh` | `test-frappe-int` (10.10.0.202) | `test-suite.fidfh.org` (Suite : la visio interne sous `/meet` ; le SFU interne tourne sur cette même VM), `test-messagerie.fidfh.org` (Raven interne) |
| `drupal-int.sh` | `test-drupal-int` (10.10.0.203) | `test-intranet.fidfh.org` |
| `monitoring.sh` | `test-monitoring` (10.10.0.204) | Prometheus, Grafana, Alertmanager |
| — | `test-poste` (10.30.0.199) | l'appareil de test : un ordinateur inscrit au VPN, posé dans la DMZ, d'où la batterie éprouve le réseau interne (tests I) et d'où partent les navigateurs automatisés de la visio. Test seulement, sans commande propre : `scripts/role.sh poste test`, et `tout.sh` le place en dernier |
| `tout.sh` | — | toutes les machines, dans l'ordre |

En production, les mêmes commandes avec `prod` : `bash /tmp/frappe.sh prod`.
Les noms y perdent leur préfixe `test-` (`formations.fidfh.org`).

**Ordre** : `pve.sh`, puis `keycloak.sh` et `vpn.sh` (ils créent les comptes
des applications dans leur annuaire), puis `proxy.sh`, puis les autres —
`sfu.sh` avant `frappe.sh` (le secret du SFU se partage d'une pile à l'autre) ;
en test, `poste` en dernier (il lit la clé de mise en route que la pile « vpn »
exporte pour lui).

## Ce que fait la commande

1. **La machine**, si elle manque : Debian 13 installée avec son disque
   chiffré (LUKS2, LVM par-dessus), déverrouillé au démarrage par le Tang de
   l'hôte. Elle existe déjà : elle est seulement redémarrée si besoin.
2. **Le durcissement** : pare-feu en refus par défaut, SSH par clé seulement,
   fail2ban, CrowdSec, mises à jour de sécurité automatiques, auditd.
3. **Docker** et les briques communes.
4. **La pile** (`stacks/<machine>/install.sh`) : paramètres, secrets tirés au
   hasard sur la machine, conteneurs, configuration.
5. **Les contrôles** (`stacks/<machine>/check.sh`) : chaque pile vérifie son
   service de bout en bout ; la commande ne dit « OK » que s'ils passent tous.

Relancée, la commande met à jour sans recréer la machine ni perdre les
secrets. Un journal par machine et par environnement :
`/root/fidfh/logs/<machine>-<environnement>.log`. La dernière ligne dit toujours
soit « ROLE … : OK », soit où la commande s'est arrêtée.

## Mémoire

Chaque machine prend la taille de son rôle dans la table des machines
(`fidfh_params`, `stacks/common/lib.sh`) : de 1 Go (le proxy de test) à 6 Go
(les VM Frappe et l'appareil de test). Son socle (CrowdSec, fail2ban,
cAdvisor, node_exporter) en consomme 200 à 400 Mio, et ses conteneurs
remplissent le reste de cache de pages : ce qui reste libre dans la VM n'est
pas du gâchis.

Pour lire l'occupation réelle : le tableau de bord « FIDFH — machines » de
Grafana (mémoire, processeur, disque de chaque VM), ou, sur l'hôte,
`qm status <vmid> --verbose` (`maxmem` en octets : ce que la VM a en marche).
`qm config` ne dit pas ce qui tourne : il porte aussitôt un changement demandé
à chaud, qui ne s'applique qu'au démarrage.

Pour changer la taille d'une machine : la table, puis relancer sa commande. Si
la mémoire ou les processeurs diffèrent de la table, la commande redémarre
proprement la VM en fin de passage, rejoue les contrôles, et ne dit « OK »
qu'avec une machine conforme. Les invités remplissent leur mémoire de cache de
pages : la somme des tailles de la table doit rester sous les 64 Go de l'hôte.

## Secrets

Aucun secret n'est dans ce dépôt. Chaque machine tire les siens à son premier
déploiement, dans son `.env` (droits 600, sur son disque chiffré). Les secrets
partagés (un client SSO que Keycloak déclare et qu'une application lit)
passent de machine en machine par SSH, sans passer par une sortie. Le seul
secret à fournir est le **jeton Cloudflare** (DNS et certificats), posé sur
l'hôte dans `/root/fidfh/secrets/<environnement>/cloudflare.env`, jamais
écrit dans le dépôt : il n'est apporté qu'aux deux piles qui demandent des
certificats par défi DNS-01 (le proxy de la DMZ et le VPN), à aucune autre
machine.

En test, le compte `alice` (groupe « formations ») permet d'éprouver la
connexion sans navigateur.

## Organisation

| Dossier | Rôle |
|---|---|
| `<machine>.sh` (racine) | les commandes ci-dessus : elles récupèrent ce dépôt sur l'hôte et lancent `scripts/role.sh` |
| `scripts/` | `pve.sh` (l'hôte), `role.sh` (une machine), `vm-hardening.sh`, `factory/` (installation chiffrée) |
| `stacks/common/` | bibliothèque commune : adresses, attentes, contrôles, Docker et cadvisor |
| `stacks/<pile>/` | `install.sh`, `check.sh`, fichiers Compose et configurations (`stacks/suite/SUITE-MEET.md` détaille la visio) |
| `images/` | les `Containerfile` des images construites par la CI : Frappe, Drupal, Caddy |
| `dns/` | enregistrements et réglages de la zone `fidfh.org` (Cloudflare) |
| `tests/` | ce que la CI vérifie (`tests/README.md`) |
| `docs/decisions.md` | chaque réglage vérifié, sa source, et ce que le rodage réel a montré |
| `docs/production.md` | la mise en production : l'ordre, les durées, et les cinq gestes de fin de l'administrateur |

## Vérifier avant de pousser

À chaque envoi sur `main`, la CI (`.github/workflows/ci.yml`) passe shellcheck
sur tous les scripts, contrôle les fichiers Compose (clés en double, variables
non déclarées, rendu) et rejoue les 22 contrôles du script DNS. Elle construit
aussi les images quand leur dossier change.

## État (2026-12-11)

Les commandes des machines de test passent dans l'ordre : deuxième passe
complète des neuf le 2026-12-10 (181 lignes « OK », durcissement des machines
compris), visio, appareil de test et batterie arrivés depuis. Chaque pile
contrôle son service de bout en bout à chaque passage : redirection vers
Keycloak, inscription et mot de passe fermés, trajet complet par l'inverseur,
résolution des noms internes, machines supervisées.

Chaque machine est chiffrée (LUKS2, volumes logiques par-dessus) et déverrouillée
au démarrage par le Tang de l'hôte : une VM arrêtée franchement et redémarrée
seule revient en 40 secondes, sans que personne tape la phrase de passe.

**En test, depuis le 2026-12-11 :**

- **Cloudflare est en place** : le jeton est sur l'hôte, les noms de test sont
  publiés dans la zone et proxifiés (`dns/records.test.json` ; le SFU et le
  VPN restent en direct, sans proxy : WebSockets et UDP). Le certificat du
  joker `*.fidfh.org` se demande par défi DNS-01 : il est reconnu de tous, il
  n'y a plus d'autorité locale à installer sur les navigateurs.
- **La visio et la Suite sont déployées** : la visio publique
  (`test-visio.fidfh.org`) sur la VM Frappe de la DMZ, en second banc — image
  `fidfh-suite`, Frappe de développement + Suite, sortie du même
  `images/frappe/Containerfile` —, son SFU sur sa VM ; en interne, la Suite
  (`test-suite.fidfh.org`, la visio sous `/meet`) et son SFU sur la VM Frappe
  interne. Le détail est dans `stacks/suite/SUITE-MEET.md`.
- **L'appareil de test est là** : la VM `test-poste`, un ordinateur inscrit au
  VPN posé dans la DMZ, d'où la batterie éprouve le réseau interne (tests I).
  Sa pile porte aussi les navigateurs automatisés de la visio.
- **La batterie existe** (`tests/batterie/`, 39 tests — `tests/README.md`) :
  ses premiers passages ont déjà servi ; les défauts trouvés et leurs
  correctifs sont consignés dans `docs/decisions.md`.

Vérifié depuis l'extérieur, par l'adresse publique : TLS servi pour chaque
nom, HTTP renvoyé vers HTTPS, redirection vers Keycloak sur les sites publics,
consoles d'administration de Keycloak refusées hors VPN.

Pas encore là :

- **Une passe complète de la batterie à 39/39**, deux fois de suite, sur
  machines détruites et recréées de zéro (`scripts/recree-machines-test.sh`).
  R1 et R2 se jouent depuis le poste (`tests/batterie/depuis-le-poste.sh`) ;
  les tests V2 à V5 attendent les navigateurs automatisés
  (`tests/batterie/visio.sh`, en cours d'écriture).
- **Les notifications de production** : en test, les alertes vont aux puits de
  réception de la pile de supervision (le test M4 compte ce qu'ils reçoivent) ;
  pour la production, les paramètres SMTP et le webhook Discord restent à
  remplir (`stacks/monitoring/.env.example`).

Chaque défaut rencontré sur ces machines, et sa source, est consigné dans
`docs/decisions.md`.
