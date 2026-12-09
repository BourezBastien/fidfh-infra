#!/usr/bin/env bash
#
# La pile Keycloak de production (fidfh-infra/keycloak), sur la boucle locale :
# image optimisée, démarrage, réglage du realm et du client, second passage sans
# changement.
#
#   fidfh-infra/tests/keycloak-local.sh          # environ deux minutes
#
# Les secrets viennent de l'environnement, comme en production du .env de la
# VM. Pour un essai, des valeurs au hasard suffisent : la commande complète est
# dans tests/README.md. Aucun n'est écrit, et tout est effacé à la fin, base
# comprise.
#
# Il faut Docker et Compose v2, et le port 8280 libre sur la boucle locale.

set -uo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
STACK="$HERE/../keycloak"
PORT=8280
REALM=fidfh-public
CLIENT=frappe-dmz
NAME=fidfh-keycloak
FAIL=0

for variable in KC_DB_ROOT_PASSWORD KC_DB_PASSWORD KEYCLOAK_ADMIN_PASSWORD KEYCLOAK_CLIENT_SECRET; do
	[ -n "${!variable:-}" ] || {
		echo "erreur : $variable absent de l'environnement (des valeurs au hasard suffisent : tests/README.md)" >&2
		exit 2
	}
done
# Boucle locale seulement, sans proxy devant : émetteur annoncé.
export KC_HOSTNAME="http://localhost:$PORT"
export KC_PROXY_TRUSTED_ADDRESSES=127.0.0.1
export KEYCLOAK_ADMIN_USERNAME=${KEYCLOAK_ADMIN_USERNAME:-admin}

dc() { docker compose --env-file "$STACK/.env.example" -f "$STACK/compose.yaml" -f "$HERE/keycloak-local.override.yaml" "$@"; }

ok() {
	if [ "$2" = "$3" ]; then echo "ok    $1 : $3"; else echo "ECHEC $1 : attendu « $2 », obtenu « $3 »"; FAIL=1; fi
}
okd() {
	if [[ "$3" == *"$2"* ]]; then echo "ok    $1 : contient « $2 »"; else echo "ECHEC $1 : « $2 » absent de « $3 »"; FAIL=1; fi
}
# État et code de sortie du service qui règle le realm, une fois arrêté.
config_state() { docker inspect -f '{{.State.Status}} {{.State.ExitCode}}' "$NAME-keycloak-config-1" 2>/dev/null; }
wait_config() {
	local n=0
	until [[ "$(config_state)" == exited* ]]; do
		n=$((n + 1))
		[ "$n" -lt 40 ] || break
		sleep 3
	done
}
# Journal du réglage depuis un instant, sans la ligne de connexion. Un second
# « up » relance le même conteneur : sans cet instant, le journal porterait
# encore les lignes du premier passage.
LOG_SINCE=""
config_log() { docker logs ${LOG_SINCE:+--since "$LOG_SINCE"} "$NAME-keycloak-config-1" 2>&1 | /usr/bin/grep -v '^Logging in'; }

trap 'dc down -v >/dev/null 2>&1' EXIT
start=$(date +%s)
dc up -d --build >/dev/null 2>&1 || {
	echo "erreur : la pile ne démarre pas" >&2
	dc up -d --build
	exit 2
}
n=0
until [ "$(docker inspect -f '{{.State.Health.Status}}' "$NAME-keycloak-1" 2>/dev/null)" = healthy ]; do
	n=$((n + 1))
	[ "$n" -lt 40 ] || break
	sleep 3
done
echo "info  Keycloak sain en $(( $(date +%s) - start )) s"

echo "--- premier passage : tout est créé"
wait_config
ok "keycloak-config terminé" "exited 0" "$(config_state)"
LOG=$(config_log)
okd "realm" "realm $REALM : créé" "$LOG"
okd "client" "client $CLIENT : créé" "$LOG"
okd "mapper des groupes" "mapper groups : créé" "$LOG"
okd "flux standard seul" '"implicitFlowEnabled" : false' "$LOG"
okd "flux direct de mot de passe coupé" '"directAccessGrantsEnabled" : false' "$LOG"
ok "client confidentiel" '"publicClient":false' "$(/usr/bin/grep '"publicClient"' <<<"$LOG" | tr -d ' \n')"
ISSUER=$(curl -s "http://127.0.0.1:$PORT/realms/$REALM/.well-known/openid-configuration" | /usr/bin/grep -o '"issuer":"[^"]*"' | cut -d'"' -f4)
ok "émetteur annoncé = KC_HOSTNAME" "$KC_HOSTNAME/realms/$REALM" "$ISSUER"
# Le client n'a pas de compte de service : un secret juste est refusé pour ce
# motif-là, un secret faux pour le sien.
TOKEN=$(curl -s -d grant_type=client_credentials -d "client_id=$CLIENT" \
	--data-urlencode "client_secret=$KEYCLOAK_CLIENT_SECRET" \
	"http://127.0.0.1:$PORT/realms/$REALM/protocol/openid-connect/token")
okd "secret du client accepté" "service account" "$TOKEN"

echo "--- second passage : rien ne change"
LOG_SINCE=$(date -u +%Y-%m-%dT%H:%M:%SZ)
dc up -d >/dev/null 2>&1
wait_config
ok "keycloak-config terminé" "exited 0" "$(config_state)"
LOG=$(config_log)
okd "realm" "realm $REALM : existe" "$LOG"
okd "client" "client $CLIENT : remis aux valeurs attendues" "$LOG"
okd "mapper des groupes" "mapper groups : présent" "$LOG"
ok "aucune création" "" "$(/usr/bin/grep -E ': créé' <<<"$LOG")"

dc down -v >/dev/null 2>&1
echo
if [ "$FAIL" = 0 ]; then echo "Keycloak local : TOUT PASSE"; else echo "Keycloak local : DES CONTRÔLES ONT ÉCHOUÉ"; fi
exit "$FAIL"
