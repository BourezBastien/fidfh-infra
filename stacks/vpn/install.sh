#!/usr/bin/env bash
#
# Pile « vpn » — installation et mise à jour, exécuté en root DANS la VM par
# role.sh (scripts/role.sh vpn test). Répertoire courant : /opt/fidfh/vpn.
# Idempotent : le relancer met à jour, sans perdre les secrets ni les données.
#
#   1. paramètres : .env depuis .env.example ; adresses et noms calculés par
#      stacks/common/lib.sh ; secrets tirés au hasard la première fois ;
#   2. management.json rendu depuis son modèle (il contient des secrets) ;
#   3. docker compose up -d ;
#   4. attente des points de contrôle, puis réglage du realm par le service
#      « keycloak-config » (configure-realm.sh) ;
#   5. sans navigateur (jeton-admin.py, puis setup-key.sh) : clés de mise en
#      route, noms internes, réseaux et politiques. En test, avec le compte de
#      test, à chaque passage ; en production, avec le compte d'amorçage, le
#      temps que le pair de routage n'a pas sa clé — cette première connexion
#      crée le domaine NetBird et en fait l'administrateur. Le conteneur
#      « routeur » y reçoit sa clé et devient le pair de routage de la zone
#      interne ; il est attendu connecté ;
#   6. premiers contrôles ; secrets des clients SSO exportés pour les autres
#      piles dans /opt/fidfh/.secrets-export.env et, en test, la clé de mise
#      en route des appareils de test, à la seule VM « poste ».
#
# S'arrête, avec un message, sur un jeton Cloudflare présent mais refusé : le
# défi DNS-01 du certificat joker en dépend. Sans jeton, le certificat est émis
# par une autorité locale. Le jeton vient de l'environnement (exporté par
# role.sh) ou du .env ; il n'est jamais affiché.
#
# Aucun secret à l'écran. Rien n'est à faire à la main : la première connexion
# au tableau de bord NetBird se fait ici, sans navigateur (jeton-admin.py, puis
# setup-key.sh), avec le compte de test en environnement de test, avec le
# compte d'amorçage en production.

set -euo pipefail
. /opt/fidfh/common/lib.sh

[ "$(id -u)" = 0 ] || die "à lancer en root dans la VM"
command -v docker >/dev/null || die "docker est requis dans la VM"
command -v openssl >/dev/null || die "openssl est requis pour tirer les secrets au hasard"
command -v curl >/dev/null || die "curl est requis"
[ -d /opt/fidfh ] || die "/opt/fidfh absent : la pile n'est pas à sa place"
for fichier in .env.example compose.yaml Caddyfile Corefile management.json.tmpl configure-realm.sh api.sh setup-key.sh; do
	[ -f "$fichier" ] || die "$fichier introuvable dans $(pwd)"
done

# Secrets partagés apportés par role.sh (/opt/fidfh/.secrets.env). La pile
# n'en consomme pas, à une exception près : CF_API_TOKEN peut y être apporté
# (un fichier de l'hôte, /root/fidfh/secrets/<environnement>/) plutôt qu'écrit
# à la main dans le .env de la VM. Le fichier ne contient aucun secret de cette
# pile qu'elle n'ait déjà.
fidfh_secrets_partages

# compose_up manque aux premières versions de lib.sh : même commande, en local.
# Une version apportée par lib.sh l'emporte.
if ! declare -F compose_up >/dev/null; then
	compose_up() { docker compose up -d --remove-orphans; }
fi

# rendre MODÈLE SORTIE nom valeur [nom valeur…] : écrit SORTIE en remplaçant
# chaque « __nom__ » du modèle par sa valeur. Bash seul : aucune valeur ne
# passe par sed, donc base64, barres obliques et espaces sont sans effet.
rendre() {
	local modele=$1 sortie=$2
	shift 2
	local -a paires=("$@")
	local ligne nom valeur i
	# Bash 5.2 : sans cela, un « & » dans une valeur serait remplacé par le
	# texte reconnu. Aucune valeur n'en contient ; par principe.
	shopt -u patsub_replacement 2>/dev/null || true
	# Le fichier naît avec les secrets dedans : créé sous umask 077.
	(
		umask 077
		while IFS= read -r ligne || [ -n "$ligne" ]; do
			for ((i = 0; i < ${#paires[@]}; i += 2)); do
				nom=${paires[i]} valeur=${paires[i + 1]}
				ligne=${ligne//"__${nom}__"/$valeur}
			done
			printf '%s\n' "$ligne"
		done <"$modele" >"$sortie.nouveau"
	)
	mv "$sortie.nouveau" "$sortie"
}

# code_ecouteur CHEMIN [options curl] : code HTTP d'une requête à l'écouteur du
# nom public, avec son en-tête Host (le proxy de la DMZ fait de même en TLS).
code_ecouteur() {
	local chemin=$1
	shift
	curl -s -o /dev/null -m 15 -w '%{http_code}' \
		-H "Host: ${NETBIRD_DOMAIN}" "$@" "http://${FIDFH_IP_DMZ}:8080${chemin}" || true
}

etape "Paramètres"
env_init

REALM=$(env_get KEYCLOAK_REALM)
[ -n "$REALM" ] || REALM=fidfh-interne
env_set KEYCLOAK_REALM "$REALM"

env_set FIDFH_ENV "$FIDFH_ENV"
env_set NETBIRD_DOMAIN "$(fidfh_fqdn vpn)"
FIDFH_IP=$(fidfh_ip vpn)
FIDFH_IP_DMZ=$(fidfh_ip vpn-dmz)
env_set FIDFH_IP "$FIDFH_IP"
env_set FIDFH_IP_DMZ "$FIDFH_IP_DMZ"
DMZ_PROXY_IP=$(fidfh_ip proxy)
env_set DMZ_PROXY_IP "$DMZ_PROXY_IP"
NETBIRD_DOMAIN=$(env_get NETBIRD_DOMAIN)
# Le nom du pair de routage dans NetBird : le conteneur « routeur » (compose.yaml).
NETBIRD_ROUTEUR_NOM="${FIDFH_PREFIX}fidfh-routeur"
env_set NETBIRD_ROUTEUR_NOM "$NETBIRD_ROUTEUR_NOM"

# Keycloak : émetteur des jetons et adresses dont il faut qu'il se voie.
env_set KC_HOSTNAME "https://${NETBIRD_DOMAIN}/auth"
env_set KC_ISSUER "https://${NETBIRD_DOMAIN}/auth/realms/${REALM}"
# Seul le Caddy de la pile lui parle : il est à l'adresse fixe du réseau Docker.
if [ -z "$(env_get FIDFH_CADDY_IP)" ]; then env_set FIDFH_CADDY_IP 10.252.252.250; fi
if [ -z "$(env_get FIDFH_NET_SUBNET)" ]; then env_set FIDFH_NET_SUBNET 10.252.252.0/24; fi
env_set KC_PROXY_TRUSTED_ADDRESSES "$(env_get FIDFH_CADDY_IP)"

# Sources d'administration de la pile : la VM elle-même (le service d'annuaire
# de NetBird y passe par le proxy de la DMZ, donc avec l'adresse de la VM pour
# visiteur), l'adresse d'administration de l'hôte — celle que son pare-feu
# admet vers SSH et sa console (scripts/pve.sh), apportée par role.sh —, la
# plage des pairs NetBird, et ce qu'on y ajoute. Pas les réseaux de la VM : une
# machine compromise de la DMZ n'a pas à administrer l'identité de l'interne
# (les deux réseaux y figuraient : la console était servie à toute la DMZ, vu
# le 2026-12-10 par le test R6 de la batterie).
# Deux usages, une seule liste : la console de Keycloak Interne
# (KEYCLOAK_ADMIN_CIDRS : 403 ailleurs), l'API de gestion et le tableau de bord
# de NetBird (NETBIRD_ADMIN_CIDRS : 404 ailleurs — Caddyfile).
adresses_admin=("${FIDFH_IP_DMZ}/32" "${FIDFH_IP}/32")
# FIDFH_ADMIN_IP vient de l'environnement (role.sh), non du .env.
admin_ip=${FIDFH_ADMIN_IP:-}
if [ -n "$admin_ip" ]; then adresses_admin+=("$admin_ip/32"); fi
adresses_admin+=("100.64.0.0/10")
read -r -a extra <<<"$(env_get KEYCLOAK_ADMIN_CIDRS_EXTRA)" || true
for adresse in ${extra[@]+"${extra[@]}"}; do adresses_admin+=("$adresse"); done
env_set KEYCLOAK_ADMIN_CIDRS "${adresses_admin[*]}"
env_set NETBIRD_ADMIN_CIDRS "${adresses_admin[*]}"

# Noms internes et services en amont. Un nom interne résout vers l'adresse
# interne de cette VM (Corefile) : c'est son Caddy qui termine le TLS du joker
# et relaie vers la VM de l'application. Un pair du VPN ne parle donc qu'à
# cette VM — porte unique de la zone interne —, jamais aux VM internes elles-mêmes.
env_set FIDFH_FQDN_INTRANET "$(fidfh_fqdn intranet)"
env_set UPSTREAM_INTRANET "$(fidfh_ip drupal-int):8080"
# Suite (branche de développement de Frappe : port 8090) et le chat interne
# (Raven, banc stable : 8080), sur la même VM (stacks/suite, stacks/frappe).
env_set FIDFH_FQDN_SUITE "$(fidfh_fqdn suite)"
env_set UPSTREAM_SUITE "$(fidfh_ip frappe-int):8090"
env_set FIDFH_FQDN_MESSAGERIE "$(fidfh_fqdn messagerie)"
env_set UPSTREAM_MESSAGERIE "$(fidfh_ip frappe-int):8080"
# Signalisation du SFU de la visio interne (WebSocket ; réseau de l'hôte de la
# VM Frappe interne). Son média (UDP 40000 à 40003) ne passe pas par ici.
env_set FIDFH_FQDN_SFU_INTERNE "$(fidfh_fqdn sfu-interne)"
env_set UPSTREAM_SFU_INTERNE "$(fidfh_ip frappe-int):3000"
env_set FIDFH_FQDN_MONITORING "$(fidfh_fqdn monitoring)"
port_monitoring=$(env_get MONITORING_PORT)
[ -n "$port_monitoring" ] || port_monitoring=3000
env_set MONITORING_PORT "$port_monitoring"
env_set UPSTREAM_MONITORING "$(fidfh_ip monitoring):${port_monitoring}"
# Les adresses propres à chaque VM, d'un temps où les noms résolvaient vers
# elles : plus lues nulle part (les noms résolvent vers cette VM).
sed -i '/^FIDFH_IP_INTRANET=/d; /^FIDFH_IP_SUITE=/d; /^FIDFH_IP_MONITORING=/d' .env

[ -n "$(env_get NETBIRD_STUN)" ] || env_set NETBIRD_STUN "stun:stun.netbird.io:443"

# --- Jeton Cloudflare --------------------------------------------------------
# En test, facultatif : sans lui, le joker des noms internes est émis par
# l'autorité locale de Caddy, reconnue des seuls clients qui ont sa racine
# (role.sh la relève et l'apporte aux autres machines). En production, requis
# (voir plus bas). Avec lui, défi DNS-01. L'environnement d'abord (role.sh peut
# l'apporter), le .env ensuite.
if [ -z "$(env_get CF_API_TOKEN)" ] && [ -n "${CF_API_TOKEN:-}" ]; then
	env_set CF_API_TOKEN "$CF_API_TOKEN"
fi
mkdir -p conf
if [ -n "$(env_get CF_API_TOKEN)" ]; then
	env_set TLS_MODE dns-01
	{
		echo "# Certificat joker *.fidfh.org, demande DNS-01 auprès de Cloudflare."
		echo "tls {"
		echo "	dns cloudflare {env.CF_API_TOKEN}"
		echo "}"
	} > conf/tls.caddy
	echo "  certificat des noms internes : DNS-01 Cloudflare (reconnu de tous)"
else
	# En production, les noms internes sont servis aux navigateurs des pairs :
	# un certificat d'autorité locale exigerait d'installer sa racine sur chaque
	# appareil. Le jeton est requis, comme sur le proxy de la DMZ. En test seul,
	# l'autorité locale remplace (racine relevée par role.sh dans le faisceau).
	[ "$FIDFH_ENV" = test ] ||
		die "le jeton Cloudflare manque : requis en production (les noms internes seraient servis avec un certificat que les navigateurs refusent)"
	env_set CF_API_TOKEN ""
	env_set TLS_MODE interne
	{
		echo "# Sans jeton Cloudflare : autorité locale de Caddy. Ses certificats ne"
		echo "# sont reconnus que des clients qui ont sa racine (ca-root.crt)."
		echo "tls internal"
	} > conf/tls.caddy
	echo "  certificat des noms internes : autorité locale (jeton Cloudflare absent)"
fi
unset CF_API_TOKEN

# Le conteneur « routeur » (pair de routage du VPN) a son fichier hosts et son
# résolveur, montés par compose.yaml : le nom public du VPN y mène au proxy de
# la DMZ — le trajet de tous les pairs, en TLS —, sans dépendre d'un retour NAT
# ni d'un résolveur public ; le STUN de NetBird va à deux résolveurs publics.
mkdir -p conf/routeur
printf '127.0.0.1 localhost\n::1 localhost\n%s %s\n' "$DMZ_PROXY_IP" "$NETBIRD_DOMAIN" > conf/routeur/hosts
printf 'nameserver 1.1.1.1\nnameserver 9.9.9.9\noptions timeout:2 attempts:2\n' > conf/routeur/resolv.conf
# Le routeur a besoin du périphérique tun et partage avec le démon Docker le
# verrou d'iptables : ils écrivent tous deux dans les mêmes chaînes. Docker
# allume le transfert IP de la VM, dont le routeur a besoin : contrôlé, pas supposé.
modprobe tun 2>/dev/null || true
echo tun > /etc/modules-load.d/fidfh-tun.conf
# Le verrou vit sur tmpfs. Au démarrage de la VM, Docker relance le routeur
# avant qu'il n'existe, et le crée en répertoire : le montage échoue pour de
# bon (conteneur sorti en 127, plus de pair de routage — vu au premier
# redémarrage de l'hôte, le 2026-12-12). Même remède que le poste : le
# fichier est exigé avant Docker (tmpfiles, joué par sysinit, dont Docker
# dépend), et réparé ici s'il a déjà été créé autrement qu'en fichier.
[ -f /run/xtables.lock ] || { rm -rf /run/xtables.lock; : > /run/xtables.lock; }
printf 'f /run/xtables.lock 0600 root root -\n' > /etc/tmpfiles.d/fidfh-xtables.conf
systemd-tmpfiles --create /etc/tmpfiles.d/fidfh-xtables.conf
[ "$(cat /proc/sys/net/ipv4/ip_forward)" = 1 ] ||
	die "la VM ne transfère pas les paquets (net.ipv4.ip_forward vaut 0) : le démon Docker ne l a pas allumé"
ok "paramètres écrits dans .env ; fichiers du routeur écrits (conf/routeur)"

etape "Secrets"
# Tirés au hasard s'ils manquent, conservés sinon. Rien n'est affiché.
for secret in KC_DB_ROOT_PASSWORD KC_DB_PASSWORD KEYCLOAK_ADMIN_PASSWORD \
	SSO_INTERNE_FRAPPE SSO_INTERNE_DRUPAL SSO_INTERNE_GRAFANA SSO_INTERNE_NETBIRD \
	NETBIRD_RELAY_SECRET; do
	env_secret "$secret"
done
# La clé du magasin de gestion de NetBird est en base64, padding compris (Go
# la décode en base64 standard) : pas le format hexadécimal de env_secret.
[ -n "$(env_get NETBIRD_DATASTORE_KEY)" ] ||
	env_set NETBIRD_DATASTORE_KEY "$(openssl rand -base64 32)"
[ -n "$(env_get KEYCLOAK_ADMIN_USERNAME)" ] || env_set KEYCLOAK_ADMIN_USERNAME admin
if [ "$FIDFH_ENV" = "test" ]; then
	env_secret TEST_ALICE_PASSWORD
else
	# En production, personne ne peut encore se connecter : le compte d'amorçage
	# du realm interne — c'est lui qui fera la première connexion au tableau de
	# bord NetBird, qui crée alors le domaine et en fait l'administrateur. Son
	# mot de passe, tiré ici, est repris par la feuille des identifiants.
	env_set KEYCLOAK_AMORCAGE_USERNAME bastien
	env_secret KEYCLOAK_AMORCAGE_PASSWORD
	# Keycloak exige une adresse à la fiche de ce compte (attribut requis du
	# profil : sans elle, la connexion s'arrête sur la fiche à compléter — vu à
	# l'amorçage de production). Adresse technique au nom du service, sauf si
	# l'hôte en pose une (KEYCLOAK_AMORCAGE_EMAIL des secrets partagés).
	if [ -n "${KEYCLOAK_AMORCAGE_EMAIL:-}" ]; then
		env_set KEYCLOAK_AMORCAGE_EMAIL "$KEYCLOAK_AMORCAGE_EMAIL"
	else
		env_set KEYCLOAK_AMORCAGE_EMAIL "bastien@${NETBIRD_DOMAIN}"
	fi
fi
# L'amorçage de NetBird n'est pas fini tant que le pair de routage n'a pas sa
# clé : le compte d'amorçage est alors remis en état de le faire à chaque
# passage (configure-realm.sh, service keycloak-config).
if [ -z "$(env_get NETBIRD_ROUTEUR_KEY)" ] && [ -n "$(env_get KEYCLOAK_AMORCAGE_USERNAME)" ]; then
	env_set KEYCLOAK_AMORCAGE_A_REGLER 1
else
	env_set KEYCLOAK_AMORCAGE_A_REGLER 0
fi
ok "secrets présents dans .env (non affichés)"

# Le service de gestion annonce aux pairs, depuis son fichier de configuration,
# l'adresse du service de signal : « https » sur le nom public, que le proxy de
# la DMZ sert en TLS. Annoncé en « http » — le schéma de l'écouteur interne —,
# le client l'appelait en clair au port 443 du proxy, qui fermait la connexion :
# la gestion seule se connectait, jamais le signal (vu au rodage, sur une
# capture d'en-têtes). Le fichier dit aussi de ne créer aucune politique par
# défaut (tout pair vers tout pair, tous ports) : setup-key.sh désactive celle
# qu'un domaine déjà créé porte.
etape "Configuration de NetBird (management.json)"
KC_ISSUER=$(env_get KC_ISSUER)
rendre management.json.tmpl management.json \
	NETBIRD_STUN "$(env_get NETBIRD_STUN)" \
	NETBIRD_DOMAIN "$NETBIRD_DOMAIN" \
	NETBIRD_RELAY_SECRET "$(env_get NETBIRD_RELAY_SECRET)" \
	NETBIRD_DATASTORE_KEY "$(env_get NETBIRD_DATASTORE_KEY)" \
	KC_ISSUER "$KC_ISSUER" \
	KC_JWKS "${KC_ISSUER}/protocol/openid-connect/certs" \
	KC_TOKEN_ENDPOINT "${KC_ISSUER}/protocol/openid-connect/token" \
	KC_AUTH_ENDPOINT "${KC_ISSUER}/protocol/openid-connect/auth" \
	KC_ADMIN_REALM "https://${NETBIRD_DOMAIN}/auth/admin/realms/${REALM}" \
	SSO_INTERNE_NETBIRD "$(env_get SSO_INTERNE_NETBIRD)" \
	CADDY_IP "$(env_get FIDFH_CADDY_IP)"
if command -v python3 >/dev/null; then
	python3 -c 'import json, sys; json.load(open(sys.argv[1]))' management.json ||
		die "management.json n'est pas du JSON valide"
fi
ok "management.json rendu (0600), JSON valide"
# Les deux annonces d'un pair au service de signal et à sa politique par défaut,
# contrôlées sur le fichier rendu : l'une a déjà coûté un pair de routage muet.
grep -q '"Proto": "https"' management.json ||
	die "management.json : le service de signal n est pas annoncé en https (management.json.tmpl)"
grep -q '"DisableDefaultPolicy": true' management.json ||
	die "management.json : la politique par défaut n est pas désactivée (management.json.tmpl)"
# L'adresse réelle d'un appareil arrive par l'en-tête X-Forwarded-For, que le
# service de gestion ne croit que venant de son écouteur (l'adresse fixe de son
# Caddy, compose.yaml). Listes vides : il le croit venant de n'importe qui et
# le dit en avertissement à chaque démarrage (documentation NetBird,
# « Upgrade » : « Set reverseProxy.trustedPeers »).
grep -q "\"TrustedPeers\": \[\"$(env_get FIDFH_CADDY_IP)/32\"\]" management.json ||
	die "management.json : le service de gestion croirait X-Forwarded-For venant de tous (management.json.tmpl)"

etape "Conteneurs"
compose_up
# Caddy, CoreDNS et le service de gestion lisent leurs fichiers montés à leur
# démarrage seuls : ils redémarrent quand ces fichiers changent. Le routeur
# aussi : il tient du service de gestion, à sa connexion, l'adresse du service
# de signal, qui est dans management.json.
relancer_si_change vpn "$(empreinte_fichiers Caddyfile Corefile management.json)" caddy dns management routeur

etape "Réglage du realm et des clients (keycloak-config)"
# Un seul passage : le conteneur s'arrête normalement. Son code de sortie dit
# si le réglage a réussi. Son journal ne contient aucun secret. Un « up » de la
# pile entière le relance : il est attendu après chacun (vu au rodage :
# relancé par la clé du routeur, trouvé en marche au contrôle de la pile).
attendre_realm() {
	local n=0 etat
	while :; do
		etat=$(docker inspect -f '{{.State.Status}} {{.State.ExitCode}}' \
			fidfh-vpn-keycloak-config-1 2>/dev/null || echo "absent")
		case "$etat" in exited*) break ;; esac
		n=$((n + 1))
		if [ "$n" -ge 60 ]; then
			docker compose ps --all >&2
			die "keycloak-config ne s'est pas terminé après 300 s"
		fi
		sleep 5
	done
	if [ "${etat#exited }" != "0" ]; then
		docker compose logs --tail 60 keycloak-config >&2 || true
		die "keycloak-config a échoué (code ${etat#exited })"
	fi
}
attendre_realm
ok "realm $REALM, clients, groupes : réglés (docker compose logs keycloak-config)"

wait_healthy 300 || die "conteneurs non prêts"
ok "tous les conteneurs prêts"

# --- Clé de mise en route et noms internes --------------------------------------
# Sans navigateur, jeton-admin.py joue la connexion au tableau de bord (chemin
# public vers Keycloak Interne, puis jeton personnel par l'API de gestion), et
# setup-key.sh crée les clés de mise en route, le groupe de noms internes, les
# réseaux et les politiques :
#  - en test, avec le compte de test « alice », à chaque passage ;
#  - en production, avec le compte d'amorçage, tant que le pair de routage n'a
#    pas sa clé : cette première connexion crée le domaine NetBird et en fait
#    l'administrateur. Le compte a été remis en état juste avant (service
#    keycloak-config : son mot de passe, rien d'exigé à la connexion) : un
#    amorçage interrompu reprend au passage suivant.
# Ce passage vient avant l'export de la racine de l'autorité locale : il joint
# le proxy de la DMZ en TLS, et le fichier de confiance de la VM contient alors
# encore le faisceau entier (racine du proxy comprise), pas la seule racine de
# cette pile.
# Le script lit lui-même les mots de passe dans le .env de la pile (0600,
# root) : ils ne passent par aucune variable ni aucun argument.
amorcage_fait=false
if [ "$FIDFH_ENV" = "test" ]; then
	etape "Clé de mise en route des postes et noms internes (compte de test, sans navigateur)"
	jeton=$(env NETBIRD_DOMAIN="$NETBIRD_DOMAIN" KC_ISSUER="$KC_ISSUER" DMZ_PROXY_IP="$DMZ_PROXY_IP" \
		FIDFH_IP_DMZ="$FIDFH_IP_DMZ" FIDFH_PILE="$PWD" \
		${FIDFH_CACERT:+FIDFH_CACERT="$FIDFH_CACERT"} python3 jeton-admin.py) ||
		die "jeton personnel du compte de test non obtenu (jeton-admin.py : voir son message)"
	NETBIRD_PAT=$jeton bash setup-key.sh
	unset jeton
elif [ "$(env_get KEYCLOAK_AMORCAGE_A_REGLER)" = 1 ]; then
	etape "Première connexion au tableau de bord NetBird (compte d'amorçage, sans navigateur)"
	jeton=$(env NETBIRD_DOMAIN="$NETBIRD_DOMAIN" KC_ISSUER="$KC_ISSUER" DMZ_PROXY_IP="$DMZ_PROXY_IP" \
		FIDFH_IP_DMZ="$FIDFH_IP_DMZ" FIDFH_PILE="$PWD" \
		NETBIRD_LOGIN="$(env_get KEYCLOAK_AMORCAGE_USERNAME)" \
		NETBIRD_LOGIN_PASSWORD_KEY=KEYCLOAK_AMORCAGE_PASSWORD NETBIRD_TOKEN_NAME=fidfh-amorcage \
		${FIDFH_CACERT:+FIDFH_CACERT="$FIDFH_CACERT"} python3 jeton-admin.py) ||
		die "première connexion au tableau de bord non menée au bout (jeton-admin.py : voir son message)"
	ok "compte d'amorçage « $(env_get KEYCLOAK_AMORCAGE_USERNAME) » : connecté au tableau de bord, dont il est l'administrateur"
	NETBIRD_PAT=$jeton bash setup-key.sh
	unset jeton
	amorcage_fait=true
fi

# Le pair de routage : inscrit par sa clé, il doit être connecté aux trois
# services (gestion, signal, relais). Sans clé — si l'amorçage n'a pas pu se
# faire —, il attend : rien n'est contrôlé, c'est dit.
# routeur_pret : la sortie JSON de « netbird status », dans le conteneur, dit
# ses trois services rendus : gestion et signal connectés, au moins un relais
# disponible (les champs y sont en minuscules : management, signal, relais —
# vu au rodage).
routeur_pret() {
	docker compose exec -T routeur netbird status --json 2>/dev/null </dev/null | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except ValueError:
    sys.exit(1)
ok = d.get("management", {}).get("connected") is True and d.get("signal", {}).get("connected") is True \
    and (d.get("relays") or {}).get("available", 0) >= 1
sys.exit(0 if ok else 1)
'
}
if [ -n "$(env_get NETBIRD_ROUTEUR_KEY)" ]; then
	etape "Pair de routage (conteneur « routeur ») : connexion"
	n=0
	until routeur_pret; do
		n=$((n + 1))
		if [ "$n" -ge 24 ]; then
			# Le journal du routeur ne montre jamais la clé de mise en route.
			docker compose logs --tail 30 routeur 2>&1 |
				sed "s|$(env_get NETBIRD_ROUTEUR_KEY)|<clé>|g" >&2 || true
			die "le pair de routage n est pas connecté après 120 s (docker compose logs routeur)"
		fi
		sleep 5
	done
	ok "pair de routage connecté (gestion, signal, relais) : ${NETBIRD_ROUTEUR_NOM}"
else
	echo "  pair de routage sans clé de mise en route : il attend (setup-key.sh)"
fi
# Le réglage du realm a été relancé si la pile entière a été remise en service
# depuis : il est attendu de nouveau, sorti avec succès.
attendre_realm

etape "Contrôles"
# Attendre que chaque service réponde derrière le Caddy, puis comparer le code.
delai=0
until [ "$(code_ecouteur /auth/)" != "000" ] && [ "$(code_ecouteur /api/)" != "000" ]; do
	delai=$((delai + 5))
	[ "$delai" -lt 120 ] || break
	sleep 5
done
# La racine du serveur n'est pas une page : depuis la version 24, la page
# d'accueil renvoie d'elle-même à la console d'administration, en 302
# (documentation « Upgrading » de Keycloak, « Changes to the Welcome themes »).
code=$(code_ecouteur /auth/)
case "$code" in
302) ok "Keycloak Interne répond sur /auth/ (302 : renvoie à sa console d'administration)" ;;
*) ko "Keycloak Interne sur /auth/ : code $code, 302 attendu (renvoi à la console)" ;;
esac
code=$(code_ecouteur /api/)
case "$code" in 2?? | 3?? | 4??) ok "API de gestion NetBird répond sur /api/ ($code)" ;; *) ko "API de gestion NetBird sur /api/ : code $code" ;; esac
code=$(code_ecouteur /)
case "$code" in 2?? | 3??) ok "tableau de bord NetBird répond sur / ($code)" ;; *) ko "tableau de bord NetBird sur / : code $code" ;; esac

# Racine de l'autorité locale, s'il y en a une : exportée au chemin que
# role.sh relève (il la joint au faisceau de confiance des autres machines,
# et le rapporte à cette VM aussitôt). Dernier geste d'ici, après le passage
# sans navigateur et les contrôles : entre cet écrit et le retour du faisceau,
# le fichier ne porte que cette racine, et le conteneur « management », qui le
# monte, ne reconnaît plus alors le TLS du proxy de la DMZ.
if [ "$(env_get TLS_MODE)" = interne ]; then
	n=0
	until docker compose cp caddy:/data/caddy/pki/authorities/local/root.crt conf/root.crt >/dev/null 2>&1; do
		n=$((n + 1))
		[ "$n" -lt 24 ] || die "racine de l'autorité locale de Caddy introuvable"
		sleep 5
	done
	mkdir -p /opt/fidfh/common
	cp conf/root.crt /opt/fidfh/common/ca-root.crt
	echo "  racine de l'autorité locale exportée (/opt/fidfh/common/ca-root.crt)"
else
	# Certificats réels : aucune racine locale. Le fichier de confiance de la
	# VM redevient le magasin du système, écrit sur place (le conteneur
	# « management » le monte) ; role.sh y apportera ensuite le faisceau.
	cat /etc/ssl/certs/ca-certificates.crt >/opt/fidfh/common/ca-root.crt
fi

etape "Secrets partagés"
# Lignes « NOM=valeur », lues par role.sh et apportées aux autres piles.
# Le umask vaut dans la sous-coquille, qui crée elle-même le fichier.
(
	umask 077
	{
		printf 'SSO_INTERNE_FRAPPE=%s\n' "$(env_get SSO_INTERNE_FRAPPE)"
		printf 'SSO_INTERNE_DRUPAL=%s\n' "$(env_get SSO_INTERNE_DRUPAL)"
		printf 'SSO_INTERNE_GRAFANA=%s\n' "$(env_get SSO_INTERNE_GRAFANA)"
		printf 'SSO_INTERNE_NETBIRD=%s\n' "$(env_get SSO_INTERNE_NETBIRD)"
	} > /opt/fidfh/.secrets-export.env
)
chmod 600 /opt/fidfh/.secrets-export.env
ok "4 secrets de clients exportés vers /opt/fidfh/.secrets-export.env (0600)"
# En test, la clé de mise en route « fidfh » part à la seule VM « poste » —
# l'appareil de test de la batterie —, par un fichier à part que role.sh ne lui
# apporte qu'à elle : une machine de la DMZ n'a pas à s'inscrire au VPN. En
# production, les appareils s'inscrivent eux-mêmes (ou par leur propre clé).
pour_poste=/opt/fidfh/.secrets-export-pour-poste.env
if [ "$FIDFH_ENV" = "test" ]; then
	(
		umask 077
		printf 'NETBIRD_SETUP_KEY=%s\n' "$(env_get NETBIRD_SETUP_KEY)" > "$pour_poste.nouveau"
	)
	chmod 600 "$pour_poste.nouveau"
	mv -f "$pour_poste.nouveau" "$pour_poste"
	echo "  clé de mise en route des appareils de test : exportée pour la seule VM « poste » ($pour_poste, 0600)"
else
	rm -f "$pour_poste"
fi

ok "pile « vpn » installée : https://${NETBIRD_DOMAIN}"
if [ "$FIDFH_ENV" = "test" ]; then
	echo "Clés de mise en route, réseaux et résolution des noms internes : réglés avec le compte de test (jeton-admin.py, setup-key.sh)."
else
	if $amorcage_fait; then
		echo "Première connexion faite avec le compte d'amorçage : il est l'administrateur du domaine NetBird."
	fi
	echo "Clés de mise en route, réseaux et résolution des noms internes : réglés sans navigateur (jeton-admin.py, setup-key.sh)."
fi
echo "  Contrôles complets : ${PWD}/check.sh"
fidfh_resume
