#!/usr/bin/env bash
#
# Le Caddyfile de la DMZ, éprouvé en chaîne : trois Caddy, l'un tenant le rôle
# de Cloudflare, un autre celui des applications. Contrôle ce que « caddy
# validate » laisse passer : le nom des variables, l'ordre des directives.
#
#   fidfh-infra/tests/caddy-chain/chain.sh          # moins d'une minute
#
# « edge » reçoit le vrai Caddyfile, où seuls les trois noms de site sont
# remplacés par des noms de test, servis en HTTP. Ses adresses en amont viennent
# de l'environnement de son conteneur (compose.yaml), comme en production du
# .env du Caddy.
#
#   par « Cloudflare »  navigateur → cf :8289 → edge :8288 → echo
#   en direct           navigateur ────────────→ edge :8288 → echo
#
# Il faut Docker et Compose v2. Les ports de la boucle locale 8288 et 8289
# doivent être libres ; tout est effacé à la fin.

set -uo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
CADDYFILE=${CADDYFILE:-"$HERE/../../caddy/Caddyfile"}
RUN="$HERE/run"
EDGE_PORT=${CHAIN_EDGE_PORT:-8288}
CF_PORT=${CHAIN_CF_PORT:-8289}
GATEWAY=172.31.255.1 # la passerelle du sous-réseau : un visiteur direct de ce poste
FAIL=0

dc() { docker compose -f "$HERE/compose.yaml" "$@"; }

ok() {
	if [ "$2" = "$3" ]; then echo "ok    $1 : $3"; else echo "ECHEC $1 : attendu « $2 », obtenu « $3 »"; FAIL=1; fi
}
okd() {
	if [[ "$3" == *"$2"* ]]; then echo "ok    $1 : contient « $2 »"; else echo "ECHEC $1 : « $2 » absent de « $3 »"; FAIL=1; fi
}
# Corps de la réponse de l'application.
body() { curl -s --max-time 5 "$@"; }
# Code de la réponse.
code() { curl -s -o /dev/null --max-time 5 -w '%{http_code}' "$@"; }

# Copie de travail : noms de site remplacés. Le fichier monté doit exister avant
# « up », sans quoi Compose crée un dossier à sa place.
mkdir -p "$RUN"
sed -e 's|^lms\.fidfh\.org {|http://lms.test {|' \
	-e 's|^id\.fidfh\.org {|http://id.test {|' \
	-e 's|^vpn\.fidfh\.org {|http://vpn.test {|' \
	"$CADDYFILE" >"$RUN/edge.Caddyfile"
RENAMED=$(/usr/bin/grep -cE '^http://(lms|id|vpn)\.test \{' "$RUN/edge.Caddyfile")
LEFT=$(/usr/bin/grep -cE '^[a-z0-9.-]+\.fidfh\.org \{' "$RUN/edge.Caddyfile")
if [ "$RENAMED" != 3 ] || [ "$LEFT" != 0 ]; then
	echo "erreur : noms de site inattendus dans $CADDYFILE ($RENAMED remplacés, $LEFT restants) : mettre chain.sh à jour" >&2
	exit 2
fi

trap 'dc down >/dev/null 2>&1' EXIT
export CHAIN_EDGE_PORT=$EDGE_PORT CHAIN_CF_PORT=$CF_PORT
dc up -d >/dev/null 2>&1 || {
	echo "erreur : la chaîne ne démarre pas" >&2
	dc up -d
	exit 2
}
EDGE="http://127.0.0.1:$EDGE_PORT"
CF="http://127.0.0.1:$CF_PORT"
n=0
until curl -s -o /dev/null --max-time 2 -H 'Host: id.test' "$EDGE/"; do
	n=$((n + 1))
	[ "$n" -lt 20 ] || break
	sleep 1
done

echo "--- par « Cloudflare » (CF-Connecting-IP 203.0.113.7)"
# Frappe lit X-Forwarded-Host et X-Forwarded-Proto : ils doivent décrire la
# demande du navigateur, tels quels.
R=$(body -H 'Host: lms.test' "$CF/courses/x")
okd "LMS : une seule adresse, celle du visiteur" "xff=[203.0.113.7]" "$R"
okd "LMS : nom du site transmis intact" "host=[lms.test]" "$R"
R=$(body -H 'Host: id.test' "$CF/")
okd "Keycloak : une seule adresse, celle du visiteur" "xff=[203.0.113.7]" "$R"
okd "Keycloak : nom du site transmis intact" "host=[id.test]" "$R"
ok "console d'administration, adresse autorisée (/admin)" 200 "$(code -H 'Host: id.test' "$CF/admin")"
ok "console (/admin/clients/x)" 200 "$(code -H 'Host: id.test' "$CF/admin/clients/x")"
ok "realm master (/realms/master/master-admin/console/)" 200 "$(code -H 'Host: id.test' "$CF/realms/master/master-admin/console/")"
ok "realm public, hors console : servi" 200 "$(code -H 'Host: id.test' "$CF/realms/fidfh-public/protocol/openid-connect/auth")"

echo "--- visiteur direct, qui forge les en-têtes d'un proxy"
R=$(body -H 'Host: id.test' "$EDGE/")
okd "Keycloak : l'adresse réelle du visiteur" "xff=[$GATEWAY]" "$R"
okd "Keycloak : nom du site transmis intact" "host=[id.test]" "$R"
R=$(body -H 'Host: id.test' -H 'CF-Connecting-IP: 203.0.113.7' "$EDGE/")
okd "Keycloak : CF-Connecting-IP ignoré" "xff=[$GATEWAY]" "$R"
R=$(body -H 'Host: id.test' -H 'X-Forwarded-For: 203.0.113.7, 203.0.113.8' "$EDGE/")
okd "Keycloak : X-Forwarded-For ignoré" "xff=[$GATEWAY]" "$R"
R=$(body -H 'Host: id.test' -H 'X-Forwarded-Host: evil.example' "$EDGE/")
okd "Keycloak : X-Forwarded-Host ignoré" "host=[id.test]" "$R"
R=$(body -H 'Host: id.test' -H 'X-Forwarded-Proto: https' "$EDGE/")
okd "Keycloak : X-Forwarded-Proto ignoré" "proto=[http]" "$R"
R=$(body -H 'Host: lms.test' -H 'X-Forwarded-Host: evil.example' "$EDGE/")
okd "LMS : l'adresse réelle du visiteur" "xff=[$GATEWAY]" "$R"
okd "LMS : X-Forwarded-Host ignoré" "host=[lms.test]" "$R"
ok "console, CF-Connecting-IP forgé (/admin) : refusée" 403 "$(code -H 'Host: id.test' -H 'CF-Connecting-IP: 203.0.113.7' "$EDGE/admin")"
ok "console, X-Forwarded-For forgé (/realms/master/) : refusée" 403 "$(code -H 'Host: id.test' -H 'X-Forwarded-For: 203.0.113.7' "$EDGE/realms/master/master-admin/console/")"

dc down >/dev/null 2>&1
echo
if [ "$FAIL" = 0 ]; then echo "Chaîne Caddy : TOUT PASSE"; else echo "Chaîne Caddy : DES CONTRÔLES ONT ÉCHOUÉ"; fi
exit "$FAIL"
