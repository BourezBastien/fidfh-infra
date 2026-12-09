# Tests

Ce qui éprouve les fichiers de ce dépôt, et la pile assemblée. Chaque script
écrit une ligne par contrôle, et rend un code non nul si l'un d'eux échoue.

| Test | Ce qu'il éprouve | Il faut | Durée |
|---|---|---|---|
| `maquette/check-all.sh` | la maquette Frappe assemblée : départ vers Keycloak, clé de connexion, rôles, boucles, tests de `fidfh_sso` | la maquette en marche avec son Keycloak de test, son site créé | quelques minutes |
| `caddy-chain/chain.sh` | les règles du `caddy/Caddyfile` : adresse du visiteur, en-têtes transmis, console réservée | Docker, les ports 8288 et 8289 libres | moins d'une minute |
| `keycloak-local.sh` | la pile `keycloak/` : image optimisée, realm, client, second passage sans changement | Docker, le port 8280 libre, des secrets dans l'environnement | environ deux minutes |
| `dns/test_cloudflare_dns.py` | le script DNS contre une API simulée | Python 3 | secondes |

Les tests unitaires de l'app (57) sont dans son propre dépôt :
`fidfh_sso/README.md`, « Tests ».

## La maquette assemblée

```bash
fidfh-infra/tests/maquette/check-all.sh
```

La pile se pilote depuis `stacks/frappe` de ce dépôt (variable
`MAQUETTE` pour en indiquer un autre dossier), et le site testé est `client1.localhost`
(variable `SITE`). `IMAGE` fixe l'identifiant de l'image attendu.

La batterie passe par des flux en curl, sans navigateur : les cookies `Secure`
que Keycloak pose sur `*.localhost` sont renvoyés à la main (`oidc-flow.sh`,
`logout-test.sh`, `loop-test.sh`). Elle écrit ses pages et ses en-têtes dans un
dossier temporaire, effacé à la fin (`KEEP=1` pour le conserver). Les
identifiants de l'utilisateur de test viennent du `.env` de la maquette et ne
s'affichent pas. Elle règle `allow_tests` à 1 sur le site : à ne lancer que sur
un site de test.

## Le Caddyfile, en chaîne

```bash
fidfh-infra/tests/caddy-chain/chain.sh
```

Trois Caddy, l'image de la pile : `cf` tient le rôle de Cloudflare et ajoute
`CF-Connecting-IP`, `edge` celui du Caddy de la DMZ, `echo` celui des
applications, en répondant ce qu'il a reçu. `edge` reçoit le vrai `Caddyfile`,
où seuls les trois noms de site sont remplacés par des noms de test servis en
HTTP. Si le `Caddyfile` change de noms de site, le script s'arrête et demande
à être mis à jour.

Le test couvre ce que `caddy validate` laisse passer : une variable inexistante,
un ordre de directives. Il vérifie que l'application reçoit une seule adresse du
visiteur, la bonne, même derrière « Cloudflare » ; que le nom du site et le
protocole demandés passent intacts ; qu'un visiteur direct ne peut forger
aucun de ces en-têtes ; que la console d'administration répond aux adresses
autorisées et refuse les autres.

## Keycloak, sur la boucle locale

```bash
for variable in KC_DB_ROOT_PASSWORD KC_DB_PASSWORD KEYCLOAK_ADMIN_PASSWORD KEYCLOAK_CLIENT_SECRET; do
	export "$variable=$(openssl rand -hex 12)"
done
export KEYCLOAK_ADMIN_USERNAME=admin
fidfh-infra/tests/keycloak-local.sh
```

Des valeurs au hasard suffisent : rien n'est conservé. Le script lit ses
secrets dans l'environnement, comme la pile lit ceux de sa VM, et n'en écrit
aucun. Il tire l'image, attend Keycloak, lit le compte rendu du réglage du
realm, contrôle l'émetteur annoncé et le secret du client, rejoue un `up` et
vérifie que le second passage ne crée rien, puis efface tout, base comprise.

## Le DNS

```bash
python3 -m unittest discover -s fidfh-infra/dns -p 'test_*.py'
```

Ou, depuis `dns/` : `python3 -m unittest test_cloudflare_dns`. Rien ne sort sur
le réseau : l'API est simulée. Contre Cloudflare pour de vrai, il faut le jeton
(`../README.md`, « Mise en service »).

## Ce qu'aucun test d'ici ne couvre

- Cloudflare et NetBird réels, l'émission des certificats : il faut les VM et
  le jeton.
- La pile Frappe derrière le vrai Caddy, en HTTPS.
- Un navigateur : les flux sont simulés. Le parcours a été rejoué à la main
  dans un navigateur le 2026-12-09
  (`../docs/maquette-runbook.md`, section 8).
