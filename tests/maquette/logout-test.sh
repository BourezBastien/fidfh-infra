#!/usr/bin/env bash
#
# Déconnexion, puis retour sur / et /login : le visiteur se retrouve-t-il
# reconnecté parce que la session Keycloak est encore ouverte ? Sans navigateur,
# les cookies Secure que Keycloak pose sur *.localhost sont renvoyés à la main.
#
# Variables d'environnement :
#   BASE        adresse du site (défaut : http://client1.localhost:8080)
#   WORK        dossier où écrire les pages, en-têtes et cookies (défaut : .)
#   KC_USER, KC_PASSWORD   utilisateur de test du Keycloak de test
#
# Sortie : les étapes, puis une ligne « RESULTAT » par page visitée, que lit
# check-all.sh : code de la réponse, 302 si la page repart vers Keycloak.

set -uo pipefail

BASE=${BASE:-http://client1.localhost:8080}
WORK=${WORK:-.}
U=${KC_USER:?KC_USER}
P=${KC_PASSWORD:?KC_PASSWORD}
cd "$WORK"

hdr() { /usr/bin/grep -i "^$2:" "$1" | tail -n 1 | cut -d' ' -f2- | tr -d '\r'; }
# nom=valeur de chaque Set-Cookie d'un fichier d'en-têtes
ck() { /usr/bin/grep -i '^set-cookie:' "$1" | sed -E 's/^[^:]*: *//; s/;.*$//'; }
# page CHEMIN : GET avec le jar de la session fermée, puis une ligne « RESULTAT »
# que lit la batterie : code de la réponse, 302 si la page repart vers Keycloak.
page() {
	A2=$(curl -s -o l2.body -D l2.hdr -b s.jar -w '%{http_code}' "$BASE$1")
	if /usr/bin/grep -qi '^location:' l2.hdr; then
		echo "6 $1 -> Keycloak     $(hdr l2.hdr Location)"
		code=302
	else
		echo "6 $1                 HTTP $A2 : page affichée, sans départ automatique"
		code=200
	fi
	echo "  cookies posés          $(/usr/bin/grep -i '^set-cookie:' out.hdr | sed -E 's/;.*$//' | cut -d= -f1 | tr '\n' ' ')"
	echo "RESULTAT $1 $code"
}

# 1. départ direct vers Keycloak
A=$(curl -s -o /dev/null -D l.hdr "$BASE/login?redirect-to=%2Flms%2Fcourses"; hdr l.hdr Location)
# 2. Keycloak : formulaire
curl -s -o k.html -D k1.hdr "$A"
ACTION=$(/usr/bin/grep -oE 'action="[^"]+"' k.html | head -n 1 | sed -E 's/^action="//; s/"$//; s/&amp;/\&/g')
# 3. identifiants ; on garde tous les cookies posés par Keycloak
curl -s -o /dev/null -D k2.hdr -H "Cookie: $(ck k1.hdr | paste -sd '; ' -)" \
	--data-urlencode "username=$U" --data-urlencode "password=$P" "$ACTION"
KC="$(ck k1.hdr | paste -sd '; ' -); $(ck k2.hdr | paste -sd '; ' -)"
# 4. rappel Frappe : session ouverte
CB=$(hdr k2.hdr Location)
curl -s -o /dev/null -c s.jar -D cb.hdr "$CB"
echo "4 session ouverte        $(hdr cb.hdr Location) -> $(curl -s -b s.jar "$BASE/api/method/frappe.auth.get_logged_user")"

# 5. déconnexion (POST avec jeton CSRF, comme le font les applications)
TOK=$(/usr/bin/grep -E '\tcsrf_token\t' s.jar | tail -n 1 | awk '{print $7}')
code=$(curl -s -b s.jar -c s.jar -o out.body -D out.hdr -w '%{http_code}' -X POST -H "X-Frappe-CSRF-Token: $TOK" "$BASE/api/method/logout")
echo "5 /api/method/logout     HTTP $code  corps=$(head -c 80 out.body | tr -d '\n')"
echo "  session après          $(curl -s -b s.jar "$BASE/api/method/frappe.auth.get_logged_user")"

# 6. retour sur les pages à départ direct, session Keycloak toujours active
page "/login?redirect-to=%2Flms%2Fcourses"
page /
