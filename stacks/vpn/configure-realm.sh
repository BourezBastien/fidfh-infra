#!/usr/bin/env bash
#
# Règle le realm « fidfh-interne » de Keycloak Interne : les clients SSO, les
# groupes et, en environnement de test, l'utilisateur « alice ». Idempotent :
# deux exécutions donnent le même état.
#
# Exécuté à chaque « docker compose up -d » par le service « keycloak-config »,
# dans un conteneur de l'image officielle Keycloak. À la main :
#   docker compose up keycloak-config
#   docker compose logs keycloak-config
#
# Il passe par kcadm.sh, l'outil d'administration de Keycloak, avec l'option
# « --config /tmp/kcadm.config » en fin de chaque commande : le dossier
# personnel de l'image n'est pas inscriptible, d'où « Failed to create config
# file: /home/keycloak/.keycloak/kcadm.config » avec le fichier par défaut.
# Sous Keycloak 26.8.2, l'option avant la commande est refusée (« Unknown
# options »).
#
# Clients du realm (tous en flux standard, le flux direct de mot de passe coupé,
# et un mapper « groups » qui annonce les groupes dans le claim du même nom) :
#   frappe_interne   confidentiel, rappel sur https://<suite>/* et
#                    https://<messagerie>/* (les deux bancs Frappe de la VM
#                    interne : la Suite et le chat interne)
#   drupal_intranet  confidentiel, rappel sur https://<intranet>/*
#   grafana          confidentiel, rappel sur https://<monitoring>/login/generic_oauth
#   netbird_client   public (navigateur et ligne de commande : PKCE), rappel sur
#                    tout le nom public de NetBird et sur http://localhost:53000,
#                    plus un mapper d'audience « netbird_client » (doc NetBird)
#   netbird_backend  confidentiel, compte de service (client_credentials), rôle
#                    « view-users » : NetBird lit ainsi l'annuaire des utilisateurs
#
# Variables de l'environnement (remplies par compose.yaml depuis .env) :
#   KEYCLOAK_URL              Keycloak lui-même (défaut http://keycloak:8080/auth)
#   KEYCLOAK_ADMIN_USERNAME   administrateur du realm master      obligatoire
#   KEYCLOAK_ADMIN_PASSWORD   son mot de passe                     obligatoire, secret
#   KEYCLOAK_REALM            fidfh-interne
#   FIDFH_ENV                 « test » : crée l'utilisateur « alice »
#   FIDFH_FQDN_SUITE, FIDFH_FQDN_MESSAGERIE, FIDFH_FQDN_INTRANET, FIDFH_FQDN_MONITORING, NETBIRD_DOMAIN
#   SSO_INTERNE_FRAPPE, SSO_INTERNE_DRUPAL, SSO_INTERNE_GRAFANA
#                             secrets des clients correspondants  obligatoires, secrets
#   SSO_INTERNE_NETBIRD       secret du client netbird_backend    obligatoire, secret
#   TEST_ALICE_EMAIL, TEST_ALICE_PASSWORD                        environnement de test
#   KEYCLOAK_AMORCAGE_USERNAME   si non vide : compte d'amorçage de la production
#                                (créé au premier passage ; son mot de passe et
#                                sa fiche sont réglés à sa création, puis tant que
#                                KEYCLOAK_AMORCAGE_A_REGLER vaut 1, jamais ensuite)
#   KEYCLOAK_AMORCAGE_PASSWORD   son mot de passe (secret)
#   KEYCLOAK_AMORCAGE_EMAIL      son adresse (attribut requis du profil) : écrit
#                                par install.sh, ou posé par l'hôte
#   KEYCLOAK_AMORCAGE_A_REGLER   1 : l'amorçage de NetBird n'est pas fini, le
#                                compte est remis en état de le faire
#
# Le script n'affiche aucun secret. Le fichier de session, qui contient un
# jeton d'administration, est effacé à la fin.

set -euo pipefail

# Valeurs par défaut : les guillemets d'un tableau JSON tiennent dans des
# simples guillemets, sinon bash les retire (« [+] » n'est pas du JSON).
KEYCLOAK_URL=${KEYCLOAK_URL:-http://keycloak:8080/auth}
KEYCLOAK_REALM=${KEYCLOAK_REALM:-fidfh-interne}
KCADM=/opt/keycloak/bin/kcadm.sh
SESSION_FILE=/tmp/kcadm.config

die() {
	echo "erreur : $*" >&2
	exit 1
}

for variable in KEYCLOAK_ADMIN_USERNAME KEYCLOAK_ADMIN_PASSWORD \
	SSO_INTERNE_FRAPPE SSO_INTERNE_DRUPAL SSO_INTERNE_GRAFANA SSO_INTERNE_NETBIRD \
	FIDFH_FQDN_SUITE FIDFH_FQDN_MESSAGERIE FIDFH_FQDN_INTRANET FIDFH_FQDN_MONITORING NETBIRD_DOMAIN; do
	[ -n "${!variable:-}" ] || die "$variable absent de l'environnement"
done

trap 'rm -f "$SESSION_FILE"' EXIT
kc() {
	local command=$1
	shift
	"$KCADM" "$command" "$@" --config "$SESSION_FILE"
}

kc config credentials --server "$KEYCLOAK_URL" --realm master \
	--user "$KEYCLOAK_ADMIN_USERNAME" --password "$KEYCLOAK_ADMIN_PASSWORD" >/dev/null

# --- outil de lecture --------------------------------------------------------
# kcadm n'a pas de sortie exploitable en CSV sous 26.8.2. Une requête à un seul
# champ répond « [ { "id" : "…" } ] », un objet par ligne trouvée ; quand rien
# ne correspond, elle répond vide et sort en erreur. Un identifiant Keycloak
# est un UUID. uuid_ou_vide rend le premier UUID d'une réponse, ou rien.

UUID_PATTERN='[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}'

uuid_ou_vide() {
	{ kc get "$@" 2>/dev/null || true; } |
		/usr/bin/grep -oE "$UUID_PATTERN" | head -n 1 || true
}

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
# À chaque passage, pas seulement à la création : l'inscription libre reste
# fermée. Un compte naît de l'administrateur (il enrollera son appareil par le
# SSO), ou l'appareil se munit d'une clé de mise en route — jamais d'un
# formulaire public, sur le realm qui garde l'interne (decisions.md).
kc update "realms/$KEYCLOAK_REALM" -s registrationAllowed=false >/dev/null
echo "realm $KEYCLOAK_REALM : inscription libre fermée (registrationAllowed=false)"

# --- clients -----------------------------------------------------------------
# Créé ou remis aux valeurs attendues : deux exécutions donnent le même client.
# Après l'appel, CLIENT_UUID porte l'identifiant du client.
#
#   regler_client ID CONFIDENTIEL SECRET REDIRECT_URIS
#     CONFIDENTIEL   true : secret exigé (client-authenticator « client-secret »)
#                    false : client public, sans secret

regler_client() {
	local id=$1 confidentiel=$2 secret=$3 redirect=$4
	local -a reglages=(
		-s "clientId=$id"
		-s enabled=true
		-s "publicClient=$([ "$confidentiel" = true ] && echo false || echo true)"
		-s standardFlowEnabled=true
		-s implicitFlowEnabled=false
		-s directAccessGrantsEnabled=false
		-s fullScopeAllowed=false
		-s "redirectUris=$redirect"
		-s 'webOrigins=["+"]'
	)
	if [ "$confidentiel" = true ]; then
		reglages+=(
			-s clientAuthenticatorType=client-secret
			-s "secret=$secret"
		)
	fi

	CLIENT_UUID=$(uuid_ou_vide clients -r "$KEYCLOAK_REALM" -q "clientId=$id" --fields id)
	if [ -z "$CLIENT_UUID" ]; then
		kc create clients -r "$KEYCLOAK_REALM" "${reglages[@]}"
		CLIENT_UUID=$(uuid_ou_vide clients -r "$KEYCLOAK_REALM" -q "clientId=$id" --fields id)
		echo "client $id : créé"
	else
		kc update "clients/$CLIENT_UUID" -r "$KEYCLOAK_REALM" "${reglages[@]}"
		echo "client $id : remis aux valeurs attendues"
	fi
	[ -n "$CLIENT_UUID" ] || die "client $id introuvable après son écriture"
}

# mapper NOM TYPE CONFIG : ajoute un mapper de protocole au client courant s'il
# n'existe pas déjà (repéré par son nom). « groups » annonce les groupes dans
# le claim du même nom, sans le chemin complet : Frappe et Grafana les y lisent
# (userinfo pour Frappe : d'où le claim dans userinfo aussi).
ajouter_mapper() {
	local nom=$1 type=$2 config=$3 mappers
	# Aucun mapper encore : grep ne trouve rien et sort en erreur, c'est attendu.
	mappers=$({ kc get "clients/$CLIENT_UUID/protocol-mappers/models" -r "$KEYCLOAK_REALM" --fields name || true; } |
		/usr/bin/grep -oE '"name" : "[^"]*"' | cut -d'"' -f4 | paste -sd, - || true)
	if [[ ",$mappers," == *",$nom,"* ]]; then
		echo "  mapper $nom : présent"
	else
		kc create "clients/$CLIENT_UUID/protocol-mappers/models" -r "$KEYCLOAK_REALM" \
			-s "name=$nom" \
			-s protocol=openid-connect \
			-s "protocolMapper=$type" \
			-s "config=$config"
		echo "  mapper $nom : créé"
	fi
}

MAPPER_GROUPES='{"claim.name": "groups", "full.path": "false", "userinfo.token.claim": "true", "id.token.claim": "true", "access.token.claim": "true"}'

NETBIRD_FQDN=$NETBIRD_DOMAIN

# Frappe revient sur /api/method/frappe.integrations.oauth2_logins.login_via_keycloak
# après la connexion : le joker couvre ce rappel. Même client pour les deux
# bancs Frappe de la VM interne : la Suite (pile « suite ») et le chat interne
# (pile « frappe »).
regler_client frappe_interne true "$SSO_INTERNE_FRAPPE" "[\"https://$FIDFH_FQDN_SUITE/*\",\"https://$FIDFH_FQDN_MESSAGERIE/*\"]"
ajouter_mapper groups oidc-group-membership-mapper "$MAPPER_GROUPES"

regler_client drupal_intranet true "$SSO_INTERNE_DRUPAL" "[\"https://$FIDFH_FQDN_INTRANET/*\"]"
ajouter_mapper groups oidc-group-membership-mapper "$MAPPER_GROUPES"

# Grafana : l'URI de rappel est <root_url>/login/generic_oauth (doc Grafana,
# « Generic OAuth »).
regler_client grafana true "$SSO_INTERNE_GRAFANA" "[\"https://$FIDFH_FQDN_MONITORING/login/generic_oauth\"]"
ajouter_mapper groups oidc-group-membership-mapper "$MAPPER_GROUPES"

# NetBird, connexion (navigateur et ligne de commande). Client public : le
# tableau de bord tourne dans le navigateur, la ligne de commande sur le poste ;
# un secret servi à un navigateur n'en est pas un. Rappels de la doc NetBird
# (« Advanced: self-hosted with external identity provider », Keycloak) :
# tout le nom public, et localhost pour la ligne de commande. Plus l'audience
# attendue dans le jeton d'accès.
regler_client netbird_client false "" "[\"https://$NETBIRD_FQDN/*\",\"http://localhost:53000\"]"
ajouter_mapper audience-netbird oidc-audience-mapper \
	'{"included.client.audience": "netbird_client", "userinfo.token.claim": "false", "id.token.claim": "false", "access.token.claim": "true", "introspection.token.claim": "true"}'
ajouter_mapper groups oidc-group-membership-mapper "$MAPPER_GROUPES"

# NetBird, annuaire : compte de service du client netbird_backend. Au moment
# d'une connexion, NetBird lit et complète l'utilisateur dans ce realm par
# l'API d'administration de Keycloak (lecture, écriture des métadonnées) : il
# lui faut les rôles « realm-management » ci-dessous. Et comme regler_client
# coupe « fullScopeAllowed » (un jeton ne porte que ce qui lui est destiné), le
# jeton de ce compte ne porterait aucun rôle d'un autre client. Le compte est
# remis à porter tout ce qui lui est assigné. (Keycloak 26.8.2 annonce cette
# commutateur comme dépréciée : elle vaut encore.)
regler_client netbird_backend true "$SSO_INTERNE_NETBIRD" "[]"
kc update "clients/$CLIENT_UUID" -r "$KEYCLOAK_REALM" \
	-s serviceAccountsEnabled=true -s fullScopeAllowed=true >/dev/null
for role in view-users query-users manage-users query-groups view-realm view-clients; do
	kc add-roles -r "$KEYCLOAK_REALM" \
		--uusername "service-account-netbird_backend" \
		--cclientid realm-management \
		--rolename "$role"
done
echo "  compte de service netbird_backend : rôles view-users, query-users, manage-users, query-groups, view-realm, view-clients"

# Depuis Keycloak 26.8.2, l'API d'administration n'accepte qu'un jeton qui
# porte la portée « kc-admin-api » (contrôle d'audience, notes de mise à
# niveau) : sans elle, tout appel répond 401, quels que soient les rôles — vu
# au rodage. La portée cliente intégrée du même nom devient une portée par
# défaut de ce client (les jetons du compte de service la portent d'office).
# La portée se résout par son nom exact : l'endpoint « client-scopes » ignore
# le filtre « name » de kcadm et répond la liste complète (vu le 2026-12-11,
# premier passage en production : le premier identifiant de la liste était
# pris, quel que soit son nom). La sortie liste « id » puis « name », lue en
# bash pur : l'image n'a ni python ni awk.
portee_admin=""
id_courant=""
while IFS= read -r ligne; do
	case $ligne in
	*'"id" : "'*)
		id_courant=${ligne#*'"id" : "'}
		id_courant=${id_courant%%'"'*}
		;;
	*'"name" : "kc-admin-api"'*)
		portee_admin=$id_courant
		break
		;;
	esac
done < <({ kc get client-scopes -r "$KEYCLOAK_REALM" --fields name,id 2>/dev/null || true; })
[ -n "$portee_admin" ] || die "portée cliente « kc-admin-api » introuvable dans le realm $KEYCLOAK_REALM (Keycloak antérieur à 26.8.2 ?)"
# L'ajout d'une portée aux portées par défaut se fait par le PUT sur
# l'élément, SANS CORPS (source 26.8.2 : addDefaultClientScope ; un corps
# quelconque y fait répondre 404). La vérification qui suit fait foi : elle
# est ce qui a exposé les deux défauts — portée mal résolue, corps en trop.
kc update "clients/$CLIENT_UUID/default-client-scopes/$portee_admin" -r "$KEYCLOAK_REALM" >/dev/null
portees=$({ kc get "clients/$CLIENT_UUID/default-client-scopes" -r "$KEYCLOAK_REALM" --fields name || true; } |
	/usr/bin/grep -oE '"name" : "[^"]*"' | cut -d'"' -f4 | paste -sd, - || true)
[[ ",$portees," == *",kc-admin-api,"* ]] ||
	die "portée « kc-admin-api » absente des portées par défaut de netbird_backend (portées lues : ${portees:-aucune})"
echo "  client netbird_backend : portée kc-admin-api par défaut"

# --- groupes -----------------------------------------------------------------

uuid_groupe() {
	uuid_ou_vide "group-by-path/$1" -r "$KEYCLOAK_REALM" --fields id
}

# creer_groupe NOM : le groupe de premier niveau s'il manque ; GROUPE_UUID porte
# son identifiant.
creer_groupe() {
	local nom=$1
	GROUPE_UUID=$(uuid_groupe "$nom")
	if [ -n "$GROUPE_UUID" ]; then
		echo "groupe $nom : existe"
	else
		kc create groups -r "$KEYCLOAK_REALM" -s "name=$nom"
		GROUPE_UUID=$(uuid_groupe "$nom")
		echo "groupe $nom : créé"
	fi
	[ -n "$GROUPE_UUID" ] || die "groupe $nom introuvable après son écriture"
}

creer_groupe formations
UUID_FORMATIONS=$GROUPE_UUID
creer_groupe supervision
UUID_SUPERVISION=$GROUPE_UUID

# --- utilisateur de test (environnement de test seulement) -------------------

if [ "${FIDFH_ENV:-}" = "test" ]; then
	[ -n "${TEST_ALICE_PASSWORD:-}" ] || die "TEST_ALICE_PASSWORD absent de l'environnement (environnement de test)"
	alice=$(uuid_ou_vide users -r "$KEYCLOAK_REALM" -q "username=alice" -q "exact=true" --fields id)
	if [ -z "$alice" ]; then
		kc create users -r "$KEYCLOAK_REALM" \
			-s username=alice -s enabled=true -s emailVerified=true \
			-s "email=${TEST_ALICE_EMAIL:-alice@test.fidfh.org}" \
			-s firstName=Alice -s lastName=Test
		alice=$(uuid_ou_vide users -r "$KEYCLOAK_REALM" -q "username=alice" -q "exact=true" --fields id)
		echo "utilisateur alice : créé"
	else
		kc update "users/$alice" -r "$KEYCLOAK_REALM" -s enabled=true -s emailVerified=true \
			-s "email=${TEST_ALICE_EMAIL:-alice@test.fidfh.org}"
		echo "utilisateur alice : existe"
	fi
	[ -n "$alice" ] || die "utilisateur alice introuvable après son écriture"
	# Le mot de passe du .env fait foi : le remettre rend un .env changé effectif.
	# L'option de set-password est « --new-password » (Admin CLI) : avec
	# « --password », kcadm le réclame à la console et s'arrête.
	kc set-password -r "$KEYCLOAK_REALM" --username alice --new-password "$TEST_ALICE_PASSWORD"
	echo "  mot de passe : remis à la valeur du .env"
	for groupe in "$UUID_FORMATIONS" "$UUID_SUPERVISION"; do
		kc update "users/$alice/groups/$groupe" -r "$KEYCLOAK_REALM" \
			-s "realm=$KEYCLOAK_REALM" -s "userId=$alice" -s "groupId=$groupe" -n
	done
	echo "  groupes : formations, supervision"
fi

# --- compte d'amorçage (production) ------------------------------------------
# Sans lui, personne ne peut se connecter : les applications internes n'ont que
# la connexion par Keycloak, le tableau de bord NetBird aussi — et c'est la
# première connexion à celui-ci qui crée le domaine NetBird et en fait
# l'administrateur. Install.sh la fait lui-même, sans navigateur (jeton-admin.py).
# Ce compte n'a qu'une adresse technique, au nom du service : l'administrateur
# se créera son vrai compte (avec son adresse) ensuite, dans la console
# Keycloak Public ou Interne (par le VPN). La voie de secours reste
# l'administrateur du realm master.
#
# Le compte est réglé à sa création, puis à chaque passage tant que l'amorçage
# de NetBird n'est pas fini (KEYCLOAK_AMORCAGE_A_REGLER, écrit par install.sh
# quand le pair de routage n'a pas sa clé) : son mot de passe est remis à la
# valeur du .env et rien n'est exigé de lui à la connexion. Un amorçage
# interrompu se reprend ainsi d'un passage neuf ; fini, le compte garde le mot
# de passe du .env, comme les autres comptes d'administration, et
# l'administrateur le change quand il le veut.
if [ -n "${KEYCLOAK_AMORCAGE_USERNAME:-}" ]; then
	[ -n "${KEYCLOAK_AMORCAGE_PASSWORD:-}" ] || die "KEYCLOAK_AMORCAGE_PASSWORD requis pour $KEYCLOAK_AMORCAGE_USERNAME"
	amorcage=$(uuid_ou_vide users -r "$KEYCLOAK_REALM" -q "username=$KEYCLOAK_AMORCAGE_USERNAME" -q "exact=true" --fields id)
	if [ -z "$amorcage" ]; then
		kc create users -r "$KEYCLOAK_REALM" \
			-s "username=$KEYCLOAK_AMORCAGE_USERNAME" \
			-s enabled=true \
			-s firstName=Bastien -s lastName=Fidfh
		amorcage=$(uuid_ou_vide users -r "$KEYCLOAK_REALM" -q "username=$KEYCLOAK_AMORCAGE_USERNAME" -q "exact=true" --fields id)
		[ -n "$amorcage" ] || die "compte $KEYCLOAK_AMORCAGE_USERNAME introuvable après sa création"
		echo "compte d'amorçage $KEYCLOAK_AMORCAGE_USERNAME : créé"
		regler=true
	elif [ "${KEYCLOAK_AMORCAGE_A_REGLER:-}" = 1 ]; then
		echo "compte d'amorçage $KEYCLOAK_AMORCAGE_USERNAME : existe, l'amorçage de NetBird n'est pas fini"
		regler=true
	else
		echo "compte d'amorçage $KEYCLOAK_AMORCAGE_USERNAME : existe (mot de passe et fiche non retouchés)"
		regler=false
	fi
	if $regler; then
		# L'option de set-password est « --new-password » (Admin CLI).
		kc set-password -r "$KEYCLOAK_REALM" --username "$KEYCLOAK_AMORCAGE_USERNAME" \
			--new-password "$KEYCLOAK_AMORCAGE_PASSWORD"
		# Rien d'exigé à la connexion. Par défaut, un compte neuf doit changer
		# son mot de passe puis compléter sa fiche, qui exige une adresse : la
		# première connexion de production s'y est arrêtée (2026-12-12). L'adresse
		# est un attribut requis du profil ; la sienne est technique, marquée
		# vérifiée — ce compte n'a pas de boîte.
		courriel=()
		if [ -n "${KEYCLOAK_AMORCAGE_EMAIL:-}" ]; then
			courriel=(-s "email=$KEYCLOAK_AMORCAGE_EMAIL" -s emailVerified=true)
		fi
		kc update "users/$amorcage" -r "$KEYCLOAK_REALM" "${courriel[@]}" -s 'requiredActions=[]'
		echo "  mot de passe : celui du .env ; rien d'exigé à la connexion"
	fi
fi

# --- contrôle ----------------------------------------------------------------
# Affiché sans secret : ce que la console montrerait des clients.

kc get clients -r "$KEYCLOAK_REALM" --fields clientId,publicClient,standardFlowEnabled,directAccessGrantsEnabled
echo "realm $KEYCLOAK_REALM : réglé"
