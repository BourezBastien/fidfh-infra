#!/usr/bin/env bash
#
# Batterie de la maquette DMZ : une ligne par contrôle, un code de retour non
# nul si l'un d'eux échoue. Elle passe par des flux en curl, sans navigateur :
# les cookies Secure que Keycloak pose sur *.localhost sont renvoyés à la main
# (oidc-flow.sh).
#
#   fidfh-infra/tests/maquette/check-all.sh
#
# Il faut la maquette en marche avec son Keycloak de test, et son site créé
# (maquette-dmz/README.md, sections 2 et 3). Compter quelques minutes : la garde
# de déconnexion y attend une minute.
#
# Variables d'environnement, toutes facultatives :
#   MAQUETTE  dossier de la maquette. Défaut : le dossier voisin de fidfh-infra
#   SITE      site testé (défaut : client1.localhost)
#   IMAGE     identifiant attendu de l'image, 12 premiers caractères
#   KEEP      1 : conserve le dossier de travail (pages, en-têtes, cookies)
#             et en affiche le chemin
#
# Les identifiants de l'utilisateur de test viennent du .env de la maquette et
# ne s'affichent pas. Les tests de fidfh_sso créent et suppriment leurs
# documents et restituent la clé « keycloak » du site. La batterie règle
# allow_tests à 1 sur le site : à ne lancer que sur un site de test.

set -uo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
MAQUETTE=${MAQUETTE:-"$(cd "$HERE/../../.." && pwd)/maquette-dmz"}
SITE=${SITE:-client1.localhost}
IMAGE=${IMAGE:-}
KEEP=${KEEP:-0}
FAIL=0
# Tests de fidfh_sso : sur le site, puis sans Frappe (deux groupes). À changer
# quand des tests s'ajoutent.
UNIT_SITE=36
UNIT_PURE=21
# Adresse d'un compte qui ne doit jamais être créé.
NOBODY="nobody-$(date +%s)@example.org"

[ -f "$MAQUETTE/.env" ] || {
	echo "erreur : $MAQUETTE/.env absent (MAQUETTE=$MAQUETTE)" >&2
	exit 2
}

# La pile se pilote depuis son dossier : Compose y lit .env et les fichiers de
# la pile. Le dossier courant du shell ne change pas. Sous Git Bash, un
# argument qui commence par « / » est réécrit en chemin Windows avant d'atteindre
# Docker : la variable le désactive pour ces seuls appels.
dc() { (cd "$MAQUETTE" && MSYS_NO_PATHCONV=1 docker compose -f compose.yaml -f compose.keycloak-test.yaml "$@"); }
# Valeur d'une variable du .env de la maquette.
envval() { /usr/bin/grep "^$1=" "$MAQUETTE/.env" | tail -n 1 | cut -d= -f2- | tr -d '\r'; }
# ok LIBELLÉ attendu obtenu
ok() {
	if [ "$2" = "$3" ]; then echo "ok    $1 : $3"; else echo "ECHEC $1 : attendu « $2 », obtenu « $3 »"; FAIL=1; fi
}
# okd LIBELLÉ motif obtenu : la valeur obtenue doit contenir le motif
okd() {
	if [[ "$3" == *"$2"* ]]; then echo "ok    $1 : contient « $2 »"; else echo "ECHEC $1 : « $2 » absent de « $3 »"; FAIL=1; fi
}
# okn LIBELLÉ indésirable obtenu : la valeur obtenue ne doit pas y être égale
okn() {
	if [ "$2" != "$3" ]; then echo "ok    $1 : $3"; else echo "ECHEC $1 : obtenu « $3 »"; FAIL=1; fi
}
# Valeur d'un champ d'un DocType à formulaire unique. bench execute n'imprime
# rien pour une valeur à 0 : un champ attendu à 0 se lit par single_raw.
single() { dc exec -T backend bench --site "$SITE" execute frappe.db.get_single_value --kwargs "{\"doctype\": \"$2\", \"fieldname\": \"$1\"}" 2>&1 | tail -n 1; }
# Valeur attendue « 0 » ou « 1 », lue brute dans tabSingles. Le DocType et le
# champ sont des paramètres de la requête.
single_raw() { dc exec -T backend bench --site "$SITE" execute frappe.db.sql --kwargs "{\"query\": \"select value from tabSingles where doctype=%(doctype)s and field=%(field)s\", \"values\": {\"doctype\": \"$2\", \"field\": \"$1\"}}" 2>&1 | tail -n 1 | tr -d '[]"() '; }
loc() { curl -s -o /dev/null -D - "$@" | /usr/bin/grep -i '^location:' | cut -d' ' -f2- | tr -d '\r'; }
code() { curl -s -o /dev/null -w '%{http_code}' "$@"; }
# Noms des cookies posés par une réponse.
cookies_of() { curl -s -o /dev/null -D - "$@" | /usr/bin/grep -i '^set-cookie:' | sed -E 's/^[^:]*: *//; s/;.*$//' | cut -d= -f1 | tr '\n' ' '; }
# Un champ du Social Login Key « keycloak ».
field() { dc exec -T backend bench --site "$SITE" execute frappe.db.get_value --kwargs "{\"doctype\": \"Social Login Key\", \"filters\": {\"name\": \"keycloak\"}, \"fieldname\": \"$1\"}" 2>&1 | tail -n 1 | tr -d '"'; }
# Le secret stocké est-il celui de l'environnement du conteneur ? (aucun secret affiché)
secret_check() { dc exec -T -i backend bash -c 'cd sites && ../env/bin/python - "$1"' _ "$SITE" <"$HERE/secret-check.py" 2>&1 | tail -n 1; }

T=$(mktemp -d)
fin() {
	if [ "$KEEP" = 1 ]; then echo "dossier de travail conservé : $T"; else rm -rf "$T"; fi
}
trap fin EXIT

# Adresse du site, de ses réglages de publication.
SCHEME=$(envval SITE_SCHEME)
PORT=$(envval HTTP_PUBLISH_PORT)
HOST=$SITE
case "$SCHEME:$PORT" in
	http:80 | https:443) ;;
	*) HOST="$SITE:$PORT" ;;
esac
B="$SCHEME://$HOST"
KC=$(envval KEYCLOAK_BASE_URL)
TEST_EMAIL=$(envval KEYCLOAK_TEST_EMAIL)
PORT_MARK="$SITE%3A$PORT" # le port, dans un redirect_uri encodé
export "KC_USER=$(envval KEYCLOAK_TEST_USERNAME)" "KC_PASSWORD=$(envval KEYCLOAK_TEST_PASSWORD)"
export BASE=$B WORK=$T

echo "--- services"
st() { dc ps -a --format '{{.Service}} {{.Status}}'; }
ok "services listés (hors configurator, achevé)" 11 "$(/usr/bin/grep -vc '^configurator' <<<"$(st)")"
ok "services en marche" 11 "$(/usr/bin/grep -v '^configurator' <<<"$(st)" | /usr/bin/grep -c 'Up')"
ok "configurator" "Exited (0)" "$(/usr/bin/grep '^configurator' <<<"$(st)" | cut -d' ' -f2-3)"
SERVICES=$(/usr/bin/grep -v '^configurator' <<<"$(st)" | cut -d' ' -f1)
for s in db keycloak-test; do ok "$s sain" sain "$(/usr/bin/grep "^$s " <<<"$(st)" | /usr/bin/grep -q '(healthy)' && echo sain || echo KO)"; done
r=$(for s in $SERVICES; do docker inspect "frappe-dmz-$s-1" --format '{{.RestartCount}}'; done | sort -u | tr '\n' ' ')
ok "redémarrages (toutes valeurs)" "0 " "$r"
RUNNING_IMAGE=$(docker inspect frappe-dmz-backend-1 --format '{{.Image}}' | cut -c8-19)
if [ -n "$IMAGE" ]; then ok "image des conteneurs" "$IMAGE" "$RUNNING_IMAGE"; else echo "info  image des conteneurs : $RUNNING_IMAGE"; fi

echo "--- HTTP"
for p in /lms /lms/courses /raven; do ok "GET $p" 200 "$(code "$B$p")"; done
ok "GET /api/method/ping" 200 "$(code "$B/api/method/ping")"
ok "GET /app" 301 "$(code "$B/app")"
ok "GET /socket.io (poignée de main)" 200 "$(code "$B/socket.io/?EIO=4&transport=polling")"
ok "ping" '{"message":"pong"}' "$(curl -s "$B/api/method/ping")"
curl -s -o "$T/login.html" "$B/login?no_sso=1"
ASSET=$(/usr/bin/grep -oE '/assets/[^" ]+\.js' "$T/login.html" | head -n 1)
ok "GET /login?no_sso=1" 200 "$(code "$B/login?no_sso=1")"
ok "GET /?no_sso=1" 200 "$(code "$B/?no_sso=1")"
ok "GET asset de la page ($ASSET)" 200 "$(code "$B$ASSET")"

echo "--- connexion directe vers Keycloak (app fidfh_sso)"
ok "GET /login" 302 "$(code "$B/login")"
ok "HEAD /login" 302 "$(curl -s -I -o /dev/null -w '%{http_code}' "$B/login")"
ok "GET /" 302 "$(code "$B/")"
ok "HEAD /" 302 "$(curl -s -I -o /dev/null -w '%{http_code}' "$B/")"
okn "POST /login (non concerné)" 302 "$(curl -s -o /dev/null -w '%{http_code}' -X POST "$B/login")"
okn "POST / (non concerné)" 302 "$(curl -s -o /dev/null -w '%{http_code}' -X POST "$B/")"
L=$(loc "$B/login?redirect-to=%2Flms%2Fcourses")
okd "/login : cible = Keycloak" "$KC/protocol/openid-connect/auth?" "$L"
okd "/login : response_type=code" "response_type=code" "$L"
okd "/login : redirect_uri avec le port" "$PORT_MARK" "$L"
okd "/login : client_id" "client_id=$(envval KEYCLOAK_CLIENT_ID)" "$L"
okd "/login : state jeton" "state=" "$L"
ok "/login : pas de port serveur (:8000) dans la cible" 0 "$(/usr/bin/grep -o ':8000' <<<"$L" | wc -l | tr -d ' ')"
L=$(loc "$B/")
okd "/ : cible = Keycloak" "$KC/protocol/openid-connect/auth?" "$L"
okd "/ : response_type=code" "response_type=code" "$L"
okd "cookie de tentative posé au départ (/login)" "fidfh_sso_attempt" "$(cookies_of "$B/login")"
okd "cookie de tentative posé au départ (/)" "fidfh_sso_attempt" "$(cookies_of "$B/")"
ok "/api : pas de cookie de tentative" 0 "$(/usr/bin/grep -c fidfh_sso_attempt <<<"$(cookies_of "$B/api/method/ping")")"
for pair in "before_request:fidfh_sso.sso_redirect.redirect_to_sso" "after_request:fidfh_sso.sso_redirect.mark_on_response" "on_logout:fidfh_sso.sso_redirect.note_logout" "on_social_login:fidfh_sso.roles.sync_role_profiles" "after_migrate:fidfh_sso.setup_oidc.setup"; do
	h=${pair%%:*}
	f=${pair##*:}
	ok "hook $h enregistré" 1 "$(dc exec -T backend bench --site "$SITE" execute frappe.get_hooks --kwargs "{\"hook\": \"$h\", \"app_name\": \"fidfh_sso\"}" 2>&1 | tail -n 1 | /usr/bin/grep -c "$f")"
done
ok "app installée sur le site" 1 "$(dc exec -T backend bench --site "$SITE" list-apps 2>&1 | /usr/bin/grep -c '^fidfh_sso ')"
ok "/signup : page inexistante en v16 (l'inscription est l'ancre #signup de /login)" 404 "$(code "$B/signup?no_sso=1")"

echo "--- page de connexion de Frappe (/login?no_sso=1)"
ok "formulaire de mot de passe" 0 "$(/usr/bin/grep -ciE 'type="password"|name="pwd"' "$T/login.html")"
ok "login par lien e-mail (déclencheur dans la page)" 0 "$(/usr/bin/grep -ciE 'href="#login-with-email-link"|Login with Email Link' "$T/login.html")"
# Le JavaScript de la page cite la fonction d'inscription de Frappe dans tous
# les cas : se comptent les champs et le formulaire de LMS.
ok "formulaire d'inscription" 0 "$(/usr/bin/grep -ciE 'lms\.lms\.user\.sign_up|name="signup_email"|name="full_name"' "$T/login.html")"
okd "section d'inscription fermée" "for-signup signup-disabled" "$(/usr/bin/grep -E 'for-signup' "$T/login.html" | head -n 1)"
okd "message d'inscription fermée" "Signup Disabled" "$(/usr/bin/grep -iE 'Signup Disabled' "$T/login.html" | head -n 1)"
ok "lien Keycloak" 2 "$(/usr/bin/grep -ciE 'login_via_keycloak' "$T/login.html")"
ok "redirect_uri avec le port" 2 "$(/usr/bin/grep -oE "$PORT_MARK" "$T/login.html" | wc -l | tr -d ' ')"
ok "response_type=code dans le lien du bouton" 2 "$(/usr/bin/grep -oE 'response_type=code' "$T/login.html" | wc -l | tr -d ' ')"

echo "--- réglages du site"
ok "host_name" "$B" "$(dc exec -T backend grep host_name "sites/$SITE/site_config.json" | sed -E 's/.*: "(.*)",?/\1/')"
ok "enable_scheduler" 1 "$(single enable_scheduler 'System Settings')"
ok "disable_user_pass_login" 1 "$(single disable_user_pass_login 'System Settings')"
ok "login_with_email_link" 0 "$(single_raw login_with_email_link 'System Settings')"
ok "disable_signup (Website Settings)" 1 "$(single disable_signup 'Website Settings')"
KEYS=$(dc exec -T backend bench --site "$SITE" execute frappe.client.get_count --kwargs '{"doctype": "Social Login Key", "filters": {"name": "keycloak", "enable_social_login": 1}}' 2>&1 | tail -n 1 | tr -d '[:space:]')
ok "Social Login Key keycloak active" 1 "$KEYS"
ok "une seule clé de connexion" 1 "$(dc exec -T backend bench --site "$SITE" execute frappe.client.get_count --kwargs '{"doctype": "Social Login Key"}' 2>&1 | tail -n 1 | tr -d '[:space:]')"
ok "apps officielles installées" 4 "$(dc exec -T backend bench --site "$SITE" list-apps 2>&1 | /usr/bin/grep -cE '^(frappe|payments|lms|raven) ')"

echo "--- image"
# Le port de l'en-tête Host ne passe au backend que si l'image a été construite
# avec NGINX_HOST_WITH_PORT=true : requis sur un port autre que 80 et 443.
ok "nginx : port transmis au backend (NGINX_HOST_WITH_PORT)" 2 "$(dc exec -T backend grep -c 'proxy_set_header Host \$http_host;' /templates/nginx/frappe.conf.template)"
echo "info  Frappe de l'image : $(dc exec -T backend bash -c 'cd apps/frappe && grep __version__ frappe/__init__.py' 2>&1 | tail -n 1 | cut -d'"' -f2)"
echo "info  apps de l'image : $(dc exec -T backend bash -c 'cd apps && for a in payments lms raven; do grep -h __version__ $a/$a/__init__.py | cut -d "\"" -f2; done' 2>&1 | tr '\n' ' ')"

echo "--- clé de connexion : fidfh_sso.setup_oidc, d'après l'environnement du backend"
ok "base_url = SSO_ISSUER_URL" "$(dc exec -T backend printenv SSO_ISSUER_URL)" "$(field base_url)"
ok "client_id = SSO_CLIENT_ID" "$(dc exec -T backend printenv SSO_CLIENT_ID)" "$(field client_id)"
okd "auth_url_data porte response_type" "response_type" "$(field auth_url_data)"
okd "auth_url_data porte le scope" "openid profile email" "$(field auth_url_data)"
ok "redirect_url" "/api/method/frappe.integrations.oauth2_logins.login_via_keycloak" "$(field redirect_url)"
ok "user_id_property (preset Keycloak de Frappe)" preferred_username "$(field user_id_property)"
ok "secret = SSO_CLIENT_SECRET" identique "$(secret_check)"
AGAIN=$(dc exec -T backend bench --site "$SITE" execute fidfh_sso.setup_oidc.setup 2>&1 | tail -n 1)
okd "second passage de setup : clé non réécrite" '"key": "unchanged"' "$AGAIN"
okd "second passage de setup : host_name non réécrit" '"host_name_status": "unchanged"' "$AGAIN"
ok "compte rendu de setup sans le secret" 0 "$(/usr/bin/grep -c "$(dc exec -T backend printenv SSO_CLIENT_SECRET)" <<<"$AGAIN")"

echo "--- bench migrate (hook after_migrate)"
M1=$(field modified)
dc exec -T backend bench --site "$SITE" migrate >"$T/migrate.out" 2>&1
ok "bench migrate" 0 "$?"
okd "hooks after_migrate exécutés" "Executing \`after_migrate\` hooks" "$(/usr/bin/grep -E 'Executing `after_migrate`' "$T/migrate.out" | head -n 1)"
ok "migrate : clé non réécrite (modified)" "$M1" "$(field modified)"
ok "migrate : secret = SSO_CLIENT_SECRET" identique "$(secret_check)"
ok "migrate : aucune erreur" 0 "$(/usr/bin/grep -cE 'Traceback|Migration failed' "$T/migrate.out")"
n=0
until curl -s --fail "$B/api/method/ping" >/dev/null; do
	n=$((n + 1))
	[ "$n" -lt 15 ] || break
	sleep 2
done

echo "--- voies de connexion sans Keycloak, fermées"
# Le bon mot de passe Administrator est refusé.
ok "login par mot de passe (POST cmd=login)" 401 "$(curl -s -o /dev/null -w '%{http_code}' --data-urlencode "cmd=login" --data-urlencode "usr=Administrator" --data-urlencode "pwd=$(envval ADMIN_PASSWORD)" "$B/")"
# Les fonctions d'inscription refusent, et ne créent rien. Frappe : « Sign Up is
# disabled ». LMS : à son tag v16.6.0, sa limite d'inscription lit un champ que le
# site n'a pas, ce qui la fait échouer avant même disable_signup.
signup() {
	curl -s -o "$T/signup.body" -w '%{http_code}' -X POST --data-urlencode "email=$NOBODY" --data-urlencode "full_name=Nobody" "$@"
}
c=$(signup --data-urlencode "redirect_to=/" "$B/api/method/frappe.core.doctype.user.user.sign_up")
ok "inscription Frappe (API) : refusée" 417 "$c"
okd "inscription Frappe (API) : motif" "Sign Up is disabled" "$(cat "$T/signup.body")"
ok "inscription LMS (API) : refusée" 417 "$(signup --data-urlencode "verify_terms=1" --data-urlencode "user_category=" "$B/api/method/lms.lms.user.sign_up")"
ok "aucun compte créé par ces appels" "" "$(dc exec -T backend bench --site "$SITE" execute frappe.db.exists --kwargs "{\"dt\": \"User\", \"dn\": \"$NOBODY\"}" 2>&1 | tail -n 1)"

echo "--- flux OpenID Connect simulés"
# run ÉTIQUETTE [args de oidc-flow.sh] ; show ÉTIQUETTE affiche les étapes clés
run() { local label=$1; shift; bash "$HERE/oidc-flow.sh" "$@" >"$T/flow-$label.out" 2>&1; }
show() { echo "      $(/usr/bin/grep -E '^1 |^4 |^5 |^6 ' "$T/flow-$1.out" | sed -E 's/  +/ /g' | tr '\n' '|' | cut -c1-230)"; }
# A : départ direct, comme LMS
run a /lms/courses; ok "A départ direct, redirect-to=/lms/courses" 0 "$?"; show a
okd "A retour après connexion" "Location=$B/lms/courses" "$(/usr/bin/grep -E '^4 ' "$T/flow-a.out")"
okd "A pas de 301 au départ" "1 login            302" "$(/usr/bin/grep -E '^1 ' "$T/flow-a.out")"
# Rôles : le groupe Keycloak « lms-student » de l'utilisateur de test devient le
# Role Profile « FIDFH Student » dès cette première connexion.
ok "rôle : Role Profile issu du groupe Keycloak" '[["FIDFH Student"]]' "$(dc exec -T backend bench --site "$SITE" execute frappe.db.get_values --kwargs "{\"doctype\": \"User Role Profile\", \"filters\": {\"parent\": \"$TEST_EMAIL\", \"parenttype\": \"User\"}, \"fieldname\": \"role_profile\"}" 2>&1 | tail -n 1)"
ok "rôles : ceux du Role Profile, rien d'autre" '[["LMS Student"]]' "$(dc exec -T backend bench --site "$SITE" execute frappe.db.get_values --kwargs "{\"doctype\": \"Has Role\", \"filters\": {\"parent\": \"$TEST_EMAIL\", \"parenttype\": \"User\"}, \"fieldname\": \"role\"}" 2>&1 | tail -n 1)"
# B : départ direct, sans redirect-to
run b; ok "B départ direct, sans redirect-to" 0 "$?"; show b
okd "B retour après connexion" "Location=$B/lms" "$(/usr/bin/grep -E '^4 ' "$T/flow-b.out")"
# C : page de Frappe, bouton
run c /lms/courses no_sso=1; ok "C page de Frappe (no_sso=1), bouton" 0 "$?"; show c
okd "C départ par le bouton" "(bouton)" "$(/usr/bin/grep -E '^1 ' "$T/flow-c.out")"
# D : cible sur un autre site : ramenée sur le site (étape 5 en 403, attendu pour un utilisateur web sur /desk)
run d "https://evil.example/x"; show d
okd "D cible externe ramenée sur le site" "Location=$B/desk" "$(/usr/bin/grep -E '^4 ' "$T/flow-d.out")"
ok "D utilisateur connecté quand même" "{\"message\":\"$TEST_EMAIL\"}" "$(/usr/bin/grep -E '^6 ' "$T/flow-d.out" | sed -E 's/^6 get_logged_user +//')"
ok "/login avec session ouverte (301 natif vers l'accueil)" 301 "$(curl -s -b "$T/f.jar" -o /dev/null -w '%{http_code}' "$B/login")"
ok "/ avec session ouverte (page du site)" 200 "$(curl -s -b "$T/f.jar" -o /dev/null -w '%{http_code}' "$B/")"
# E : déconnexion, puis retour sur / et /login alors que la session Keycloak vit toujours
bash "$HERE/logout-test.sh" >"$T/flow-e.out" 2>&1
okd "E déconnexion effective" '"full_name":"Guest"' "$(/usr/bin/grep -E '^5 |^  session' "$T/flow-e.out")"
okd "E /login affiche la page, ne repart pas" "RESULTAT /login?redirect-to=%2Flms%2Fcourses 200" "$(cat "$T/flow-e.out")"
okd "E / affiche la page, ne repart pas" "RESULTAT / 200" "$(cat "$T/flow-e.out")"
okd "E cookie de garde posé" "fidfh_logged_out" "$(/usr/bin/grep -E 'cookies posés' "$T/flow-e.out")"
# F : retour de Keycloak sans session ouverte (cookie de session refusé)
bash "$HERE/loop-test.sh" >"$T/flow-f.out" 2>&1
ok "F retour sans session : pas de boucle" 0 "$?"
echo "      $(/usr/bin/grep -E '^[134] ' "$T/flow-f.out" | tr '\n' '|')"
n=0
for _ in $(seq 1 18); do
	c=$(curl -s -b "$T/s.jar" -o /dev/null -w '%{http_code}' "$B/login?redirect-to=%2Flms%2Fcourses")
	c2=$(curl -s -b "$T/s.jar" -o /dev/null -w '%{http_code}' "$B/")
	[ "$c" = 302 ] && [ "$c2" = 302 ] && break
	sleep 5
	n=$((n + 1))
done
ok "E au-delà de la minute, le départ automatique reprend (/login)" 302 "$c"
ok "E au-delà de la minute, le départ automatique reprend (/)" 302 "$c2"

echo "--- tests de fidfh_sso"
# bench run-tests exécute deux groupes : les tests qui ont besoin d'un site,
# puis les règles sans Frappe.
dc exec -T backend bench --site "$SITE" set-config allow_tests true >"$T/unit.out" 2>&1
dc exec -T backend bench --site "$SITE" run-tests --app fidfh_sso >>"$T/unit.out" 2>&1
ok "bench run-tests --app fidfh_sso" 0 "$?"
ok "bilans" "OK OK " "$(/usr/bin/grep -E '^(OK|FAILED)' "$T/unit.out" | tr '\n' ' ')"
ok "tests sur le site, puis règles sans Frappe" "$UNIT_SITE $UNIT_PURE " "$(/usr/bin/grep -oE 'Ran [0-9]+ tests' "$T/unit.out" | cut -d' ' -f2 | tr '\n' ' ')"
ok "aucun rôle de test laissé" "" "$(dc exec -T backend bench --site "$SITE" execute frappe.client.get_count --kwargs '{"doctype": "Role", "filters": {"name": ["like", "FIDFH Test%"]}}' 2>&1 | tail -n 1)"
ok "après les tests : clé du site restituée (secret)" identique "$(secret_check)"
ok "après les tests : le départ direct fonctionne encore" 302 "$(code "$B/login")"

echo "--- journaux"
for s in backend websocket queue-short queue-long scheduler frontend proxy; do
	ok "$s : erreurs" 0 "$(dc logs --no-log-prefix "$s" 2>&1 | /usr/bin/grep -cE 'Traceback|Exception|ERROR|emerg|alert]')"
done
ok "keycloak-test : avertissements" 0 "$(dc logs --no-log-prefix keycloak-test 2>&1 | /usr/bin/grep -cE 'full-scope-allowed|invalid_redirect_uri|invalid_client')"
ERRLOG=$(dc exec -T backend bench --site "$SITE" execute frappe.db.count --kwargs '{"dt": "Error Log"}' 2>&1 | tail -n 1 | tr -d '[:space:]')
ok "Error Log du site" 0 "${ERRLOG:-0}"

echo "--- planificateur"
n=0
for _ in $(seq 1 30); do
	n=$(dc logs --no-log-prefix queue-short queue-long 2>&1 | /usr/bin/grep -c 'scheduled_job')
	[ "$n" -gt 0 ] && break
	sleep 10
done
ok "tâches planifiées exécutées (> 0)" oui "$([ "$n" -gt 0 ] && echo oui || echo non)"
echo "      $n tâches planifiées exécutées"
ok "tâches en échec" 0 "$(dc logs --no-log-prefix queue-short queue-long 2>&1 | /usr/bin/grep -cE 'Job (failed|stopped)')"

echo
if [ "$FAIL" = 0 ]; then echo "Batterie : TOUT PASSE"; else echo "Batterie : DES CONTRÔLES ONT ÉCHOUÉ"; fi
exit "$FAIL"
