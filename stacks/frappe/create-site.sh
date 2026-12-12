#!/usr/bin/env bash
#
# Crée un site Frappe de la pile, avec la connexion obligatoire par Keycloak.
# Un site par nom public, sur le même bench (l'en-tête Host choisit le site).
#
#   1. bench new-site <nom>, avec les applications demandées et fidfh_sso ; un
#      site existant installe les applications nouvelles et migre quand l'image
#      a changé depuis le dernier passage ;
#   2. réglages du site : adresse publique (host_name), planificateur activé,
#      renvoi de tout visiteur vers Keycloak (« sso_redirect_all »), chemins
#      laissés aux visiteurs (« sso_open_paths »), groupes qui ouvrent le site
#      (« sso_required_groups »), correspondance « groupe Keycloak → Role
#      Profile » (sso_role_profiles), déconnexion qui ferme aussi la session
#      Keycloak (« sso_logout_end_session ») ;
#   3. Social Login Key « keycloak » : réglée par fidfh_sso d'après
#      l'environnement du conteneur backend, comme après chaque migrate ;
#   4. app fidfh_sso : ses hooks, contrôlés un un par un ;
#   5. Role Profile que la correspondance nomme, avec leurs rôles ;
#   6. site Suite (la visio) : origine publique du SFU et secret des jetons ;
#   7. voies de connexion sans Keycloak fermées (mot de passe, lien e-mail,
#      inscription locale).
#
# Usage, en root DANS la VM, par le install.sh de chaque pile :
#   ./create-site.sh <préfixe-du-nom> [application…]
#   ./create-site.sh test-formations payments lms
# La pile Suite (stacks/suite) appelle ce même script depuis son propre dossier,
# avec FIDFH_BENCH_DIR : même code, autre image et autres sites.
#
# Les paramètres sont lus dans .env (modèle : .env.example). Ceux de la
# connexion unique ont une valeur par application — suffixe « _<APPLICATION> »
# (formations, chat, messagerie, visio, suite) —, sinon une valeur commune :
#   SSO_ROLE_PROFILES_<APPLICATION>   sinon SSO_ROLE_PROFILES   (objet JSON)
#   SSO_REQUIRED_GROUPS_<APPLICATION> (liste JSON)
#   SSO_OPEN_PATHS_<APPLICATION>      sinon SSO_OPEN_PATHS      (liste JSON)
# Les secrets de Keycloak ne passent pas par ce script : Compose les donne au
# conteneur backend, et l'app les lit là. Le secret du SFU (SFU_SECRET, apporté
# par la pile sfu) va de l'environnement du conteneur au site sans s'afficher.

set -euo pipefail

# Le dossier du banc : celui de ce script, sauf si la pile Suite l'appelle
# (elle recopie les fichiers Compose de la pile Frappe dans le sien, avec son
# .env : même script, autre image et autres sites).
cd "${FIDFH_BENCH_DIR:-$(dirname "${BASH_SOURCE[0]}")}"

SSO_APP=fidfh_sso # app de l'image : clé Keycloak, départ direct, rôles
APPS_PAR_DEFAUT=(payments lms raven fidfh_sso) # lms exige payments : cet ordre compte
KEY_NAME=keycloak # nom du Social Login Key, forgé par Frappe depuis « Keycloak »
# Les hooks de l'app, contrôlés un par un une fois le site créé.
SSO_HOOKS=(
	"before_request:$SSO_APP.sso_redirect.redirect_to_sso"
	"after_request:$SSO_APP.sso_redirect.mark_on_response"
	"on_logout:$SSO_APP.sso_redirect.note_logout"
	"on_social_login:$SSO_APP.access.refuse_without_group"
	"on_social_login:$SSO_APP.roles.sync_role_profiles"
	"after_migrate:$SSO_APP.setup_oidc.setup"
)
# Marque, dans le dossier du site, de l'image du dernier passage : elle change,
# les applications sont réinstallées et le site migre.
MARQUE_IMAGE=.fidfh-image

die() {
	echo "erreur : $*" >&2
	exit 1
}

# cfg CLEF DÉFAUT : la variable d'environnement, sinon le .env de la pile.
cfg() {
	local v
	v=$(grep -E "^$1=" .env 2>/dev/null | tail -n 1 | cut -d= -f2-)
	v=${v%$'\r'}
	echo "${!1:-${v:-$2}}"
}

# cfg_app CLEF APPLICATION DÉFAUT : la valeur propre à l'application
# (CLEF_APPLICATION), sinon la commune (CLEF), sinon le défaut.
cfg_app() {
	local propre=${1}_${2^^}
	[ -n "$(cfg "$propre" "")" ] && { cfg "$propre" ""; return; }
	cfg "$1" "$3"
}

json_str() {
	local s=$1
	s=${s//\\/\\\\}
	s=${s//\"/\\\"}
	s=${s//$'\n'/\\n}
	s=${s//$'\r'/\\r}
	s=${s//$'\t'/\\t}
	printf '"%s"' "$s"
}

check_plain() {
	if [[ $2 =~ [[:cntrl:]] ]]; then
		die "$1 : caractère de contrôle interdit"
	fi
}

dc() {
	docker compose "$@"
}

# conf CLEF EXPRESSION : un réglage de site_config.json ; EXPRESSION est du
# Python (True, False, une liste, json.loads(…)).
conf() {
	dc exec -T backend bench --site "$SITE" execute frappe.installer.update_site_config \
		--kwargs "{\"key\": \"$1\", \"value\": $2}" >/dev/null
}

# conf_json CLEF VALEUR : idem, avec une liste ou un objet JSON.
conf_json() {
	local litteral
	litteral=$(json_str "$2")
	dc exec -T backend bench --site "$SITE" execute json.loads --kwargs "{\"s\": $litteral}" >/dev/null ||
		die "$1 : liste ou objet JSON attendu"
	conf "$1" "json.loads($litteral)"
}

# existe DOCTYPE NOM : le document est-il dans le site ? (vide sinon)
existe() {
	dc exec -T backend bench --site "$SITE" execute frappe.db.exists \
		--kwargs "{\"dt\": \"$1\", \"dn\": \"$2\"}" 2>/dev/null | tail -n 1
}

# marque_image CHEMIN IMAGE : écrit dans le site la marque de l'image du
# passage. Les deux valeurs passent par l'environnement du conteneur, jamais
# par le texte d'une commande.
marque_image() {
	dc exec -T -e MARQUE="$1" -e IMAGE="$2" backend sh -c 'printf "%s\n" "$IMAGE" > "$MARQUE"'
}

# --- paramètres ---------------------------------------------------------------

if [ $# -lt 1 ]; then
	echo "usage : $0 <préfixe-du-nom> [application…]" >&2
	exit 2
fi
CLIENT=$1
shift
if [ $# -gt 0 ]; then
	APPS=("$@")
else
	APPS=("${APPS_PAR_DEFAUT[@]}")
fi
if [[ " ${APPS[*]} " != *" $SSO_APP "* ]]; then
	APPS+=("$SSO_APP")
fi
[[ "$CLIENT" =~ ^[a-z0-9]([a-z0-9-]{0,58}[a-z0-9])?$ ]] ||
	die "nom invalide : lettres, chiffres et tirets, en minuscules"
# L'application que sert le site : le nom sans son préfixe d'environnement
# (test-formations → formations).
APPLICATION=${CLIENT#*-}

DB_ROOT_SECRET=$(cfg DB_PASSWORD "")
ADMIN_SECRET=$(cfg ADMIN_PASSWORD "")
SITE_SUFFIX=$(cfg SITE_SUFFIX fidfh.org)
SITE_SCHEME=$(cfg SITE_SCHEME https)
HTTP_PORT=$(cfg HTTP_PUBLISH_PORT 8080)
KEYCLOAK_CLIENT_ID=$(cfg KEYCLOAK_CLIENT_ID "")
DISABLE_PASSWORD_LOGIN=$(cfg DISABLE_PASSWORD_LOGIN 1)
SSO_AUTO_REDIRECT=$(cfg SSO_AUTO_REDIRECT 1)
SSO_REDIRECT_ALL=$(cfg SSO_REDIRECT_ALL "$SSO_AUTO_REDIRECT")
SSO_LOGOUT_END_SESSION=$(cfg SSO_LOGOUT_END_SESSION 1)
SSO_ROLE_PROFILES=$(cfg_app SSO_ROLE_PROFILES "$APPLICATION" "")
SSO_REQUIRED_GROUPS=$(cfg_app SSO_REQUIRED_GROUPS "$APPLICATION" "")
SSO_OPEN_PATHS=$(cfg_app SSO_OPEN_PATHS "$APPLICATION" "[]")
SSO_ROLE_PROFILES_DEFS=$(cfg SSO_ROLE_PROFILES_DEFS "{}")
SFU_URL=$(cfg SFU_URL "")
# Invités sans compte sur la visio : 1 en zone publique (le lien d'une salle
# suffit, avec son prénom), 0 en zone interne. C'est un réglage du site Suite
# (Meet Settings, « allow_guest »), qui l'emporte sur celui de chaque salle à
# sa création (suite/meet/api/meeting.py, v0.1.0) : laissé à sa valeur par
# défaut — oui — il rendait l'API d'invitation ouverte à un visiteur, quand
# bien même la page de la salle le renvoie vers Keycloak (vu au rodage).
VISIO_INVITES=$(cfg VISIO_INVITES 1)

for valeur in CLIENT DB_ROOT_SECRET ADMIN_SECRET SSO_ROLE_PROFILES SSO_REQUIRED_GROUPS SSO_OPEN_PATHS SSO_ROLE_PROFILES_DEFS SFU_URL VISIO_INVITES; do
	check_plain "$valeur" "${!valeur}"
done
case "$VISIO_INVITES" in 0 | 1) ;; *) die "VISIO_INVITES vaut 0 ou 1 (lu : $VISIO_INVITES)" ;; esac
[ -n "$DB_ROOT_SECRET" ] || die "DB_PASSWORD manquant (.env)"
[ -n "$ADMIN_SECRET" ] || die "ADMIN_PASSWORD manquant (.env)"
[ -n "$KEYCLOAK_CLIENT_ID" ] || die "KEYCLOAK_CLIENT_ID manquant (.env)"
[ -n "$(cfg KEYCLOAK_CLIENT_SECRET "")" ] || die "KEYCLOAK_CLIENT_SECRET manquant (.env)"
[[ "$SITE_SUFFIX" =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$ ]] || die "SITE_SUFFIX invalide"
[[ "$SITE_SCHEME" =~ ^https?$ ]] || die "SITE_SCHEME invalide"
case "$DISABLE_PASSWORD_LOGIN$SSO_AUTO_REDIRECT$SSO_REDIRECT_ALL$SSO_LOGOUT_END_SESSION" in
[01][01][01][01]) ;;
*) die "DISABLE_PASSWORD_LOGIN, SSO_AUTO_REDIRECT, SSO_REDIRECT_ALL et SSO_LOGOUT_END_SESSION valent 0 ou 1" ;;
esac

SITE="$CLIENT.$SITE_SUFFIX"
# Le nom public, sans port, dès que le site est servi en https : c'est
# l'inverseur de la pile (ou celui de la DMZ) qui reçoit le visiteur, sur le
# 443 du schéma ; le 8080 interne n'apparaît dans aucune adresse. host_name
# en découle, et avec lui l'URI de rappel OIDC : avec un port (vu au rodage :
# « https://test-formations.fidfh.org:8080 »), Keycloak refuserait le rappel.
HOST=$SITE
case "$SITE_SCHEME" in
	https) ;;
	http)
		case "$HTTP_PORT" in
		80) ;;
		*) HOST="$SITE:$HTTP_PORT" ;;
		esac
		;;
	*) die "SITE_SCHEME invalide" ;;
esac
SITE_URL="$SITE_SCHEME://$HOST"

# --- 1. site ----------------------------------------------------------------

echo "==> attente du backend (base démarrée, configurateur terminé)"
n=0
until dc exec -T backend grep -q db_host sites/common_site_config.json >/dev/null 2>&1; do
	n=$((n + 1))
	[ "$n" -lt 60 ] || die "backend non prêt. Voir « docker compose logs configurator »."
	sleep 5
done
dc exec -T backend test -d "apps/$SSO_APP" || die "$SSO_APP absent de l'image"
for app in "${APPS[@]}"; do
	dc exec -T backend test -d "apps/$app" || die "l'application $app est absente de l'image"
done

# Compose a fixé l'environnement des conteneurs au dernier « up -d ». L'app
# règle la clé Keycloak d'après celui du backend : il doit être celui de .env.
# Le message n'affiche aucune valeur.
for spec in \
	"SSO_ISSUER_URL:KEYCLOAK_BASE_URL" \
	"SSO_CLIENT_ID:KEYCLOAK_CLIENT_ID" \
	"SSO_CLIENT_SECRET:KEYCLOAK_CLIENT_SECRET"; do
	variable=${spec#*:}
	valeur=$(cfg "$variable" "")
	[ -n "$valeur" ] || die "$variable manquant (.env)"
	[ "$(dc exec -T backend printenv "${spec%%:*}" 2>/dev/null || true)" = "$valeur" ] ||
		die "$variable : l'environnement du conteneur backend diffère de .env. Relancer install.sh"
done

IMAGE=$(docker inspect -f '{{.Image}}' "$(dc ps -q backend)" 2>/dev/null) ||
	die "conteneur backend introuvable"
[ -n "$IMAGE" ] || die "conteneur backend introuvable"

INSTALL_ARGS=()
for app in "${APPS[@]}"; do
	INSTALL_ARGS+=(--install-app "$app")
done

if dc exec -T backend test -d "sites/$SITE"; then
	if [ "$(dc exec -T backend cat "sites/$SITE/$MARQUE_IMAGE" 2>/dev/null)" = "$IMAGE" ]; then
		echo "==> le site $SITE existe : image inchangée, ses réglages sont remis aux valeurs attendues"
	else
		# Une image nouvelle apporte du code nouveau : les applications de ce
		# site qui n'y étaient pas s'installent (les autres ne font rien), puis
		# le site migre — patches, fixtures, schéma.
		echo "==> le site $SITE existe : image changée, applications installées et migration"
		for app in "${APPS[@]}"; do
			dc exec -T backend bench --site "$SITE" install-app "$app" >/dev/null
		done
		dc exec -T backend bench --site "$SITE" migrate >/dev/null
	fi
else
	# Les secrets restent des arguments de « bench new-site », comme dans la
	# documentation amont de frappe_docker.
	echo "==> création du site $SITE avec : ${APPS[*]}"
	dc exec -T backend bench new-site \
		--mariadb-user-host-login-scope=% \
		--db-root-username root \
		--db-root-password "$DB_ROOT_SECRET" \
		--admin-password "$ADMIN_SECRET" \
		"${INSTALL_ARGS[@]}" \
		"$SITE"
fi
marque_image "sites/$SITE/$MARQUE_IMAGE" "$IMAGE"

# --- 2. réglages du site -----------------------------------------------------

echo "==> réglages du site : adresse publique, planificateur, connexion par Keycloak"
# Frappe fabrique ses URL absolues, dont l'URI de rappel OIDC, à partir de
# host_name quand il est défini.
conf host_name "\"$SITE_URL\""

# Un site Frappe v16 est livré planificateur désactivé : aucune tâche planifiée
# ne tournerait.
dc exec -T backend bench --site "$SITE" execute frappe.db.set_single_value \
	--kwargs '{"doctype": "System Settings", "fieldname": "enable_scheduler", "value": 1}' >/dev/null

if [ "$SSO_AUTO_REDIRECT" = 0 ]; then
	# Sans départ direct : Frappe garde sa page de connexion (bouton Keycloak).
	conf sso_redirect_paths "[]"
elif [ "$SSO_REDIRECT_ALL" = 1 ]; then
	# Tout visiteur demande une page : il part vers Keycloak et y revient après
	# la connexion ; restent ouverts les chemins techniques (ressources, API,
	# fichiers, socket) et ceux que le site déclare — le lien d'invité d'une
	# salle de visio.
	conf sso_redirect_all True
	conf_json sso_open_paths "$SSO_OPEN_PATHS"
fi
# Sans sso_required_groups, ce sont les groupes de la correspondance de rôles
# qui ouvrent le site ; une liste vide y admettrait tout compte du realm.
if [ -n "$SSO_REQUIRED_GROUPS" ]; then
	conf_json sso_required_groups "$SSO_REQUIRED_GROUPS"
fi
if [ -n "$SSO_ROLE_PROFILES" ]; then
	conf_json sso_role_profiles "$SSO_ROLE_PROFILES"
fi
if [ "$SSO_LOGOUT_END_SESSION" = 1 ]; then
	conf sso_logout_end_session True
else
	conf sso_logout_end_session False
fi

# --- 3. Social Login Key ----------------------------------------------------

SETUP=$(dc exec -T backend bench --site "$SITE" execute "$SSO_APP.setup_oidc.setup" | tail -n 1)
[ -n "$SETUP" ] || die "aucune clé réglée : SSO_ISSUER_URL manque à l'environnement du backend"
echo "    Social Login Key « $KEY_NAME » réglée par $SSO_APP"

ENABLED=$(dc exec -T backend bench --site "$SITE" execute frappe.client.get_count \
	--kwargs '{"doctype": "Social Login Key", "filters": {"name": "'"$KEY_NAME"'", "enable_social_login": 1}}' |
	tail -n 1 | tr -d '[:space:]')

# --- 4. hooks de l'app -------------------------------------------------------

for item in "${SSO_HOOKS[@]}"; do
	h=${item%%:*}
	f=${item#*:}
	HOOKS=$(dc exec -T backend bench --site "$SITE" execute frappe.get_hooks \
		--kwargs "{\"hook\": \"$h\", \"app_name\": \"$SSO_APP\"}" | tail -n 1)
	case "$HOOKS" in
	*"$f"*) ;;
	*) die "hook $f non trouvé sur le site" ;;
	esac
done
echo "==> $SSO_APP : ${#SSO_HOOKS[@]} hooks présents"

# --- 5. Role Profile issus des groupes ---------------------------------------
# Un profil manque : il est créé, avec les rôles que lui donne
# SSO_ROLE_PROFILES_DEFS (« profil → rôles », objet JSON). Un utilisateur qui a
# un Role Profile porte ses rôles réunis, et rien d'autre : ses rôles doivent
# donc être tous là. Un rôle que le site n'a pas arrête — l'application qui le
# fournit n'y est pas installée.
#
# Les noms se calculent ici, en Python, des deux objets JSON. Auparavant ils
# venaient d'un « bench execute json.dumps » : bench réimprime en JSON le
# résultat d'un « execute », et une chaîne JSON y revient échappée
# (« [\"FIDFH Student\"] »), que le découpage ne lisait pas — sans rien dire.
# Les quatre sites Frappe se sont ainsi retrouvés sans aucun profil : les
# groupes Keycloak ne donnaient plus de rôle (vu à la première passe complète
# de la batterie, le 2026-12-12, sur des machines neuves). Un JSON fautif
# arrête maintenant, et les profils sont contrôlés à la fin.
if [ -n "$SSO_ROLE_PROFILES" ] && [ "$SSO_ROLE_PROFILES" != "{}" ]; then
	# Nom de profil ou de rôle : lettres, chiffres, espace, soulignement, tiret.
	nom_simple='^[A-Za-z0-9][A-Za-z0-9 _-]{0,57}$'
	profils=$(python3 -c '
import json, sys
try:
    print("\n".join(sorted(set(json.loads(sys.argv[1]).values()))))
except (AttributeError, TypeError, ValueError):
    sys.exit(1)' "$SSO_ROLE_PROFILES") ||
		die "SSO_ROLE_PROFILES : objet JSON attendu (groupe → Role Profile)"
	while IFS= read -r profil; do
		[ -n "$profil" ] || continue
		[[ $profil =~ $nom_simple ]] || die "nom de Role Profile refusé : « $profil »"
		[ -z "$(existe "Role Profile" "$profil")" ] || continue
		roles=$(python3 -c '
import json, sys
try:
    print("\n".join(json.loads(sys.argv[1]).get(sys.argv[2], [])))
except (AttributeError, TypeError, ValueError):
    sys.exit(1)' "$SSO_ROLE_PROFILES_DEFS" "$profil") ||
			die "SSO_ROLE_PROFILES_DEFS : objet JSON attendu (Role Profile → rôles)"
		[ -n "$roles" ] || die "profil « $profil » : aucun rôle dans SSO_ROLE_PROFILES_DEFS"
		lignes=""
		while IFS= read -r role; do
			[ -n "$role" ] || continue
			[[ $role =~ $nom_simple ]] || die "nom de rôle refusé : « $role »"
			[ -n "$(existe "Role" "$role")" ] ||
				die "rôle « $role » absent du site $SITE (profil « $profil ») : l application qui le fournit n y est pas installée"
			lignes="${lignes:+$lignes, }{\"role\": \"$role\"}"
		done <<<"$roles"
		dc exec -T backend bench --site "$SITE" execute frappe.client.insert \
			--kwargs '{"doc": {"doctype": "Role Profile", "role_profile": "'"$profil"'", "roles": ['"$lignes"']}}' >/dev/null
		echo "    Role Profile « $profil » créé"
	done <<<"$profils"
	# Contrôle : la correspondance ne nomme que des profils du site.
	manquants=""
	while IFS= read -r profil; do
		[ -n "$profil" ] || continue
		[ -n "$(existe "Role Profile" "$profil")" ] || manquants="$manquants $profil"
	done <<<"$profils"
	[ -z "$manquants" ] || die "Role Profile toujours absents du site $SITE :$manquants"
fi

# --- 6. site Suite : le serveur SFU et les invités ----------------------------
# stacks/suite/SUITE-MEET.md : deux clés du site, l'origine publique du SFU
# (en https, sans chemin) et le secret qui signe les jetons des participants.
# Le secret va de l'environnement au site sans s'afficher. Puis le réglage des
# invités sans compte (VISIO_INVITES), remis à chaque passage.
if [[ " ${APPS[*]} " == *" suite "* ]]; then
	[ -n "$SFU_URL" ] || die "SFU_URL manque (.env) : un site Suite a besoin de son serveur SFU"
	[ -n "${SFU_SECRET:-}" ] || die "SFU_SECRET manque : lancer d abord « role.sh sfu », puis le rôle de cette pile"
	dc exec -T -e SFU_SECRET -e SITE="$SITE" -e SFU_URL="$SFU_URL" -e INVITES="$VISIO_INVITES" backend bash -c '
		bench --site "$SITE" set-config sfu_server_url "$SFU_URL" &&
		bench --site "$SITE" set-config sfu_secret "$SFU_SECRET" &&
		bench --site "$SITE" execute frappe.db.set_single_value --kwargs "{\"doctype\": \"Meet Settings\", \"fieldname\": \"allow_guest\", \"value\": $INVITES}" &&
		bench --site "$SITE" execute frappe.db.commit &&
		bench --site "$SITE" clear-cache' >/dev/null
	echo "    serveur SFU : $SFU_URL ; invités sans compte : $([ "$VISIO_INVITES" = 1 ] && echo admis || echo exclus)"
fi

# --- 7. connexions sans Keycloak ----------------------------------------------

if [ "$DISABLE_PASSWORD_LOGIN" = 1 ]; then
	[ "$ENABLED" = 1 ] || die "clé Keycloak non vérifiée : connexion par mot de passe laissée active"
	# Ces trois réglages sont ceux du site, dans sa base (System Settings,
	# Website Settings).
	dc exec -T backend bench --site "$SITE" execute frappe.db.set_single_value \
		--kwargs '{"doctype": "System Settings", "fieldname": "disable_user_pass_login", "value": 1}' >/dev/null
	# Frappe propose aussi un login par lien envoyé par e-mail.
	dc exec -T backend bench --site "$SITE" execute frappe.db.set_single_value \
		--kwargs '{"doctype": "System Settings", "fieldname": "login_with_email_link", "value": 0}' >/dev/null
	# L'inscription locale crée un compte sans passer par Keycloak.
	dc exec -T backend bench --site "$SITE" execute frappe.db.set_single_value \
		--kwargs '{"doctype": "Website Settings", "fieldname": "disable_signup", "value": 1}' >/dev/null
fi

echo "==> site $SITE prêt : $SITE_URL"
