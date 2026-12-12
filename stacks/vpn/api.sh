# shellcheck shell=bash
# stacks/vpn/api.sh — appels de l'API de gestion de NetBird, pour les scripts de
# la pile (setup-key.sh) et pour la batterie (tests I). À sourcer après
# stacks/common/lib.sh, dans le dossier de la pile (/opt/fidfh/vpn).
#
# Le jeton personnel vient de l'environnement (NETBIRD_PAT) : il n'est ni affiché
# ni écrit. Il voyage jusqu'à l'écouteur de la VM seulement (HTTP sur son adresse
# DMZ), et passe à curl par un fichier, pas en argument de commande : il n'est pas
# dans « ps ».
#
# API de gestion de NetBird v0.85.0 (source : netbirdio/netbird,
# shared/management/http/api/types.gen.go et management/server/http/handlers) :
#   Authorization: Token <jeton personnel>
#   GET, POST      /api/groups                        {name, description?}
#   GET, POST      /api/setup-keys                    {name, type (« reusable » ou « one-off »),
#                                                        expires_in en secondes,
#                                                        usage_limit (0 : sans limite),
#                                                        auto_groups, revoked}
#   PUT, DELETE    /api/setup-keys/{id}               PUT : {revoked, auto_groups}
#   GET            /api/groups?name=…  /api/peers?name=… /api/peers?ip=…
#                  (pour les pairs, un « LIKE » : la sous-chaîne suffit —
#                  management/server/store/sql_store_peer.go, v0.85.0 ; les
#                  fonctions ci-dessous comparent le nom et l'adresse exacts)
#   GET, POST      /api/networks                      {name, description}
#   GET, POST      /api/networks/{id}/resources       {name, description, address, enabled, groups}
#   PUT            /api/networks/{id}/resources/{id}
#   GET, POST      /api/networks/{id}/routers         {peer | peer_groups, metric, masquerade, enabled}
#   PUT            /api/networks/{id}/routers/{id}
#   GET, POST      /api/policies ; PUT, DELETE /api/policies/{id}
#                  {name, description, enabled, rules:[{name, description?, enabled, action,
#                   bidirectional, protocol, ports | port_ranges, sources:[identifiants],
#                   destinations:[identifiants] | destinationResource:{id, type}}]}
#                  Une politique, une règle : celles qu'une requête apporte sans
#                  identifiant reçoivent toutes celui de la politique, et une
#                  seule survit (policy.go, validatePolicy, v0.85.0 ; vu au
#                  rodage). La règle en place garde son identifiant ; une
#                  politique égale à celle en place n'est pas réécrite
#                  (policy.go, SavePolicy).
#   DELETE         /api/peers/{id}

[ -f .env ] || die ".env absent : lancer d'abord install.sh"
command -v curl >/dev/null || die "curl est requis"
command -v python3 >/dev/null || die "python3 est requis"
NETBIRD_DOMAIN=$(env_get NETBIRD_DOMAIN)
API="http://$(env_get FIDFH_IP_DMZ):8080/api"
[ -n "${NETBIRD_PAT:-}" ] || die "jeton absent (NETBIRD_PAT) : en production, relancer la commande de la machine « vpn » (elle se connecte et le tire) ; à la main, le créer dans le tableau de bord (Settings → Personal access tokens)"

# api MÉTHODE CHEMIN [CORPS] : appelle l'API de gestion avec le jeton. Rend sur
# sa sortie le code HTTP puis le corps, chacun en ligne.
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

# lire_api : un appel réussi, ou l'arrêt avec son code et sa réponse.
lire_api() {
	appeler "$@"
	[ "$API_CODE" = "200" ] || die "API NetBird, $1 $2 : code ${API_CODE} — ${RETOUR}"
}

# champ CHAMP : la valeur d un champ de l objet JSON lu sur l entrée (vide si
# le champ manque) ; champ_de RETOUR CHAMP : de même, sur une réponse rangée.
champ() {
	python3 -c 'import json, sys; v = json.load(sys.stdin).get(sys.argv[1], ""); print(v if isinstance(v, str) else json.dumps(v))' "$1"
}

# id_par_nom NOM : dans le JSON lu sur l entrée (une liste d objets, ou un
# seul), l identifiant de l objet portant ce nom ; rien s il n y est pas. Une
# collection vide vient en « null » (vu au rodage : les ressources d un réseau
# tout neuf) : elle se lit « aucun objet », comme une liste vide.
id_par_nom() {
	python3 -c '
import json, sys
try:
	objets = json.load(sys.stdin)
except ValueError:
	objets = None
if not objets:
	sys.exit(0)
if isinstance(objets, dict):
	objets = [objets]
for objet in objets:
	if objet.get("name") == sys.argv[1] and objet.get("id"):
		print(objet["id"])
		break
' "$1"
}

# ids_par_nom NOM : comme id_par_nom, pour tous les objets portant ce nom (des
# clés de mise en route créées par un essai interrompu).
ids_par_nom() {
	python3 -c '
import json, sys
try:
    objets = json.load(sys.stdin)
except ValueError:
    objets = None
for objet in objets or []:
    if isinstance(objet, dict) and objet.get("name") == sys.argv[1] and objet.get("id"):
        print(objet["id"])
' "$1"
}

# id_par_ip NOM IP : l identifiant du pair de ce nom dont l adresse NetBird est
# IP ; ids_orphelins NOM IP : ceux des pairs de ce nom dont elle ne l est pas.
# Un appareil réinscrit reçoit un nouveau pair et son ancien reste au registre
# (vu au rodage : le retrait portait sur l ancien pair, hors ligne, et le
# pair vivant gardait son tunnel). C est l adresse qui les distingue.
id_par_ip() { pairs_par_ip "$1" "$2" meme; }
ids_orphelins() { pairs_par_ip "$1" "$2" autre; }
pairs_par_ip() {
	python3 -c '
import json, sys
try:
    objets = json.load(sys.stdin)
except ValueError:
    objets = None
for objet in objets or []:
    if not isinstance(objet, dict) or objet.get("name") != sys.argv[1] or not objet.get("id"):
        continue
    if (objet.get("ip") == sys.argv[2]) == (sys.argv[3] == "meme"):
        print(objet["id"])
' "$1" "$2" "$3"
}

# regles_de_politique : les règles d une politique telle que GET la rend, mises
# sous la forme que PUT attend (groupes par leurs identifiants, ressources par
# les leurs), sur la sortie.
regles_de_politique() {
	python3 -c '
import json, sys
def identifiants(groupes):
	return [g["id"] if isinstance(g, dict) else g for g in (groupes or [])]
def ressource(r):
	return {k: r[k] for k in ("id", "type")} if r else None
corps = []
for r in json.load(sys.stdin).get("rules", []):
	regle = {"id": r.get("id", ""), "name": r["name"], "enabled": r.get("enabled", True),
	         "action": r["action"], "bidirectional": r.get("bidirectional", False), "protocol": r["protocol"]}
	for champ in ("description", "ports", "port_ranges", "authorized_groups"):
		if r.get(champ):
			regle[champ] = r[champ]
	if r.get("sources"):
		regle["sources"] = identifiants(r["sources"])
	if r.get("sourceResource"):
		regle["sourceResource"] = ressource(r["sourceResource"])
	if r.get("destinations"):
		regle["destinations"] = identifiants(r["destinations"])
	if r.get("destinationResource"):
		regle["destinationResource"] = ressource(r["destinationResource"])
	corps.append(regle)
print(json.dumps(corps, ensure_ascii=False))
'
}
