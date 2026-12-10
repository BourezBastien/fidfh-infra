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
| `sfu.sh` | `test-sfu` (10.30.0.105) | le serveur de flux de la visio (en attente de la visio) |
| `frappe.sh` | `test-frappe` (10.30.0.103) | `test-formations.fidfh.org` (LMS, paiements), `test-chat.fidfh.org` (Raven) |
| `drupal.sh` | `test-drupal` (10.30.0.104) | `test-extranet.fidfh.org` (Open Intranet) |
| `frappe-int.sh` | `test-frappe-int` (10.10.0.202) | `test-suite.fidfh.org` : Raven interne |
| `drupal-int.sh` | `test-drupal-int` (10.10.0.203) | `test-intranet.fidfh.org` |
| `monitoring.sh` | `test-monitoring` (10.10.0.204) | Prometheus, Grafana, Alertmanager |
| `tout.sh` | — | toutes les machines, dans l'ordre |

En production, les mêmes commandes avec `prod` : `bash /tmp/frappe.sh prod`.
Les noms y perdent leur préfixe `test-` (`formations.fidfh.org`).

**Ordre** : `pve.sh`, puis `keycloak.sh` et `vpn.sh` (ils créent les comptes
des applications dans leur annuaire), puis `proxy.sh`, puis les autres.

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

## Secrets

Aucun secret n'est dans ce dépôt. Chaque machine tire les siens à son premier
déploiement, dans son `.env` (droits 600, sur son disque chiffré). Les secrets
partagés (un client SSO que Keycloak déclare et qu'une application lit)
passent de machine en machine par SSH, sans passer par une sortie. Le seul
secret à fournir est le **jeton Cloudflare** (DNS et certificats), apporté à
l'hôte dans `/root/fidfh/secrets/<environnement>/`, jamais écrit dans le
dépôt.

En test, le compte `alice` (groupe « formations ») permet d'éprouver la
connexion sans navigateur.

## Organisation

| Dossier | Rôle |
|---|---|
| `<machine>.sh` (racine) | les commandes ci-dessus : elles récupèrent ce dépôt sur l'hôte et lancent `scripts/role.sh` |
| `scripts/` | `pve.sh` (l'hôte), `role.sh` (une machine), `vm-hardening.sh`, `factory/` (installation chiffrée) |
| `stacks/common/` | bibliothèque commune : adresses, attentes, contrôles, Docker et cadvisor |
| `stacks/<pile>/` | `install.sh`, `check.sh`, fichiers Compose et configurations |
| `images/` | les `Containerfile` des images construites par la CI : Frappe, Drupal, Caddy |
| `dns/` | enregistrements et réglages de la zone `fidfh.org` (Cloudflare) |
| `tests/` | ce que la CI vérifie (`tests/README.md`) |
| `docs/decisions.md` | chaque réglage vérifié, sa source, et ce que le rodage réel a montré |

## Vérifier avant de pousser

À chaque envoi sur `main`, la CI (`.github/workflows/ci.yml`) passe shellcheck
sur tous les scripts, contrôle les fichiers Compose (clés en double, variables
non déclarées, rendu) et rejoue les 22 contrôles du script DNS. Elle construit
aussi les images quand leur dossier change.

## État (2026-12-10, soir)

Les neuf commandes passent sur les machines de test — deuxième passe
complète, dans l'ordre, sur le même dépôt : `proxy`, `keycloak`, `sfu`,
`drupal` (extranet), `frappe` (formations, chat), `vpn`, `frappe-int` (Raven
interne), `drupal-int` (intranet), `monitoring` — 4 minutes pour les neuf. Chaque pile
contrôle son service de bout en bout (181 lignes « OK » dans cette passe,
durcissement des machines compris) : redirection vers Keycloak, inscription et
mot de passe fermés, trajet complet par l'inverseur, résolution des noms
internes, neuf VM supervisées.

Chaque machine est chiffrée (LUKS2, volumes logiques par-dessus) et déverrouillée
au démarrage par le Tang de l'hôte : une VM arrêtée franchement et redémarrée
seule revient en 40 secondes, sans que personne tape la phrase de passe.

Vérifié depuis l'extérieur, par l'adresse publique : TLS servi pour chaque
nom, HTTP renvoyé vers HTTPS, redirection vers Keycloak sur l'extranet, les
formations et le chat, console d'administration de Keycloak refusée hors VPN.

Chaque défaut rencontré sur ces machines, et sa source, est consigné dans
`docs/decisions.md`.

Pas encore là :

- **La visio et la Suite interne** (Drive, Writer, Sheets, Slides, Meet) :
  Frappe Suite v0.1.0 ne s'installe pas encore par bench (il lui faut pnpm,
  que bench n'utilise pas). Le serveur de flux est prêt ; il attend la visio
  (`docs/decisions.md`).
- **Cloudflare** : sans le jeton, les noms de test ne sont pas publiés et les
  certificats viennent d'une autorité locale (à installer sur les navigateurs
  de test : `/root/fidfh/secrets/test/ca-bundle.crt` sur l'hôte).
- **Le VPN depuis un appareil** : la clé de mise en route est créée
  (`/opt/fidfh/vpn/.env`, variable `NETBIRD_SETUP_KEY`, valable 30 jours) ;
  l'inscription d'un poste reste à faire une fois, dans le client NetBird.
- **La batterie des 39 tests**, sur machines détruites et recréées de zéro, en
  deux passes consécutives, avant toute production. Les piles ont été éprouvées
  en relançant leur commande sur les mêmes machines, pas encore ainsi.
- **Alertes par e-mail et Discord** : les paramètres SMTP et le webhook sont
  vides ; la supervision tourne et n'envoie rien tant qu'ils manquent (à
  renseigner dans `/opt/fidfh/monitoring/.env`, sur la VM).
