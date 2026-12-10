# Maquette « Zone DMZ » — Frappe v16 + payments + lms + raven

> **Archive (2026-12-10).** Ce guide décrit la maquette locale d'avant la
> reprise à zéro : ses dossiers (`stacks/caddy/`, le Keycloak de test, les
> scripts `create-client-site.sh` et `init-env.sh`) et ses tests n'existent
> plus. Il est gardé pour son histoire : construction de l'image Frappe,
> écart avec l'amont, problèmes rencontrés. Pour déployer, lire `README.md` à
> la racine ; pour le pourquoi d'un réglage, `docs/decisions.md`.

Pile locale pour Kiri (WSL 2, contexte Docker `kiri`) : un bench Frappe v16 en
image immuable, MariaDB, deux Redis, Traefik. Un site Frappe par entreprise
cliente, connexion par Keycloak (OpenID Connect).

À lancer depuis ce dossier. `../_ressources/` sert de contexte de build : il
fournit le dossier `resources/` de l'image et reste en lecture seule. L'app
`fidfh_sso` vit dans son propre dossier, `../fidfh_sso/`, destiné à devenir un
dépôt Git.

## Contenu

| Fichier | Rôle |
|---|---|
| `apps.json` | Apps intégrées à l'image, épinglées par tag |
| `Containerfile` | Image custom, dérivée de `_ressources/frappe_docker/images/custom/Containerfile` |
| `compose.yaml` | Pile complète : services Frappe, MariaDB, Redis, Traefik |
| `compose.keycloak-test.yaml` | Keycloak de test, à combiner avec `compose.yaml` (section 2) |
| `compose.caddy.yaml` | La même pile derrière le Caddy de la DMZ, sans Traefik : la forme de production (section 9) |
| `../fidfh_sso/` | App Frappe de l'utilisateur, hors de ce dossier : `/login` et la page d'accueil partent directement vers Keycloak, la clé de connexion suit l'environnement du backend à chaque migrate, les groupes Keycloak deviennent des Role Profile (section 4) |
| `../fidfh-infra/tests/maquette/check-all.sh` | Batterie de vérifications de la maquette assemblée (section 8) |
| `.env.example` | Modèle des paramètres |
| `.gitignore` | Garde `.env` et l'état des plugins hors du dépôt |
| `init-env.sh` | Crée `.env` depuis le modèle, avec des secrets tirés au hasard |
| `create-client-site.sh` | Crée un site client et configure le SSO |
| `README.md` | Ce guide |

`.env` ne figure pas dans la liste : il est local (mots de passe de la
maquette), ne se partage pas, et `.gitignore` le garde hors du dépôt.

## Versions épinglées

| Composant | Référence | Contrainte vérifiée dans le dépôt |
|---|---|---|
| Frappe | tag `v16.64.0` ; la branche `version-16` (≥ 16.60) suit ses correctifs | `bench` accepte une branche ou un tag, jamais un commit (`_ressources/bench/bench/utils/__init__.py:105`) |
| payments | tag `v16.0.2` | Frappe >=16.0.0,<17.0.0 |
| lms | tag `v16.6.0` | Frappe >=16.0.0,<17.0.0, app `payments` requise |
| raven | tag `v3.2.0` | Frappe >=15.111.0,<=17.0.0-dev, sans branche de version |
| Python | 3.14 | exigé par Frappe v16 |
| contexte de build `frappe_docker` | commit `d2593e8` (`main`, 2026-12-04) | fournit `resources/` et le template nginx, que le `Containerfile` ne corrige que sur demande (`NGINX_HOST_WITH_PORT`) |

Build du 2026-12-08 : Frappe 16.64.0 (tag `v16.64.0`, commit `d555933`),
payments 16.0.2, lms 16.6.0, raven 3.2.0, Python 3.14.10, Node 24.23.0,
ffmpeg 7.1.6.

Deux builds à des dates différentes ne donnent pas la même image : une
branche avance, et les paquets Debian comme l'image `python` aussi. L'image
validée est donc à conserver telle quelle (registre, ou `docker save`) et à
déployer par son identifiant. Le tag fige le code de Frappe : le build de la
section 1 le prend, et a été rejoué avec lui le 2026-12-09.

## 1. Build (Kiri)

```bash
kiri builder use buildkit
kiri builder status
```

Forge est le moteur par défaut de `kiri build` ; cette commande choisit
BuildKit à sa place. `kiri builder status` annonce « BuildKit: running ».
`docker buildx build` passe de toute façon par BuildKit.

Contrôle préalable, en quelques secondes : il analyse le `Containerfile` sans
lancer le build.

```bash
docker buildx build --call=check --build-context fidfh_sso=../fidfh_sso \
  --file Containerfile ../_ressources/frappe_docker
```

Build complet :

```bash
docker buildx build \
  --file Containerfile \
  --secret id=apps_json,src=apps.json \
  --build-context fidfh_sso=../fidfh_sso \
  --build-arg FRAPPE_BRANCH=v16.64.0 \
  --build-arg NGINX_HOST_WITH_PORT=true \
  --tag frappe-dmz:local \
  --load \
  ../_ressources/frappe_docker
```

- `FRAPPE_BRANCH` : `v16.64.0` fige Frappe au code de l'image validée ;
  `version-16` suit les correctifs de la branche (voir « Versions épinglées »).
- `NGINX_HOST_WITH_PORT` : `true` pour la maquette, qui sert ses sites sur un
  port autre que 80 et 443. L'image transmet alors au backend l'en-tête `Host`
  avec son port (`$http_host`), sans quoi l'URI de redirection le perd.
  Sans l'argument, le template nginx est celui de l'amont : la forme à garder
  derrière le Caddy de la DMZ (section 9). `create-client-site.sh` refuse un
  site sur un port non standard si l'image ne transmet pas le port.
- `apps.json` passe en secret BuildKit, jamais en `--build-arg`.
- `--build-context` apporte `fidfh_sso`, l'app de l'utilisateur, qui vit hors du
  contexte de build `_ressources/frappe_docker`, dans `../fidfh_sso`. Le build
  échoue s'il manque. Seuls le paquet, `pyproject.toml` et `README.md` entrent
  dans l'image : pas `.git`, ni rien d'autre que contienne le dossier.
- Le builder courant de buildx (`kiri-build`, pilote `docker-container`)
  n'enregistre l'image dans Kiri qu'avec `--load`.
- Le build complet dure un quart d'heure : 14 minutes mesurées avec le tag
  (851 s, le cache du builder étant encore chaud), une quinzaine à froid. Il
  s'arrête tout seul si les dépendances Python de l'image sont incohérentes ou
  s'il lui manque une bibliothèque partagée (section 6).

Contrôle : `docker images frappe-dmz` doit lister `frappe-dmz:local`.

### Ajouter `fidfh_sso` par `apps.json`

Une fois l'app dans un dépôt Git, elle s'ajoute comme les apps officielles, sans
contexte de build nommé :

```json
{"url": "https://github.com/<organisation>/fidfh_sso", "branch": "main"}
```

`bench get-app` la clone pendant le build, qui l'installe avec les autres. Deux
changements alors : retirer le `COPY --from=fidfh_sso` du `Containerfile`, et
ne plus donner `--build-context`. `create-client-site.sh` installe l'app sur le
site (étape 1). Le dépôt doit être public : rien, dans ce build, ne
authentifie `bench get-app` auprès d'un dépôt privé. C'est la voie à retenir
pour déployer l'app ailleurs ; le contexte nommé suffit à la maquette, où l'app
est un dossier voisin.

## 2. Démarrage

```bash
./init-env.sh
docker compose up -d
docker compose ps
docker compose logs configurator
```

- `init-env.sh` crée `.env` depuis `.env.example` et tire au hasard cinq secrets
  avec `openssl rand -hex 24` : mot de passe root de MariaDB, mot de passe
  Administrator du site, mot de passe de l'administrateur et de l'utilisateur de
  test du Keycloak de test, secret du client Keycloak. Il n'affiche que les noms
  des variables.
- Dans `.env.example`, ces cinq secrets sont vides. Remplir le `.env` à la main
  (`cp .env.example .env`) revient donc à les choisir : `docker compose` refuse
  de démarrer sans `DB_PASSWORD` et, quand le Keycloak de test est utilisé,
  sans `KEYCLOAK_ADMIN_PASSWORD`, `KEYCLOAK_CLIENT_SECRET` ni
  `KEYCLOAK_TEST_PASSWORD` ; `create-client-site.sh` refuse un site sans
  `ADMIN_PASSWORD` ni `KEYCLOAK_CLIENT_SECRET`. Chaque refus nomme la variable.
- `./init-env.sh --force` remplace un `.env` existant. Lancer ensuite
  `docker compose down -v` : le mot de passe root de MariaDB est fixé à la
  première initialisation de son volume, et le secret du client est importé au
  démarrage de Keycloak.
- Le `configurator` écrit les adresses de MariaDB et de Redis dans le volume
  `sites`. Il doit se terminer sans erreur avant la création d'un site.
- Traefik lit sa route dans un fichier que Compose crée lui-même (section
  `configs` du `compose.yaml`) : tout `Host` arrive au nginx Frappe, qui choisit
  le site. Rien n'utilise le socket Docker ni un chemin de l'hôte.
- La pile est publiée sur `HTTP_BIND_ADDRESS:HTTP_PUBLISH_PORT`, soit
  `http://127.0.0.1:8080` : ce PC seulement. Pour tester depuis un autre
  appareil, mettre `0.0.0.0` dans `HTTP_BIND_ADDRESS`.

### Keycloak de test

Pour tester sans Keycloak réel, la maquette fournit un Keycloak éphémère. Il
reste hors de `compose.yaml`, qui décrit la pile telle qu'elle tournerait avec
votre Keycloak (section 4) :

```bash
docker compose -f compose.yaml -f compose.keycloak-test.yaml up -d
```

Dans ce mode, chaque commande Compose cite les deux fichiers. Pour aller vite :

```bash
dc() { docker compose -f compose.yaml -f compose.keycloak-test.yaml "$@"; }
dc ps
```

`create-client-site.sh` n'en a pas besoin : il n'utilise que `compose.yaml`.

| Élément | Valeur |
|---|---|
| Realm | `fidfh-public`, importé à chaque démarrage ; rien n'est conservé |
| Client | `KEYCLOAK_CLIENT_ID`, confidentiel, flux standard, « Full scope allowed » désactivé |
| URI de redirection | celle de `client1.localhost` sur `HTTP_PUBLISH_PORT` |
| Utilisateur | `KEYCLOAK_TEST_USERNAME` et `KEYCLOAK_TEST_PASSWORD` |
| Groupe | `lms-student`, avec l'utilisateur de test. Un mapper du client l'annonce dans le claim `groups` de userinfo |
| Administration | `http://keycloak.localhost:8180`, avec `KEYCLOAK_ADMIN_USERNAME` et `KEYCLOAK_ADMIN_PASSWORD` |

- Un seul site est déclaré dans le client. Pour un second site, ajouter son URI
  de redirection (affichée par le script) à `redirectUris` du realm.
- Après toute modification du realm, forcer la recréation :
  `dc up -d --force-recreate keycloak-test`. Sur Kiri, Compose ne recrée pas le
  conteneur quand seul le contenu en ligne d'une config change.
- HTTP seulement (`start-dev`), sans persistance : réservé à la maquette.
- Keycloak marque ses cookies de session `Secure`, même en HTTP sur
  `*.localhost`. Un navigateur Chromium les accepte (vérifié). curl ne les
  renvoie pas : un test scripté doit lire les en-têtes `Set-Cookie` et les
  renvoyer lui-même.

## 3. Premier site client

```bash
./create-client-site.sh client1
```

Le script lit ses paramètres dans `.env`, sauf variable de même nom exportée
dans l'environnement. Il enchaîne six étapes et s'arrête à la première qui
échoue :

1. `bench new-site` avec `payments`, `lms`, `raven` et `fidfh_sso`, dans cet
   ordre : lms exige payments. Compter deux minutes.
2. Réglages du site : `host_name`, planificateur activé, départ direct ou non
   (`sso_redirect_paths`), et, si `SSO_ROLE_PROFILES` est renseigné, la
   correspondance « groupe Keycloak → Role Profile ».
3. Le `Social Login Key` « keycloak » : l'app le règle d'après l'environnement
   du conteneur `backend`. C'est la fonction que Frappe lance après chaque
   `bench migrate` ; le script l'appelle une fois, puis contrôle que la clé est
   active.
4. Contrôle que les cinq hooks de `fidfh_sso` sont enregistrés sur le site.
5. Si `SSO_ROLE_PROFILES` désigne le profil de démonstration « FIDFH Student »,
   création de celui-ci quand il manque.
6. Si `DISABLE_PASSWORD_LOGIN=1`, voies de connexion sans Keycloak fermées :
   mot de passe, lien e-mail, inscription locale.

Les secrets de Keycloak ne passent pas par le script. Compose les donne au
conteneur `backend` sous les noms `SSO_ISSUER_URL`, `SSO_CLIENT_ID`,
`SSO_CLIENT_SECRET` et `SSO_SIGNUPS` (`compose.yaml`, service `backend`), à
partir de `KEYCLOAK_*` dans `.env`. Avant de créer le site, le script vérifie que
l'environnement du conteneur est bien celui de `.env` : après un changement de
ces valeurs, `docker compose up -d` doit passer en premier.

Les processus web gardent un `site_config.json` en mémoire pendant 60 s
(`frappe/config.py:149`). Le script relance donc le conteneur `backend` avant de
rendre la main : les réglages s'appliquent dès la première connexion.

Il affiche l'URI de redirection à déclarer dans Keycloak.

Test, avec le Keycloak de test :

1. Ouvrir `http://client1.localhost:8080/lms`. La page des cours s'affiche, avec
   un bouton « Log in » dans la barre latérale.
2. « Log in » mène à `/login`, qui envoie directement sur la page de connexion
   Keycloak, sans étape intermédiaire. La page d'accueil
   `http://client1.localhost:8080` fait de même pour un visiteur non connecté.
3. Après la connexion avec l'utilisateur de test, le navigateur revient sur
   `/lms/courses`, connecté.
4. `http://client1.localhost:8080/login?no_sso=1` affiche quand même la page de
   connexion de Frappe, avec son bouton « Login with Keycloak ».
5. L'utilisateur de test appartient au groupe Keycloak `lms-student` : il a
   maintenant le Role Profile « FIDFH Student » (section 4).

LMS v16.6.0 n'a pas d'écran de connexion : son bouton « Log in » renvoie à la
page `/login` de Frappe (`_ressources/lms/frontend/src/utils/login.ts:4`,
`_ressources/lms/frontend/src/components/Sidebar/AppSidebar.vue:44`). C'est là
qu'intervient la connexion directe décrite en section 4.

Avec curl :

```bash
curl.exe http://client1.localhost:8080/api/method/ping
```

Réponse attendue : `{"message":"pong"}`. Windows résout `*.localhost` en boucle
locale ; `http://client1.localhost:8080/lms` et `/raven` s'ouvrent dans le
navigateur. `payments` se règle dans le bureau (`/app`).

Sous Git Bash, un argument commençant par `/` est réécrit en chemin Windows
(`/etc/x` devient `C:/Program Files/Git/etc/x`). Le script s'en protège. Pour
une commande manuelle qui en contient :

```bash
MSYS_NO_PATHCONV=1 docker compose exec backend bench --site client1.localhost migrate
```

### L'adresse publique du site et le port

Frappe fabrique des URL absolues à partir de deux sources. Sur un port autre
que 80 et 443, il faut régler les deux :

- Sans requête (tâches planifiées, e-mails) : `host_name` dans
  `site_config.json`. Le script l'écrit, sous la forme `SITE_SCHEME://<site>`,
  suivi du port s'il n'est pas implicite.
- Pendant une requête : l'en-tête `Host` tel que nginx le transmet au backend.
  Le template amont l'envoie sans son port
  (`_ressources/frappe_docker/resources/core/nginx/nginx-template.conf:77`) ;
  l'image lui substitue `$http_host` (section 6).

## 4. Keycloak

### L'URL du realm

Frappe utilise `KEYCLOAK_BASE_URL` depuis deux endroits : pour rediriger le
navigateur (autorisation) et depuis le conteneur `backend` (jeton, userinfo).
Elle doit être joignable des deux. `http://localhost:8180/...` ne convient pas :
dans le conteneur, `localhost` désigne le conteneur lui-même.

| Votre Keycloak | `KEYCLOAK_BASE_URL` |
|---|---|
| Joignable par un nom DNS (réseau, VPN) | son URL, en `https` |
| En conteneur dans le même runtime Kiri | `http://keycloak.localhost:8180/realms/demo` |

Dans le second cas, Keycloak doit écouter sur le port 8180 et le publier tel
quel, puis être relié au réseau de la pile :

```bash
docker network connect --alias keycloak.localhost frappe-dmz_default <conteneur-keycloak>
```

Les conteneurs de la pile résolvent alors `keycloak.localhost` vers Keycloak, et
Windows le résout en boucle locale. Le port doit être le même dedans et dehors :
par l'alias, seul le port du conteneur est joignable.

### Le client

1. Créer un client confidentiel (authentification du client activée) avec le
   flux standard activé.
2. Vérifier que « Full scope allowed » est désactivé : Keycloak 26 le signale
   comme déprécié quand il est activé, et Frappe ne demande que
   `openid profile email`.
3. Renseigner son identifiant et son secret dans `.env`
   (`KEYCLOAK_CLIENT_ID`, `KEYCLOAK_CLIENT_SECRET`).
4. Ajouter comme URI de redirection valide celle affichée par le script, de la
   forme `http://client1.localhost:8080/api/method/frappe.integrations.oauth2_logins.login_via_keycloak`.
5. Vérifier que le conteneur atteint le realm :

   ```bash
   docker compose exec backend curl -sI http://keycloak.localhost:8180/realms/demo
   ```

La page `http://client1.localhost:8080/login?no_sso=1` propose alors « Login
with Keycloak ». `KEYCLOAK_SIGNUPS=Allow` crée le compte Frappe au premier
login ; `Deny` ne laisse se connecter que les comptes Frappe déjà existants.

### La clé de connexion côté Frappe

Côté Frappe, rien ne se règle à la main. L'app `fidfh_sso` lit quatre variables
de l'environnement du conteneur `backend` et, après chaque `bench migrate`,
remet le `Social Login Key` « keycloak » et `host_name` à leur valeur. Un
migrate qui ne change rien n'écrit rien.

| `.env` | Conteneur `backend` | Rôle |
|---|---|---|
| `KEYCLOAK_BASE_URL` | `SSO_ISSUER_URL` | adresse du realm |
| `KEYCLOAK_CLIENT_ID` | `SSO_CLIENT_ID` | identifiant du client |
| `KEYCLOAK_CLIENT_SECRET` | `SSO_CLIENT_SECRET` | secret du client |
| `KEYCLOAK_SIGNUPS` | `SSO_SIGNUPS` | `Allow` ou `Deny` |
| — | `SSO_SITE_URL` | adresse publique du site, sans port. Non réglée dans la maquette : ses sites n'ont pas la même adresse, et le script écrit `host_name` |

Après un changement de ces valeurs dans `.env` :

```bash
docker compose up -d
docker compose exec backend bench --site client1.localhost migrate
```

Un réglage absent ou mal formé arrête le migrate avec le nom de la variable.
Une adresse avec un port (`https://lms.fidfh.org:8000`) est refusée : Frappe le
recopierait dans toutes ses URL, dont l'URI de redirection.

### Connexion directe vers Keycloak

Par défaut, un visiteur doit cliquer sur « Login with Keycloak ». L'app
`fidfh_sso` lui évite ce clic : une demande de `/login` ou de `/` reçoit un 302
vers Keycloak, et le paramètre `redirect-to` est conservé pour le retour.

| Demande | Réponse |
|---|---|
| `/`, `/login`, `/login?redirect-to=…` | 302 vers Keycloak |
| `/login?no_sso=1`, `/?no_sso=1` | la page demandée |
| `/`, `/login` dans la minute qui suit une déconnexion, ou au retour d'une connexion qui n'a pas ouvert de session | la page demandée |
| `/api/…`, `/assets/…`, `/.well-known/…` | sans changement |
| Fournisseur absent ou désactivé | la page demandée |
| Visiteur déjà connecté | sans changement |

Toujours un 302, jamais un 301 : un 301 reste dans le cache du navigateur.

La ligne sur la déconnexion corrige un effet de la redirection directe. Frappe
ferme sa session et renvoie vers sa page d'accueil, sans prévenir Keycloak, dont
la session reste ouverte. Sans cette garde, Keycloak renvoyait un code sans
redemander le mot de passe : l'utilisateur était reconnecté aussitôt (reproduit).
La session Keycloak n'est donc pas fermée par une déconnexion Frappe : tant
qu'elle vit, un clic sur le bouton rouvre une session sans mot de passe. Sur un
ordinateur partagé, il faut en tenir compte dans les réglages du realm.

- `SSO_AUTO_REDIRECT=1` (défaut) : `/login` et `/` partent vers Keycloak. À 0,
  l'app est installée quand même, puisqu'elle règle la clé de connexion, et
  `sso_redirect_paths` reçoit une liste vide : la page de connexion de Frappe
  sert, avec son bouton.
- L'app ne modifie aucune ligne du code officiel. Elle tient en cinq hooks et
  s'appuie sur deux fonctions de Frappe : celle qui fabrique l'URL du bouton
  (`get_oauth2_authorize_url`) et celle qui empêche une redirection vers un
  autre site (`sanitize_redirect`). Ses références de code, prises sur Frappe
  16.64.0, sont dans `../fidfh_sso/README.md`.
- Le fournisseur visé est `sso_provider`, dans le `hooks.py` de l'app. Un
  réglage de site du même nom le remplace.
- Retirer l'app d'un site :

  ```bash
  docker compose exec backend bench --site client1.localhost uninstall-app fidfh_sso
  ```

**Pourquoi une app, et pas une règle du reverse proxy.** L'URL de départ n'est
pas fixe : Frappe y met un jeton `state` à usage unique, créé à chaque tentative
et vérifié au retour (`create_oauth_state` et `consume_oauth_state`,
`frappe/utils/oauth.py:98` et `:108`). Caddy ou Traefik ne peut donc rediriger
que vers une adresse qu'un serveur Frappe a calculée. Et
`/api/method/frappe.integrations.oauth2_logins.login_via_keycloak` n'en est pas
une : c'est l'adresse de **retour** depuis Keycloak, qui attend un `code` et un
`state` (`frappe/integrations/oauth2_logins.py:47`). Appelée seule, elle répond
417 (`frappe/utils/oauth.py:187`).

### Rôles issus de Keycloak

À chaque connexion, l'app lit les groupes que Keycloak annonce et donne à
l'utilisateur les Role Profile Frappe qui leur correspondent. La correspondance
vient de `SSO_ROLE_PROFILES` dans `.env` :

```json
{"lms-student": "FIDFH Student"}
```

`create-client-site.sh` l'écrit dans `site_config.json`, sous la clé
`sso_role_profiles`. Il crée aussi le Role Profile « FIDFH Student » quand il
manque, avec le seul rôle `LMS Student`, celui que LMS donne à tout compte
neuf : la synchronisation se voit sans que les droits changent. Avec un
Keycloak réel, prévoir ses propres groupes et ses propres Role Profile, avec
leurs rôles.

| Situation | Effet |
|---|---|
| Groupes présents dans la correspondance | Role Profile correspondants attribués |
| Plusieurs groupes | union de leurs rôles |
| Groupe perdu | Role Profile retiré à la connexion suivante, avec ses rôles |
| Role Profile attribué à la main dans Frappe | conservé : seuls ceux que la correspondance peut donner sont gérés |
| `SSO_ROLE_PROFILES` vide | les rôles ne sont pas synchronisés |

- C'est le hook `on_social_login` de Frappe qui porte les claims
  (`frappe/utils/oauth.py:277`), pas `on_session_creation`, qui ne reçoit que
  le `LoginManager` (`frappe/auth.py:253`).
- Frappe lit les groupes dans la réponse de userinfo
  (`frappe/utils/oauth.py:223`) : côté Keycloak, le client a besoin d'un mapper
  « Group Membership » nommé `groups`, avec « Add to userinfo » coché. Le realm
  de test en contient un.
- Dès qu'un utilisateur a des Role Profile, ses rôles sont l'union des leurs,
  rien d'autre (`frappe/core/doctype/user/user.py:287`). Un profil doit donc
  contenir tout ce dont l'utilisateur a besoin. Sans aucun Role Profile, il
  garde ses rôles, dont le rôle par défaut du portail que LMS règle sur
  `LMS Student` : vider ce réglage pour que Keycloak soit la seule source des
  rôles.
- Les tests de l'app tournent sur un site de test :

  ```bash
  docker compose exec backend bench --site client1.localhost set-config allow_tests true
  docker compose exec backend bench --site client1.localhost run-tests --app fidfh_sso
  ```

  Ils créent puis suppriment leurs rôles, leurs Role Profile et leurs
  utilisateurs, et restituent la clé « keycloak » du site. Le
  `scripts/check.sh` de l'app n'entre pas dans l'image, qui ne prend que le
  paquet : dans le conteneur, ce sont ces deux commandes. La batterie de la
  maquette les relance avec une centaine d'autres contrôles :
  `../fidfh-infra/tests/maquette/check-all.sh` (section 8).

Les références `frappe/…:ligne` de ce guide sont celles de Frappe 16.64.0, la
version de l'image (tag `v16.64.0`). Le clone `_ressources/frappe` est sur
`develop`, où elles diffèrent.

Le guide complet de l'app est dans `../fidfh_sso/README.md`.

### Les autres moyens de connexion

Avec `DISABLE_PASSWORD_LOGIN=1`, il ne reste que Keycloak pour obtenir un
compte et ouvrir une session. Trois réglages Frappe sont en jeu, que le script
positionne ensemble :

- `disable_user_pass_login` retire le formulaire de mot de passe. Il bloque aussi
  `Administrator` dans l'interface.
- `login_with_email_link` retire « Login with Email Link ». Un site Frappe v16
  l'active par défaut : c'est un lien de connexion envoyé par e-mail, qui se
  passe de Keycloak autant que le mot de passe.
- `disable_signup` (Website Settings) ferme l'inscription locale : les
  fonctions d'inscription de Frappe et de LMS refusent, et `/login` affiche
  « Signup Disabled » à la place du formulaire.

Frappe v16 n'a pas de page `/signup` : elle répond 404. Le formulaire
d'inscription est l'ancre `#signup` de `/login` (`frappe/www/login.py:56-65`
et `frappe/www/login.html:138-142`, lus dans l'image), et un visiteur qui
demande `/login` part vers Keycloak avant de l'atteindre. Ajouter `/signup` à
`sso_redirect_paths` ne servirait donc à rien.

À son tag `v16.6.0`, la fonction d'inscription de LMS lit d'abord un champ
`max_signups_per_minute` de Website Settings qu'elle ne crée pas, et échoue
dessus sur un site neuf : elle refuse pour cette raison, avant même
`disable_signup`.

Les commandes `bench` continuent de fonctionner. Pour revenir aux réglages par
défaut :

```bash
docker compose exec backend bench --site client1.localhost execute frappe.db.set_single_value --kwargs '{"doctype": "System Settings", "fieldname": "disable_user_pass_login", "value": 0}'
docker compose exec backend bench --site client1.localhost execute frappe.db.set_single_value --kwargs '{"doctype": "System Settings", "fieldname": "login_with_email_link", "value": 1}'
docker compose exec backend bench --site client1.localhost execute frappe.db.set_single_value --kwargs '{"doctype": "Website Settings", "fieldname": "disable_signup", "value": 0}'
```

### Avec lms : `block_endpoints`

Pour durcir un site LMS public, on active parfois `block_endpoints` dans
`site_config.json`. LMS refuse alors aux utilisateurs du site web (tout compte
qui n'est pas « System User ») toute l'API absente de sa liste `ALLOWED_PATHS`
(`_ressources/lms/lms/auth.py:71`).

Cette liste garde les anciens chemins des rappels de connexion sociale
(`frappe.www.login.login_via_*`, `_ressources/lms/lms/auth.py:36`). Frappe v16
les a déplacés dans `frappe.integrations.oauth2_logins`
(`_ressources/frappe/frappe/integrations/oauth2_logins.py:56`). Le rappel
Keycloak est donc refusé : `403`, « Access not allowed for this URL ». Plus
personne ne peut se connecter.

La maquette n'active pas `block_endpoints`. Pour l'activer, déclarer le rappel
comme exception :

```bash
docker compose exec backend bench --site client1.localhost execute frappe.installer.update_site_config --kwargs '{"key": "block_endpoints", "value": 1}'
docker compose exec backend bench --site client1.localhost execute frappe.installer.update_site_config --kwargs '{"key": "allowed_custom_endpoints", "value": ["/api/method/frappe.integrations.oauth2_logins.login_via_keycloak"]}'
```

Avec ces deux réglages, la connexion Keycloak passe de nouveau (vérifié).

## 5. Cycle de vie

- Nouveau client : `./create-client-site.sh client2`, puis son client Keycloak.
- Journaux : `docker compose logs -f backend`.
- Après un rebuild de l'image : `docker compose up -d`, puis sur chaque site
  `docker compose exec backend bench --site <site> migrate`. Le migrate remet
  aussi la clé de connexion et `host_name` à la valeur de l'environnement.
- Après un changement de `.env` : `docker compose up -d`, qui recrée les
  conteneurs dont la définition a changé, puis `bench migrate` sur chaque site
  si les valeurs Keycloak ont bougé. `DB_PASSWORD` mis à part : voir
  `init-env.sh --force`.
- Après un changement de `site_config.json` : Frappe le prend en compte sous
  une minute au plus tard. Chaque processus web garde en mémoire 60 secondes la
  configuration d'un site (`frappe/config.py:149`).
- Après un changement du code de `fidfh_sso` (dossier `../fidfh_sso`) :
  reconstruire l'image, puis `docker compose up -d`. L'app vit dans l'image,
  pas dans le volume `sites`.
- Arrêt : `docker compose down`. Remise à zéro totale, sites compris :
  `docker compose down -v`. `DB_PASSWORD` est exigé pour arrêter la pile : si
  le `.env` a disparu, `DB_PASSWORD=x docker compose down -v` (la valeur n'y
  est pas utilisée).

## 6. Écarts avec l'amont

`Containerfile` (chaque écart est marqué « DMZ » en commentaire) :

- Paquets ajoutés : `libcairo2`, `libxml2`, `libxslt1.1` (lms), `libgomp1`
  (raven), `ffmpeg`, et leurs équivalents `-dev` pour le build. À son tag
  `v16.6.0`, lms ne déclare pas `ffmpeg` dans ses dépendances ; il le fait sur
  sa branche `develop`.
- Template nginx, sur demande seulement (`NGINX_HOST_WITH_PORT=true`, pour la
  maquette et ses ports non standard) : `$http_host` remplace `$host` dans les
  deux directives `proxy_set_header Host`. Sans l'argument, le template est
  celui de l'amont. Le choix du site se fait toujours sur `$host`, et le build
  échoue si l'amont reformule ces lignes.
- Dépendances Python : une passe unique de `pip install -e` sur toutes les
  apps après `bench init`, puis `pip check`.
- Import de `cairocffi`, `onnxruntime` et `lxml` : le build échoue là, et non au
  premier usage, s'il manque une bibliothèque partagée.
- Import de `fidfh_sso` : même contrôle, pour l'app de l'utilisateur. Un
  fichier du paquet qui ne compile pas, ou un module qu'un hook appelle et qui
  ne s'importe pas, arrête le build là.
- Ajout de `fidfh_sso` par un second contexte de build. Seuls le paquet,
  `pyproject.toml` et `README.md` entrent dans l'image, sans leurs `.pyc`.

`compose.yaml` :

- La route Traefik vient d'un fichier créé par Compose, pas d'étiquettes Docker.
- Le service `backend` reçoit la connexion au fournisseur d'identité
  (`SSO_*`), tirée de `.env`.
- `DB_PASSWORD` est exigé. L'amont garde `123` par défaut
  (`overrides/compose.mariadb.yaml`) : la pile démarrait avec ce mot de passe
  root, sans message. Dans `compose.keycloak-test.yaml`, `KEYCLOAK_ADMIN_PASSWORD`,
  `KEYCLOAK_CLIENT_SECRET` et `KEYCLOAK_TEST_PASSWORD` le sont aussi.

`fidfh_sso` (dossier `../fidfh_sso`) :

- App de l'utilisateur, à part du code officiel, copiée dans l'image par un
  second contexte de build. Elle ne dépend que de Frappe.

`create-client-site.sh` :

- `host_name`, planificateur activé, `sso_redirect_paths`, `sso_role_profiles`,
  `login_with_email_link` désactivé et `disable_signup` ne sont pas des
  réglages amont. Ils corrigent des comportements de Frappe v16 décrits en
  section 7, ou servent la maquette. Le script contrôle aussi, avant de créer
  un site sur un port non standard, que l'image transmet le port de l'en-tête
  `Host`. Le `Social Login Key`, lui, n'est pas écrit par le script : l'app le
  règle d'après l'environnement du conteneur.

## 7. Problèmes rencontrés pendant la mise au point

Chaque symptôme a été reproduit avant d'être corrigé. Les chemins de code de
Frappe sont ceux de la version de l'image, 16.64.0 (branche `version-16`), lus
dans l'image même : le clone `_ressources/frappe` est sur `develop`, où les
numéros de ligne diffèrent. Les autres chemins sont ceux des clones de
`_ressources/`.

| Symptôme | Cause | Correctif |
|---|---|---|
| Le conteneur `proxy` sort au démarrage | Traefik v3.8 refuse les routeurs et services passés en arguments de ligne de commande | route déclarée dans un fichier de configuration dynamique, créé par Compose |
| `bench execute` refuse le `Social Login Key` | le document JSON était passé sur plusieurs lignes dans `--kwargs` | `create-client-site.sh` l'échappe en une seule chaîne JSON |
| `pip check` signale que `litellm 1.103.2` exige `openai<3.0.0` | `bench init` installe les dépendances app par app : `openai-agents` (raven) fait monter `openai` en 3.x | une passe unique de `pip install` sur toutes les apps, qui impose un ensemble cohérent ; `pip check` arrête le build sinon |
| `bench` affiche `Scheduler is disabled` ; aucune tâche planifiée ne tourne | un site Frappe v16 est créé planificateur désactivé | le script l'active |
| Keycloak répond `400 Invalid parameter: redirect_uri` | l'URI de redirection perdait son port : Frappe la construit sur l'en-tête `Host`, que nginx transmettait sans port | `host_name` dans le site, et `$http_host` dans le template nginx |
| Après la connexion, le navigateur part sur `http://client1.localhost/lms/courses`, sans port | `sanitize_redirect` rend absolu le paramètre `redirect-to` à partir du même en-tête `Host` (`frappe/www/login.py:233`) | `$http_host` dans le template nginx |
| Avec `block_endpoints`, le rappel Keycloak est refusé en `403` | la liste `ALLOWED_PATHS` de lms est périmée | `allowed_custom_endpoints` (section 4) |
| Une redirection vers `/api/method/…login_via_keycloak` ne mène pas à Keycloak (417) | c'est l'adresse de retour, qui attend un `code` et un `state` ; l'adresse de départ contient un jeton calculé par Frappe | l'app `fidfh_sso` calcule l'adresse de départ (section 4) |
| `/login` répond `500` dès l'installation de `fidfh_sso` | `frappe.Redirect`, levée hors du rendu d'une page, devient une page d'erreur ; Werkzeug 3 n'a plus de classe de redirection | une `HTTPException` de Werkzeug portant une réponse 302 toute faite |
| Après une déconnexion, un passage sur `/login` reconnecte l'utilisateur sans mot de passe | Frappe ne ferme pas la session Keycloak ; la redirection directe repart vers Keycloak, qui renvoie un code | un cookie de 60 s après la déconnexion : `/login` et `/` affichent leur page (section 4) |
| Le build échoue : « No file/folder found for module fidfh_sso » | `COPY` aplati un dossier donné parmi plusieurs sources : le paquet se retrouvait à la racine de l'app | le paquet est copié à part, puis `pyproject.toml` et `README.md` |
| Les tests de l'app passent un par un, pas ensemble | le lanceur de tests de Frappe ne remet pas la base à zéro entre deux méthodes | fixtures créées une fois par classe, utilisateur neuf à chaque test |
| `create-client-site.sh` s'arrête à l'étape des rôles | en v16, `frappe.db.exists` prend `dt` et `dn`, et `frappe.parse_json` n'existe plus | `dt` et `dn`, et `json.loads` |
| « backend sans réponse après son relancement », alors qu'il répond | sous `MSYS_NO_PATHCONV=1`, le `curl.exe` natif ne peut pas ouvrir `/dev/null` (code 23) | la sortie part dans une redirection du shell ; `--fail` exige une réponse 2xx |
| La première connexion après `create-client-site.sh` ne synchronisait pas les rôles | les processus web gardent `site_config.json` en mémoire 60 s | le script relance le conteneur `backend` avant de rendre la main |
| Keycloak répond « Missing parameter: response_type » | rauth n'ajoute que `client_id` à l'adresse d'autorisation ; `response_type` vient du champ `auth_url_data` de la clé, vide par défaut | la clé réglée par l'app porte `response_type=code`, et l'app en ajoute un à une adresse qui en manque |
| Une boucle de redirection entre le site et Keycloak | un retour de Keycloak sans session, ou une déconnexion alors que Keycloak reste connecté, repart aussitôt | 302 seulement, et deux cookies de courte durée (section 4) |
| La clé « keycloak » était réécrite à chaque migrate | le champ `client_secret` d'un document chargé est une suite d'étoiles : Frappe range le secret dans sa table `__Auth` | la comparaison passe par `get_password` |
| `create-client-site.sh` s'arrête : l'environnement du conteneur diffère de `.env` | `.env` modifié sans `docker compose up -d` : le conteneur garde ses anciennes variables | le script contrôle avant de créer le site, sans afficher de valeur |
| Tout rebuild échoue : « unterminated `s' command » | le dernier délimiteur du `sed` du template nginx avait disparu du `Containerfile` après le dernier build réussi | délimiteur rétabli, et build rejoué avec le tag (section 1) |

## 8. Validation du 2026-12-09

Sur Kiri, avec le Keycloak de test, et deux images le même jour, du même code
pour Frappe (16.64.0) et pour `fidfh_sso` (0.3.0) :

- La première, construite depuis la branche `version-16`
  (`b3e320f9fa64`, gardée sous `frappe-dmz:before-tag`). En partant de zéro :
  `docker compose down -v`, `up -d` en 52 s, `create-client-site.sh client1` en
  90 s ; puis la même série après qu'`init-env.sh --force` a renouvelé tous les
  secrets : 17 s et 85 s, même résultat. Un second site, `client2`, a été créé
  par le script (82 s). Le parcours principal, la déconnexion et le
  contournement ont été rejoués dans un navigateur.
- La seconde, construite depuis le tag `v16.64.0` (`a96b2164ecaa`, l'image
  `frappe-dmz:local` actuelle, 851 s). `up -d` recrée la pile en 17 s, puis
  `bench migrate` passe sans erreur sur les deux sites existants.

La batterie, `../fidfh-infra/tests/maquette/check-all.sh` (2 min 30), passe ses
115 contrôles sur la seconde image ; elle en passait 105 sur la première.

Vérifié :

- Build complet : 14 minutes avec le tag (851 s), une quinzaine à froid (le
  cache du builder ne survit pas à l'arrêt de Kiri). Dans l'image, `pip check`
  est propre, le paquet `fidfh_sso` compile, ses modules s'importent, et le
  template nginx contient `$http_host` dans ses deux directives. Construit sans
  `NGINX_HOST_WITH_PORT`, le stade `base` garde le template amont : c'est la
  forme de production, dont l'image complète n'a pas été construite.
- 12 services : 11 en marche, `configurator` terminé avec le code 0, `db` et
  `keycloak-test` sains, aucun redémarrage.
- `http://client1.localhost:8080` : `/api/method/ping`, `/lms`, `/lms/courses`
  et `/raven` répondent 200, `/app` redirige, socket.io accepte la poignée de
  main.
- `/` et `/login` répondent 302 vers Keycloak (`HEAD` compris), avec un jeton
  `state` neuf, `response_type=code`, un `redirect_uri` qui porte le port, le
  bon `client_id` et aucun `:8000`. Les `POST` ne sont pas touchés. Les cinq
  hooks de `fidfh_sso` sont enregistrés sur le site.
- `/login?no_sso=1` et `/?no_sso=1` répondent 200 ; `/login?no_sso=1` est la
  page de connexion de Frappe, sans formulaire de mot de passe ni lien e-mail,
  avec le bouton Keycloak. `/api/method/ping`, un asset et un visiteur connecté
  ne sont jamais redirigés.
- Connexion par mot de passe refusée (401), même avec le bon mot de passe
  `Administrator`.
- Inscription locale fermée : `/signup` répond 404 ; `/login?no_sso=1` affiche
  « Signup Disabled », sans formulaire ; les fonctions d'inscription de Frappe
  et de LMS refusent (417) et ne créent aucun compte.
- Clé de connexion : `base_url`, `client_id` et le secret sont ceux de
  l'environnement du conteneur `backend` (secret contrôlé sans être affiché) ;
  `auth_url_data` porte `response_type=code`. Un second passage de
  `fidfh_sso.setup_oidc.setup` n'écrit rien, un vrai `bench migrate` non plus :
  la clé garde sa date de modification.
- Flux OpenID Connect simulés par curl, puis rejoués dans un navigateur :
  - départ direct, avec `redirect-to=/lms/courses` : retour sur cette page ;
  - départ direct, sans cible : retour sur `/lms` ;
  - départ par le bouton de `/login?no_sso=1` ;
  - cible sur un autre site : ramenée sur `/desk` ;
  - retour de Keycloak sans que la session s'ouvre : `/` et `/login` s'affichent
    au lieu de repartir, il n'y a pas de boucle.

  Le compte est créé au premier login.
- Dans un navigateur : `/` en visiteur mène au formulaire Keycloak ; après la
  connexion, le navigateur est sur `/lms/` ; connecté, `/` s'affiche et
  `/login` renvoie à l'accueil ; après « Log out » dans LMS, `/` et `/login`
  s'affichent sans reconnecter.
- Rôles : dès cette première connexion, le groupe Keycloak `lms-student` de
  l'utilisateur de test lui donne le Role Profile « FIDFH Student », et ses
  rôles sont exactement ceux du profil, soit `LMS Student` (section 4).
- Les 57 tests de `fidfh_sso` passent (`bench run-tests --app fidfh_sso`) : 36
  sur le site, 21 sans Frappe. Ils restituent la clé « keycloak » du site et ne
  laissent aucun rôle de test dans la base.
- Déconnexion : `/login` et `/` affichent leur page pendant une minute, puis
  le départ direct reprend. Le bouton Keycloak, lui, reconnecte sans mot de
  passe tant que la session Keycloak reste ouverte (section 4).
- Planificateur : des tâches planifiées s'exécutent, aucune en échec.
- Aucune erreur dans les journaux des services Frappe ni dans l'Error Log du
  site ; aucun avertissement du Keycloak de test sur le client.
- Un second site client : `create-client-site.sh client2` va au bout (82 s), sa
  clé de connexion porte sa propre adresse, `/` et `/login` partent vers
  Keycloak. Le premier site répond toujours.
- Montée d'image : sur les deux sites existants, `bench migrate` passe sans
  erreur et exécute les hooks `after_migrate` ; la clé de connexion garde sa
  date de modification.
- Modèle sans secret : les cinq secrets de `.env.example` sont vides, et
  `docker compose config` s'arrête sur chacun en le nommant. La batterie a été
  rejouée après ce changement, avec le `.env` réel.

Non testé :

- TLS, et un Keycloak réel (HTTPS, nom DNS, groupes et Role Profile réels).
- La connexion complète d'un second site : le realm de test ne déclare que
  l'URI de `client1.localhost`.
- Le retrait d'un groupe Keycloak sur une vraie connexion (couvert par les
  tests unitaires de l'app).
- L'ajout de `fidfh_sso` par `apps.json` : l'app entre par le contexte de build,
  et cette voie exigerait en plus un dépôt public (section 1).
- L'usage fonctionnel de payments, raven et lms (création de cours, vidéo,
  e-mails).
- Un navigateur sur l'image construite depuis le tag : les flux y sont simulés
  par curl (section 4). Le parcours dans un navigateur date de l'image
  précédente.
- L'image complète de production, sans `NGINX_HOST_WITH_PORT` : seul son stade
  `base` a été construit.
- La déconnexion unique (« single logout ») : Frappe ne ferme pas la session
  Keycloak.

## 9. En production : derrière le Caddy de la DMZ

La pile est la même, sans son routeur local. `compose.caddy.yaml` s'ajoute à
`compose.yaml` sur la VM Frappe (`10.30.0.20`) :

```bash
docker compose -f compose.yaml -f compose.caddy.yaml up -d
./create-client-site.sh lms        # le site lms.fidfh.org
```

- Le nginx Frappe publie son port sur l'adresse de la VM
  (`FRAPPE_BIND_ADDRESS`), en HTTP : le TLS est terminé par le Caddy, et le
  pare-feu ne laisse arriver ce port que depuis lui. L'en-tête `Host` arrive
  intact, donc le site est toujours choisi par son nom.
- L'adresse du visiteur vient du Caddy (`UPSTREAM_REAL_IP_ADDRESS`), qui lui
  en envoie une seule, la bonne, même derrière Cloudflare.
- `SSO_SITE_URL` (vide dans la maquette) règle `host_name` à chaque migrate.
- `create-client-site.sh` attend le retour du backend depuis le conteneur, sur
  son port local : l'adresse publique du site n'y est pas forcément joignable.
- Le patch du template nginx (`$http_host`, section 6) ne sert qu'aux ports
  autres que 80 et 443 : il est sans effet ici.

Les valeurs de `.env` pour ce mode, le Caddy, Keycloak et le DNS sont dans
`../fidfh-infra/README.md`.

Pour basculer la maquette d'un mode à l'autre, arrêter d'abord la pile
(`docker compose … down`, sans `-v`) : le routeur local et le port publié
gardent le même port.

Éprouvé en local, en HTTP : pile sans Traefik, `/` et `/login` en 302,
`/login?no_sso=1` en 200. Pas éprouvé : la même pile derrière le vrai Caddy,
en HTTPS.
