#!/usr/bin/env bash
#
# Pile Frappe — contrôles, en root DANS la VM (rôles « frappe » et
# « frappe-int »), sans rien modifier. Sort en erreur si un contrôle échoue.
#
# Les sites de la visio (Suite, Meet) sont sur l'autre banc de ces VM : c'est
# la pile « suite » qui les contrôle (stacks/suite/check.sh).

. /opt/fidfh/common/lib.sh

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

if [ "$FIDFH_ROLE" = frappe-int ]; then
	SITES=("$(fidfh_fqdn messagerie)|raven")
else
	SITES=("$(fidfh_fqdn formations)|lms" "$(fidfh_fqdn chat)|raven")
fi
for entree in "${SITES[@]}"; do
	nom=${entree%%|*}
	app=${entree#*|}
	docker compose exec -T backend test -d "sites/$nom" &&
		ok "$nom : site présent" || { ko "$nom : site absent"; continue; }
	# Le document « Installed Application » porte le titre de l'application
	# (« LMS », « Raven ») ; son nom technique est dans « app_name ». Un résultat
	# faux ne s'imprime pas (bench execute) : seule une valeur non vide compte.
	installe=$(docker compose exec -T backend bench --site "$nom" execute frappe.db.exists \
		--kwargs "{\"dt\": \"Installed Application\", \"dn\": {\"app_name\": \"$app\"}}" 2>/dev/null | tail -n 1 | tr -d '[:space:]')
	[ -n "$installe" ] && ok "$nom : application $app installée" || ko "$nom : application $app absente"
	reponse=$(curl -s -o /dev/null -m 30 -D - -H "Host: $nom" -H "X-Forwarded-Proto: https" "http://$FIDFH_IP:8080/")
	code=$(head -n 1 <<< "$reponse" | tr -d '\r' | awk '{print $2}')
	ou=$(awk 'tolower($1) == "location:" { print $2; exit }' <<< "$reponse" | tr -d '\r')
	if [ "$code" = 302 ] && [[ $ou == https://*keycloak* || $ou == https://*/realms/* ]]; then
		ok "$nom : non connecté → Keycloak"
	else
		ko "$nom : le visiteur non connecté n est pas renvoyé vers Keycloak (code $code, location « $ou »)"
	fi
	# De toute page (fidfh_sso : sso_redirect_all).
	code=$(curl -s -o /dev/null -m 30 -H "Host: $nom" -H "X-Forwarded-Proto: https" -w '%{http_code}' "http://$FIDFH_IP:8080/app")
	[ "$code" = 302 ] && ok "$nom : une page profonde renvoie le visiteur vers Keycloak" || ko "$nom : une page profonde répond $code à un visiteur non connecté (302 attendu)"
	motdepasse=$(docker compose exec -T backend bench --site "$nom" execute frappe.db.get_single_value \
		--kwargs '{"doctype": "System Settings", "fieldname": "disable_user_pass_login"}' 2>/dev/null | tail -n 1 | tr -d '[:space:]')
	[ "$motdepasse" = 1 ] && ok "$nom : connexion par mot de passe fermée" || ko "$nom : connexion par mot de passe ouverte"
	# Les Role Profile que la correspondance nomme sont sur le site : sans eux,
	# les groupes Keycloak ne donnent aucun rôle. Ce contrôle manquait — quatre
	# sites sans profil ont passé (2026-12-12, machines neuves). La
	# correspondance est lue du site_config du site, par un tube : seuls les
	# noms de profils en sortent, jamais les autres clés du fichier. Un nom par
	# ligne — un nom porte un espace (« FIDFH Student »).
	profils=$(docker compose exec -T backend cat "sites/$nom/site_config.json" 2>/dev/null |
		python3 -c '
import json, sys
try:
    print("\n".join(sorted(set(json.load(sys.stdin).get("sso_role_profiles", {}).values()))))
except (AttributeError, TypeError, ValueError):
    pass')
	absents=""
	while IFS= read -r profil; do
		[ -n "$profil" ] || continue
		existe=$(docker compose exec -T backend bench --site "$nom" execute frappe.db.exists \
			--kwargs "{\"dt\": \"Role Profile\", \"dn\": \"$profil\"}" 2>/dev/null | tail -n 1)
		[ -n "$existe" ] || absents="$absents $profil"
	done <<<"$profils"
	if [ -z "${profils// /}" ]; then
		ok "$nom : aucune correspondance de Role Profile sur ce site"
	elif [ -z "$absents" ]; then
		ok "$nom : Role Profile de la correspondance présents ($(tr '\n' ',' <<<"$profils"))"
	else
		ko "$nom : Role Profile absents alors que la correspondance les nomme :$absents"
	fi
done
# L'ancien site de la visio (ou de la Suite) n'a plus sa place sur ce banc :
# la visio a la pile « suite » (install.sh le retire).
if [ "$FIDFH_ROLE" = frappe-int ]; then ancien=$(fidfh_fqdn suite); else ancien=$(fidfh_fqdn visio); fi
if docker compose exec -T backend test -d "sites/$ancien" >/dev/null 2>&1; then
	ko "$ancien : ancien site encore sur ce banc (la visio a la pile suite)"
else
	ok "$ancien : aucun ancien site de la visio sur ce banc"
fi
fidfh_resume
