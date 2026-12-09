# Piles FIDFH — contrat commun

Chaque service vit dans sa propre VM (Debian 13, disque chiffré), en Docker
Compose, sous `/opt/fidfh/<pile>/`. Tout est piloté depuis l'hôte Proxmox par
**une commande par machine** :

```
/root/fidfh/fidfh-infra/scripts/role.sh <rôle> test      # machines et noms de test
/root/fidfh/fidfh-infra/scripts/role.sh <rôle> prod      # production
```

`role.sh` : crée la VM si elle manque (fabrique), durcit la VM, copie
`stacks/common/` et `stacks/<pile>/` dans `/opt/fidfh/`, apporte les secrets
partagés, puis exécute `install.sh` dans la VM. Relancée, elle met à jour.

## Rôles et adresses (environnement de test)

| Rôle | VMID | Nom | Pont | Adresse | Applications |
|---|---|---|---|---|---|
| `proxy` | 101 | test-proxy | vmbr2 | 10.30.0.101 | inverseur de la DMZ (Caddy) |
| `keycloak` | 102 | test-keycloak | vmbr2 | 10.30.0.102 | `test-id.fidfh.org` (realm `fidfh-public`) |
| `frappe` | 103 | test-frappe | vmbr2 | 10.30.0.103 | `test-formations`, `test-chat`, `test-visio` |
| `drupal` | 104 | test-drupal | vmbr2 | 10.30.0.104 | `test-extranet.fidfh.org` |
| `sfu` | 105 | test-sfu | vmbr2 | 10.30.0.105 | SFU de la visio (UDP 40000-40003, 3478) |
| `vpn` | 201 | test-vpn | vmbr1 | 10.10.0.201 (+ 10.30.0.201 côté DMZ) | NetBird, Keycloak Interne (`fidfh-interne`), DNS interne |
| `frappe-int` | 202 | test-frappe-int | vmbr1 | 10.10.0.202 | `test-suite` (Suite, Raven interne) |
| `drupal-int` | 203 | test-drupal-int | vmbr1 | 10.10.0.203 | `test-intranet.fidfh.org` |
| `monitoring` | 204 | test-monitoring | vmbr1 | 10.10.0.204 | Prometheus, Grafana, Alertmanager |

En production, mêmes rôles, autres VMID et adresses (`stacks/common/lib.sh`,
fonction `fidfh_params`) et noms sans préfixe.

La table est dans `stacks/common/lib.sh` : `fidfh_ip <rôle>`, `fidfh_fqdn <app>`,
`fidfh_stack <rôle>` (l'intranet réutilise la pile `drupal`).

## Contenu d'une pile : `stacks/<pile>/`

- `compose.yaml` — `name: fidfh-<pile>` ; lit `.env` ; variables secrètes
  exigées par `${VAR:?message}` ; images officielles épinglées (version
  exacte) ; `restart: unless-stopped` ; un `healthcheck` par service ; un port
  publié seulement si un autre machine doit l'atteindre, et alors sur
  l'adresse de la VM (`${FIDFH_IP}:PORT:PORT`) et réservé à sa source dans
  `fidfh_docker_sources` (lib.sh).
- `.env.example` — toutes les valeurs non secrètes remplies pour le test ;
  secrets laissés vides ; un commentaire par variable.
- `install.sh` — exécuté en root **dans la VM**, répertoire courant
  `/opt/fidfh/<pile>`. Idempotent : le relancer met à jour.

  ```bash
  #!/usr/bin/env bash
  . /opt/fidfh/common/lib.sh
  fidfh_secrets_partages          # si la pile consomme un secret partagé
  env_init
  env_set CLE valeur              # valeurs calculées (adresses, noms)
  env_secret CLE                  # secret tiré au hasard s'il est vide
  compose_up
  wait_healthy 300 || { docker compose logs --tail 40 >&2; die "…"; }
  # … configuration d'après-démarrage, contrôles …
  ok "…"
  fidfh_resume
  ```

- `check.sh` — exécuté en root dans la VM, même répertoire : des contrôles
  seulement, rien de modifié ; un `ok` ou un `ko` par contrôle, puis
  `fidfh_resume` (sort en erreur si un contrôle a échoué).

## Secrets

- Propres à la pile : `env_secret` les tire au hasard dans la VM ; ils restent
  dans le `.env` (0600, disque chiffré). Jamais affichés, jamais dans Git.
- Partagés entre piles (secrets des clients SSO, connus de Keycloak **et** de
  l'application) : la pile qui les déclare (Keycloak Public, VPN/Keycloak
  Interne) les écrit dans `/opt/fidfh/.secrets-export.env` (lignes
  `NOM=valeur`) ; `role.sh` les rapporte sur l'hôte puis les apporte aux autres
  piles dans `/opt/fidfh/.secrets.env`. Une pile qui en a besoin s'en sert
  après `fidfh_secrets_partages`, et s'arrête avec un message clair s'ils
  manquent (« lancer d'abord role.sh keycloak »).

  - Keycloak Public (générés par `stacks/keycloak`) : `SSO_PUBLIC_FRAPPE`,
    `SSO_PUBLIC_DRUPAL`
  - Keycloak Interne (générés par `stacks/vpn`) : `SSO_INTERNE_FRAPPE`,
    `SSO_INTERNE_DRUPAL`, `SSO_INTERNE_GRAFANA`, et `SSO_INTERNE_NETBIRD` si
    NetBird en a besoin
- Aucun autre secret ne figure dans un dépôt, une sortie ou un journal.

## Règles d'écriture

1. **Context7 d'abord** : avant d'écrire la configuration d'une brique, on
   interroge Context7 sur chaque point employé (option, port, variable,
   syntaxe) et on consigne le résultat dans `docs/decisions.md`.
2. Sources officielles uniquement ; écart documenté par un commentaire.
3. Commentaires et messages en français ; fins de ligne LF.
4. Le pare-feu de la VM (`scripts/vm-hardening.sh`) laisse entrer SSH depuis
   l'hôte et la supervision, le port 9100 (node_exporter) depuis la
   supervision seulement, et réserve chaque port publié par Docker à sa
   source (`fidfh_docker_sources`). Une pile n'ouvre rien elle-même.
5. Les retours entre VM passent par les adresses des tables, pas par les noms
   publics ; les navigateurs, par les noms publics et l'inverseur de proxy.
