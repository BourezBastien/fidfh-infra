#!/usr/bin/env bash
#
# NetBird après la première connexion : clés de mise en route, résolution des
# noms internes, réseau de la zone interne et politiques. Exécuté en root DANS
# la VM (même répertoire qu'install.sh), une fois qu'un administrateur s'est
# connecté au tableau de bord NetBird : le premier utilisateur connecté crée le
# domaine NetBird, et seule une personne connectée peut créer le jeton qui
# appelle son API ensuite.
#
# En production, install.sh fait lui-même cette première connexion (compte
# d'amorçage, sans navigateur : jeton-admin.py) puis lance ce script avec le
# jeton d'un jour qu'il tire : aucun geste. À la main, pour reprendre ou
# refaire :
#   1. https://<nom public de la VM> : se connecter (le compte devient
#      administrateur du domaine NetBird) ;
#   2. Settings → Personal access tokens → Create token (un jour suffit) ;
#   3. dans la VM :  ./setup-key.sh   (le jeton y est demandé, saisie masquée)
#
#      ./setup-key.sh                   le jeton est demandé, saisie masquée
#      ./setup-key.sh --nouvelle-cle    une autre clé pour le routeur
#
# Ce qu'il fait (tout est remis aux valeurs attendues à chaque passage) :
#   - groupe « fidfh-routeurs » : le pair de routage de la zone interne — le
#     conteneur « routeur » de cette VM, inscrit par sa clé de mise en route ;
#   - clés de mise en route réutilisables → .env, jamais affichées. Pour la
#     lire : /usr/bin/grep '^NETBIRD_SETUP_KEY=' .env
#       « fidfh-routeur » (un an, groupe fidfh-routeurs) → NETBIRD_ROUTEUR_KEY
#       « fidfh » (30 jours, les appareils à inscrire) → NETBIRD_SETUP_KEY
#     Le tableau de bord ne montre une clé qu'à sa création. Une clé de ce nom
#     qui existe déjà sans être dans le .env est révoquée et remplacée pour le
#     routeur (personne ne le sert), demandée pour « fidfh » (la révoquer à la
#     main si elle est perdue) ;
#   - groupe de serveurs de noms « fidfh-interne » : pour tous les pairs, les
#     noms internes sont envoyés au résolveur de la pile (Corefile), qui les
#     résout vers l'adresse interne de cette VM ;
#   - réseau « fidfh-zone-interne » : la porte — l'adresse interne de cette VM,
#     où sont servis le HTTPS et le DNS des noms internes — et le SFU de la
#     visio interne. Le pair de routage n'y masque pas les adresses : le SFU
#     voit celles des pairs (100.64.0.0/10), seules que son pare-feu admet ;
#   - réseau « fidfh-hote » : l'hôte Proxmox (SSH, console). Le pair de routage
#     y masque les adresses : l'hôte voit la VM du VPN, qu'il admet déjà ;
#   - politiques, des pairs (groupe « All ») vers ces trois destins, sur leurs
#     seuls ports — une politique par règle (le service de gestion n'en garde
#     qu'une par politique) ; la porte, portée par le pair de routage lui-même,
#     à la fois comme ressource (la route) et comme pair (l'admission) ; la
#     politique « Default » de NetBird (tout pair vers tout pair, tous ports)
#     est désactivée.
#
# Le jeton personnel n'est ni affiché ni écrit. Il voyage jusqu'à l'écouteur de
# la VM seulement (HTTP sur son adresse DMZ, sans quitter la VM).
# Les appels sont dans api.sh, avec ce que l'API attend (v0.85.0).

set -euo pipefail

[ -f .env ] || { echo "ERREUR : .env absent : lancer d'abord install.sh" >&2; exit 1; }
# À la main (production), l'environnement n'est pas exporté : il vient du .env
# de la pile, où install.sh l'a écrit (lib.sh le prendrait pour « test »).
case "${FIDFH_ENV:-}" in
test | prod) ;;
*) FIDFH_ENV=$(sed -n 's/^FIDFH_ENV=//p' .env | tail -n 1 || true) ;;
esac
. /opt/fidfh/common/lib.sh
command -v docker >/dev/null || die "docker est requis"

NOUVELLE=false
case "${1:-}" in
"") ;;
--nouvelle-cle) NOUVELLE=true ;;
*) die "usage : $0 [--nouvelle-cle]" ;;
esac

if [ -z "${NETBIRD_PAT:-}" ]; then
	read -r -s -p "Jeton personnel NetBird (rien ne s'affiche) : " NETBIRD_PAT >&2 || true
	echo >&2
fi
# shellcheck source=api.sh
. ./api.sh

NOM_CLE=fidfh
NOM_CLE_ROUTEUR=fidfh-routeur
NOM_GROUPE=fidfh-interne
NOM_ROUTEURS=fidfh-routeurs
NOM_RESEAU=fidfh-zone-interne
NOM_RESEAU_HOTE=fidfh-hote
ID=""

etape "Jeton"
lire_api GET /users/current
ok "jeton accepté"

# --- Groupes ---------------------------------------------------------------------
etape "Groupe « ${NOM_ROUTEURS} » (le pair de routage de la zone interne)"
lire_api GET /groups
id_routeurs=$(id_par_nom "$NOM_ROUTEURS" <<< "$RETOUR") || die "réponse illisible de l API (groups)"
if [ -z "$id_routeurs" ]; then
	lire_api POST /groups "{\"name\":\"${NOM_ROUTEURS}\"}"
	id_routeurs=$(champ id <<< "$RETOUR")
	ok "groupe créé"
else
	ok "groupe présent"
fi
[ -n "$id_routeurs" ] || die "identifiant du groupe « ${NOM_ROUTEURS} » absent de la réponse"

# L'API distribue un groupe de serveurs de noms, les ressources et les politiques
# à des groupes de pairs désignés par leur identifiant, jamais par leur nom : « All »
# y est refusé (« group id all not found », vu au rodage). L'identifiant du groupe
# de tous les pairs est donc lu dans l'annuaire des groupes.
GROUPE_TOUS=All
lire_api GET "/groups?name=${GROUPE_TOUS}"
id_tous=$(id_par_nom "$GROUPE_TOUS" <<< "$RETOUR") || die "réponse illisible de l API (groups)"
[ -n "$id_tous" ] || die "aucun groupe « ${GROUPE_TOUS} » dans le domaine NetBird : indiquer ici le groupe qui rassemble tous les pairs"

# --- Clés de mise en route -------------------------------------------------------
# cle_mise_en_route NOM VARIABLE VALIDITÉ ROTATION [GROUPE…] : la clé de mise en
# route réutilisable NOM (VALIDITÉ en secondes, les groupes par identifiant)
# est conservée du .env (variable VARIABLE), ou créée et rangée sous VARIABLE.
cle_mise_en_route() {
	local nom=$1 variable=$2 validite=$3 rotation=$4 cle="" id_existante="" g liste="" corps
	shift 4
	for g in "$@"; do liste="${liste}\"${g}\","; done
	corps="{\"name\":\"${nom}\",\"type\":\"reusable\",\"expires_in\":${validite},\"usage_limit\":0,\"auto_groups\":[${liste%,}],\"revoked\":false}"
	cle=$(env_get "$variable")
	if [ -n "$cle" ] && [ "$NOUVELLE" = false ]; then
		ok "${variable} déjà dans .env : conservé (--nouvelle-cle : une autre pour le routeur)"
		return 0
	fi
	lire_api GET /setup-keys
	id_existante=$(id_par_nom "$nom" <<< "$RETOUR") || die "réponse illisible de l API (setup-keys)"
	if [ -n "$id_existante" ]; then
		# L'API ne redonne jamais la valeur d'une clé déjà créée.
		if [ "$rotation" = oui ]; then
			lire_api PUT "/setup-keys/${id_existante}" "{\"revoked\":true,\"auto_groups\":[]}"
			echo "  clé « ${nom} » d'avant : révoquée"
		else
			read -r -s -p "Une clé « ${nom} » existe déjà : la coller ici (rien ne s'affiche ; vide = arrêt) : " cle >&2 || true
			echo >&2
			[ -n "$cle" ] || die "la révoquer dans le tableau de bord (Setup Keys), puis relancer"
			env_set "$variable" "$cle"
			ok "${variable} écrit dans .env (non affiché)"
			return 0
		fi
	fi
	lire_api POST /setup-keys "$corps"
	cle=$(champ key <<< "$RETOUR")
	[ -n "$cle" ] || die "création de la clé « ${nom} » : valeur absente de la réponse"
	env_set "$variable" "$cle"
	ok "${variable} écrit dans .env (non affiché ; clé « ${nom} » réutilisable, $((validite / 86400)) jours)"
}

etape "Clés de mise en route « ${NOM_CLE_ROUTEUR} » et « ${NOM_CLE} »"
cle_mise_en_route "$NOM_CLE_ROUTEUR" NETBIRD_ROUTEUR_KEY 31536000 oui "$id_routeurs"
cle_mise_en_route "$NOM_CLE" NETBIRD_SETUP_KEY 2592000 non
# Le conteneur « routeur » reçoit sa clé par son environnement : lui seul est
# remis en service ici. Un « up » de la pile entière relancerait le service à
# un passage qui règle le realm, et le contrôle de la pile le trouverait en
# marche (vu au rodage).
docker compose up -d routeur >/dev/null
ok "routeur remis en service avec sa clé (docker compose logs routeur)"

# --- Résolution des noms internes ------------------------------------------------
etape "Résolution des noms internes (groupe de serveurs de noms « ${NOM_GROUPE} »)"
# Les noms internes, tous résolus par le résolveur de la pile (Corefile) vers
# l'adresse interne de cette VM.
noms=()
for variable in FIDFH_FQDN_INTRANET FIDFH_FQDN_SUITE FIDFH_FQDN_MESSAGERIE FIDFH_FQDN_SFU_INTERNE FIDFH_FQDN_MONITORING; do
	nom=$(env_get "$variable")
	[ -n "$nom" ] || die "$variable absent du .env : relancer install.sh"
	noms+=("\"$nom\"")
done
corps=$(printf '{"name":"%s","description":"Noms internes FIDFH : resolveur de la pile vpn","nameservers":[{"ip":"%s","ns_type":"udp","port":53}],"domains":[%s],"groups":["%s"],"primary":false,"enabled":true,"search_domains_enabled":false}' \
	"$NOM_GROUPE" "$(env_get FIDFH_IP)" "$(IFS=,; echo "${noms[*]}")" "$id_tous")
lire_api GET /dns/nameservers
identifiant=$(id_par_nom "$NOM_GROUPE" <<< "$RETOUR") || die "réponse illisible de l API (dns/nameservers)"
if [ -n "$identifiant" ]; then
	lire_api PUT "/dns/nameservers/${identifiant}" "$corps"
	ok "groupe remis aux valeurs attendues (tous les pairs, ${#noms[@]} noms internes)"
else
	lire_api POST /dns/nameservers "$corps"
	ok "groupe créé (tous les pairs, ${#noms[@]} noms internes)"
fi

# --- Réseaux ---------------------------------------------------------------------
# reseau NOM DESCRIPTION : le réseau de ce nom existe (créé sinon) ; son
# identifiant est dans ID.
reseau() {
	lire_api GET /networks
	ID=$(id_par_nom "$1" <<< "$RETOUR") || die "réponse illisible de l API (networks)"
	if [ -z "$ID" ]; then
		lire_api POST /networks "{\"name\":\"$1\",\"description\":\"$2\"}"
		ID=$(champ id <<< "$RETOUR")
		[ -n "$ID" ] || die "création du réseau « $1 » : identifiant absent de la réponse"
	fi
}
# ressource ID_RÉSEAU NOM DESCRIPTION ADRESSE : la ressource de ce nom, à cette
# adresse, distribuée à tous les pairs ; son identifiant est dans ID.
ressource() {
	local corps
	corps="{\"name\":\"$2\",\"description\":\"$3\",\"address\":\"$4\",\"enabled\":true,\"groups\":[\"${id_tous}\"]}"
	lire_api GET "/networks/$1/resources"
	ID=$(id_par_nom "$2" <<< "$RETOUR") || die "réponse illisible de l API (resources)"
	if [ -z "$ID" ]; then
		lire_api POST "/networks/$1/resources" "$corps"
	else
		lire_api PUT "/networks/$1/resources/${ID}" "$corps"
	fi
	ID=$(champ id <<< "$RETOUR")
	[ -n "$ID" ] || die "ressource « $2 » : identifiant absent de la réponse"
}
# routeur ID_RÉSEAU MASQUERADE : le réseau a pour pair de routage le groupe
# « fidfh-routeurs » (écart 9999 : il ne devance aucun autre), à jour.
routeur() {
	local corps
	corps="{\"peer_groups\":[\"${id_routeurs}\"],\"metric\":9999,\"masquerade\":$2,\"enabled\":true}"
	lire_api GET "/networks/$1/routers"
	ID=$(python3 -c 'import json, sys; d = json.load(sys.stdin); print(d[0]["id"] if d else "")' <<< "$RETOUR")
	if [ -z "$ID" ]; then
		lire_api POST "/networks/$1/routers" "$corps"
	else
		lire_api PUT "/networks/$1/routers/${ID}" "$corps"
	fi
}

etape "Réseaux « ${NOM_RESEAU} » (la porte et le SFU interne) et « ${NOM_RESEAU_HOTE} » (l hôte)"
FIDFH_IP=$(env_get FIDFH_IP)
[ -n "$FIDFH_IP" ] || die "FIDFH_IP absent du .env : relancer install.sh"
reseau "$NOM_RESEAU" "Zone interne FIDFH : la porte (la VM du VPN) et le SFU de la visio interne"
id_interne=$ID
reseau "$NOM_RESEAU_HOTE" "Hôte Proxmox FIDFH : SSH et console, par le VPN"
id_hote=$ID
ressource "$id_interne" porte "Cette VM : HTTPS et DNS des noms internes" "${FIDFH_IP}/32"
id_porte=$ID
ressource "$id_interne" sfu-interne "SFU de la visio interne : média UDP 40000 à 40003" "$(fidfh_ip frappe-int)/32"
id_sfu=$ID
ressource "$id_hote" hote "Hôte Proxmox : SSH (22), console (8006) et proxy SPICE (3128)" "${FIDFH_IP%.*}.1/32"
id_hote_ressource=$ID
unset ID
routeur "$id_interne" false
routeur "$id_hote" true
ok "porte, SFU interne et hôte : distribués à tous les pairs, routés par « ${NOM_ROUTEURS} » (adresses masquées pour l hôte seul)"

# --- Politiques ------------------------------------------------------------------
# regle NOM DESCRIPTION PROTOCOLE PORTS SOURCES CHAMP DESTINATION : une règle
# « accept », dans le sens SOURCES → DESTINATION. PORTS : vide (tous les
# ports), ou une paire JSON complète — « "ports":[…] » ou « "port_ranges":[…] »
# ; SOURCES et DESTINATION : des listes JSON déjà écrites (des identifiants de
# groupes pour SOURCES ; des groupes sous « destinations », ou
# « {"id":…,"type":"host"} » sous « destinationResource ») ; CHAMP nomme le
# champ de la destination.
regle() {
	printf '{"name":"%s","description":"%s","enabled":true,"action":"accept","bidirectional":false,"protocol":"%s"%s,"sources":%s,"%s":%s}' \
		"$1" "$2" "$3" "${4:+,$4}" "$5" "$6" "$7"
}
# politique RÈGLE : la politique qui porte cette règle, une politique par règle,
# du nom et de la description de sa règle. Le service de gestion ne garde qu'une
# règle par politique : celles qu'une même requête apporte reçoivent toutes
# l'identifiant de la politique, et une seule survit (management/server/policy.go,
# validatePolicy, et son « TODO: Refactor to support multiple rules per policy »,
# v0.85.0 ; vu au rodage : quatre règles envoyées, une seule gardée — et déjà
# deux, au passage d'avant). La règle en place garde son identifiant ; une
# politique égale à celle en place n'est pas réécrite (SavePolicy).
politique() {
	local regle=$1 nom description id id_regle corps
	nom=$(champ name <<<"$regle") || die "règle sans nom"
	description=$(champ description <<<"$regle") || true
	lire_api GET /policies
	id=$(id_par_nom "$nom" <<< "$RETOUR") || die "réponse illisible de l API (policies)"
	if [ -n "$id" ]; then
		lire_api GET "/policies/${id}"
		id_regle=$(python3 -c 'import json, sys; r = json.load(sys.stdin).get("rules") or []; print(r[0].get("id", "") if len(r) == 1 else "")' <<< "$RETOUR") ||
			die "réponse illisible de l API (policies)"
		[ -z "$id_regle" ] || regle=$(python3 -c 'import json, sys; r = json.loads(sys.argv[1]); r["id"] = sys.argv[2]; print(json.dumps(r, ensure_ascii=False))' "$regle" "$id_regle")
	fi
	corps="{\"name\":\"${nom}\",\"description\":\"${description}\",\"enabled\":true,\"rules\":[${regle}]}"
	if [ -z "$id" ]; then
		lire_api POST /policies "$corps"
		ok "politique « ${nom} » créée"
	else
		lire_api PUT "/policies/${id}" "$corps"
		ok "politique « ${nom} » remise à sa règle attendue"
	fi
}
# politique_absente NOM : une politique d'un réglage antérieur est supprimée,
# si elle existe (rien sinon).
politique_absente() {
	local id
	lire_api GET /policies
	id=$(id_par_nom "$1" <<< "$RETOUR") || die "réponse illisible de l API (policies)"
	[ -n "$id" ] || return 0
	lire_api DELETE "/policies/${id}"
	echo "  politique « $1 » d'avant : supprimée"
}

etape "Politiques : des pairs vers la porte, le SFU interne et l hôte"
tous="[$(printf '"%s"' "$id_tous")]"
routeurs="[$(printf '"%s"' "$id_routeurs")]"
# D'un temps où plusieurs règles étaient tenues en une seule politique : une
# seule y survivait.
for ancienne in postes-vers-routeurs postes-vers-sfu-interne postes-vers-hote; do
	politique_absente "$ancienne"
done
# La porte tient sur le pair de routage lui-même, à l'adresse interne de sa VM.
# NetBird demande alors deux règles par protocole pour un service porté par le
# pair de routage (documentation, « Reach services on the routing peer ») :
#   - vers la ressource « porte » : c'est elle qui distribue la route aux
#     appareils. Une ressource n'est distribuée que si une politique la vise
#     nommément, comme ressource — une règle vers le seul groupe des pairs de
#     routage laisse passer le trafic mais n'envoie pas la route (vu au rodage ;
#     shared/management/networkmap/networkmapcompute.go, v0.85.0) ;
#   - vers le groupe des pairs de routage : l'admission sur le pair lui-même —
#     joindre le pair est une permission distincte de joindre ce qui est
#     derrière lui (même page de la documentation). Le client du pair en tire
#     des règles dans sa chaîne d'entrée, et marque les paquets à destination de
#     ses propres adresses pour qu'ils passent sa chaîne de transit : un port
#     publié par Docker y est traduit avant d'être filtré (chaînes « netbird »
#     lues sur le pair, v0.85.0 ; vu au rodage : la route était là, la porte
#     restait muette).
politique "$(regle porte-tcp "HTTPS et DNS (TCP) des noms internes, servis par la porte (la VM du VPN) : la route vers elle" tcp '"ports":["443","53"]' "$tous" destinationResource "{\"id\":\"${id_porte}\",\"type\":\"host\"}")"
politique "$(regle porte-udp "DNS (UDP) des noms internes, servi par la porte (la VM du VPN) : la route vers elle" udp '"ports":["53"]' "$tous" destinationResource "{\"id\":\"${id_porte}\",\"type\":\"host\"}")"
politique "$(regle porte-sur-routeur-tcp "HTTPS et DNS (TCP) de la porte : reçus par le pair de routage lui-même" tcp '"ports":["443","53"]' "$tous" destinations "$routeurs")"
politique "$(regle porte-sur-routeur-udp "DNS (UDP) de la porte : reçu par le pair de routage lui-même" udp '"ports":["53"]' "$tous" destinations "$routeurs")"
politique "$(regle sfu-interne "Média UDP du SFU de la visio interne (VM frappe-int)" udp '"port_ranges":[{"start":40000,"end":40003}]' "$tous" destinationResource "{\"id\":\"${id_sfu}\",\"type\":\"host\"}")"
politique "$(regle hote "SSH (22), console (8006) et proxy SPICE (3128) de l hôte Proxmox" tcp '"ports":["22","8006","3128"]' "$tous" destinationResource "{\"id\":\"${id_hote_ressource}\",\"type\":\"host\"}")"

# La politique « Default » de NetBird laisse tout pair joindre tout pair, tous
# ports confondus : un appareil inscrit rejoindrait les autres appareils, et le
# routeur sur autre chose que la porte. Les appareils n'ont à se joindre ni
# entre eux, ni le routeur, hors de ce qui précède.
lire_api GET /policies
id_defaut=$(id_par_nom "Default" <<< "$RETOUR") || die "réponse illisible de l API (policies)"
if [ -z "$id_defaut" ]; then
	ok "politique « Default » de NetBird : absente"
else
	lire_api GET "/policies/${id_defaut}"
	if [ "$(champ enabled <<< "$RETOUR")" = true ]; then
		description_defaut=$(champ description <<< "$RETOUR")
		regles=$(regles_de_politique <<< "$RETOUR")
		lire_api PUT "/policies/${id_defaut}" "{\"name\":\"Default\",\"description\":\"${description_defaut}\",\"enabled\":false,\"rules\":${regles}}"
		ok "politique « Default » de NetBird : désactivée (les appareils ne se joignent pas entre eux)"
	else
		ok "politique « Default » de NetBird : désactivée"
	fi
fi
unset NETBIRD_PAT

fidfh_resume
