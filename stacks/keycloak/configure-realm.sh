#!/usr/bin/env bash
#
# Règle le realm, ses clients, ses groupes et, en test, son utilisateur de
# test — à l'identique à chaque exécution.
#
# Exécuté par le service « keycloak-config » à chaque « docker compose up -d »
# (il lit le .env de la pile). À la main :
#   docker compose exec keycloak bash /opt/keycloak/scripts/configure-realm.sh
#
# Il passe par kcadm.sh, l'outil d'administration de Keycloak, avec l'option
# « --config /tmp/kcadm.config » en fin de chaque commande : le dossier
# personnel de l'image n'est pas inscriptible, d'où « Failed to create config
# file: /home/keycloak/.keycloak/kcadm.config » avec le fichier par défaut.
# Sous Keycloak 26.8.2, l'option avant la commande est refusée (« Unknown
# options »).
#
# Variables d'environnement :
#   KEYCLOAK_URL                 Keycloak lui-même (défaut http://127.0.0.1:8080)
#   KEYCLOAK_ADMIN_USERNAME      administrateur du realm master     obligatoire
#   KEYCLOAK_ADMIN_PASSWORD      son mot de passe                    obligatoire, secret
#   KEYCLOAK_REALM               fidfh-public
#   KEYCLOAK_CLIENTS             clients à régler, séparés par des espaces
#                                (ex. « frappe_public drupal_extranet ») ; le nom
#                                sert d'identifiant de client
#   CLIENT_<nom>_SECRET          secret du client <nom>              obligatoire, secret
#   CLIENT_<nom>_REDIRECT_URIS   tableau JSON des URI de rappel       obligatoire
#   CLIENT_<nom>_WEB_ORIGINS     tableau JSON (défaut ["+"] : déduit des URI)
#   KEYCLOAK_GROUPS              groupes à créer s'ils manquent (ex. « lms-student formations »)
#   KEYCLOAK_TEST_USERNAME       si non vide : utilisateur de test à créer
#   KEYCLOAK_TEST_PASSWORD       son mot de passe (secret)
#   KEYCLOAK_TEST_EMAIL          son adresse (défaut : <nom>@fidfh.org)
#   KEYCLOAK_TEST_GROUPS         ses groupes, par chemin (ex. « /lms-student /formations »)
#   KEYCLOAK_AMORCAGE_USERNAME   si non vide : compte d'amorçage de la production
#                                ( créé au premier passage seul ; mot de passe
#                                posé alors, à changer à la première connexion,
#                                rôle realm-admin — les mises à jour ne le
#                                retouchent pas, la valeur du .env devenant
#                                obsolète après son premier changement )
#   KEYCLOAK_AMORCAGE_PASSWORD   son mot de passe (secret)
#
# Le script n'affiche aucun secret. Le fichier de session, qui contient un
# jeton d'administration, est effacé à la fin.

set -euo pipefail

# Valeurs par défaut : les guillemets d'un tableau JSON tiennent dans des
# simples guillemets, sinon bash les retire (« [+] » n'est pas du JSON).
KEYCLOAK_URL=${KEYCLOAK_URL:-http://127.0.0.1:8080}
KEYCLOAK_REALM=${KEYCLOAK_REALM:-fidfh-public}
KCADM=/opt/keycloak/bin/kcadm.sh
SESSION_FILE=/tmp/kcadm.config

die() {
	echo "erreur : $*" >&2
	exit 1
}

for variable in KEYCLOAK_ADMIN_USERNAME KEYCLOAK_ADMIN_PASSWORD; do
	[ -n "${!variable:-}" ] || die "$variable absent de l'environnement"
done
[ -n "${KEYCLOAK_CLIENTS:-}" ] || die "KEYCLOAK_CLIENTS absent de l'environnement"

trap 'rm -f "$SESSION_FILE"' EXIT
kc() {
	local commande=$1
	shift
	"$KCADM" "$commande" "$@" --config "$SESSION_FILE"
}

kc config credentials --server "$KEYCLOAK_URL" --realm master \
	--user "$KEYCLOAK_ADMIN_USERNAME" --password "$KEYCLOAK_ADMIN_PASSWORD"

# --- realm -------------------------------------------------------------------
# Créé s'il manque, avec ses réglages de sécurité ; les autres réglages d'un
# realm existant ne sont pas touchés.

# Sortie capturée, pas de tube : sous « pipefail », un « cmd | grep -q » qui
# trouve tôt sa ligne ferme le tube et fait échouer la commande (SIGPIPE).
if /usr/bin/grep -q '"id"' <<< "$(kc get "realms/$KEYCLOAK_REALM" --fields id 2>/dev/null || true)"; then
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

UUID_MODELE='[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}'

# kcadm n'a pas de sortie exploitable en CSV sous 26.8.2. Une requête à un seul
# champ répond « [ { "id" : "…" } ] », un objet par ligne trouvée ; quand rien
# ne correspond, elle répond vide et sort en erreur : c'est le cas « à créer ».
trouver_uuid() {
	local requete=$1 filtre=$2
	{ kc get "$requete" -r "$KEYCLOAK_REALM" -q "$filtre" --fields id 2>/dev/null || true; } |
		/usr/bin/grep -oE "$UUID_MODELE" | head -n 1 || true
}

# --- clients -----------------------------------------------------------------
# Créés ou remis aux valeurs attendues : deux exécutions donnent le même client.
regler_client() {
	local nom=$1 secret uris origines uuid mappers
	secret=$(printenv "CLIENT_${nom}_SECRET" || true)
	uris=$(printenv "CLIENT_${nom}_REDIRECT_URIS" || true)
	origines=$(printenv "CLIENT_${nom}_WEB_ORIGINS" || true)
	[ -n "$secret" ] && [ -n "$uris" ] || die "CLIENT_${nom}_SECRET et CLIENT_${nom}_REDIRECT_URIS sont requis"
	[[ $uris == \[*\] ]] || die "CLIENT_${nom}_REDIRECT_URIS : tableau JSON attendu"
	[ -n "$origines" ] || origines='["+"]'

	# La valeur d'un « -s » passe en argument du processus : elle n'est jamais
	# affichée par le script.
	local reglages=(
		-s "clientId=$nom"
		-s enabled=true
		-s publicClient=false
		-s clientAuthenticatorType=client-secret
		-s "secret=$secret"
		-s standardFlowEnabled=true
		-s implicitFlowEnabled=false
		-s directAccessGrantsEnabled=false
		-s fullScopeAllowed=false
		-s "redirectUris=$uris"
		-s "webOrigins=$origines"
	)

	uuid=$(trouver_uuid clients "clientId=$nom")
	if [ -z "$uuid" ]; then
		kc create clients -r "$KEYCLOAK_REALM" "${reglages[@]}" >/dev/null
		uuid=$(trouver_uuid clients "clientId=$nom")
		echo "client $nom : créé"
	else
		kc update "clients/$uuid" -r "$KEYCLOAK_REALM" "${reglages[@]}" >/dev/null
		echo "client $nom : remis aux valeurs attendues"
	fi
	[ -n "$uuid" ] || die "client $nom introuvable après son écriture"

	# Les applications lisent les groupes dans la réponse de userinfo : un
	# mapper du client les y annonce, sous le nom « groups » et sans le chemin.
	mappers=$({ kc get "clients/$uuid/protocol-mappers/models" -r "$KEYCLOAK_REALM" --fields name 2>/dev/null || true; } |
		/usr/bin/grep -oE '"name" : "[^"]*"' | cut -d'"' -f4 | paste -sd, - || true)
	if [[ ",$mappers," == *",groups,"* ]]; then
		echo "  mapper groups : présent"
	else
		kc create "clients/$uuid/protocol-mappers/models" -r "$KEYCLOAK_REALM" \
			-s name=groups \
			-s protocol=openid-connect \
			-s protocolMapper=oidc-group-membership-mapper \
			-s 'config={"claim.name": "groups", "full.path": "false", "userinfo.token.claim": "true", "id.token.claim": "true", "access.token.claim": "true"}' >/dev/null
		echo "  mapper groups : créé"
	fi
}

for client in $KEYCLOAK_CLIENTS; do
	regler_client "$client"
done

# --- groupes -----------------------------------------------------------------
groupe_id() {
	local nom=$1 trouve
	trouve=$(trouver_uuid groups "search=$nom")
	[ -n "$trouve" ] || return 0
	# La recherche approchée : on vérifie le nom exact.
	if kc get "groups/$trouve" -r "$KEYCLOAK_REALM" --fields name 2>/dev/null |
		/usr/bin/grep -q "\"name\" : \"$nom\""; then
		echo "$trouve"
	fi
	return 0
}

for groupe in ${KEYCLOAK_GROUPS:-}; do
	if [ -n "$(groupe_id "$groupe")" ]; then
		echo "groupe $groupe : existe"
	else
		kc create groups -r "$KEYCLOAK_REALM" -s "name=$groupe" >/dev/null
		echo "groupe $groupe : créé"
	fi
done

# --- utilisateur de test (environnement de test seulement) -------------------
if [ -n "${KEYCLOAK_TEST_USERNAME:-}" ]; then
	utilisateur=$KEYCLOAK_TEST_USERNAME
	[ -n "${KEYCLOAK_TEST_PASSWORD:-}" ] || die "KEYCLOAK_TEST_PASSWORD requis pour $utilisateur"
	mel=${KEYCLOAK_TEST_EMAIL:-}
	[ -n "$mel" ] || mel="$utilisateur@fidfh.org"
	uuid=$(trouver_uuid users "username=$utilisateur")
	if [ -z "$uuid" ]; then
		kc create users -r "$KEYCLOAK_REALM" \
			-s "username=$utilisateur" \
			-s enabled=true \
			-s emailVerified=true \
			-s firstName=Test \
			-s lastName=Fidfh \
			-s "email=$mel" >/dev/null
		uuid=$(trouver_uuid users "username=$utilisateur")
		echo "utilisateur de test $utilisateur : créé"
	else
		echo "utilisateur de test $utilisateur : existe"
	fi
	[ -n "$uuid" ] || die "utilisateur $utilisateur introuvable après son écriture"
	# L'option de set-password est « --new-password » (Admin CLI, « Resetting a
	# user's password »). Avec « --password », inconnue de cette commande, kcadm
	# réclame le mot de passe à la console et s'arrête : « Console is not active,
	# but password is required ».
	kc set-password -r "$KEYCLOAK_REALM" --username "$utilisateur" --new-password "$KEYCLOAK_TEST_PASSWORD" >/dev/null
	for chemin in ${KEYCLOAK_TEST_GROUPS:-}; do
		id=$(groupe_id "${chemin#/}")
		[ -n "$id" ] || die "groupe $chemin introuvable"
		# « add-element » n'existe pas dans kcadm.sh (26.8.2) : « Unmatched
		# arguments », et — toléré par un « || true » — l'utilisateur restait
		# hors de ses groupes (vu au rodage). L'appartenance s'écrit par
		# « update » sur le lien, comme dans la pile « vpn » ; déjà membre, la
		# commande réussit.
		kc update "users/$uuid/groups/$id" -r "$KEYCLOAK_REALM" \
			-s "realm=$KEYCLOAK_REALM" -s "userId=$uuid" -s "groupId=$id" -n >/dev/null
	done
	echo "  mot de passe posé, groupes : ${KEYCLOAK_TEST_GROUPS:-aucun}"
fi

# --- compte d'amorçage (production) ------------------------------------------
# Sans lui, personne ne peut se connecter en production : les applications n'ont
# que la connexion par Keycloak, et la console d'administration aussi. Il est
# créé au premier passage seul (mot de passe et changement forcé posés alors) :
# une mise à jour qui reposerait l'un ou l'autre rendrait la valeur du .env
# fausse, ou reposerait un mot de passe déjà changé. La voie de secours reste
# l'administrateur du realm master (mot de passe dans la feuille des
# identifiants). Sans adresse e-mail : l'administrateur se créera son vrai
# compte (avec son adresse) dans la console ; les comptes des utilisateurs
# naissent au premier passage par Keycloak.
if [ -n "${KEYCLOAK_AMORCAGE_USERNAME:-}" ]; then
	[ -n "${KEYCLOAK_AMORCAGE_PASSWORD:-}" ] || die "KEYCLOAK_AMORCAGE_PASSWORD requis pour $KEYCLOAK_AMORCAGE_USERNAME"
	if [ -z "$(trouver_uuid users "username=$KEYCLOAK_AMORCAGE_USERNAME")" ]; then
		kc create users -r "$KEYCLOAK_REALM" \
			-s "username=$KEYCLOAK_AMORCAGE_USERNAME" \
			-s enabled=true \
			-s firstName=Bastien -s lastName=Fidfh >/dev/null
		[ -n "$(trouver_uuid users "username=$KEYCLOAK_AMORCAGE_USERNAME")" ] ||
			die "compte $KEYCLOAK_AMORCAGE_USERNAME introuvable après sa création"
		echo "compte d'amorçage $KEYCLOAK_AMORCAGE_USERNAME : créé"
		# « --temporary » : le mot de passe se change à la première connexion.
		kc set-password -r "$KEYCLOAK_REALM" --username "$KEYCLOAK_AMORCAGE_USERNAME" \
			--new-password "$KEYCLOAK_AMORCAGE_PASSWORD" --temporary >/dev/null
		# Administration du realm : le rôle composite du client realm-management
		# (membres et groupes compris : c'est ce que la console sert à faire).
		kc add-roles -r "$KEYCLOAK_REALM" \
			--uusername "$KEYCLOAK_AMORCAGE_USERNAME" \
			--cclientid realm-management \
			--rolename realm-admin
		echo "  mot de passe posé (à changer à la première connexion), rôle realm-admin"
	else
		echo "compte d'amorçage $KEYCLOAK_AMORCAGE_USERNAME : existe (ni mot de passe ni rôles retouchés)"
	fi
fi

# --- contrôle ----------------------------------------------------------------
for client in $KEYCLOAK_CLIENTS; do
	kc get "clients/$(trouver_uuid clients "clientId=$client")" -r "$KEYCLOAK_REALM" \
		--fields clientId,publicClient,standardFlowEnabled,redirectUris
done
