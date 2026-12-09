#!/usr/bin/env bash
#
# Proxy de la DMZ — installation et mise à jour de la pile, en root DANS la VM
# (rôle « proxy », par scripts/role.sh ; répertoire /opt/fidfh/proxy).
#
#   1. .env : noms publics et adresses en amont calculés, plages, jeton
#      Cloudflare apporté par l'hôte (DNS-01 du certificat joker) ;
#   2. pile levée, certificat joker demandé ;
#   3. contrôles.
#
# Aucun secret n'est affiché. Idempotent.

. /opt/fidfh/common/lib.sh

etape "Proxy de la DMZ : préparation du .env"
fidfh_secrets_partages
env_init
for paire in "FQDN_ID:id" "FQDN_EXTRANET:extranet" "FQDN_FORMATIONS:formations" \
	"FQDN_CHAT:chat" "FQDN_VISIO:visio" "FQDN_SFU:sfu" "FQDN_VPN:vpn"; do
	env_set "${paire%%:*}" "$(fidfh_fqdn "${paire#*:}")"
done
env_set KEYCLOAK_UPSTREAM "$(fidfh_ip keycloak):8080"
env_set DRUPAL_UPSTREAM "$(fidfh_ip drupal):8080"
env_set FRAPPE_UPSTREAM "$(fidfh_ip frappe):8080"
env_set SFU_UPSTREAM "$(fidfh_ip sfu):3000"
env_set VPN_UPSTREAM "$(fidfh_ip vpn-dmz):8080"
env_set RESEAUX_INTERNES "$(fidfh_ip proxy | cut -d. -f1-3).0/24 $(fidfh_ip monitoring | cut -d. -f1-3).0/24"
env_set KEYCLOAK_ADMIN_CIDRS 100.64.0.0/10
if [ -z "${CF_API_TOKEN:-}" ]; then
	die "CF_API_TOKEN manque : poser le jeton Cloudflare (portée DNS:Edit de la zone fidfh.org) dans /root/fidfh/secrets/$FIDFH_ENV/cloudflare.env sur l'hôte, puis relancer role.sh proxy $FIDFH_ENV"
fi
env_set CF_API_TOKEN "$CF_API_TOKEN"
unset CF_API_TOKEN
echo "  .env prêt"

etape "Démarrage de Caddy et demande du certificat joker *.fidfh.org (DNS-01)"
docker compose pull --quiet 2>/dev/null || docker compose pull
compose_up
wait_healthy 180 || { docker compose logs --tail 40 >&2; die "Caddy ne devient pas sain"; }
n=0
until docker compose logs --no-color caddy 2>/dev/null | /usr/bin/grep -q 'certificate obtained successfully'; do
	n=$((n + 1))
	if [ "$n" -ge 36 ]; then
		docker compose logs --no-color --tail 30 caddy >&2
		die "le certificat joker n'a pas été obtenu en 3 min (jeton Cloudflare, zone, ou DNS-01)"
	fi
	sleep 5
done
echo "  certificat joker obtenu"

etape "Contrôles"
requete "http://127.0.0.1:80/" -o /dev/null -w '%{http_code}\n' 2>/dev/null | /usr/bin/grep -qx '308\|301\|302' &&
	ok "HTTP renvoyé vers HTTPS (port 80)" || ko "pas de redirection HTTP → HTTPS sur le port 80"
code=$(requete "https://$(fidfh_fqdn id)/realms/fidfh-public/.well-known/openid-configuration" -o /dev/null -w '%{http_code}' --resolve "$(fidfh_fqdn id):443:127.0.0.1" 2>/dev/null)
[ -n "$code" ] && [ "$code" != 000 ] && ok "TLS du joker servi pour $(fidfh_fqdn id) (code $code)" || ko "pas de réponse TLS pour $(fidfh_fqdn id)"
fidfh_resume
echo "== Proxy de la DMZ installé : $(for app in id extranet formations chat visio vpn; do printf '%s ' "$(fidfh_fqdn "$app")"; done)"
