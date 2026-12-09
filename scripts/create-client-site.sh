#!/usr/bin/env bash
#
# Crée un site client de la maquette DMZ. Un site Frappe = une entreprise cliente.
#
#   1. bench new-site <client>.<SITE_SUFFIX>, avec payments, lms, raven et
#      fidfh_sso
#   2. réglages du site : adresse publique (host_name), planificateur activé,
#      départ direct vers Keycloak ou non (sso_redirect_paths), correspondance
#      « groupe Keycloak → Role Profile » (sso_role_profiles)
#   3. Social Login Key « keycloak » : réglée par fidfh_sso d'après
#      l'environnement du conteneur backend, comme après chaque migrate
#   4. app fidfh_sso : ses hooks, contrôlés un par un
#   5. Role Profile de démonstration « FIDFH Student » (Keycloak de test)
#   6. voies de connexion sans Keycloak fermées (mot de passe, lien e-mail,
#      inscription locale)
#
# Usage :
#   ./create-client-site.sh <client>
#   ./create-client-site.sh client1     ->  http://client1.localhost:8080
#
# Les paramètres sont lus dans .env (modèle : .env.example). Une variable
# d'environnement de même nom est prioritaire.
#
# Les secrets de Keycloak ne passent pas par ce script : Compose les donne au
# conteneur backend (compose.yaml, service backend) et l'app les lit là.

set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."

# Sous Git Bash, MSYS réécrit en chemin Windows les arguments de docker.exe qui
# commencent par « / ». Aucun argument de ce script n'est un chemin hôte.
export MSYS_NO_PATHCONV=1

APPS=(payments lms raven fidfh_sso) # lms exige payments : cet ordre compte
SSO_APP=fidfh_sso # app de la maquette : clé Keycloak, départ direct, rôles
KEY_NAME=keycloak # nom du Social Login Key, forgé par Frappe depuis « Keycloak »
REDIRECT_PATH=/api/method/frappe.integrations.oauth2_logins.login_via_keycloak
# Les hooks de l'app, contrôlés un par un une fois le site créé.
SSO_HOOKS=(
	"before_request:$SSO_APP.sso_redirect.redirect_to_sso"
	"after_request:$SSO_APP.sso_redirect.mark_on_response"
	"on_logout:$SSO_APP.sso_redirect.note_logout"
	"on_social_login:$SSO_APP.roles.sync_role_profiles"
	"after_migrate:$SSO_APP.setup_oidc.setup"
)
DEMO_ROLE_PROFILE="FIDFH Student" # profil de démonstration du Keycloak de test (étape 5)

die() {
	echo "erreur : $*" >&2
	exit 1
}

# cfg CLEF DÉFAUT : variable d'environnement, sinon .env de la pile Frappe
cfg() {
	local v
	v=$(grep -E "^$1=" stacks/frappe/.env 2>/dev/null | tail -n 1 | cut -d= -f2-)
	v=${v%$'\r'} # un .env enregistré avec des fins de ligne Windows
	v=${v#\"}
	v=${v%\"}
	echo "${!1:-${v:-$2}}"
}

# Valeur en chaîne JSON, guillemets compris. Échappe ce que JSON impose :
# barre oblique inverse, guillemet et caractères de contrôle.
json_str() {
	local s=$1
	s=${s//\\/\\\\}
	s=${s//\"/\\\"}
	s=${s//$'\n'/\\n}
	s=${s//$'\r'/\\r}
	s=${s//$'\t'/\\t}
	printf '"%s"' "$s"
}

# Refuse les caractères de contrôle dans une valeur saisie : JSON ne les
# admet pas dans une chaîne, et json_str ne les échappe pas.
check_plain() {
	if [[ $2 =~ [[:cntrl:]] ]]; then
		die "$1 : caractère de contrôle interdit"
	fi
}

dc() {
	docker compose -f stacks/frappe/compose.yaml "$@"
}

# --- paramètres ---------------------------------------------------------------

if [ $# -ne 1 ]; then
	echo "usage : $0 <client>" >&2
	exit 2
fi
CLIENT=$1
[[ "$CLIENT" =~ ^[a-z0-9]([a-z0-9-]{0,38}[a-z0-9])?$ ]] ||
	die "nom de client invalide : lettres, chiffres et tirets, en minuscules"

DB_ROOT_SECRET=$(cfg DB_PASSWORD "")
ADMIN_SECRET=$(cfg ADMIN_PASSWORD "")
SITE_SUFFIX=$(cfg SITE_SUFFIX localhost)
SITE_SCHEME=$(cfg SITE_SCHEME http)
HTTP_PORT=$(cfg HTTP_PUBLISH_PORT 8080)
KEYCLOAK_CLIENT_ID=$(cfg KEYCLOAK_CLIENT_ID "")
DISABLE_PASSWORD_LOGIN=$(cfg DISABLE_PASSWORD_LOGIN 1)
SSO_AUTO_REDIRECT=$(cfg SSO_AUTO_REDIRECT 1)
SSO_ROLE_PROFILES=$(cfg SSO_ROLE_PROFILES "") # {groupe Keycloak: Role Profile Frappe}

# Contrôles : chaque message nomme la variable telle que l'utilisateur l'a saisie.
check_plain CLIENT "$CLIENT"
check_plain DB_PASSWORD "$DB_ROOT_SECRET"
check_plain ADMIN_PASSWORD "$ADMIN_SECRET"
[ -n "$DB_ROOT_SECRET" ] || die "DB_PASSWORD manquant (stacks/frappe/.env)"
[ -n "$ADMIN_SECRET" ] || die "ADMIN_PASSWORD manquant (stacks/frappe/.env)"
[[ "$SITE_SUFFIX" =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$ ]] || die "SITE_SUFFIX invalide : $SITE_SUFFIX"
[[ "$SITE_SCHEME" =~ ^https?$ ]] || die "SITE_SCHEME invalide : $SITE_SCHEME"
[[ "$HTTP_PORT" =~ ^[0-9]+$ ]] || die "HTTP_PUBLISH_PORT invalide : $HTTP_PORT"
case "$DISABLE_PASSWORD_LOGIN" in
	0 | 1) ;;
	*) die "DISABLE_PASSWORD_LOGIN : 0 ou 1" ;;
esac
case "$SSO_AUTO_REDIRECT" in
	0 | 1) ;;
	*) die "SSO_AUTO_REDIRECT : 0 ou 1" ;;
esac
check_plain SSO_ROLE_PROFILES "$SSO_ROLE_PROFILES"

SITE="$CLIENT.$SITE_SUFFIX"

# Adresse publique, sans le port quand il est implicite pour le schéma.
HOST=$SITE
case "$SITE_SCHEME:$HTTP_PORT" in
	http:80 | https:443) ;;
	*) HOST="$SITE:$HTTP_PORT" ;;
esac
SITE_URL="$SITE_SCHEME://$HOST"

# --- 1. site ----------------------------------------------------------------

echo "==> attente du backend (base démarrée, configurateur terminé)"
ready=0
for _ in $(seq 1 60); do
	if dc exec -T backend grep -q db_host sites/common_site_config.json >/dev/null 2>&1; then
		ready=1
		break
	fi
	sleep 5
done
[ "$ready" = 1 ] ||
	die "backend non prêt. Lancer « docker compose up -d », puis « docker compose logs configurator »."

if dc exec -T backend test -d "sites/$SITE"; then
	die "le site $SITE existe déjà"
fi
dc exec -T backend test -d "apps/$SSO_APP" ||
	die "$SSO_APP absent de l'image : la reconstruire"

# Sur un port autre que 80 et 443, l'URI de redirection ne garde son port que
# si l'image transmet l'en-tête Host avec son port (NGINX_HOST_WITH_PORT=true
# au build). Avec une image qui ne le fait pas, le fournisseur d'identité
# refuse l'URI.
if [[ "$HOST" == *:* ]] &&
	! dc exec -T backend grep -q 'proxy_set_header Host \$http_host;' /templates/nginx/frappe.conf.template >/dev/null 2>&1; then
	die "cette image transmet le nom d'hôte sans son port ; la reconstruire avec --build-arg NGINX_HOST_WITH_PORT=true"
fi

# Compose a fixé l'environnement des conteneurs au dernier « up -d ». L'app règle
# la clé Keycloak d'après celui du backend : il doit être celui de .env, sinon
# le site reçoit d'anciens identifiants. Le message n'affiche aucune valeur.
for spec in \
	"SSO_ISSUER_URL:KEYCLOAK_BASE_URL" \
	"SSO_CLIENT_ID:KEYCLOAK_CLIENT_ID" \
	"SSO_CLIENT_SECRET:KEYCLOAK_CLIENT_SECRET"; do
	container=${spec%%:*}
	variable=${spec#*:}
	value=$(cfg "$variable" "")
	[ -n "$value" ] || die "$variable manquant (stacks/frappe/.env)"
	[ "$(dc exec -T backend printenv "$container" 2>/dev/null || true)" = "$value" ] ||
		die "$variable : l'environnement du conteneur backend diffère de .env. Recréer les conteneurs : docker compose up -d"
done

INSTALL_ARGS=()
for app in "${APPS[@]}"; do
	INSTALL_ARGS+=(--install-app "$app")
done

# Les secrets restent des arguments de `bench new-site`, comme dans la
# documentation amont de frappe_docker ; ils ne sont jamais écrits sur disque.
NEW_SITE_ARGS=(
	--mariadb-user-host-login-scope=%
	--db-root-username root
	--db-root-password "$DB_ROOT_SECRET"
	--admin-password "$ADMIN_SECRET"
	"${INSTALL_ARGS[@]}"
	"$SITE"
)

echo "==> création du site $SITE avec : ${APPS[*]}"
dc exec -T backend bench new-site "${NEW_SITE_ARGS[@]}"

# --- 2. réglages du site -----------------------------------------------------

echo "==> réglages du site : adresse publique, planificateur, départ direct"

# Frappe fabrique ses URL absolues, dont l'URI de redirection OIDC, à partir de
# host_name quand il est défini, sinon de l'en-tête Host. Le nginx amont
# transmet le nom d'hôte sans le port : sur un port non standard, l'URI perd
# son port et Keycloak le refuse. La maquette n'a pas de SSO_SITE_URL (ses sites
# n'ont pas la même adresse) : fidfh_sso garde celle-ci.
dc exec -T backend bench --site "$SITE" execute frappe.installer.update_site_config \
	--kwargs '{"key": "host_name", "value": "'"$SITE_URL"'"}'

# Un site Frappe v16 est livré planificateur désactivé : aucune tâche planifiée
# (files d'e-mails, rappels) ne tournerait.
dc exec -T backend bench --site "$SITE" execute frappe.db.set_single_value \
	--kwargs '{"doctype": "System Settings", "fieldname": "enable_scheduler", "value": 1}'

# 1 : un visiteur qui demande /login ou la page d'accueil part vers Keycloak.
# 0 : la liste vide retire toute page (fidfh_sso.sso_redirect) ; la page de
# connexion de Frappe sert, avec son bouton Keycloak.
if [ "$SSO_AUTO_REDIRECT" = "0" ]; then
	dc exec -T backend bench --site "$SITE" execute frappe.installer.update_site_config \
		--kwargs '{"key": "sso_redirect_paths", "value": []}' >/dev/null
fi

# Correspondance « groupe Keycloak → Role Profile Frappe », lue par fidfh_sso à
# chaque connexion.
if [ -n "$SSO_ROLE_PROFILES" ]; then
	roles_json=$(json_str "$SSO_ROLE_PROFILES")
	dc exec -T backend bench --site "$SITE" execute json.loads \
		--kwargs "{\"s\": $roles_json}" >/dev/null ||
		die "SSO_ROLE_PROFILES : objet JSON attendu, {groupe Keycloak: Role Profile Frappe}"
	dc exec -T backend bench --site "$SITE" execute frappe.installer.update_site_config \
		--kwargs "{\"key\": \"sso_role_profiles\", \"value\": json.loads($roles_json)}"
fi

# --- 3. Social Login Key ----------------------------------------------------

# fidfh_sso règle la clé « keycloak » d'après l'environnement du backend :
# c'est la fonction que Frappe lance après chaque migrate. Aucun autre endroit
# ne connaît le secret du client.
echo "==> Social Login Key « $KEY_NAME » : réglée par $SSO_APP d'après l'environnement du backend"
SETUP=$(dc exec -T backend bench --site "$SITE" execute "$SSO_APP.setup_oidc.setup" | tail -n 1)
[ -n "$SETUP" ] || die "aucune clé réglée : SSO_ISSUER_URL manque à l'environnement du backend"
echo "    $SETUP"

ENABLED=$(dc exec -T backend bench --site "$SITE" execute frappe.client.get_count \
	--kwargs '{"doctype": "Social Login Key", "filters": {"name": "'"$KEY_NAME"'", "enable_social_login": 1}}' |
	tail -n 1 | tr -d '[:space:]')

# --- 4. hooks de l'app -------------------------------------------------------

# La page de connexion de Frappe reste joignable à /login?no_sso=1.
echo "==> $SSO_APP : hooks"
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

# --- 5. rôles issus de Keycloak -------------------------------------------------
#
# Avec le Keycloak de test, l'utilisateur de test appartient au groupe
# « lms-student ». Le profil de démonstration « FIDFH Student » porte le rôle
# LMS Student, celui que LMS donne à tout compte neuf : il montre la
# synchronisation sans rien changer aux droits. Un Keycloak réel a ses propres
# groupes ; ses Role Profile se créent dans Frappe, avec leurs rôles.

if [ -n "$SSO_ROLE_PROFILES" ]; then
	echo "==> rôles issus de Keycloak : $SSO_ROLE_PROFILES"
	case "$SSO_ROLE_PROFILES" in
		*"$(json_str "$DEMO_ROLE_PROFILE")"*)
			EXISTS=$(dc exec -T backend bench --site "$SITE" execute frappe.db.exists \
				--kwargs '{"dt": "Role Profile", "dn": "'"$DEMO_ROLE_PROFILE"'"}' | tail -n 1)
			[ -n "$EXISTS" ] ||
				dc exec -T backend bench --site "$SITE" execute frappe.client.insert \
					--kwargs '{"doc": {"doctype": "Role Profile", "role_profile": "'"$DEMO_ROLE_PROFILE"'", "roles": [{"role": "LMS Student"}]}}' >/dev/null
			;;
	esac
fi

# --- 6. logins sans Keycloak -------------------------------------------------

if [ "$DISABLE_PASSWORD_LOGIN" = "1" ]; then
	[ "$ENABLED" = 1 ] || die "clé Keycloak non vérifiée : login par mot de passe laissé actif"
	echo "==> fermeture des voies de connexion sans Keycloak"
	dc exec -T backend bench --site "$SITE" execute frappe.db.set_single_value \
		--kwargs '{"doctype": "System Settings", "fieldname": "disable_user_pass_login", "value": 1}'

	# Frappe propose aussi, actif par défaut, un login par lien envoyé par e-mail :
	# il se passe de Keycloak autant que le mot de passe.
	dc exec -T backend bench --site "$SITE" execute frappe.db.set_single_value \
		--kwargs '{"doctype": "System Settings", "fieldname": "login_with_email_link", "value": 0}'

	# L'inscription locale crée un compte Frappe sans passer par Keycloak. Frappe
	# n'a pas de page /signup : le formulaire est l'ancre #signup de /login, que
	# le départ direct fait déjà quitter. disable_signup (Website Settings) la
	# ferme nativement : les fonctions d'inscription de Frappe et de LMS refusent,
	# et /login affiche « Signup Disabled » à la place du formulaire.
	dc exec -T backend bench --site "$SITE" execute frappe.db.set_single_value \
		--kwargs '{"doctype": "Website Settings", "fieldname": "disable_signup", "value": 1}'
fi

# Les processus web gardent la configuration d'un site en mémoire pendant 60 s.
# On les relance : les réglages ci-dessus s'appliquent dès maintenant.
# L'attente se fait depuis le conteneur, sur le port local du backend : l'adresse
# publique du site n'y est pas forcément joignable (NAT, pare-feu). L'en-tête
# Host lui sert à choisir le site. La sortie passe par une redirection du
# shell : sous MSYS_NO_PATHCONV, curl ne peut pas ouvrir /dev/null. --fail : une
# réponse d'erreur n'est pas un backend prêt.
dc restart -t 5 backend >/dev/null
n=0
until dc exec -T backend curl -s --fail -H "Host: $HOST" http://127.0.0.1:8000/api/method/ping >/dev/null 2>&1; do
	n=$((n + 1))
	[ "$n" -lt 30 ] || die "backend sans réponse après son relancement"
	sleep 2
done

# --- récapitulatif -----------------------------------------------------------

PASSWORD_NOTE="actifs"
if [ "$DISABLE_PASSWORD_LOGIN" = "1" ]; then
	PASSWORD_NOTE="fermés (mot de passe, lien e-mail, inscription locale)"
fi

LOGIN_NOTE="$SITE_URL/login : page de connexion, bouton Keycloak"
if [ "$SSO_AUTO_REDIRECT" = "1" ]; then
	LOGIN_NOTE="$SITE_URL/login et la page d'accueil : partent directement vers Keycloak
  Page locale   $SITE_URL/login?no_sso=1 : page de connexion de Frappe, sans départ automatique"
fi

ROLE_NOTE="non synchronisés (SSO_ROLE_PROFILES vide)"
if [ -n "$SSO_ROLE_PROFILES" ]; then
	ROLE_NOTE="$SSO_ROLE_PROFILES (groupes Keycloak → Role Profile, à chaque connexion)"
fi

cat <<EOF

Site créé : $SITE
  Frappe        $SITE_URL
  LMS           $SITE_URL/lms
  Raven         $SITE_URL/raven
  Connexion     $LOGIN_NOTE
  Sans Keycloak $PASSWORD_NOTE
  Rôles         $ROLE_NOTE

À enregistrer dans Keycloak, sur le client $KEYCLOAK_CLIENT_ID
  (confidentiel, flux standard), comme URI de redirection valide :
  $SITE_URL$REDIRECT_PATH

Réactiver les voies de connexion sans Keycloak si besoin :
  docker compose -f stacks/frappe/compose.yaml exec backend bench --site $SITE execute frappe.db.set_single_value --kwargs '{"doctype": "System Settings", "fieldname": "disable_user_pass_login", "value": 0}'
  docker compose -f stacks/frappe/compose.yaml exec backend bench --site $SITE execute frappe.db.set_single_value --kwargs '{"doctype": "System Settings", "fieldname": "login_with_email_link", "value": 1}'
  docker compose -f stacks/frappe/compose.yaml exec backend bench --site $SITE execute frappe.db.set_single_value --kwargs '{"doctype": "Website Settings", "fieldname": "disable_signup", "value": 0}'
EOF
