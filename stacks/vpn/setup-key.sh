#!/usr/bin/env bash
#
# NetBird après la première connexion : clé de mise en route des postes, et
# résolution des noms internes. Exécuté en root DANS la VM (même répertoire
# qu'install.sh), une fois qu'un administrateur s'est connecté au tableau de
# bord NetBird : le premier utilisateur connecté crée le domaine NetBird, et
# seule une personne connectée peut créer le jeton qui appelle son API ensuite.
#
# La marche la plus courte (trois clics) :
#   1. https://<nom public de la VM> : se connecter (le compte devient
#      administrateur du domaine NetBird) ;
#   2. Settings → Personal access tokens → Create token (un jour suffit) ;
#   3. dans la VM :  NETBIRD_PAT=<jeton> ./setup-key.sh
#
#      ./setup-key.sh                   le jeton est demandé, saisie masquée
#      ./setup-key.sh --nouvelle-cle    une nouvelle clé malgré celle du .env
#
# Ce qu'il fait :
#   - clé de mise en route réutilisable « fidfh » (30 jours) → .env, variable
#     NETBIRD_SETUP_KEY. Le tableau de bord ne montre une clé qu'à sa création :
#     elle est donc lue ici, jamais affichée. Pour la lire :
#       /usr/bin/grep '^NETBIRD_SETUP_KEY=' .env
#   - groupe de serveurs de noms « fidfh-interne » : pour tous les pairs, les
#     noms internes sont envoyés au résolveur de la pile (Corefile), qui les
#     résout vers l'adresse interne de cette VM.
#
# Le jeton personnel n'est ni affiché ni écrit. Il voyage jusqu'à l'écouteur de
# la VM seulement (HTTP sur son adresse DMZ, sans quitter la VM).
#
# API de gestion de NetBird v0.85.0 (source : netbirdio/netbird,
# management/server/http/handlers et shared/management/http/api/types.gen.go) :
#   Authorization: Token <jeton personnel>
#   GET, POST  /api/setup-keys        {name, type, expires_in en secondes, usage_limit, auto_groups}
#   GET        /api/groups?name=…     [{id, name, …}]
#   GET, POST  /api/dns/nameservers   {name, nameservers[{ip, ns_type, port}], domains, groups, primary, enabled, …}
#              « groups » : identifiants (pas noms) des groupes de pairs qui
#              reçoivent ces serveurs de noms (nameserver.go, validateGroups)

set -euo pipefail
. /opt/fidfh/common/lib.sh

[ -f .env ] || die ".env absent : lancer d'abord install.sh"
command -v curl >/dev/null || die "curl est requis"

NOUVELLE=false
case "${1:-}" in
"") ;;
--nouvelle-cle) NOUVELLE=true ;;
*) die "usage : $0 [--nouvelle-cle]" ;;
esac

NETBIRD_DOMAIN=$(env_get NETBIRD_DOMAIN)
FIDFH_IP=$(env_get FIDFH_IP)
FIDFH_IP_DMZ=$(env_get FIDFH_IP_DMZ)
API="http://${FIDFH_IP_DMZ}:8080/api"
NOM_CLE=fidfh
NOM_GROUPE=fidfh-interne

if [ -z "${NETBIRD_PAT:-}" ]; then
	read -r -s -p "Jeton personnel NetBird (rien ne s'affiche) : " NETBIRD_PAT >&2 || true
	echo >&2
fi
[ -n "$NETBIRD_PAT" ] || die "jeton absent : le créer dans le tableau de bord (Settings → Personal access tokens)"

# api MÉTHODE CHEMIN [CORPS] : appelle l'API de gestion avec le jeton. Rend sur
# sa sortie le code HTTP puis le corps, chacun en ligne. Le jeton passe à curl
# par un fichier, pas en argument de commande : il n'apparaît pas dans « ps ».
api() {
	local methode=$1 chemin=$2 corps=${3:-} reponse
	local -a options=(-s -m 20 -w '\n%{http_code}' -X "$methode" -H "Host: ${NETBIRD_DOMAIN}")
	if [ -n "$corps" ]; then
		options+=(-H 'content-type: application/json' --data-binary "$corps")
	fi
	reponse=$(curl "${options[@]}" \
		--header @<(printf 'Authorization: Token %s\n' "$NETBIRD_PAT") \
		"${API}${chemin}" || true)
	printf '%s\n%s' "${reponse##*$'\n'}" "${reponse%$'\n'*}"
}

# appeler MÉTHODE CHEMIN [CORPS] : comme api, et range le résultat dans le
# shell courant — le corps dans RETOUR, le code dans API_CODE. Un appel lu par
# « $(api …) » tourne dans un sous-shell : API_CODE y disparaissait, et le
# script s'arrêtait sur « unbound variable » (vu au rodage).
appeler() {
	local brut
	brut=$(api "$@")
	API_CODE=${brut%%$'\n'*}
	RETOUR=${brut#*$'\n'}
}

etape "Jeton"
appeler GET /users/current
[ "$API_CODE" = "200" ] ||
	die "jeton refusé ou domaine pas encore créé (code ${API_CODE}) : connecter d'abord un administrateur au tableau de bord"
ok "jeton accepté"

etape "Clé de mise en route « ${NOM_CLE} »"
cle=$(env_get NETBIRD_SETUP_KEY)
if [ -n "$cle" ] && [ "$NOUVELLE" = false ]; then
	ok "NETBIRD_SETUP_KEY déjà dans .env : conservé (--nouvelle-cle pour en créer une autre)"
else
	appeler GET /setup-keys
	[ "$API_CODE" = "200" ] || die "lecture des clés de mise en route : code ${API_CODE}"
	if /usr/bin/grep -q "\"name\":\"${NOM_CLE}\"" <<< "$RETOUR"; then
		# L'API ne redonne jamais la valeur d'une clé déjà créée.
		read -r -s -p "Une clé « ${NOM_CLE} » existe déjà : la coller ici (rien ne s'affiche ; vide = arrêt) : " cle >&2 || true
		echo >&2
		[ -n "$cle" ] || die "la révoquer dans le tableau de bord (Setup Keys), puis relancer"
	else
		appeler POST /setup-keys "{\"name\":\"${NOM_CLE}\",\"type\":\"reusable\",\"expires_in\":2592000,\"usage_limit\":0,\"auto_groups\":[],\"revoked\":false}"
		[ "$API_CODE" = "200" ] || die "création de la clé : code ${API_CODE} — ${RETOUR}"
			cle=$(python3 -c 'import json, sys; print(json.load(sys.stdin).get("key", ""))' <<< "$RETOUR" 2>/dev/null || true)
		[ -n "$cle" ] || die "création de la clé : valeur absente de la réponse"
		echo "  clé créée (réutilisable, 30 jours)"
	fi
	env_set NETBIRD_SETUP_KEY "$cle"
	unset cle
	ok "NETBIRD_SETUP_KEY écrit dans .env (non affiché)"
fi

# id_par_nom NOM : dans le JSON lu sur l'entrée (une liste d'objets, ou un
# seul), l'identifiant de l'objet portant ce nom ; rien s'il n'y est pas.
id_par_nom() {
	python3 -c '
import json, sys
try:
	objets = json.load(sys.stdin)
except ValueError:
	sys.exit(3)
if isinstance(objets, dict):
	objets = [objets]
for objet in objets:
	if objet.get("name") == sys.argv[1] and objet.get("id"):
		print(objet["id"])
		break
' "$1"
}

etape "Résolution des noms internes (groupe de serveurs de noms « ${NOM_GROUPE} »)"
# L'API distribue un groupe de serveurs de noms aux groupes de pairs désignés
# par leur identifiant, jamais par leur nom : « All » y est refusé (« group id
# all not found », vu au rodage). L'identifiant du groupe de tous les pairs est
# donc lu dans l'annuaire des groupes.
GROUPE_TOUS=All
appeler GET "/groups?name=${GROUPE_TOUS}"
[ "$API_CODE" = "200" ] || die "lecture du groupe « ${GROUPE_TOUS} » : code ${API_CODE}"
id_tous=$(id_par_nom "$GROUPE_TOUS" <<< "$RETOUR") || die "réponse illisible de l API (groups)"
[ -n "$id_tous" ] || die "aucun groupe « ${GROUPE_TOUS} » dans le domaine NetBird : indiquer ici le groupe qui rassemble tous les pairs"
# Les noms internes, tous résolus par le résolveur de la pile (Corefile) vers
# l'adresse interne de cette VM.
noms=()
for variable in FIDFH_FQDN_INTRANET FIDFH_FQDN_SUITE FIDFH_FQDN_MESSAGERIE FIDFH_FQDN_SFU_INTERNE FIDFH_FQDN_MONITORING; do
	nom=$(env_get "$variable")
	[ -n "$nom" ] || die "$variable absent du .env : relancer install.sh"
	noms+=("\"$nom\"")
done
corps=$(printf '{"name":"%s","description":"Noms internes FIDFH : resolveur de la pile vpn","nameservers":[{"ip":"%s","ns_type":"udp","port":53}],"domains":[%s],"groups":["%s"],"primary":false,"enabled":true,"search_domains_enabled":false}' \
	"$NOM_GROUPE" "$FIDFH_IP" "$(IFS=,; echo "${noms[*]}")" "$id_tous")
appeler GET /dns/nameservers
[ "$API_CODE" = "200" ] || die "lecture des groupes de serveurs de noms : code ${API_CODE}"
identifiant=$(id_par_nom "$NOM_GROUPE" <<< "$RETOUR") || die "réponse illisible de l API (dns/nameservers)"
if [ -n "$identifiant" ]; then
	appeler PUT "/dns/nameservers/${identifiant}" "$corps"
	[ "$API_CODE" = "200" ] || die "mise à jour du groupe : code ${API_CODE} — ${RETOUR}"
	ok "groupe remis aux valeurs attendues (tous les pairs, ${#noms[@]} noms internes)"
else
	appeler POST /dns/nameservers "$corps"
	[ "$API_CODE" = "200" ] || die "création du groupe : code ${API_CODE} — ${RETOUR}"
	ok "groupe créé (tous les pairs, ${#noms[@]} noms internes)"
fi
unset NETBIRD_PAT

fidfh_resume
