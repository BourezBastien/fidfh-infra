# fidfh-infra

Identité, connexion unique, inverseur de proxy et DNS de `fidfh.org`, tenus
dans des fichiers : chaque VM se redéploie depuis ce dépôt, et un réglage s'y
reapplique à l'identique au lieu d'être corrigé à la main.

| Dossier | VM | Rôle |
|---|---|---|
| `dns/` | poste d'administration | enregistrements Cloudflare de `lms.fidfh.org`, `id.fidfh.org` et `vpn.fidfh.org` |
| `caddy/` | `10.30.0.2` (DMZ) | inverseur de proxy public : TLS, `X-Forwarded-*`, WebSockets, gRPC |
| `keycloak/` | `10.30.0.10` (DMZ) | Keycloak Public, `https://id.fidfh.org` ; realm et client de Frappe |
| `../maquette-dmz/` | `10.30.0.20` (DMZ) | pile Frappe du LMS, `https://lms.fidfh.org`, avec l'app `../fidfh_sso/` |
| `tests/` | poste de travail | ce qui éprouve ces fichiers et la pile assemblée (`tests/README.md`) |

## Le chemin d'une connexion

```
navigateur ──► Cloudflare ──► Caddy 10.30.0.2 ──► Keycloak 10.30.0.10    id.fidfh.org (proxifié)
navigateur ──► Cloudflare ──► Caddy 10.30.0.2 ──► Frappe 10.30.0.20      lms.fidfh.org (proxifié)
navigateur ─────────────────► Caddy 10.30.0.2 ──► NetBird 10.10.0.2      vpn.fidfh.org (direct)

1. Un visiteur demande / ou /login sur lms.fidfh.org.
2. fidfh_sso lui répond 302 vers Keycloak, avec un jeton state et response_type=code.
3. Keycloak authentifie, revient sur /api/method/frappe.integrations.oauth2_logins.login_via_keycloak.
4. Frappe ouvre la session ; fidfh_sso donne les Role Profile des groupes Keycloak.
```

Chaque réglage n'a qu'une source :

| Réglage | Où il vit | Quand il s'applique |
|---|---|---|
| Adresses DNS | `dns/records.json` | `cloudflare_dns.py apply` |
| Routage, TLS | `caddy/Caddyfile` | `docker compose up -d` |
| Realm, client Keycloak | `keycloak/configure-realm.sh` | chaque `docker compose up -d` |
| Adresse du visiteur | `caddy/Caddyfile` | calculée par le Caddy ; Frappe et Keycloak ne croient que lui |
| Clé de connexion et `host_name` de Frappe | l'environnement du conteneur `backend` | chaque `bench migrate` (hook `after_migrate` de `fidfh_sso`) |
| Départ direct, rôles | `site_config.json` du site | à chaque requête, à chaque connexion |

## Secrets et dépendances à renseigner

> À fournir avant tout déploiement. Aucun n'est dans le dépôt : chaque `.env`
> se crée depuis son `.env.example`, reste sur la VM (`chmod 600 .env`) et
> n'entre jamais dans Git.

| Emplacement | Variable | Nature |
|---|---|---|
| Environnement du poste (DNS) | `CF_API_TOKEN` | **secret** : jeton Cloudflare, « Zone : DNS : Edit » et « Zone : Read » sur `fidfh.org` |
| `keycloak/.env` | `KC_DB_ROOT_PASSWORD`, `KC_DB_PASSWORD` | **secrets** |
| `keycloak/.env` | `KEYCLOAK_ADMIN_PASSWORD` | **secret** : administrateur Keycloak |
| `keycloak/.env` et `maquette-dmz/.env` | `KEYCLOAK_CLIENT_SECRET` | **secret**, identique des deux côtés : c'est lui qui joint Keycloak et Frappe |
| `maquette-dmz/.env` | `DB_PASSWORD`, `ADMIN_PASSWORD` | **secrets** |
| `maquette-dmz/.env` | `FRAPPE_BIND_ADDRESS`, `UPSTREAM_REAL_IP_ADDRESS` | requis en production, non secrets |
| `caddy/.env` | `ACME_EMAIL`, `KEYCLOAK_ADMIN_CIDRS`, `CLOUDFLARE_RANGES` | requis, non secrets |

Dépendances externes :

- Les trois dépôts clonés côte à côte (section 0) : l'image Frappe prend
  `fidfh_sso` dans `../fidfh_sso/`, par son second contexte de build. Le dépôt
  peut donc rester privé ; la voie `apps.json` de la pile Frappe exigerait un
  dépôt public, `bench get-app` ne s'authentifiant pas.
- Accès sortant depuis les VM : Docker Hub et `quay.io` (Caddy 2.11,
  MariaDB 11.8, Keycloak 26.8.2), ou un miroir interne.
- Pare-feu : 80 et 443 vers `10.30.0.2` depuis partout ; `8080` de
  `10.30.0.10` et de `10.30.0.20` depuis `10.30.0.2` seulement ; du Caddy
  `10.30.0.2` vers NetBird `10.10.0.2` en TCP 8080, 8081, 8083, 8084 et 10000
  (à confirmer sur `vm-int-vpn`, comme les ports) ; UDP 3478 vers `10.10.0.2`
  si NetBird sert son STUN.
- Cloudflare, zone `fidfh.org` : « Full (strict) ». `lms.fidfh.org` et
  `id.fidfh.org` y sont proxifiés, `vpn.fidfh.org` est en direct. Un nom
  proxifié reçoit son certificat par le défi HTTP, que Cloudflare laisse passer.
- Les limites de Cloudflare s'appliquent au LMS, puisqu'il est proxifié
  (documentation de Cloudflare, relevé du 2026-12-09, à revérifier) : un corps
  de requête ne dépasse pas 100 Mo (plans Free et Pro), et une réponse qui met
  plus de 125 s est coupée (erreur 524). L'envoi d'une vidéo par le site a ces
  limites-là ; pour des fichiers plus gros, un stockage externe (S3), ou passer
  le nom en direct dans `records.json`.
- Le conteneur `backend` de Frappe doit joindre `https://id.fidfh.org` : il
  sort vers Cloudflare et revient. Pour garder le trajet dans la DMZ, ajouter au
  service `backend` de la pile Frappe
  `extra_hosts: ["id.fidfh.org:10.30.0.2"]`.

## Mise en service (environ 5 minutes, hors build de l'image Frappe)

L'image Frappe se construit une fois, à l'avance (une quinzaine de minutes à
froid) : `../maquette-dmz/README.md`, section 1. Elle se conserve dans un
registre ou sur la VM.

### 0. Dépôts

Les trois dépôts, privés, clonés côte à côte (l'image Frappe prend `fidfh_sso`
dans `../fidfh_sso/`) :

```bash
git clone https://github.com/BourezBastien/fidfh-infra
git clone https://github.com/BourezBastien/maquette-dmz
git clone https://github.com/BourezBastien/fidfh_sso
```

Python 3 sur le poste, Docker et Compose v2 sur chaque VM.

### 1. DNS (secondes)

```bash
cd fidfh-infra/dns
export CF_API_TOKEN=…            # jamais en argument de ligne de commande
python3 -m unittest test_cloudflare_dns     # 22 contrôles, sans réseau
python3 cloudflare_dns.py plan             # ce qui va changer
python3 cloudflare_dns.py apply            # lms et id (proxifiés), vpn (direct)
python3 cloudflare_dns.py apply            # « Rien à faire »
```

- `apply --clean-duplicates` supprime les doublons d'un nom géré (le plus
  ancien sert de référence).
- `python3 cloudflare_dns.py delete id.fr.fidfh.org --yes` retire un ancien
  nom, tous types compris. Sans `--yes`, il liste seulement.
- Un nom déjà présent en direct, `lms.fidfh.org` par exemple, passe en proxifié
  par le même `apply` : `plan` montre l'écart avant.

### 2. Caddy (10.30.0.2)

```bash
cd fidfh-infra/caddy && cp .env.example .env   # puis remplir
docker compose run --rm caddy caddy validate --config /etc/caddy/Caddyfile
docker compose up -d && docker compose logs caddy
curl -s -o /dev/null -w '%{http_code}\n' https://id.fidfh.org/realms/fidfh-public/.well-known/openid-configuration   # 200
```

### 3. Keycloak (10.30.0.10, environ 70 secondes)

```bash
cd fidfh-infra/keycloak && cp .env.example .env  # puis remplir
openssl rand -hex 24                             # KEYCLOAK_CLIENT_SECRET
docker compose up -d --build
docker compose ps            # db et keycloak « healthy », keycloak-config « Exited (0) »
docker compose logs keycloak-config
curl -s https://id.fidfh.org/realms/fidfh-public/.well-known/openid-configuration | grep -o '"issuer":"[^"]*"'
```

L'émetteur annoncé doit être `https://id.fidfh.org/realms/fidfh-public`. Le
service `keycloak-config` rejoue à chaque `up -d` : un second passage affiche
« existe », « remis aux valeurs attendues », « présent ».

### 4. Frappe LMS (10.30.0.20)

`.env` depuis `../maquette-dmz/.env.example`, en https : `SITE_SUFFIX=fidfh.org`,
`SITE_SCHEME=https`, `HTTP_PUBLISH_PORT=443`,
`KEYCLOAK_BASE_URL=https://id.fidfh.org/realms/fidfh-public`,
`SSO_SITE_URL=https://lms.fidfh.org`, `FRAPPE_BIND_ADDRESS=10.30.0.20`,
`UPSTREAM_REAL_IP_ADDRESS=10.30.0.2`. Les secrets y sont vides, à remplir :
`DB_PASSWORD` et `ADMIN_PASSWORD` à choisir, et le même `KEYCLOAK_CLIENT_SECRET`
que dans `keycloak/.env`. `docker compose up -d` refuse de démarrer sans
`DB_PASSWORD` ; `create-client-site.sh` s'arrête sans `ADMIN_PASSWORD` ni
`KEYCLOAK_CLIENT_SECRET`. Le mot de passe root de MariaDB ne change plus après
le premier démarrage : le choisir avant.

```bash
cd maquette-dmz
docker compose -f compose.yaml -f compose.caddy.yaml up -d
./create-client-site.sh lms        # environ 90 secondes : le site lms.fidfh.org
docker compose exec backend bench --site lms.fidfh.org migrate
```

### 5. Contrôles

```bash
B=https://lms.fidfh.org
curl -s -o /dev/null -w '%{http_code}\n' "$B/login"          # 302
curl -s -o /dev/null -D - "$B/login" | grep -i '^location:'  # Keycloak, response_type=code, redirect_uri avec https://lms.fidfh.org
curl -s -o /dev/null -w '%{http_code}\n' "$B/login?no_sso=1" # 200
curl -s -o /dev/null -w '%{http_code}\n' "$B/api/method/ping" # 200
```

Puis dans un navigateur : `https://lms.fidfh.org` mène au formulaire Keycloak,
et la connexion ramène sur LMS. Dans le conteneur `backend` :

```bash
bench --site lms.fidfh.org execute fidfh_sso.setup_oidc.setup   # "key": "unchanged"
```

## Au quotidien

- **Changer un réglage** : modifier le fichier, `docker compose up -d` (ou
  `bench migrate` côté Frappe). Ne rien corriger à la main : le réglage du
  dépôt l'emporte au passage suivant.
- **Tourner le secret du client** : nouveau secret dans les deux `.env`
  (Keycloak et Frappe), `up -d` côté Keycloak, puis `up -d` et `bench migrate`
  côté Frappe.
- **Couper le départ direct** (utiliser la page de connexion de Frappe, avec
  son bouton) :
  `bench --site <site> execute frappe.installer.update_site_config --kwargs '{"key": "sso_redirect_paths", "value": []}'`,
  puis relancer les processus web. En cas d'urgence seulement :
  `/login?no_sso=1` suffit pour un visiteur.
- **Keycloak** : tout ce qui se décide au build (`KC_HEALTH_ENABLED`, `KC_DB`)
  est dans `keycloak/Containerfile`. En mode optimisé, une valeur différente au
  démarrage arrête le conteneur (code 2).

## Connexion unique et multi-apps

**Une seule règle, dans le site.** Tous les apps d'un site Frappe partagent la
page `/login` : LMS, Raven et le Desk passent par le même hook de `fidfh_sso`.
Aucune règle de proxy par app, aucun patch dans leur code. Un app qui veut
connecter quelqu'un envoie sur `/login?redirect-to=<sa page>` : le visiteur
revient dessus.

**`#login` n'arrive jamais au serveur.** C'est une ancre dans la page de
connexion de Frappe (`frappe/www/login.html:175` et `:202`) et dans le
formulaire d'inscription de LMS (`lms/templates/signup-form.html:64`). Un
navigateur n'envoie pas le fragment : `/login#login` et `/login` sont la même
requête. Une règle de proxy ou un hook ne peut donc rien en faire, et n'a pas à
s'en occuper : `/login`, ancre comprise, part vers Keycloak.

- **LMS** envoie sur `/login?redirect-to=…` (`frontend/src/utils/login.ts:4`) :
  couvert sans changement.
- **Raven** n'a pas de page de connexion propre : il suit la session Frappe.
- **Boucles** : l'app ne renvoie qu'un visiteur, en lecture, sur les chemins
  listés, et seulement quand l'adresse d'autorisation a pu être construite. Au
  retour du fournisseur, le cookie de session le fait passer pour connecté ;
  sinon un cookie de tentative empêche un second départ. Toujours un 302 : un
  301 reste dans le cache du navigateur.
- **Pas de page `/signup` à couvrir.** Frappe v16 n'en a pas : elle répond 404.
  Le formulaire d'inscription est l'ancre `#signup` de `/login`
  (`frappe/www/login.py:56-65`, lu dans l'image), donc déjà derrière le départ
  vers Keycloak. L'inscription locale est fermée nativement :
  `disable_signup`, dans Website Settings, réglé par `create-client-site.sh`.
- **Pages à ajouter** : le réglage `sso_redirect_paths` du site, pour une page
  qu'un app fournirait en plus de `/login` et `/`.
- **Un second site** (autre entreprise cliente) : même règle, autre `host_name`.
  Il lui faut son URI de redirection dans `KEYCLOAK_REDIRECT_URIS`.

## Ce qui a été éprouvé, et ce qui ne l'a pas

Éprouvé sur le poste, avec le runtime de conteneurs local. Chaque test se
relance par son script (`tests/README.md`).

- `tests/maquette/check-all.sh` : 115 contrôles sur la pile Frappe assemblée
  avec son Keycloak de test, sur l'image construite depuis le tag `v16.64.0`
  (`a96b2164ecaa`). Ils couvrent le départ vers Keycloak, la clé de connexion,
  les rôles, les boucles, la fermeture des autres voies de connexion, les 57
  tests de `fidfh_sso`, et les deux sites existants migrés sur cette image.
- `tests/caddy-chain/chain.sh` : 18 contrôles sur `caddy/Caddyfile`, trois
  Caddy en chaîne, l'un tenant le rôle de Cloudflare. L'application reçoit une
  seule adresse du visiteur, la bonne ; le nom du site et le protocole demandés
  passent intacts ; un en-tête forgé par un visiteur direct est ignoré,
  `X-Forwarded-Host` et `X-Forwarded-Proto` compris ; la console répond aux
  adresses autorisées et refuse les autres. `caddy validate` passe aussi, avec
  la commande du runbook.
- `tests/keycloak-local.sh` : 15 contrôles sur la pile `keycloak/`, en boucle
  locale et sans secret écrit : image, démarrage optimisé, realm, client et
  mapper créés, flux standard seul, émetteur égal à `KC_HOSTNAME`, secret du
  client accepté, second passage sans création.
- `dns/test_cloudflare_dns.py` : 22 contrôles contre une API simulée.

Ce que ces tests ont révélé, et qui est corrigé :

- Dans le `Caddyfile` : une variable inexistante, et un ordre de directives qui
  refusait la console d'administration à toutes les adresses. `caddy validate`
  ne voit ni l'un ni l'autre.
- Dans le `Containerfile` de la pile Frappe : le dernier délimiteur d'un `sed`
  avait disparu, et tout rebuild aurait échoué.

Pas éprouvé, faute d'accès :

- Le script DNS contre Cloudflare : il faut le jeton.
- L'émission réelle des certificats, le passage par Cloudflare, et NetBird :
  les chemins et ports viennent de sa documentation, à confirmer sur
  `vm-int-vpn`.
- Frappe derrière le vrai Caddy, en HTTPS : `redirect_uri` et boucle complète.
  La pile sans Traefik (`compose.caddy.yaml`) a tourné en local, sur HTTP, sur
  l'image précédente.
- Keycloak derrière le vrai Caddy et Cloudflare : l'adresse du visiteur dans
  ses journaux.
- Un navigateur sur l'image construite depuis le tag : les flux y sont simulés
  par curl. Le parcours a été rejoué dans un navigateur sur l'image précédente
  (`../maquette-dmz/README.md`, section 8).
- L'image complète de production, sans `NGINX_HOST_WITH_PORT` : son stade
  `base` a été construit seul et garde le template nginx amont.
