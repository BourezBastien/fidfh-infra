# Site Suite de la visio : le brancher sur le SFU

Le site Suite de la visio (`test-visio.fidfh.org`, VM `frappe`) ne garde du SFU (`stacks/sfu/`) que deux clés de son
`site_config.json` (`_ressources/suite/suite/meet/utils/sfu_config.py:8-16`). **Aucune variable d'environnement à donner
aux conteneurs Frappe** : Frappe ne lit sa configuration dans l'environnement que pour `FRAPPE_DB_*` et `FRAPPE_REDIS_*`
(`_ressources/frappe/frappe/config.py:74-92`). Chemins ci-dessous : sous `_ressources/suite/`.

## Réglages du site — VM `frappe`, en root, après `role.sh sfu`

    cd /opt/fidfh/frappe && (
      . /opt/fidfh/common/lib.sh && fidfh_secrets_partages && [ -n "${SFU_SECRET:-}" ] ||
        { echo "SFU_SECRET absent : lancer d'abord role.sh sfu" >&2; exit 1; }   # le secret ne s'affiche pas
      docker compose exec -T -e SFU_SECRET -e SITE="$(fidfh_fqdn visio)" \
        -e SFU_URL="https://$(fidfh_fqdn sfu)" backend bash -c '
        bench --site "$SITE" set-config sfu_server_url "$SFU_URL" &&
        bench --site "$SITE" set-config sfu_secret "$SFU_SECRET" &&
        bench --site "$SITE" clear-cache')

- `sfu_server_url` : origine publique **en https**, sans chemin ni barre finale. En https, le navigateur joint
  `wss://<origine>/socket.io` et ignore `sfu_server_port` ; en http, il ouvrirait `ws:`, refusé par une page https (`frontend/src/apps/meet/utils/SFUClient.ts:545-561`).
- `sfu_secret` signe les jetons des participants (HS256, `suite/meet/api/meeting.py:57-89`) ; le SFU les vérifie avec `JWT_SECRET`
  (`suite/meet/sfu-server/src/server/AuthManager.ts:54`). `get_sfu_config` reste 5 minutes en cache Redis (`sfu_config.py:8`) : d'où `clear-cache`.

## Secret partagé : `SFU_SECRET`

`stacks/sfu/install.sh` le tire au hasard (`env_secret`, 48 caractères hexadécimaux), le garde dans `/opt/fidfh/sfu/.env` et l'écrit dans
`/opt/fidfh/.secrets-export.env` (0600). `role.sh` le rapporte sur l'hôte puis l'apporte à la pile Frappe dans `/opt/fidfh/.secrets.env`, que lit
`fidfh_secrets_partages`. Ordre : `role.sh sfu` puis `role.sh frappe`. Une VM `sfu` refaite tire un autre secret : refaire les commandes ci-dessus.

## Réseau exigé par le navigateur

- **Ni STUN, ni TURN, ni repli TCP** : le client ne déclare aucun serveur ICE (`frontend/src/apps/meet/utils/media/TransportManager.ts:190-201`)
  et le SFU coupe TCP (`suite/meet/sfu-server/src/config.ts:320-323`). Le flux part en UDP, directement, vers `WEBRTC_ANNOUNCED_IP:40000-40003`
  (un port par worker, `config.ts:247-258,296-300`), ports traduits par l'hôte Proxmox (`stacks/sfu/compose.yaml`). 3478 n'appartient à personne :
  un serveur TURN n'est ni fourni ni configurable. Un réseau qui bloque l'UDP sortant n'a ni image ni son.
- DNS : `test-sfu.fidfh.org` → 213.246.57.151, sans proxy Cloudflare. Caddy de la DMZ : `test-sfu.fidfh.org { reverse_proxy 10.30.0.105:3000 }` (WebSockets sans réglage).
- Invités : `/meet/<salle>` (`suite/hooks.py:39-40`), que la redirection SSO ne reprend pas (`fidfh_sso/sso_redirect.py:13,53-54`) ; sans « Allow Guest Access »,
  le client renvoie vers `/login?redirect-to=/meet/<salle>` (`frontend/src/apps/meet/pages/Meeting.vue:1111`).
