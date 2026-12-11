#!/usr/bin/env bash
#
# Pile Suite — contrôles, en root DANS la VM (rôles « frappe » : visio publique
# ; « frappe-int » : Suite interne), sans rien modifier. Sort en erreur si un
# contrôle échoue. Les contrôles propres à la visio (création d'une réunion,
# invité par son prénom, salle d'attente) demandent un navigateur : ils sont
# ceux de la batterie (tests V1 à V5, tests/README.md).
#
# Aucun secret ne s'affiche.

. /opt/fidfh/common/lib.sh

PORT=8090
if [ "$FIDFH_ROLE" = frappe-int ]; then
	INTERNE=1
	NOM=$(fidfh_fqdn suite)
else
	INTERNE=0
	NOM=$(fidfh_fqdn visio)
fi

# --- Banc -----------------------------------------------------------------------
# Les fichiers Compose de cette pile sont ceux de la pile Frappe voisine,
# recopiés par install.sh à chaque passage.
for fichier in compose.yaml compose.caddy.yaml; do
	if [ -f "$fichier" ] && cmp -s "../frappe/$fichier" "$fichier"; then
		ok "$fichier : celui de la pile Frappe"
	else
		ko "$fichier diffère de celui de la pile Frappe (ou manque) : relancer install.sh"
	fi
done
projet=$(env_get COMPOSE_PROJECT_NAME)
[ "$projet" = fidfh-suite ] && ok "projet Compose : $projet (banc distinct de la pile Frappe)" ||
	ko "projet Compose « ${projet} », fidfh-suite attendu (.env, install.sh)"
# Une valeur lue vide ne dit pas si la ligne manque ou si elle est vide : le
# message le dit (vu au rodage : le nom mal orthographié, la variable n'existait
# pas, et le défaut a été cherché côté machine).
port=$(env_get FRAPPE_HTTP_PORT)
if [ "$port" = "$PORT" ]; then
	ok "écouteur publié sur le port $PORT de la VM"
else
	if grep -q '^FRAPPE_HTTP_PORT=' .env; then present=''; else present=', ligne absente du .env'; fi
	ko "port publié « ${port:-vide}${present} », $PORT attendu (.env, FRAPPE_HTTP_PORT)"
fi

# --- Conteneurs et image --------------------------------------------------------
arretes=$(compose_ps | python3 -c '
import json, sys
bruts = sys.stdin.read().strip()
try:
	d = json.loads(bruts)
	d = [d] if isinstance(d, dict) else d
except json.JSONDecodeError:
	d = [json.loads(l) for l in bruts.splitlines() if l.strip()]
print(",".join(sorted(c.get("Service", "?") for c in d if c.get("State") != "running" and c.get("Service") != "configurator")))
' 2>/dev/null)
[ -z "$arretes" ] && ok "conteneurs en cours d exécution" || ko "conteneurs arrêtés : $arretes"
# Le banc a son propre Python (env/bin), seul à connaître les applications :
# « python » seul est celui de l'image (vu au rodage : « No module named frappe »).
PY=/home/frappe/frappe-bench/env/bin/python
image=$(docker compose exec -T backend "$PY" -c 'import frappe; print(frappe.__version__)' 2>/dev/null | tail -n 1 | tr -d '[:space:]' || true)
case $image in
*dev*) ok "Frappe de développement ($image) : celui que Suite exige" ;;
*) ko "Frappe « ${image:-illisible} » : la branche de développement est attendue (image fidfh-suite, role.sh $FIDFH_ROLE)" ;;
esac
if docker compose exec -T backend "$PY" -c 'import frappe.storage.url' >/dev/null 2>&1; then
	ok "module frappe.storage présent (absent de la branche stable)"
else
	ko "module frappe.storage absent : ce n est pas l image de la pile Suite"
fi

# --- Site -----------------------------------------------------------------------
docker compose exec -T backend test -d "sites/$NOM" &&
	ok "$NOM : site présent" || { ko "$NOM : site absent"; fidfh_resume; }
# Le document « Installed Application » porte le titre de l application
# (« Suite ») ; son nom technique est dans « app_name ». Un résultat faux ne
# s imprime pas (bench execute) : seule une valeur non vide compte.
installe=$(docker compose exec -T backend bench --site "$NOM" execute frappe.db.exists \
	--kwargs '{"dt": "Installed Application", "dn": {"app_name": "suite"}}' 2>/dev/null | tail -n 1 | tr -d '[:space:]')
[ -n "$installe" ] && ok "$NOM : application suite installée" || ko "$NOM : application suite absente"
reponse=$(curl -s -o /dev/null -m 30 -D - -H "Host: $NOM" -H "X-Forwarded-Proto: https" "http://$FIDFH_IP:$PORT/")
code=$(head -n 1 <<< "$reponse" | tr -d '\r' | awk '{print $2}')
ou=$(awk 'tolower($1) == "location:" { print $2; exit }' <<< "$reponse" | tr -d '\r')
if [ "$code" = 302 ] && [[ $ou == https://*keycloak* || $ou == https://*/realms/* || $ou == https://*/auth/* ]]; then
	ok "$NOM : non connecté → Keycloak"
else
	ko "$NOM : le visiteur non connecté n est pas renvoyé vers Keycloak (code $code, location « $ou »)"
fi
# De toute page (fidfh_sso : sso_redirect_all).
code=$(curl -s -o /dev/null -m 30 -H "Host: $NOM" -H "X-Forwarded-Proto: https" -w '%{http_code}' "http://$FIDFH_IP:$PORT/app")
[ "$code" = 302 ] && ok "$NOM : une page profonde renvoie le visiteur vers Keycloak" || ko "$NOM : une page profonde répond $code à un visiteur non connecté (302 attendu)"
# Le lien d invité d une salle : ouvert au visiteur en zone publique, fermé en
# zone interne (aucun invité extérieur).
code=$(curl -s -o /dev/null -m 30 -H "Host: $NOM" -H "X-Forwarded-Proto: https" -w '%{http_code}' "http://$FIDFH_IP:$PORT/meet/une-salle")
if [ "$INTERNE" = 1 ]; then
	[ "$code" = 302 ] && ok "$NOM : lien d invité d une salle → Keycloak (visio interne : aucun invité extérieur)" ||
		ko "$NOM : lien d invité d une salle (code $code, 302 attendu)"
else
	[ "$code" = 200 ] && ok "$NOM : lien d invité d une salle servi au visiteur" ||
		ko "$NOM : lien d invité d une salle (code $code, 200 attendu)"
fi
motdepasse=$(docker compose exec -T backend bench --site "$NOM" execute frappe.db.get_single_value \
	--kwargs '{"doctype": "System Settings", "fieldname": "disable_user_pass_login"}' 2>/dev/null | tail -n 1 | tr -d '[:space:]')
[ "$motdepasse" = 1 ] && ok "$NOM : connexion par mot de passe fermée" || ko "$NOM : connexion par mot de passe ouverte"
# Le serveur SFU du site : son origine publique, et un secret. Seule l'origine
# est lue et affichée — le fichier du site en contient d'autres (create-site.sh,
# étape 6).
sfu=$(docker compose exec -T backend cat "sites/$NOM/site_config.json" 2>/dev/null |
	python3 -c 'import json, sys; print(json.load(sys.stdin).get("sfu_server_url", ""))' 2>/dev/null || true)
sfu=$(tail -n 1 <<< "$sfu" | tr -d '[:space:]')
if [ -n "$sfu" ] && [[ $sfu == https://* ]]; then
	ok "$NOM : origine du SFU réglée ($sfu)"
else
	ko "$NOM : sfu_server_url absent du site ou sans https (lu : « $sfu » ; create-site.sh, SFU_URL)"
fi
fidfh_resume
