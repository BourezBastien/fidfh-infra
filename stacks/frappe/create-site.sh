#!/usr/bin/env bash
#
# Crée un site Frappe de la pile, avec la connexion obligatoire par Keycloak.
# Un site par nom public, sur le même bench (l'en-tête Host choisit le site).
#
#   1. bench new-site <nom>, avec les applications demandées et fidfh_sso ;
#   2. réglages du site : adresse publique (host_name), planificateur activé,
#      départ direct vers Keycloak, correspondance « groupe Keycloak →
#      Role Profile » (sso_role_profiles) ;
#   3. Social Login Key « keycloak » : réglée par fidfh_sso d'après
#      l'environnement du conteneur backend, comme après chaque migrate ;
#   4. app fidfh_sso : ses hooks, contrôlés un un par un ;
#   5. Role Profile « FIDFH Student » (groupe de test) ;
#   6. voies de connexion sans Keycloak fermées (mot de passe, lien e-mail,
#      inscription locale).
#
# Usage, en root DANS la VM (répertoire /opt/fidfh/frappe, par install.sh) :
#   ./create-site.sh <préfixe-du-nom> [application…]
#   ./create-site.sh test-formations payments lms
#
# Les paramètres sont lus dans .env (modèle : .env.example). Les secrets de
# Keycloak ne passent pas par ce script : Compose les donne au conteneur
# backend, et l'app les lit là.

set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")"

SSO_APP=fidfh_sso # app de l'image : clé Keycloak, départ direct, rôles
APPS_PAR_DEFAUT=(payments lms raven fidfh_sso) # lms exige payments : cet ordre compte
KEY_NAME=keycloak # nom du Social Login Key, forgé par Frappe depuis « Keycloak »
# Les hooks de l'app, contrôlés un par un une fois le site créé.
SSO_HOOKS=(
	"before_request:$SSO_APP.sso_redirect.redirect_to_sso"
	"after_request:$SSO_APP.sso_redirect.mark_on_response"
	"on_logout:$SSO_APP.sso_redirect.note_logout"
	"on_social_login:$SSO_APP.roles.sync_role_profiles"
	"after_migrate:$SSO_APP.setup_oidc.setup"
)
DEMO_ROLE_PROFILE="FIDFH Student"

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

DB_ROOT_SECRET=$(cfg DB_PASSWORD "")
ADMIN_SECRET=$(cfg ADMIN_PASSWORD "")
SITE_SUFFIX=$(cfg SITE_SUFFIX fidfh.org)
SITE_SCHEME=$(cfg SITE_SCHEME https)
HTTP_PORT=$(cfg HTTP_PUBLISH_PORT 8080)
KEYCLOAK_CLIENT_ID=$(cfg KEYCLOAK_CLIENT_ID "")
DISABLE_PASSWORD_LOGIN=$(cfg DISABLE_PASSWORD_LOGIN 1)
SSO_AUTO_REDIRECT=$(cfg SSO_AUTO_REDIRECT 1)
SSO_ROLE_PROFILES=$(cfg SSO_ROLE_PROFILES "")

for valeur in CLIENT DB_ROOT_SECRET ADMIN_SECRET SSO_ROLE_PROFILES; do
	check_plain "$valeur" "${!valeur}"
done
[ -n "$DB_ROOT_SECRET" ] || die "DB_PASSWORD manquant (.env)"
[ -n "$ADMIN_SECRET" ] || die "ADMIN_PASSWORD manquant (.env)"
[ -n "$KEYCLOAK_CLIENT_ID" ] || die "KEYCLOAK_CLIENT_ID manquant (.env)"
[ -n "$(cfg KEYCLOAK_CLIENT_SECRET "")" ] || die "KEYCLOAK_CLIENT_SECRET manquant (.env)"
[[ "$SITE_SUFFIX" =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$ ]] || die "SITE_SUFFIX invalide"
[[ "$SITE_SCHEME" =~ ^https?$ ]] || die "SITE_SCHEME invalide"
case "$DISABLE_PASSWORD_LOGIN$SSO_AUTO_REDIRECT" in
	00 | 01 | 10 | 11) ;;
	*) die "DISABLE_PASSWORD_LOGIN et SSO_AUTO_REDIRECT valent 0 ou 1" ;;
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

INSTALL_ARGS=()
for app in "${APPS[@]}"; do
	INSTALL_ARGS+=(--install-app "$app")
done

if dc exec -T backend test -d "sites/$SITE"; then
	echo "==> le site $SITE existe : ses réglages sont remis aux valeurs attendues"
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

# --- 2. réglages du site -----------------------------------------------------

echo "==> réglages du site : adresse publique, planificateur, départ direct"
# Frappe fabrique ses URL absolues, dont l'URI de rappel OIDC, à partir de
# host_name quand il est défini.
dc exec -T backend bench --site "$SITE" execute frappe.installer.update_site_config \
	--kwargs '{"key": "host_name", "value": "'"$SITE_URL"'"}' >/dev/null

# Un site Frappe v16 est livré planificateur désactivé : aucune tâche planifiée
# ne tournerait.
dc exec -T backend bench --site "$SITE" execute frappe.db.set_single_value \
	--kwargs '{"doctype": "System Settings", "fieldname": "enable_scheduler", "value": 1}' >/dev/null

if [ "$SSO_AUTO_REDIRECT" = "0" ]; then
	dc exec -T backend bench --site "$SITE" execute frappe.installer.update_site_config \
		--kwargs '{"key": "sso_redirect_paths", "value": []}' >/dev/null
fi

if [ -n "$SSO_ROLE_PROFILES" ]; then
	roles_json=$(json_str "$SSO_ROLE_PROFILES")
	dc exec -T backend bench --site "$SITE" execute json.loads \
		--kwargs "{\"s\": $roles_json}" >/dev/null ||
		die "SSO_ROLE_PROFILES : objet JSON attendu"
	dc exec -T backend bench --site "$SITE" execute frappe.installer.update_site_config \
		--kwargs "{\"key\": \"sso_role_profiles\", \"value\": json.loads($roles_json)}" >/dev/null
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

# --- 5. rôle issu du groupe de test -----------------------------------------
# Uniquement là où lms est installé : le rôle « LMS Student » vient de lui.
# Ailleurs (chat, visio), Frappe refuse le Role Profile (« Could not find
# Row #1: Role: LMS Student ») — vu au rodage, sur le site chat.
if [[ " ${APPS[*]} " == *" lms "* && "$SSO_ROLE_PROFILES" == *"$(json_str "$DEMO_ROLE_PROFILE")"* ]]; then
	EXISTS=$(dc exec -T backend bench --site "$SITE" execute frappe.db.exists \
		--kwargs '{"dt": "Role Profile", "dn": "'"$DEMO_ROLE_PROFILE"'"}' | tail -n 1)
	[ -n "$EXISTS" ] ||
		dc exec -T backend bench --site "$SITE" execute frappe.client.insert \
			--kwargs '{"doc": {"doctype": "Role Profile", "role_profile": "'"$DEMO_ROLE_PROFILE"'", "roles": [{"role": "LMS Student"}]}}' >/dev/null
fi

# --- 6. connexions sans Keycloak ----------------------------------------------

if [ "$DISABLE_PASSWORD_LOGIN" = "1" ]; then
	[ "$ENABLED" = 1 ] || die "clé Keycloak non vérifiée : connexion par mot de passe laissée active"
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
