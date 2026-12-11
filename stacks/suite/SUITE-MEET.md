# Pile Suite : la visio (Frappe Suite Meet) et son SFU

La visio est celle de Frappe Suite (`_ressources/suite`). Elle vit dans sa propre pile,
`stacks/suite`, sur la même VM que la pile Frappe : rôle « frappe » (zone publique, site
`test-visio.fidfh.org` en test), rôle « frappe-int » (zone interne, site `test-suite.fidfh.org`,
sa visio sous `…/meet`).

## Pourquoi une pile à part

Suite v0.1.0 (publication du 2 décembre 2026) importe `frappe.storage`, un module que la
branche de développement de Frappe a seul — par exemple `_ressources/suite/suite/composition/security_headers.py:66`
et `_ressources/suite/suite/drive/patches/cleanup/attachments.py:6`. Sur la branche stable (v16),
`bench new-site --install-app suite` échoue : `ModuleNotFoundError: No module named 'frappe.storage'`
(vu au rodage le 2026-12-11). La pile Suite a donc sa propre image, `fidfh-suite` (cible
`backend_suite` de `images/frappe/Containerfile`) : Frappe de développement, épinglé par commit
(`FRAPPE_COMMIT_SUITE`, `.github/workflows/images-frappe.yml`) — celui de la publication de Suite.
L'image de la branche stable ne porte plus Suite.

**Conséquence assumée** : la visio repose sur une version de développement de Frappe, sans
publication stable de son module de stockage à ce jour. À la première publication stable qui le
contient, ré-épingler l'image sur elle. Si la visio déçoit, Jitsi Meet reste le repli approuvé.

## Ce que la pile partage, et ce qui lui est propre

- **Partagé avec la pile Frappe** (`stacks/frappe`) : les deux fichiers Compose — `install.sh` les
  recopie dans `/opt/fidfh/suite` à chaque passage —, le script `create-site.sh` (appelé avec
  `FIDFH_BENCH_DIR` pointant sur le dossier de la pile Suite), le client Keycloak de la zone et
  son secret, l'inverseur de proxy de la zone.
- **Propre** : le `.env` (image, port publié **8090**, site), le projet Compose `fidfh-suite`, donc
  les conteneurs, les volumes (le site, sa base) et le réseau.

Ordre des passes de `role.sh` sur la VM (`fidfh_piles`, `stacks/common/lib.sh`) : `frappe`, puis
`sfu` (zone interne seulement), puis `suite`.

## Réglages du site — faits par `create-site.sh` (étape 6), personne ne les écrit à la main

Deux clés du `site_config.json` du site (`_ressources/suite/suite/meet/utils/sfu_config.py:8-16`).
Aucune variable d'environnement à donner aux conteneurs Frappe : Frappe ne lit sa configuration
dans l'environnement que pour `FRAPPE_DB_*` et `FRAPPE_REDIS_*` (`_ressources/frappe/frappe/config.py:74-92`).

- `sfu_server_url` : origine publique **en https**, sans chemin ni barre finale (`SFU_URL` du
  `.env`). En https, le navigateur joint `wss://<origine>/socket.io` et ignore `sfu_server_port` ;
  en http, il ouvrirait `ws:`, refusé par une page https
  (`frontend/src/apps/meet/utils/SFUClient.ts:545-561`).
- `sfu_secret` : signe les jetons des participants (HS256, `suite/meet/api/meeting.py:57-89`) ; le
  SFU les vérifie avec `JWT_SECRET` (`suite/meet/sfu-server/src/server/AuthManager.ts:54`). Il va
  de l'environnement du conteneur au site sans s'afficher. `get_sfu_config` reste 5 minutes en cache
  Redis (`sfu_config.py:8`) : d'où le `clear-cache` du script, puis le relancement du backend.

## Secret partagé : `SFU_SECRET`

`stacks/sfu/install.sh` le tire au hasard (`env_secret`, 48 caractères hexadécimaux), le garde dans
le `.env` de la pile `sfu` et l'écrit dans `/opt/fidfh/.secrets-export.env` (0600).

- **Zone publique** : le SFU a sa VM (rôle `sfu`). `role.sh sfu` rapporte le secret sur l'hôte, qui
  l'apporte à la VM Frappe dans `/opt/fidfh/.secrets.env` (`fidfh_secrets_partages`). Ordre :
  `role.sh sfu`, puis `role.sh frappe`. Une VM `sfu` refaite tire un autre secret : refaire
  `role.sh frappe`.
- **Zone interne** : le SFU tourne sur la VM Frappe interne elle-même (pile `sfu` en mode interne,
  `FIDFH_ROLE=frappe-int`). Le secret est lu dans le même passage, depuis le fichier d'export.

## Réseau exigé par le navigateur

- **Ni STUN, ni TURN, ni repli TCP** : le client ne déclare aucun serveur ICE
  (`frontend/src/apps/meet/utils/media/TransportManager.ts:190-201`) et le SFU coupe TCP
  (`suite/meet/sfu-server/src/config.ts:320-323`). Le flux part en UDP, directement, vers
  `WEBRTC_ANNOUNCED_IP:40000-40003` (un port par worker, `config.ts:247-258,296-300`). 3478
  n'appartient à personne : un serveur TURN n'est ni fourni ni configurable. Un réseau qui bloque
  l'UDP sortant n'a ni image ni son.
- **Publique** : `test-sfu.fidfh.org` → 213.246.57.151, sans proxy Cloudflare. Caddy de la DMZ :
  `test-sfu.fidfh.org { reverse_proxy 10.30.0.105:3000 }` (WebSockets sans réglage). Média : UDP
  40000 à 40003 traduits par l'hôte Proxmox vers la VM du SFU (`stacks/sfu/compose.yaml`).
- **Interne** : le nom `test-sfu-interne.fidfh.org` n'existe que dans le résolveur du VPN ; l'inverseur
  de la VM VPN le relaie vers la signalisation (TCP 3000) de la VM Frappe interne. Le média part vers
  l'adresse interne de cette VM (annoncée par le SFU), atteignable des seuls pairs du VPN à travers la
  VM du VPN (`fidfh_input_udp`, rôle `frappe-int`).
- **Invités** : `/meet/<salle>` (`_ressources/suite/suite/hooks.py:39-40`). En zone publique, ce seul
  chemin reste ouvert au visiteur (`SSO_OPEN_PATHS_VISIO`) ; en zone interne, aucun ne l'est : un
  invité extérieur n'entre pas. Sans « Allow Guest Access », le client renvoie vers
  `/login?redirect-to=/meet/<salle>` (`frontend/src/apps/meet/pages/Meeting.vue:1111`).

## Après modification d'un réglage

Rien à faire à la main : `role.sh frappe test` (ou `frappe-int`, `frappe` en production) relit le
`.env`, remet les deux clés du site et vide le cache.
