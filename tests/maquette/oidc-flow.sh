#!/usr/bin/env bash
#
# Flux de connexion OpenID Connect simulé avec curl : de /login sur le site
# jusqu'à la session ouverte. Sans navigateur, les cookies Secure que Keycloak
# pose sur *.localhost sont renvoyés à la main.
#
#   oidc-flow.sh [redirect-to] [paramètre supplémentaire]
#   oidc-flow.sh /lms/courses            départ direct (302) ou bouton
#   oidc-flow.sh /lms/courses no_sso=1   page de connexion de Frappe
#
# Variables d'environnement :
#   BASE        adresse du site (défaut : http://client1.localhost:8080)
#   WORK        dossier où écrire les pages, en-têtes et cookies (défaut : .)
#   KC_USER, KC_PASSWORD   utilisateur de test du Keycloak de test
#
# Sortie : une ligne par étape. Code de retour nul si le parcours aboutit.
# check-all.sh l'appelle et lit ces lignes.

set -uo pipefail

BASE=${BASE:-http://client1.localhost:8080}
WORK=${WORK:-.}
R=${1:-}
U=${KC_USER:?KC_USER}
P=${KC_PASSWORD:?KC_PASSWORD}
cd "$WORK"

# nom=valeur de chaque Set-Cookie d'un fichier d'en-têtes. curl n'écrit pas dans
# son jar les cookies Secure reçus en http : on les lit dans les en-têtes.
cookie_header() {
	/usr/bin/grep -i '^set-cookie:' "$1" | sed -E 's/^[^:]*: *//; s/;.*$//' | paste -sd '; ' -
}
# En-tête de réponse : valeur d'un champ (dernière occurrence).
hdr() {
	/usr/bin/grep -i "^$2:" "$1" | tail -n 1 | cut -d' ' -f2- | tr -d '\r'
}

rm -f kc.hdr f.jar kc-post.hdr cb.hdr login.hdr

# 1. page de connexion Frappe : redirection directe (302) ou lien « Keycloak »
Q="redirect-to=$R"
[ -n "${2:-}" ] && Q="$Q&$2"
c1=$(curl -s -o login.html -D login.hdr -w '%{http_code}' "$BASE/login?$Q")
if [ "$c1" = 302 ]; then
	auth=$(hdr login.hdr Location)
	MODE="départ direct"
else
	auth=$(/usr/bin/grep -oE 'https?://[^" ]+/protocol/openid-connect/auth[^" ]*' login.html | head -n 1 | sed 's/&amp;/\&/g')
	MODE="bouton"
fi
echo "1 login            $c1  $Q  ($MODE)"
echo "  lien Keycloak    ${auth:-ABSENT}" | sed -E 's/&(state|session_state)=[0-9a-f]+/\&\1=…/'

# 2. Keycloak : page du formulaire
c2=$(curl -s -o kc-login.html -D kc.hdr -w '%{http_code}' "$auth")
action=$(/usr/bin/grep -oE 'action="[^"]+"' kc-login.html | head -n 1 | sed -E 's/^action="//; s/"$//; s/&amp;/\&/g')
echo "2 authorize        $c2  cookies=$(/usr/bin/grep -ic '^set-cookie:' kc.hdr)"
echo "  action           ${action%%\?*}"

# 3. Keycloak : identifiants
c3=$(curl -s -o kc-post.body -D kc-post.hdr -w '%{http_code}' \
	-H "Cookie: $(cookie_header kc.hdr)" \
	--data-urlencode "username=$U" --data-urlencode "password=$P" "$action")
cb=$(hdr kc-post.hdr Location)
echo "3 identifiants     $c3  cible=${cb%%\?*}"

# 4. rappel Frappe
c4=$(curl -s -c f.jar -b f.jar -o cb.body -D cb.hdr -w '%{http_code}' "$cb")
loc=$(hdr cb.hdr Location)
echo "4 rappel Frappe    $c4  Location=$loc"
echo "  cookies          $(/usr/bin/grep -i '^set-cookie: user_id' cb.hdr | cut -d' ' -f2 | cut -d';' -f1)"

# 5. page demandée, avec la session
c5=$(curl -s -b f.jar -o after.html -w '%{http_code}' "$loc")
echo "5 page demandée    $c5"

# 6. session vue par Frappe
echo "6 get_logged_user  $(curl -s -b f.jar "$BASE/api/method/frappe.auth.get_logged_user")"

case "$loc" in "$BASE"/*) on_site=true ;; *) on_site=false ;; esac
[ "$c2" = 200 ] && [ "$c3" = 302 ] && [ "$c4" = 302 ] && [ "$c5" = 200 ] && [ "$on_site" = true ]
