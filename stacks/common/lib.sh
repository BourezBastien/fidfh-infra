# shellcheck shell=bash
# stacks/common/lib.sh — bibliothèque commune des rôles FIDFH.
#
# Sourcée des deux côtés :
#   - scripts/role.sh, sur l'hôte Proxmox (table des machines) ;
#   - stacks/<pile>/install.sh et check.sh, DANS la VM (adresses, noms,
#     .env, attentes, contrôles), où elle est copiée en /opt/fidfh/common/lib.sh.
#
# Aucun secret ici : les secrets sont tirés au hasard dans la VM et restent
# dans le .env de la pile (0600, sur disque chiffré).

set -Eeuo pipefail
export DEBIAN_FRONTEND=noninteractive

# Une commande qui échoue arrête le script (set -e). Sans piège ERR, l'arrêt
# est muet : le journal s'arrête sans dire où (vu au rodage : un script de
# pile s'arrêtait sur une commande sans message, et son appelant aussi). Avec
# -E, le piège entre dans les fonctions et les sous-shells : la dernière ligne
# du journal dit le fichier, la ligne et le rôle. role.sh pose le sien, qui
# dit aussi où chercher, après avoir lu cette bibliothèque.
trap 'echo "ARRÊT : commande en échec (${BASH_SOURCE[0]}:${LINENO}, code $?) — ${FIDFH_ROLE:-pile}/${FIDFH_ENV:-test} n est pas à jour" >&2' ERR

die() { echo "ERREUR : $*" >&2; exit 1; }
etape() { echo "== $*"; }
ok() { echo "  OK  $*"; }
# Chaque « ko » compte : fidfh_resume sort en erreur s'il y en a un.
FIDFH_ECHECS=${FIDFH_ECHECS:-0}
ko() { echo "  ECHEC  $*" >&2; FIDFH_ECHECS=$((FIDFH_ECHECS + 1)); }
fidfh_resume() {
	if [ "${FIDFH_ECHECS:-0}" -gt 0 ]; then
		die "${FIDFH_ECHECS} contrôle(s) en échec"
	fi
}
rand() { openssl rand -hex "${1:-24}"; }

# --- Environnement -----------------------------------------------------------
# FIDFH_ENV vaut « test » (machines et noms de test) ou « prod ». En test, les
# noms publics portent un préfixe : test-formations.fidfh.org.
FIDFH_DOMAIN=fidfh.org
FIDFH_ENV=${FIDFH_ENV:-test}
case "$FIDFH_ENV" in
test) FIDFH_PREFIX=test- ;;
prod) FIDFH_PREFIX= ;;
*) die "FIDFH_ENV vaut « test » ou « prod » (lu : $FIDFH_ENV)" ;;
esac

# L'adresse publique de l'hôte Proxmox : ce qu'Internet joint (traductions de
# scripts/host-nat.sh, média de la visio compris).
fidfh_ip_publique() { echo 213.246.57.151; }

# L'hôte, sur le pont de la zone interne : la passerelle des VM de cette zone.
# La batterie y est jouée : c'est de là qu'elle joint la porte du VPN.
fidfh_hote_interne() {
	local ip
	ip=$(fidfh_ip vpn)
	echo "${ip%.*}.1"
}

# --- Table des machines ------------------------------------------------------
# rôle → « vmid nom pont adresse cœurs mémoire_Mio disque_Gio ».
# Le second NIC du VPN (coté DMZ) est décrit par fidfh_net1.
fidfh_params() {
	case "$1-$FIDFH_ENV" in
	proxy-test) echo "101 test-proxy vmbr2 10.30.0.101 2 1024 8" ;;
	keycloak-test) echo "102 test-keycloak vmbr2 10.30.0.102 2 2048 8" ;;
	# Deux bancs Frappe sur ces deux VM : la branche stable (formations, chat,
	# messagerie interne) et, pour la seule visio, Suite sur la branche de
	# développement (stacks/suite). Un banc tourne autour de 2 Gio ; un disque
	# d'image Frappe en tient deux le temps d'une mise à jour. Le disque est
	# alloué à l'usage (qcow2) et grandit sur place si la table le dit.
	frappe-test) echo "103 test-frappe vmbr2 10.30.0.103 4 6144 64" ;;
	drupal-test) echo "104 test-drupal vmbr2 10.30.0.104 2 2048 12" ;;
	sfu-test) echo "105 test-sfu vmbr2 10.30.0.105 2 2048 8" ;;
	vpn-test) echo "201 test-vpn vmbr1 10.10.0.201 2 2048 10" ;;
	frappe-int-test) echo "202 test-frappe-int vmbr1 10.10.0.202 4 6144 64" ;;
	drupal-int-test) echo "203 test-drupal-int vmbr1 10.10.0.203 2 2048 12" ;;
	monitoring-test) echo "204 test-monitoring vmbr1 10.10.0.204 2 2048 16" ;;
	# Machine de test seulement : un appareil inscrit au VPN, d'où la batterie
	# joue les tests du réseau interne (tests/batterie/interne.sh) et, avec des
	# navigateurs automatisés, ceux de la visio (applications.sh). En DMZ —
	# c'est bien un appareil extérieur, qui ne doit rien atteindre de l'interne
	# hors de son tunnel. Elle n'existe pas en production. Les navigateurs
	# (pile « poste », service « navigateur ») prennent de la place : image,
	# puis deux Chromium et leur flux vidéo.
	poste-test) echo "298 test-poste vmbr2 10.30.0.199 4 6144 24" ;;
	# Production : tailles mesurées sur les machines de test le 2026-12-11
	# (docs/decisions.md, « Mémoire de l'hôte »), seules sur l'hôte avec la
	# supervision : 36 Go au total. Deux bancs Frappe (deux sites et Suite)
	# ont besoin de 8 Go ; Keycloak, le VPN et les deux portails Drupal de 3.
	proxy-prod) echo "110 dmz-proxy vmbr2 10.30.0.2 2 2048 8" ;;
	keycloak-prod) echo "111 dmz-keycloak vmbr2 10.30.0.10 2 3072 8" ;;
	frappe-prod) echo "112 dmz-frappe vmbr2 10.30.0.20 4 8192 64" ;;
	drupal-prod) echo "113 dmz-drupal vmbr2 10.30.0.30 2 3072 20" ;;
	sfu-prod) echo "114 dmz-sfu vmbr2 10.30.0.40 2 2048 8" ;;
	vpn-prod) echo "210 int-vpn vmbr1 10.10.0.2 2 3072 10" ;;
	frappe-int-prod) echo "211 int-frappe vmbr1 10.10.0.20 4 8192 64" ;;
	drupal-int-prod) echo "212 int-drupal vmbr1 10.10.0.30 2 3072 20" ;;
	monitoring-prod) echo "213 monitoring vmbr1 10.10.0.40 2 4096 24" ;;
	*) die "rôle inconnu : $1 (environnement $FIDFH_ENV)" ;;
	esac
}

# Deuxième NIC (VM du VPN seulement) : « pont adresse », vide ailleurs.
fidfh_net1() {
	case "$1-$FIDFH_ENV" in
	vpn-test) echo "vmbr2 10.30.0.201" ;;
	vpn-prod) echo "vmbr2 10.30.0.3" ;;
	*) echo "" ;;
	esac
}

# Rôle → adresse. Le VPN a deux adresses : « vpn » donne l'adresse interne,
# « vpn-dmz » celle de la DMZ.
fidfh_ip() {
	case "$1" in
	vpn-dmz) fidfh_net1 vpn | awk '{print $2}' ;;
	*) fidfh_params "$1" | awk '{print $4}' ;;
	esac
}

# Rôle → dossier de la pile principale (stacks/). L'intranet réutilise la
# pile Drupal, la VM Frappe interne la pile Frappe ; la visio, elle, a la
# pile Suite (fidfh_piles donne la liste complète).
fidfh_stack() {
	case "$1" in
	drupal-int) echo "drupal" ;;
	frappe-int) echo "frappe" ;;
	*) echo "$1" ;;
	esac
}

# Rôle → dossiers des piles (stacks/), dans l'ordre où elles se déploient sur
# sa VM. L'intranet réutilise la pile Drupal. Les deux VM Frappe portent deux
# bancs : la pile « frappe » (branche stable), puis la pile « suite » (la visio,
# sur la branche de développement de Frappe : Suite n'y installe pas ailleurs).
# En zone interne, entre les deux, la pile « sfu » : le SFU de la visio interne
# tourne sur cette VM et la pile « suite » lit son secret au passage même.
fidfh_piles() {
	case "$1" in
	frappe) echo "frappe suite" ;;
	frappe-int) echo "frappe sfu suite" ;;
	*) fidfh_stack "$1" ;;
	esac
}

# Nom public d'une application : fidfh_fqdn formations → test-formations.fidfh.org
fidfh_fqdn() { printf '%s%s.%s' "$FIDFH_PREFIX" "$1" "$FIDFH_DOMAIN"; }

# Rôle → noms des applications servies (pour l'affichage).
fidfh_apps() {
	case "$1" in
	proxy) echo "id extranet formations chat visio sfu vpn" ;;
	keycloak) echo "id" ;;
	# La visio est un site Suite (Meet) sur la VM Frappe, lié au SFU de la VM sfu.
	frappe) echo "formations chat visio" ;;
	drupal) echo "extranet" ;;
	sfu) echo "sfu" ;;
	vpn) echo "vpn" ;;
	# Zone interne : la Suite (visio comprise), le chat Raven interne, et le
	# SFU de la visio interne, qui tourne sur cette même VM.
	frappe-int) echo "suite messagerie sfu-interne" ;;
	drupal-int) echo "intranet" ;;
	monitoring) echo "monitoring" ;;
	esac
}

# --- Durcissement : sources autorisées par rôle ------------------------------
# Affiche « port@source », pour le durcissement de la VM :
#   SSH   : l'hôte (passerelle de la VM) et la VM de supervision ;
#   TCP   : ports écoutés hors Docker (node_exporter) réservés à la supervision.
fidfh_ssh_from() {
	local passerelle
	passerelle=$(fidfh_ip "$1")
	echo "${passerelle%.*}.1/32 $(fidfh_ip monitoring)/32"
}
fidfh_input_tcp() {
	case "$1" in
	# Le SFU de la visio tourne en réseau de l'hôte : sa signalisation (TCP
	# 3000) arrive dans la chaîne d'entrée, réservée au proxy de la DMZ.
	sfu) echo "9100@$(fidfh_ip monitoring)/32 3000@$(fidfh_ip proxy)/32" ;;
	# Le SFU de la visio interne tourne en réseau de l'hôte sur la VM Frappe
	# interne : sa signalisation (TCP 3000) n'arrive que de l'inverseur du VPN.
	frappe-int) echo "9100@$(fidfh_ip monitoring)/32 3000@$(fidfh_ip vpn)/32" ;;
	# La VM de supervision se collecte elle-même : sa requête part d'un
	# conteneur de sa pile, avec l'adresse de son réseau Docker, et non celle de
	# la VM (vue au rodage : sa cible « node_exporter » restait « down »). La
	# plage couvre les réseaux que Docker alloue d'office (documentation Docker,
	# « Subnet allocation » : de 172.17.0.0 à 172.31.255.255).
	monitoring) echo "9100@$(fidfh_ip monitoring)/32 9100@172.16.0.0/12" ;;
	*) echo "9100@$(fidfh_ip monitoring)/32" ;;
	esac
}

# Ports UDP ouverts, écoutés par la VM elle-même (hors Docker) : la plage média
# des SFU de la visio (un port par ouvrier WebRtc). Le SFU public la sert à
# tous (Internet, par la traduction de l'hôte) ; l'interne, aux seuls pairs du
# VPN — l'adresse du pair, ou celle de la VM du VPN si elle traduit le trafic.
fidfh_input_udp() {
	case "$1" in
	sfu) echo "40000-40003@0.0.0.0/0" ;;
	frappe-int) echo "40000-40003@100.64.0.0/10 40000-40003@$(fidfh_ip vpn)/32" ;;
	*) echo "" ;;
	esac
}

# Rôle → route de retour vers les pairs du VPN, « plage via adresse » ; vide
# ailleurs. Le pair de routage de la zone interne ne traduit pas les adresses
# des pairs (NetBird, « masquerade » coupé : les applications voient le vrai
# pair) ; une machine qui les sert doit donc savoir leur répondre, par le pair
# de routage (documentation NetBird, « Routing peers » : sans traduction, il
# faut une route de retour pour 100.64.0.0/10).
fidfh_route_vpn() {
	case "$1" in
	frappe-int) echo "100.64.0.0/10 via $(fidfh_ip vpn)" ;;
	*) echo "" ;;
	esac
}

# Traductions de destination propres à un rôle : « réseau adresse protocole
# ports », une par ligne d'espace (table fidfh_nat du durcissement, pour ce qui
# part de ses conteneurs) ; vide ailleurs.
# L'appareil de test de la visio joue un navigateur d'Internet : le média de
# la visio publique part à l'adresse publique de l'hôte. Les traductions de
# l'hôte (scripts/host-nat.sh) ne prennent que ce qui entre par sa carte
# publique : parti d'une VM, un paquet à cette adresse arrive à l'hôte
# lui-même, qui ne sert rien. La VM de l'appareil traduit donc elle-même, pour
# son seul réseau de navigateurs ; Docker traduisant leur adresse source en
# celle de la VM, la réponse repasse par elle.
fidfh_nat() {
	case "$1" in
	poste) echo "10.253.253.0/24 $(fidfh_ip sfu) udp 40000-40003" ;;
	*) echo "" ;;
	esac
}

# Ports publiés par Docker réservés à des sources (« port@source ») : sans
# entrée pour un port, il n'est joignable de l'extérieur ; « * » : tous publics,
# par conception (le proxy de la DMZ : 80 et 443).
# cadvisor (8081) est ajouté par role.sh pour tous les rôles restreints.
fidfh_docker_sources() {
	case "$1" in
	keycloak) echo "8080@$(fidfh_ip proxy)/32" ;;
	# 8080 : le banc Frappe stable ; 8090 : le banc Suite (la visio).
	frappe) echo "8080@$(fidfh_ip proxy)/32 8090@$(fidfh_ip proxy)/32" ;;
	drupal) echo "8080@$(fidfh_ip proxy)/32" ;;
	sfu) echo "" ;;
	# Le VPN. L'écouteur du nom public (8080, sur l'adresse DMZ) : du proxy de la
	# DMZ seul — un voisin de la DMZ ne le joint pas hors de lui (vu au rodage :
	# l'appareil de test l'atteignait). Les noms internes (443, sur l'adresse
	# interne) : des VM de la zone interne, dont les applications s'authentifient
	# chez Keycloak Interne, des pairs du VPN : c'est la porte, où ils
	# arrivent avec leur adresse NetBird (sans traduction) — et de l'hôte, d'où
	# la batterie l'éprouve (fidfh_hote_interne). Le résolveur (53) : des pairs
	# seuls. Ce que le tunnel apporte, les politiques NetBird le décident
	# (chaîne « publies » du durcissement).
	vpn) echo "8080@$(fidfh_ip proxy)/32 443@$(fidfh_ip frappe-int)/32 443@$(fidfh_ip drupal-int)/32 443@$(fidfh_ip monitoring)/32 443@$(fidfh_hote_interne)/32 443@100.64.0.0/10 53@100.64.0.0/10" ;;
	frappe-int) echo "8080@$(fidfh_ip vpn)/32 8090@$(fidfh_ip vpn)/32" ;;
	drupal-int) echo "8080@$(fidfh_ip vpn)/32" ;;
	monitoring) echo "3000@$(fidfh_ip vpn)/32 9090@$(fidfh_ip vpn)/32 9093@$(fidfh_ip vpn)/32" ;;
	proxy) echo "*" ;;
	esac
}

# --- .env de la pile courante ------------------------------------------------
# Le répertoire courant est celui de la pile (/opt/fidfh/<pile>).
env_init() {
	[ -f .env.example ] || die ".env.example introuvable dans $(pwd)"
	if [ ! -f .env ]; then
		cp .env.example .env
	fi
	chmod 600 .env
}

env_get() { sed -n "s/^$1=//p" .env | tail -n 1; }

# env_set VAR valeur : écrit la ligne, ou remplace celle qui existe. Une valeur
# déjà valide dans le .env l'emporte sur le modèle (mise à jour sans perte).
env_set() {
	local nom=$1 valeur=$2
	grep -q "^${nom}=" .env || { printf '%s=%s\n' "$nom" "$valeur" >> .env; chmod 600 .env; return 0; }
	awk -v n="$nom" -v v="$valeur" 'index($0, n "=") == 1 { print n "=" v; next } { print }' .env > .env.nouveau
	cat .env.nouveau > .env
	rm -f .env.nouveau
	chmod 600 .env
}

# env_secret VAR : tire la valeur au hasard si elle est vide ou absente. Une
# valeur existante est conservée (les mises à jour ne cassent rien).
env_secret() {
	local actuelle
	actuelle=$(env_get "$1" || true)
	if [ -z "${actuelle:-}" ]; then
		env_set "$1" "$(rand 24)"
	fi
}

# Secrets partagés (jetons SSO entre autres), apportés par l'hôte dans
# /opt/fidfh/.secrets.env (0600). Absents au premier passage.
fidfh_secrets_partages() {
	if [ -f /opt/fidfh/.secrets.env ]; then
		set -a
		# shellcheck disable=SC1091
		. /opt/fidfh/.secrets.env
		set +a
	fi
}

# --- Attentes et contrôles ---------------------------------------------------
# compose_up : lance ou met à jour la pile, conteneurs obsolètes retirés.
compose_up() { docker compose up -d --remove-orphans; }

# Fichiers de configuration montés dans un conteneur. Un « up » ne recrée pas
# un conteneur dont la pile n'a pas changé, et un fichier monté n'est relu
# qu'au démarrage de son service : sans quoi une correction du fichier restait
# sans effet (vu au rodage : un Caddyfile corrigé, un écouteur inchangé).
# empreinte_fichiers rend l'empreinte d'un ensemble de fichiers du dossier de
# la pile ; relancer_si_change CLE EMPREINTE service… redémarre les services
# quand elle diffère de celle du passage précédent (.empreinte-CLE, dans le
# dossier de la pile).
empreinte_fichiers() { sha256sum "$@" | sha256sum | awk '{print $1}'; }
relancer_si_change() {
	local cle=$1 empreinte=$2
	shift 2
	if [ "$(cat ".empreinte-$cle" 2>/dev/null || true)" = "$empreinte" ]; then
		echo "  configuration montée inchangée : $(printf '%s ' "$@")non relancés"
		return 0
	fi
	docker compose restart -t 20 "$@" >/dev/null
	printf '%s\n' "$empreinte" > ".empreinte-$cle"
	echo "  configuration montée changée : $(printf '%s ' "$@")relancés"
}

compose_ps() { docker compose ps --format json 2>/dev/null || true; }

# wait_healthy DÉLAI : attend que tous les conteneurs qui ont un point de
# contrôle soient « healthy » et que les autres tournent. Les services
# listés dans FIDFH_A_GARDER (services à un seul passage, qui
# s'arrêtent normalement) sont ignorés quand ils sont sortis.
wait_healthy() {
	local delai=${1:-300} n=0 etat
	while true; do
		etat=$(compose_ps | python3 -c '
import json, sys
ignores = sys.argv[1].split()
bruts = sys.stdin.read().strip()
if not bruts:
	print("aucun"); sys.exit()
try:
	donnees = json.loads(bruts)
	if isinstance(donnees, dict):
		donnees = [donnees]
except json.JSONDecodeError:
	donnees = [json.loads(ligne) for ligne in bruts.splitlines() if ligne.strip()]
arretes = [c for c in donnees if c.get("State") != "running" and c.get("Service") not in ignores]
pas_prets = [c for c in donnees if c.get("Health") in ("starting", "unhealthy")]
if not donnees:
	print("aucun")
elif arretes or pas_prets:
	print(",".join(sorted({c.get("Service", "?") for c in arretes + pas_prets})))
else:
	print("pret")
' "${FIDFH_A_GARDER:-keycloak-config}" 2>/dev/null || echo "lecture-impossible")
		case "$etat" in
		pret) return 0 ;;
		esac
		n=$((n + 1))
		if [ "$n" -ge $((delai / 10)) ]; then
			echo "  conteneurs non prêts après ${delai}s : $etat" >&2
			docker compose ps --all >&2
			return 1
		fi
		sleep 10
	done
}

# Requêtes HTTP de contrôle : la vérification TLS reste active. Si une pile
# est servie avec une autorité privée, FIDFH_CACERT désigne son certificat
# racine (aucun « -k » : un contrôle qui croit tout sur parole ne contrôle rien).
# /opt/fidfh/common/ca-root.crt est le faisceau de confiance apporté par
# scripts/role.sh : autorités publiques du système, plus les racines locales
# des piles qui en émettent (proxy, vpn) quand le jeton Cloudflare manque.
if [ -z "${FIDFH_CACERT:-}" ] && [ -f /opt/fidfh/common/ca-root.crt ]; then
	FIDFH_CACERT=/opt/fidfh/common/ca-root.crt
	export FIDFH_CACERT
	# Même faisceau pour les outils qui lisent ces variables : curl (contrôles
	# écrits sans --cacert) et les programmes en Go.
	CURL_CA_BUNDLE=$FIDFH_CACERT
	SSL_CERT_FILE=$FIDFH_CACERT
	export CURL_CA_BUNDLE SSL_CERT_FILE
fi
requete() { curl -s -o /dev/null -m 10 ${FIDFH_CACERT:+--cacert "$FIDFH_CACERT"} "$@"; }
# corps [options curl] URL : corps de la réponse, pour qui le lit (avec
# l'option « -o fichier », l'écrit). « requete » jette le corps : lui ajouter
# « -o fichier » ne le rendrait pas.
corps() { curl -s -m 10 ${FIDFH_CACERT:+--cacert "$FIDFH_CACERT"} "$@"; }

# wait_url URL DÉLAI : attend une réponse HTTP (tout code) de l'URL.
wait_url() {
	local url=$1 delai=${2:-120} n=0
	until requete "$url"; do
		n=$((n + 1))
		if [ "$n" -ge $((delai / 5)) ]; then
			echo "  aucune réponse de $url après ${delai}s" >&2
			return 1
		fi
		sleep 5
	done
}

# code_http URL : code de statut d'une requête GET sans suivre les redirections.
code_http() { curl -s -o /dev/null -m 15 ${FIDFH_CACERT:+--cacert "$FIDFH_CACERT"} -w '%{http_code}' "$1" || echo 000; }
# certificat_reconnu CIBLE [SNI] [CAFILE] : la poignée de main TLS de CIBLE
# (« adresse:port ») sert-elle un certificat reconnu — par les autorités du
# système, ou par celle que désigne CAFILE ? Rend 0 si oui. C'est elle qui dit
# qu'un certificat est là, pas une ligne de journal : un conteneur recréé ne
# redemande pas un certificat encore valable, et ne réécrit rien.
certificat_reconnu() {
	local cafile=${3:-/etc/ssl/certs/ca-certificates.crt}
	echo | openssl s_client -connect "$1" -servername "${2:-${1%:*}}" -CAfile "$cafile" 2>/dev/null |
		grep -q 'Verify return code: 0'
}
# certificat_emetteur CIBLE [SNI] : émetteur et date de fin du certificat servi.
certificat_emetteur() {
	echo | openssl s_client -connect "$1" -servername "${2:-${1%:*}}" 2>/dev/null |
		openssl x509 -noout -issuer -enddate 2>/dev/null | tr '\n' ' ' | sed 's/issuer=//; s/ $//'
}
# entete_http URL NOM : valeur d'un en-tête de réponse (Location ; vide si absent).
entete_http() {
	curl -s -o /dev/null -m 15 ${FIDFH_CACERT:+--cacert "$FIDFH_CACERT"} -D - "$1" |
		awk -v n="$2" 'tolower($1) == tolower(n ":") { sub(/\r$/, "", $2); print $2; exit }'
}
