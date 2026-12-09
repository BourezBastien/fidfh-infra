#!/usr/bin/env bash
#
# Règle le realm et le client de Frappe dans Keycloak, à l'identique.
#
# Exécuté à chaque « docker compose up -d » par le service « keycloak-config »,
# qui le monte dans le conteneur Keycloak. À la main :
#   docker compose exec keycloak bash /opt/keycloak/scripts/configure-realm.sh
#
# Il passe par kcadm.sh, l'outil d'administration de Keycloak, avec l'option
# « --config /tmp/kcadm.config » en fin de chaque commande : le dossier
# personnel de l'image n'est pas inscriptible, d'où « Failed to create config
# file: /home/keycloak/.keycloak/kcadm.config » avec le fichier par défaut.
# Sous Keycloak 26.8.2, l'option avant la commande est refusée (« Unknown
# options »).
#
# Variables de l'environnement :
#   KEYCLOAK_URL              Keycloak lui-même (défaut http://127.0.0.1:8080)
#   KEYCLOAK_ADMIN_USERNAME    administrateur du realm master      obligatoire
#   KEYCLOAK_ADMIN_PASSWORD    son mot de passe                     obligatoire, secret
#   KEYCLOAK_REALM             fidfh-public
#   KEYCLOAK_CLIENT_ID         frappe-dmz
#   KEYCLOAK_CLIENT_SECRET     secret du client : le même que SSO_CLIENT_SECRET
#                             côté Frappe                         obligatoire, secret
#   KEYCLOAK_REDIRECT_URIS     tableau JSON des URI de rappel de Frappe
#   KEYCLOAK_WEB_ORIGINS       tableau JSON (défaut ["+"] : déduit des URI)
#   KEYCLOAK_GROUPS_MAPPER     1 (défaut) : annonce les groupes dans le claim « groups »
#
# Le script n'affiche aucun secret. Le fichier de session, qui contient un
# jeton d'administration, est effacé à la fin.

set -euo pipefail

# Valeurs par défaut : les guillemets d'un tableau JSON tiennent dans des
# simples guillemets, sinon bash les retire (« [+] » n'est pas du JSON).
KEYCLOAK_URL=${KEYCLOAK_URL:-http://127.0.0.1:8080}
KEYCLOAK_REALM=${KEYCLOAK_REALM:-fidfh-public}
KEYCLOAK_CLIENT_ID=${KEYCLOAK_CLIENT_ID:-frappe-dmz}
KEYCLOAK_WEB_ORIGINS=${KEYCLOAK_WEB_ORIGINS:-'["+"]'}
KEYCLOAK_GROUPS_MAPPER=${KEYCLOAK_GROUPS_MAPPER:-1}
KCADM=/opt/keycloak/bin/kcadm.sh
SESSION_FILE=/tmp/kcadm.config

die() {
	echo "erreur : $*" >&2
	exit 1
}

for variable in KEYCLOAK_ADMIN_USERNAME KEYCLOAK_ADMIN_PASSWORD KEYCLOAK_CLIENT_SECRET KEYCLOAK_REDIRECT_URIS; do
	[ -n "${!variable:-}" ] || die "$variable absent de l'environnement"
done
[[ $KEYCLOAK_REDIRECT_URIS == \[*\] ]] || die "KEYCLOAK_REDIRECT_URIS : tableau JSON attendu"

trap 'rm -f "$SESSION_FILE"' EXIT
kc() {
	local command=$1
	shift
	"$KCADM" "$command" "$@" --config "$SESSION_FILE"
}

kc config credentials --server "$KEYCLOAK_URL" --realm master \
	--user "$KEYCLOAK_ADMIN_USERNAME" --password "$KEYCLOAK_ADMIN_PASSWORD"

# --- realm -------------------------------------------------------------------
# Créé s'il manque, avec ses réglages de sécurité ; les autres réglages d'un
# realm existant ne sont pas touchés.

if kc get "realms/$KEYCLOAK_REALM" --fields id >/dev/null 2>&1; then
	echo "realm $KEYCLOAK_REALM : existe"
else
	kc create realms \
		-s "realm=$KEYCLOAK_REALM" \
		-s enabled=true \
		-s registrationAllowed=false \
		-s resetPasswordAllowed=false \
		-s sslRequired=external \
		-s loginWithEmailAllowed=true
	echo "realm $KEYCLOAK_REALM : créé"
fi

# --- client ------------------------------------------------------------------
# Créé ou remis aux valeurs attendues : deux exécutions donnent le même client.
# kcadm n'a pas de sortie exploitable en CSV sous 26.8.2. Une requête à un seul
# champ répond « [ { "id" : "…" } ] », un objet par ligne trouvée ; quand rien
# ne correspond, elle répond vide et sort en erreur. Un identifiant Keycloak
# est un UUID.

UUID_PATTERN='[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}'

client_uuid() {
	# Réponse vide : c'est le cas « client à créer », pas une panne.
	{ kc get clients -r "$KEYCLOAK_REALM" -q "clientId=$KEYCLOAK_CLIENT_ID" --fields id 2>/dev/null || true; } |
		/usr/bin/grep -oE "$UUID_PATTERN" | head -n 1 || true
}

settings=(
	-s "clientId=$KEYCLOAK_CLIENT_ID"
	-s enabled=true
	-s publicClient=false
	-s clientAuthenticatorType=client-secret
	-s "secret=$KEYCLOAK_CLIENT_SECRET"
	-s standardFlowEnabled=true
	-s implicitFlowEnabled=false
	-s directAccessGrantsEnabled=false
	-s fullScopeAllowed=false
	-s "redirectUris=$KEYCLOAK_REDIRECT_URIS"
	-s "webOrigins=$KEYCLOAK_WEB_ORIGINS"
)

UUID=$(client_uuid)
if [ -z "$UUID" ]; then
	kc create clients -r "$KEYCLOAK_REALM" "${settings[@]}"
	UUID=$(client_uuid)
	echo "client $KEYCLOAK_CLIENT_ID : créé"
else
	kc update "clients/$UUID" -r "$KEYCLOAK_REALM" "${settings[@]}"
	echo "client $KEYCLOAK_CLIENT_ID : remis aux valeurs attendues"
fi
[ -n "$UUID" ] || die "client $KEYCLOAK_CLIENT_ID introuvable après son écriture"

# --- groupes -----------------------------------------------------------------
# Frappe lit les groupes dans la réponse de userinfo : il faut un mapper du
# client qui les y annonce, sous le nom « groups » et sans le chemin complet.

if [ "$KEYCLOAK_GROUPS_MAPPER" = "1" ]; then
	# Aucun mapper encore : grep ne trouve rien et sort en erreur, c'est attendu.
	MAPPERS=$({ kc get "clients/$UUID/protocol-mappers/models" -r "$KEYCLOAK_REALM" --fields name || true; } |
		/usr/bin/grep -oE '"name" : "[^"]*"' | cut -d'"' -f4 | paste -sd, - || true)
	if [[ ",$MAPPERS," == *",groups,"* ]]; then
		echo "mapper groups : présent"
	else
		kc create "clients/$UUID/protocol-mappers/models" -r "$KEYCLOAK_REALM" \
			-s name=groups \
			-s protocol=openid-connect \
			-s protocolMapper=oidc-group-membership-mapper \
			-s 'config={"claim.name": "groups", "full.path": "false", "userinfo.token.claim": "true", "id.token.claim": "true", "access.token.claim": "true"}'
		echo "mapper groups : créé"
	fi
fi

# --- contrôle ----------------------------------------------------------------

kc get "clients/$UUID" -r "$KEYCLOAK_REALM" \
	--fields clientId,publicClient,standardFlowEnabled,implicitFlowEnabled,directAccessGrantsEnabled,redirectUris
