#!/usr/bin/env bash
#
# FIDFH — recrée les machines de test : détruit les VM demandées, les fait
# recréer par la fabrique toutes en même temps, puis relance les rôles en
# trois vagues. À lancer en root sur l'hôte Proxmox.
#
#   scripts/recree-machines-test.sh [--arriere-plan] [rôle…]
#
# Sans rôle : les 9 rôles de test et l'appareil « poste ». Cette commande ne
# connaît que l'environnement de test — toute autre valeur est refusée, et
# « prod » explicitement : les VM de production ont leurs propres identifiants
# et ne se détruisent pas par une commande de test.
#
# Elle refuse de partir si un rôle de test, le déploiement complet de test ou
# la batterie est en cours : deux déploiements écrivent les mêmes fichiers de
# secrets en même temps et les tronquent, et une VM détruite sous un
# déploiement laisse une pile à moitié posée. Un déploiement de production ne
# bloque pas : ni ses VM, ni ses secrets (/root/fidfh/secrets/prod), ni ses
# journaux ne sont touchés d'ici.
#
# Par rôle détruit : la VM (éteinte durement, puis détruite — une machine de
# test n'a rien à arrêter proprement), sa ligne du fichier known_hosts de la
# fabrique (une VM neuve a une autre clé d'hôte), les journaux de console de
# la fabrique, le fichier des identifiants écrits à sa création
# (/root/fidfh/vms/<nom>.txt : phrase LUKS de secours, mot de passe de
# bastien), et les secrets qu'elle avait déclarés ou relevés sur l'hôte
# (secrets/<env>/<rôle>.env, la clé de mise en route « pour-poste.env » quand
# c'est « vpn » qui la déclare, la racine relevée « ca-root-<rôle>.crt ») : la
# fabrique et role.sh les recréent, et les garder ferait vivre des secrets de
# machines disparues. Les autres piles relisent les secrets partagés à leur
# prochain passage de role.sh. Le magasin de certificats de Caddy
# (« caddy-<rôle>.tgz », piles proxy et vpn) reste, lui, exprès : c'est le
# certificat public de la machine recréée, que Let's Encrypt ne redonne pas à
# volonté (role.sh le remet à un magasin vide).
#
# Deux temps :
#   A. la fabrique pour toutes les VM demandées en même temps (départs
#      espacés de 20 s, journaux fabrique-<rôle>-test.log) : aucune
#      dépendance entre machines — chacune a son préseed rendu, son port de
#      service et son journal (vm-create.sh) ;
#   B. les rôles en trois vagues. L'ordre est vérifié dans les piles (ce que
#      chaque install.sh lit dans /opt/fidfh/.secrets.env, alimenté par les
#      fichiers que role.sh rapporte de .secrets-export.env), pas deviné :
#        1. keycloak, vpn, sfu — ceux qui DÉCLARENT des secrets pour les
#           autres (keycloak : SSO_PUBLIC_FRAPPE et SSO_PUBLIC_DRUPAL ; vpn :
#           SSO_INTERNE_* et la clé de mise en route « pour-poste » ; sfu :
#           SFU_SECRET pour la pile suite de la zone publique) ;
#        1b. proxy — son contrôle va par Cloudflare jusqu'à Keycloak (le nom
#           « id » doit répondre) : lancé en même temps que keycloak, il
#           échouait sur une machine neuve (vu le 2026-12-11 : « test-id par
#           Cloudflare : code 502 ») ;
#        2. frappe (SSO_PUBLIC_FRAPPE, SFU_SECRET, racine du proxy), drupal
#           (SSO_PUBLIC_DRUPAL), frappe-int et drupal-int (SSO_INTERNE_*
#           du vpn, racine du vpn), monitoring (SSO_INTERNE_GRAFANA du vpn),
#           poste (NETBIRD_SETUP_KEY du vpn) — aucun ne lit un secret déclaré
#           par un rôle de cette même vague ; le contrôle du poste ne sonde
#           que le routage du tunnel (le vpn, première vague), pas les
#           applications ; celui du vpn ne fait que des avertissements sur ce
#           qui dépend du proxy. Les deux autorités locales (proxy, vpn)
#           terminent avant : leurs racines, relevées à la fin de leur
#           passage, sont dans le faisceau qu'apporte role.sh à cette vague.
#      Une fabrique qui a échoué n'empêche pas les vagues : role.sh recrée la
#      VM manquante de son côté.
# Le journal de chaque rôle : /root/fidfh/logs/<rôle>-test.log ; le bilan dit
# quels rôles finissent « ROLE … : OK » et sort en erreur sinon. Son propre
# journal, en arrière-plan : /root/fidfh/logs/recree-test.log.
#
# Aucun secret n'est affiché : les fichiers sont retirés d'ici, recréés par la
# fabrique et role.sh, jamais lus.

set -Eeuo pipefail

[ "$(id -u)" = 0 ] || { echo "erreur : à lancer en root sur l'hôte Proxmox" >&2; exit 1; }

ENV="test"
[ "${FIDFH_ENV:-test}" = test ] ||
	{ echo "erreur : cette commande ne recrée que les machines de test (FIDFH_ENV=${FIDFH_ENV})" >&2; exit 2; }
export FIDFH_ENV=test

REPO_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$REPO_DIR"
# shellcheck disable=SC1091
. "$REPO_DIR/stacks/common/lib.sh"
# La bibliothèque pose son piège ERR ; celui d'ici dit le script.
trap 'etape "RECREE ARRÊT : commande en échec (ligne $LINENO, code $?)"' ERR

FACTORY_DIR=/root/fidfh/factory
KNOWN_HOSTS="$FACTORY_DIR/known_hosts"
LOGS_DIR=/root/fidfh/logs
SECRETS_DIR=/root/fidfh/secrets/$ENV
VMS_DIR=/root/fidfh/vms

TOUS=(proxy keycloak frappe drupal sfu vpn frappe-int drupal-int monitoring poste)

ARRIERE=non
DEMANDES=()
for arg in "$@"; do
	case "$arg" in
	--arriere-plan) ARRIERE=oui ;;
	test) die "l'environnement « test » est le seul ici, et il est implicite" ;;
	prod) die "production refusée : cette commande ne recrée que les machines de test" ;;
	-*) die "option inconnue : $arg" ;;
	*) DEMANDES+=("$arg") ;;
	esac
done
[ "${#DEMANDES[@]}" -gt 0 ] || DEMANDES=("${TOUS[@]}")
for role in "${DEMANDES[@]}"; do
	case " ${TOUS[*]} " in
	*" $role "*) ;;
	*) die "rôle inconnu (ou hors test) : $role" ;;
	esac
done

if [ "$ARRIERE" = oui ]; then
	mkdir -p "$LOGS_DIR"
	journal="$LOGS_DIR/recree-test.log"
	setsid nohup env FIDFH_RECREE_ENFANT=1 bash "$0" "${DEMANDES[@]}" >"$journal" 2>&1 </dev/null &
	echo "lancé en arrière-plan ; journal : $journal"
	exit 0
fi

# --- Refus de partir sur un travail en cours -------------------------------------
if [ -z "${FIDFH_RECREE_ENFANT:-}" ]; then
	en_cours=""
	for p in $(pgrep -f "recree-machines-test.s[h]" 2>/dev/null || true); do
		if [ "$p" != "$$" ]; then en_cours="$en_cours $p"; fi
	done
	if [ -n "$en_cours" ]; then die "une recréation tourne déjà (pid$en_cours)"; fi
fi
en_cours=$(pgrep -f "scripts/role.s[h] [a-z-]+ test" 2>/dev/null || true)
if [ -n "$en_cours" ]; then die "un déploiement de rôle de test tourne déjà : $en_cours"; fi
en_cours=$(pgrep -f "role-tou[t].s[h] test" 2>/dev/null || true)
if [ -n "$en_cours" ]; then die "un déploiement de toutes les machines de test tourne déjà : $en_cours"; fi
en_cours=$(pgrep -f "tests/batterie/batterie.s[h]" 2>/dev/null || true)
if [ -n "$en_cours" ]; then die "la batterie tourne déjà : $en_cours"; fi

# --- Dépôt à jour ----------------------------------------------------------------
etape "Mise à jour du dépôt sur l'hôte"
git -C "$REPO_DIR" pull --ff-only -q 2>&1 | tail -n 2 || true

# --- Les deux fichiers d'installation Debian, une fois pour toutes ---------------
# Les fabrique tournent toutes en même temps ; qu'aucune ne télécharge en
# même temps que les autres dans le même fichier.
NETBOOT_BASE="https://deb.debian.org/debian/dists/trixie/main/installer-amd64/current/images/netboot/debian-installer/amd64"
if [ ! -s "$FACTORY_DIR/linux" ] || [ ! -s "$FACTORY_DIR/initrd.gz" ]; then
	etape "Téléchargement du noyau et de l'initrd d'installation Debian 13 (netboot)"
	curl -fsSL -o "$FACTORY_DIR/linux" "$NETBOOT_BASE/linux"
	curl -fsSL -o "$FACTORY_DIR/initrd.gz" "$NETBOOT_BASE/initrd.gz"
fi

possede() {
	local r
	for r in "${DEMANDES[@]}"; do
		if [ "$1" = "$r" ]; then return 0; fi
	done
	return 1
}

detruire_role() {
	local role=$1 vmid name ip ip1
	read -r vmid name ip <<< "$(fidfh_params "$role" | awk '{print $1, $2, $4}')"
	# Garde en profondeur : seuls les identifiants de la table de test se
	# détruisent ici, quoi qu'il arrive à la table ou à l'environnement.
	case "$vmid" in
	101 | 102 | 103 | 104 | 105 | 201 | 202 | 203 | 204 | 298) ;;
	*) die "VMID hors de la table de test : $vmid ($role)" ;;
	esac
	etape "$name ($role) : extinction et destruction"
	if qm status "$vmid" >/dev/null 2>&1; then
		qm stop "$vmid" >/dev/null 2>&1 || true
		qm wait "$vmid" --timeout 120 >/dev/null 2>&1 || true
		qm destroy "$vmid" --purge >/dev/null
		echo "  VM $vmid détruite"
	else
		echo "  VM $vmid déjà absente"
	fi
	# Une VM neuve sur la même adresse a une autre clé d'hôte : la fabrique
	# l'accepte de nouveau seulement sans l'ancienne entrée.
	ssh-keygen -R "$ip" -f "$KNOWN_HOSTS" >/dev/null 2>&1 || true
	if [ "$role" = vpn ]; then
		ip1=$(fidfh_net1 vpn | awk '{print $2}')
		ssh-keygen -R "$ip1" -f "$KNOWN_HOSTS" >/dev/null 2>&1 || true
	fi
	# Identifiants et secrets périmés : la fabrique et role.sh les recréent.
	# Le magasin de certificats de Caddy (caddy-<rôle>.tgz) n'est pas touché.
	rm -f "$VMS_DIR/$name.txt" "$SECRETS_DIR/$role.env" "$SECRETS_DIR/ca-root-$role.crt"
	rm -f "$FACTORY_DIR/console-$vmid.log" "$FACTORY_DIR/console-$vmid-boot.log" "$FACTORY_DIR/http-$vmid.log"
	# La clé de mise en route des appareils est déclarée par la pile « vpn » :
	# une VM vpn neuve en déclare une nouvelle, l'ancienne n'a plus cours.
	if [ "$role" = vpn ]; then
		rm -f "$SECRETS_DIR/pour-poste.env"
	fi
	return 0
}

attendre_fabrique() {
	local role=$1 n=0 vmid name journal ligne
	read -r vmid name <<< "$(fidfh_params "$role" | awk '{print $1, $2}')"
	journal="$LOGS_DIR/fabrique-$role-$ENV.log"
	# Vu une fois, puis attendu parti : le détachement peut prendre une seconde.
	until pgrep -f "factory/vm-create.s[h] $vmid " >/dev/null 2>&1; do
		n=$((n + 1))
		[ "$n" -lt 12 ] || break
		sleep 5
	done
	if ! pgrep -f "factory/vm-create.s[h] $vmid " >/dev/null 2>&1; then
		# Finie avant d'avoir été vue (échec immédiat) ou jamais lancée :
		# le journal dit « Terminé » si la VM est prête.
		if /usr/bin/grep -q "Terminé : $name " "$journal" 2>/dev/null; then
			echo "  $name ($role) : fabrique déjà faite"
			return 0
		fi
		ligne=$(tail -n 1 "$journal" 2>/dev/null || echo "journal absent")
		echo "  $name ($role) : fabrique en échec — $ligne"
		return 1
	fi
	n=0
	while pgrep -f "factory/vm-create.s[h] $vmid " >/dev/null 2>&1; do
		n=$((n + 1))
		if [ "$n" -ge 540 ]; then
			echo "  $name ($role) : fabrique toujours en cours après 1 h 30"
			return 1
		fi
		sleep 10
	done
	if /usr/bin/grep -q "Terminé : $name " "$journal" 2>/dev/null; then
		echo "  $name ($role) : fabrique OK"
		return 0
	fi
	ligne=$(tail -n 3 "$journal" 2>/dev/null | tr '\n' ';')
	echo "  $name ($role) : fabrique en échec — $ligne"
	return 1
}

attendre_role() {
	local role=$1 n=0 derniere
	local journal="$LOGS_DIR/$role-$ENV.log"
	# Vu une fois, puis attendu parti : le détachement peut prendre une seconde.
	until pgrep -f "scripts/role.s[h] $role $ENV" >/dev/null 2>&1; do
		n=$((n + 1))
		[ "$n" -lt 12 ] || break
		sleep 5
	done
	if ! pgrep -f "scripts/role.s[h] $role $ENV" >/dev/null 2>&1; then
		# Jamais vu : échec immédiat, le journal dit déjà où.
		derniere=$(tail -n 1 "$journal" 2>/dev/null || echo "journal absent")
		echo "  $role : $derniere"
		[ "$derniere" = "ROLE $role $ENV : OK" ]
		return
	fi
	n=0
	while pgrep -f "scripts/role.s[h] $role $ENV" >/dev/null 2>&1; do
		n=$((n + 1))
		if [ "$n" -ge 720 ]; then
			echo "  $role : toujours en cours après 2 h"
			return 1
		fi
		sleep 10
	done
	derniere=$(tail -n 1 "$journal" 2>/dev/null || echo "journal absent")
	echo "  $role : $derniere"
	[ "$derniere" = "ROLE $role $ENV : OK" ]
}

vague() {
	local lancers=() role
	for role in "$@"; do
		if possede "$role"; then lancers+=("$role"); fi
	done
	[ "${#lancers[@]}" -gt 0 ] || return 0
	etape "Vague : ${lancers[*]} — lancement en arrière-plan"
	for role in "${lancers[@]}"; do
		bash "$REPO_DIR/scripts/role.sh" "$role" "$ENV" --arriere-plan
	done
	for role in "${lancers[@]}"; do
		if ! attendre_role "$role"; then
			ECHECS="$ECHECS $role"
		fi
	done
	return 0
}

# --- Destruction ------------------------------------------------------------------
etape "Destruction des machines demandées : ${DEMANDES[*]}"
for role in "${DEMANDES[@]}"; do
	detruire_role "$role"
done

# --- A. Fabrique de toutes les VM, en même temps -----------------------------------
# Dix installations en même temps partagent les disques : les garde-fous de
# temps de la fabrique sont doublés (FIDFH_INSTALL_TIMEOUT, FIDFH_BOOT_TIMEOUT).
ECHECS=""
etape "A. Création des VM en parallèle (départs espacés de 20 s)"
for role in "${DEMANDES[@]}"; do
	read -r vmid name bridge ip cores mem disk <<< "$(fidfh_params "$role")"
	journal="$LOGS_DIR/fabrique-$role-$ENV.log"
	if qm status "$vmid" >/dev/null 2>&1; then
		# N'arrive pas dans ce déroulé (tout vient d'être détruit) : la fabrique
		# refuserait de créer par-dessus. Le journal marque la VM comme prête.
		echo "== Terminé : $name ($vmid) sur $ip (déjà présente, pas recréée)" > "$journal"
		echo "  $name ($vmid) : déjà présente"
		continue
	fi
	FIDFH_NET1="$(fidfh_net1 "$role")" FIDFH_INSTALL_TIMEOUT=4800 FIDFH_BOOT_TIMEOUT=900 \
		setsid nohup bash "$REPO_DIR/scripts/factory/vm-create.sh" \
		"$vmid" "$name" "$bridge" "$ip" "$cores" "$mem" "$disk" >"$journal" 2>&1 </dev/null &
	echo "  $name ($vmid) : fabrique lancée (journal : $journal)"
	sleep 20
done
for role in "${DEMANDES[@]}"; do
	if ! attendre_fabrique "$role"; then
		ECHECS="$ECHECS $role(fabrique)"
	fi
done

# --- B. Rôles en trois vagues -------------------------------------------------------
etape "B. Relance des rôles en trois vagues"
vague keycloak vpn sfu
# Le contrôle du proxy va par Cloudflare jusqu'à Keycloak (check.sh de la pile
# proxy : « <nom de id> par Cloudflare ») : lancé dans la vague de keycloak,
# il trouvait le service arrêté et échouait (code 502).
vague proxy
vague frappe drupal frappe-int drupal-int monitoring poste

# --- Bilan -------------------------------------------------------------------------
echo
etape "Bilan"
if [ -z "$ECHECS" ]; then
	echo "RECREE TOUT OK : ${DEMANDES[*]}"
else
	echo "RECREE RÔLES EN ÉCHEC :$ECHECS"
	echo "journaux : $LOGS_DIR/fabrique-<rôle>-$ENV.log et $LOGS_DIR/<rôle>-$ENV.log"
	echo "(dernière ligne d'un rôle : « ROLE … : OK », ou « ARRÊT »)"
	exit 1
fi
