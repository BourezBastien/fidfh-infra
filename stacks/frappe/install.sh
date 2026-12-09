#!/usr/bin/env bash
#
# Pile Frappe — installation et mise à jour, en root DANS la VM (rôles
# « frappe » : formations, chat, visio ; « frappe-int » : suite), par
# scripts/role.sh ; répertoire /opt/fidfh/frappe).
#
#   1. .env : adresses calculées, secrets propres tirés au hasard, secret du
#      client SSO apporté par l'hôte (généré par keycloak, ou par vpn) ;
#   2. image tirée du registre, pile levée ;
#   3. un site par nom public (create-site.sh), connexion obligatoire par
#      Keycloak ;
#   4. contrôles : chaque site renvoie un visiteur non connecté vers Keycloak.
#
# Aucun secret n'est affiché. Idempotent : un site existe n'est pas recréé,
# ses réglages sont remis aux valeurs attendues.

. /opt/fidfh/common/lib.sh

if [ "$FIDFH_ROLE" = frappe-int ]; then
	INTERNE=1
else
	INTERNE=0
fi

etape "Pile Frappe ($FIDFH_ROLE) : préparation du .env"
fidfh_secrets_partages
env_init
env_set COMPOSE_FILE "compose.yaml:compose.caddy.yaml"
env_set CUSTOM_IMAGE ghcr.io/bourezbastien/fidfh-frappe
env_set CUSTOM_TAG v16.64.0
env_set PULL_POLICY missing
env_set HTTP_BIND_ADDRESS "$FIDFH_IP"
env_set FRAPPE_BIND_ADDRESS "$FIDFH_IP"
env_set HTTP_PUBLISH_PORT 8080
env_set NGINX_LISTEN_PORT 8080
env_set SITE_SUFFIX "$FIDFH_DOMAIN"
env_set SITE_SCHEME https
env_set KEYCLOAK_SIGNUPS Allow
env_set DISABLE_PASSWORD_LOGIN 1
env_set SSO_AUTO_REDIRECT 1
env_set SSO_ROLE_PROFILES '{"lms-student": "FIDFH Student"}'
if [ "$INTERNE" = 1 ]; then
	# Zone interne : l'inverseur est celui de la VM VPN, l'émetteur le Keycloak
	# Interne qu'elle porte.
	env_set UPSTREAM_REAL_IP_ADDRESS "$(fidfh_ip vpn)"
	env_set PROXY_IP "$(fidfh_ip vpn)"
	env_set KEYCLOAK_HOST "$(fidfh_fqdn vpn)"
	env_set KEYCLOAK_BASE_URL "https://$(fidfh_fqdn vpn)/auth/realms/fidfh-interne"
	env_set KEYCLOAK_CLIENT_ID frappe_interne
	secret=${SSO_INTERNE_FRAPPE:-}
	[ -n "$secret" ] || die "SSO_INTERNE_FRAPPE manque : lancer d'abord « role.sh vpn $FIDFH_ENV », puis « role.sh frappe-int »"
else
	env_set UPSTREAM_REAL_IP_ADDRESS "$(fidfh_ip proxy)"
	env_set PROXY_IP "$(fidfh_ip proxy)"
	env_set KEYCLOAK_HOST "$(fidfh_fqdn id)"
	env_set KEYCLOAK_BASE_URL "https://$(fidfh_fqdn id)/realms/fidfh-public"
	env_set KEYCLOAK_CLIENT_ID frappe_public
	secret=${SSO_PUBLIC_FRAPPE:-}
	[ -n "$secret" ] || die "SSO_PUBLIC_FRAPPE manque : lancer d'abord « role.sh keycloak $FIDFH_ENV », puis « role.sh frappe »"
fi
env_set KEYCLOAK_CLIENT_SECRET "$secret"
unset secret
env_secret DB_PASSWORD
env_secret ADMIN_PASSWORD
echo "  .env prêt"

etape "Image et démarrage de la pile"
docker compose pull --quiet 2>/dev/null || docker compose pull
compose_up
# La base doit être saine et le configurateur terminé : les sites en dépendent.
n=0
until docker compose exec -T backend grep -q db_host sites/common_site_config.json >/dev/null 2>&1; do
	n=$((n + 1))
	[ "$n" -lt 60 ] || { docker compose ps --all >&2; docker compose logs --tail 30 >&2; die "le configurateur ne termine pas"; }
	sleep 5
done
wait_healthy 180 >/dev/null || { docker compose ps --all >&2; die "des conteneurs de la pile ne tournent pas"; }
echo "  pile levée"

etape "Sites (connexion obligatoire par Keycloak)"
if [ "$INTERNE" = 1 ]; then
	SITES=("$(fidfh_fqdn suite)|suite raven")
else
	SITES=("$(fidfh_fqdn formations)|payments lms" "$(fidfh_fqdn chat)|raven" "$(fidfh_fqdn visio)|suite")
fi
for entree in "${SITES[@]}"; do
	nom=${entree%%|*}
	# shellcheck disable=SC2086
	bash ./create-site.sh "${nom%%.$FIDFH_DOMAIN}" ${entree#*|}
done
# Les processus web gardent la configuration d'un site en mémoire pendant 60 s :
# on les relance, les réglages s'appliquent dès maintenant.
docker compose restart -t 20 backend >/dev/null
n=0
until docker compose exec -T backend curl -s --fail -H "Host: ${nom%%|*}" http://127.0.0.1:8000/api/method/ping >/dev/null 2>&1; do
	n=$((n + 1))
	[ "$n" -lt 30 ] || die "backend sans réponse après son relancement"
	sleep 2
done

# --- Visio : le site Suite relié au serveur SFU -------------------------------
# Deux clés du site_config.json du site (stacks/frappe/SUITE-MEET.md) : l'origine
# publique du SFU et le secret qui signe les jetons des participants, généré
# par la pile sfu et apporté ici par l'hôte.
if [ "$INTERNE" = 0 ]; then
	etape "Visio : liaison du site Suite au SFU"
	if [ -n "${SFU_SECRET:-}" ]; then
		site_visio=$(fidfh_fqdn visio)
		sfu_url="https://$(fidfh_fqdn sfu)"
		docker compose exec -T backend bench --site "$site_visio" execute frappe.installer.update_site_config \
			--kwargs "{\"key\": \"sfu_server_url\", \"value\": \"$sfu_url\"}" >/dev/null
		docker compose exec -T backend bench --site "$site_visio" execute frappe.installer.update_site_config \
			--kwargs "{\"key\": \"sfu_secret\", \"value\": \"$SFU_SECRET\"}" >/dev/null
		docker compose exec -T backend bench --site "$site_visio" clear-cache >/dev/null
		ok "site $site_visio relié au SFU $sfu_url"
	else
		ko "SFU_SECRET manque : lancer « role.sh sfu $FIDFH_ENV », puis relancer « role.sh frappe $FIDFH_ENV »"
	fi
fi

etape "Contrôles"
for entree in "${SITES[@]}"; do
	nom=${entree%%|*}
	# Un visiteur non connecté demande la page d'accueil : il part vers Keycloak.
	reponse=$(curl -s -o /dev/null -m 30 -D - -H "Host: $nom" -H "X-Forwarded-Proto: https" "http://$FIDFH_IP:8080/")
	code=$(head -n 1 <<< "$reponse" | tr -d '\r' | awk '{print $2}')
	ou=$(awk 'tolower($1) == "location:" { print $2; exit }' <<< "$reponse" | tr -d '\r')
	if [ "$code" = 302 ] && [[ $ou == https://* ]]; then
		ok "$nom : non connecté → $ou"
	else
		ko "$nom : réponse inattendue (code $code, location « $ou »)"
	fi
done
fidfh_resume
echo "== Pile Frappe installée : $(for entree in "${SITES[@]}"; do printf '%s ' "${entree%%|*}"; done)"
