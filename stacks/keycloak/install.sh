#!/usr/bin/env bash
#
# Keycloak Public — installation et mise à jour de la pile, en root DANS la VM
# (rôle « keycloak », par scripts/role.sh ; répertoire /opt/fidfh/keycloak).
#
#   1. .env : adresses et noms calculés, secrets tirés au hasard s'ils manquent ;
#   2. image Keycloak optimisée construite sur la VM, pile levée ;
#   3. realm, clients, groupes, utilisateur de test (service keycloak-config) ;
#   4. secrets des clients SSO déclarés pour les applications (export).
#
# Aucun secret n'est affiché. Idempotent.

. /opt/fidfh/common/lib.sh

PILE=keycloak
FIDFH_A_GARDER=keycloak-config
export FIDFH_A_GARDER

etape "Keycloak Public ($(fidfh_fqdn id)) : préparation du .env"
env_init
env_set KC_HOSTNAME "https://$(fidfh_fqdn id)"
env_set KEYCLOAK_BIND_ADDRESS "$FIDFH_IP"
env_set KC_PROXY_TRUSTED_ADDRESSES "$(fidfh_ip proxy)"
env_set KEYCLOAK_REALM fidfh-public
env_set KEYCLOAK_CLIENTS "frappe_public drupal_extranet"
env_set CLIENT_frappe_public_REDIRECT_URIS "[\"https://$(fidfh_fqdn formations)/*\",\"https://$(fidfh_fqdn chat)/*\",\"https://$(fidfh_fqdn visio)/*\"]"
env_set CLIENT_frappe_public_WEB_ORIGINS "[\"https://$(fidfh_fqdn formations)\",\"https://$(fidfh_fqdn chat)\",\"https://$(fidfh_fqdn visio)\"]"
env_set CLIENT_drupal_extranet_REDIRECT_URIS "[\"https://$(fidfh_fqdn extranet)/*\"]"
env_set CLIENT_drupal_extranet_WEB_ORIGINS "[\"https://$(fidfh_fqdn extranet)\"]"
env_set KEYCLOAK_GROUPS "lms-student formations"
for cle in KC_DB_ROOT_PASSWORD KC_DB_PASSWORD KEYCLOAK_ADMIN_PASSWORD \
	CLIENT_frappe_public_SECRET CLIENT_drupal_extranet_SECRET; do
	env_secret "$cle"
done
if [ "$FIDFH_ENV" = test ]; then
	env_set KEYCLOAK_TEST_USERNAME alice
	env_set KEYCLOAK_TEST_GROUPS "/lms-student /formations"
	env_secret KEYCLOAK_TEST_PASSWORD
else
	env_set KEYCLOAK_TEST_USERNAME ""
	# En production, personne ne peut encore se connecter (les applications n'ont
	# que la connexion par Keycloak, la console d'administration aussi) : un
	# compte d'amorçage est créé dans le realm par configure-realm.sh — son mot
	# de passe, tiré ici, est rangé dans ce .env (0600) et repris par la feuille
	# des identifiants. Le vrai compte de l'administrateur, avec son adresse, se
	# crée ensuite dans la console, par le VPN.
	env_set KEYCLOAK_AMORCAGE_USERNAME bastien
	env_secret KEYCLOAK_AMORCAGE_PASSWORD
fi
echo "  .env prêt"

etape "Image Keycloak optimisée et démarrage de la pile"
docker compose build --quiet 2>&1 | tail -n 5 || true
compose_up
wait_healthy 600 || { docker compose ps --all >&2; docker compose logs --tail 40 keycloak >&2; die "Keycloak ne devient pas sain"; }

etape "Réglage du realm, des clients et des groupes (keycloak-config)"
n=0
until [ "$(docker inspect -f '{{.State.Status}}' "fidfh-$PILE-keycloak-config-1" 2>/dev/null)" = exited ]; do
	n=$((n + 1))
	[ "$n" -lt 36 ] || { docker compose logs --tail 30 keycloak-config >&2; die "keycloak-config ne se termine pas"; }
	sleep 5
done
code=$(docker inspect -f '{{.State.ExitCode}}' "fidfh-$PILE-keycloak-config-1")
if [ "$code" != 0 ]; then
	docker compose logs --tail 40 keycloak-config >&2
	die "keycloak-config a échoué (code $code)"
fi
docker compose logs --no-color --tail 20 keycloak-config 2>/dev/null | /usr/bin/grep -E 'realm|client|mapper|groupe|utilisateur' || true

etape "Secrets des clients, déclarés pour les applications"
# Lu du .env de cette pile, écrit sans valeur vide, en 0600, jamais affiché.
umask 077
{
	echo "SSO_PUBLIC_FRAPPE=$(env_get CLIENT_frappe_public_SECRET)"
	echo "SSO_PUBLIC_DRUPAL=$(env_get CLIENT_drupal_extranet_SECRET)"
} > /opt/fidfh/.secrets-export.env
[ -n "$(env_get CLIENT_frappe_public_SECRET)" ] && [ -n "$(env_get CLIENT_drupal_extranet_SECRET)" ] ||
	die "secrets de clients vides : export refusé"
echo "  exportés : SSO_PUBLIC_FRAPPE, SSO_PUBLIC_DRUPAL"

etape "Contrôles"
url="http://$FIDFH_IP:8080/realms/$(env_get KEYCLOAK_REALM)"
code=$(code_http "$url/.well-known/openid-configuration")
[ "$code" = 200 ] && ok "realm joignable par le proxy ($FIDFH_IP:8080, code 200)" || ko "realm injoignable (code $code)"
if corps -o /tmp/kc-oidc.json "$url/.well-known/openid-configuration"; then
	/usr/bin/grep -q "\"issuer\":\"https://$(fidfh_fqdn id)/realms/" /tmp/kc-oidc.json &&
		ok "émetteur des jetons : https://$(fidfh_fqdn id)/realms/$(env_get KEYCLOAK_REALM)" ||
		ko "émetteur inattendu dans la découverte OpenID"
else
	ko "documentation de découverte OpenID illisible"
fi
rm -f /tmp/kc-oidc.json
wait_healthy 60 >/dev/null 2>&1 && ok "conteneurs sains (base, Keycloak)" || ko "conteneurs non sains"
fidfh_resume
echo "== Keycloak Public installé : https://$(fidfh_fqdn id)"
