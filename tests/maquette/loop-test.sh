#!/usr/bin/env bash
#
# Retour de Keycloak sans que la session s'ouvre (cookie de session refusé par
# le navigateur) : la page demandée s'affiche-t-elle, ou est-on renvoyé vers
# Keycloak sans fin ? Sans navigateur, les cookies Secure que Keycloak pose sur
# *.localhost sont renvoyés à la main.
#
# Variables d'environnement :
#   BASE        adresse du site (défaut : http://client1.localhost:8080)
#   WORK        dossier où écrire les pages, en-têtes et cookies (défaut : .)
#   KC_USER, KC_PASSWORD   utilisateur de test du Keycloak de test
#
# Sortie : une ligne par étape. Code de retour nul si aucune boucle.

set -uo pipefail

BASE=${BASE:-http://client1.localhost:8080}
WORK=${WORK:-.}
U=${KC_USER:?KC_USER}
P=${KC_PASSWORD:?KC_PASSWORD}
cd "$WORK"

hdr() { /usr/bin/grep -i "^$2:" "$1" | tail -n 1 | cut -d' ' -f2- | tr -d '\r'; }
ck() { /usr/bin/grep -i '^set-cookie:' "$1" | sed -E 's/^[^:]*: *//; s/;.*$//'; }

# 1. départ : Frappe pose un cookie de tentative
A=$(curl -s -o /dev/null -D f1.hdr "$BASE/login"; hdr f1.hdr Location)
ATT=$(/usr/bin/grep fidfh_sso_attempt <(ck f1.hdr))
echo "1 départ                 cookie de tentative ${ATT%%=*}"
# 2. Keycloak : formulaire, puis identifiants
curl -s -o k.html -D k1.hdr "$A"
ACTION=$(/usr/bin/grep -oE 'action="[^"]+"' k.html | head -n 1 | sed -E 's/^action="//; s/"$//; s/&amp;/\&/g')
curl -s -o /dev/null -D k2.hdr -H "Cookie: $(ck k1.hdr | paste -sd '; ' -)" \
	--data-urlencode "username=$U" --data-urlencode "password=$P" "$ACTION"
# 3. rappel : le cookie de tentative, mais on ne garde pas la session
curl -s -o /dev/null -D cb.hdr -H "Cookie: $ATT" "$(hdr k2.hdr Location)"
ATT2=$(/usr/bin/grep fidfh_sso_attempt <(ck cb.hdr))
echo "3 rappel                 HTTP $(head -n 1 cb.hdr | tr -d '\r') ; cookie de tentative reposé ${ATT2%%=*}"
# 4. la page d'accueil, avec ce cookie et sans session
c=$(curl -s -o /dev/null -w '%{http_code}' -H "Cookie: $ATT2" "$BASE/")
c2=$(curl -s -o /dev/null -w '%{http_code}' -H "Cookie: $ATT2" "$BASE/login")
echo "4 / sans session         HTTP $c ; /login HTTP $c2"
[ "$c" = 200 ] && [ "$c2" = 200 ]
