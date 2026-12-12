#!/usr/bin/env bash
#
# FIDFH — une commande par machine, à lancer en root sur l'hôte Proxmox.
#
#   scripts/role.sh <rôle> [test|prod] [--arriere-plan]
#
# Rôles : proxy keycloak frappe drupal sfu vpn frappe-int drupal-int monitoring
# et, en test seulement, « poste » : un appareil inscrit au VPN, d'où la
# batterie éprouve le réseau interne (stacks/poste).
#
# Fait, dans l'ordre : crée la VM si elle manque (fabrique : Debian 13 chiffré,
# Clevis vers le Tang de l'hôte, cloud-init), attend SSH, durcit la VM
# (scripts/vm-hardening.sh), installe Docker et les briques communes
# (stacks/common), copie la pile (stacks/<pile>), apporte les secrets
# partagés, exécute install.sh puis check.sh dans la VM. Relancée, met à
# jour sans recréer la VM. La mémoire et les processeurs de la table des
# machines (stacks/common/lib.sh, fidfh_params) s'appliquent au démarrage : si
# l'un des deux change, la commande redémarre la VM en fin de passage et rejoue
# ses contrôles — elle ne rend la main qu'avec une machine conforme.
#
# Ordre conseillé : keycloak et vpn d'abord (ils génèrent les secrets des
# clients SSO des autres piles), puis les applications.
#
# --arriere-plan : détache le travail (il survit à une coupure de SSH) ; le
# journal est dans /root/fidfh/logs/<rôle>-<environnement>.log.
#
# Aucun secret n'est affiché : ceux que génère une pile restent dans la VM
# (son .env, 0600, disque chiffré), et les secrets partagés transitent de
# l'hôte à la VM par SSH, sans passer par une sortie.
#
# Le magasin de certificats de Caddy des piles « proxy » et « vpn » survit à
# la machine : relevé sur l'hôte à la fin d'un passage, remis à un magasin
# vide avant l'installation (secrets/<environnement>/caddy-<rôle>.tgz). Let's
# Encrypt ne donne que cinq certificats d'un même jeu de noms par 168 h : une
# machine recréée en demanderait un nouveau, et au sixième elle attendrait
# une semaine.

# -E : le piège ERR entre dans les fonctions (vm_ssh) et les sous-shells. Sans
# lui, un appel qui échoue dans une fonction arrête le script sans le dire.
set -Eeuo pipefail

[ "$(id -u)" = 0 ] || { echo "erreur : à lancer en root sur l'hôte Proxmox" >&2; exit 1; }
die() { echo "erreur : $*" >&2; exit 1; }
etape() { echo "== $(date '+%H:%M:%S') $*"; }
# Une commande qui échoue arrête le script (set -e) : la fin du journal dit
# toujours où, et que la machine n'est pas à jour.
trap 'etape "ARRÊT : commande en échec (ligne $LINENO, code $?) — $ROLE/$ENV n est pas à jour"; etape "Cause : les lignes ci-dessus, ou « docker compose logs » dans /opt/fidfh/$STACK, dans la VM"' ERR

ROLE=${1:-}
ENV=${2:-test}
ARRIERE=${3:-}
[ -n "$ROLE" ] || die "usage : $0 <rôle> [test|prod] [--arriere-plan]"
[ "$ENV" = test ] || [ "$ENV" = prod ] || die "le second argument vaut « test » ou « prod »"
[ -z "$ARRIERE" ] || [ "$ARRIERE" = "--arriere-plan" ] || die "troisième argument inconnu : $ARRIERE"

REPO_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
FACTORY_DIR=/root/fidfh/factory
AUTOMATION_KEY="$FACTORY_DIR/id_automation"
KNOWN_HOSTS="$FACTORY_DIR/known_hosts"
LOGS_DIR=/root/fidfh/logs
SECRETS_DIR=/root/fidfh/secrets/$ENV

if [ "$ARRIERE" = "--arriere-plan" ]; then
	mkdir -p "$LOGS_DIR"
	journal="$LOGS_DIR/$ROLE-$ENV.log"
	setsid nohup bash "$0" "$ROLE" "$ENV" >"$journal" 2>&1 </dev/null &
	echo "lancé en arrière-plan ($ROLE, $ENV) ; journal : $journal"
	exit 0
fi

export FIDFH_ENV="$ENV"
# shellcheck disable=SC1091
. "$REPO_DIR/stacks/common/lib.sh"

read -r VMID NAME BRIDGE IP CORES MEM DISK <<< "$(fidfh_params "$ROLE")"
# Les piles de la VM, dans l'ordre (une pour la plupart des rôles ; deux pour
# la VM Frappe de la DMZ — la branche stable, puis la visio — et trois pour la
# VM Frappe interne, qui porte de plus le SFU de la visio interne —
# stacks/common/lib.sh, fidfh_piles).
PILE_PRINCIPALE=$(fidfh_stack "$ROLE")
read -r -a PILES <<< "$(fidfh_piles "$ROLE")"
for pile in "${PILES[@]}"; do
	[ -f "$REPO_DIR/stacks/$pile/install.sh" ] || die "pile « $pile » incomplète : stacks/$pile/install.sh manque"
done
export FIDFH_ROLE="$ROLE" FIDFH_IP="$IP"

# Exécute dans la VM, en root, les variables FIDFH_* transmises ; l'entrée
# standard passe (scripts envoyés par « bash -s », archives par tar).
# Un seul argument commande : seul ce qui suit « sudo » tourne en root. Plusieurs
# commandes, des redirections, « && », « ; », « || », un « cd », vont dans
# « sh -c '…' » : posés à côté, ils seraient lus par le shell de « bastien »,
# hors sudo (un « cd » n'est pas une commande que « sudo » peut lancer ; un
# « && chmod » s'exécuterait sans droit ; une étoile serait développée dans son
# dossier personnel, pas dans celui de la pile).
vm_ssh() {
	ssh -i "$AUTOMATION_KEY" -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=10 \
		-o StrictHostKeyChecking=accept-new -o UserKnownHostsFile="$KNOWN_HOSTS" \
		"bastien@$IP" "sudo -n env FIDFH_ENV=$ENV FIDFH_ROLE=$ROLE FIDFH_IP=$IP FIDFH_PREFIX=$FIDFH_PREFIX $*"
}

# controler_pile PILE : les contrôles d'une pile, dans la VM, leur sortie montrée
# telle quelle. Échouent-ils, la commande s'arrête (piège ERR). Ne disent-ils
# rien — aucune ligne « OK » : un check.sh VIDE passe toujours —, elle s'arrête
# aussi, et le dit (vu le 2026-12-12). L'entrée standard du contrôle est vide :
# une commande du contrôle qui la lirait avalerait la fin du script.
# L'adresse d'administration (voir l'étape 2) y va comme aux install.sh : les
# contrôles vérifient que les piles à console l'ont bien reçue.
controler_pile() {
	local sortie
	sortie=$(vm_ssh "sh -c 'cd /opt/fidfh/$1 && FIDFH_ADMIN_IP=${admin_ip:-} bash check.sh </dev/null'") || { printf '%s\n' "$sortie"; return 1; }
	printf '%s\n' "$sortie"
	grep -q '  OK  ' <<<"$sortie" || die "les contrôles de la pile $1 n'ont rien contrôlé : ni « OK » ni « ECHEC » (check.sh vide ou interrompu)"
}

# --- 1. La VM -------------------------------------------------------------------
etape "$NAME ($ROLE, $ENV) : VM $VMID sur $IP — applications : $(fidfh_apps "$ROLE")"
if ! qm status "$VMID" >/dev/null 2>&1; then
	etape "VM absente : création par la fabrique (Debian 13 chiffré, ≈ 10 min)"
	FIDFH_NET1="$(fidfh_net1 "$ROLE")" bash "$REPO_DIR/scripts/factory/vm-create.sh" \
		"$VMID" "$NAME" "$BRIDGE" "$IP" "$CORES" "$MEM" "$DISK"
else
	# Processeur de l'hôte, comme à la création (vm-create.sh) : les VM d'avant
	# ce réglage ont le défaut « kvm64 », sans AES-NI ni x86-64-v2. Pris en
	# compte au démarrage : « redemarrage », en fin de commande.
	etat=$(qm status "$VMID" | awk '{print $2}')
	if [ "$(qm config "$VMID" | awk '$1 == "cpu:" { print $2 }')" != host ]; then
		etape "Processeur de la VM : passé à celui de l'hôte (appliqué au démarrage)"
		qm set "$VMID" --cpu host >/dev/null
		[ "$etat" != running ] || redemarrage=1
	fi
	# La mémoire et les processeurs suivent la table. Ce qui se compare, c'est
	# ce que la VM a EN MARCHE (« qm status --verbose »), non sa configuration :
	# celle-ci porte aussitôt le changement, qui ne s'applique qu'au démarrage.
	# Comparée à sa configuration, une VM semblait conforme (vu au rodage : deux
	# bancs Frappe restés trois jours à 4096 Mio, l'échange plein, la table et la
	# configuration en prévoyant 6144). Arrêtée, elle est comparée à sa
	# configuration : son démarrage, plus bas, applique celui-ci.
	if [ "$etat" = running ]; then
		# maxmem : en octets.
		memoire=$(( $(qm status "$VMID" --verbose | awk '$1 == "maxmem:" { print $2 }') / 1048576 ))
		coeurs=$(qm status "$VMID" --verbose | awk '$1 == "cpus:" { print $2 }')
	else
		memoire=$(qm config "$VMID" | awk '$1 == "memory:" { print $2 }')
		coeurs=$(qm config "$VMID" | awk '$1 == "cores:" { print $2 }')
	fi
	if [ "$memoire" != "$MEM" ]; then
		etape "Mémoire de la VM : ${memoire} → ${MEM} Mio (la table des machines ; appliquée par le redémarrage en fin de commande)"
		qm set "$VMID" --memory "$MEM" >/dev/null
		[ "$etat" != running ] || redemarrage=1
	fi
	if [ "$coeurs" != "$CORES" ]; then
		etape "Processeurs de la VM : ${coeurs} → ${CORES} (la table des machines ; appliqués par le redémarrage en fin de commande)"
		qm set "$VMID" --cores "$CORES" >/dev/null
		[ "$etat" != running ] || redemarrage=1
	fi
	# Taille actuelle du disque virtuel (Gio), lue de sa ligne « scsi0: ».
	actuel=$(qm config "$VMID" | awk '$1 == "scsi0:" { print $2 }' | sed -n 's/.*size=\([0-9]\{1,9\}\)G.*/\1/p')
	if [ "$etat" != running ]; then
		etape "VM arrêtée : démarrage (déverrouillage par Clevis → Tang)"
		qm start "$VMID"
	fi
	n=0
	until vm_ssh true >/dev/null 2>&1; do
		n=$((n + 1))
		[ "$n" -lt 42 ] || die "SSH ne répond pas sur $IP après 7 min : déverrouillage ou cloud-init en cause. Console : qm terminal $VMID"
		sleep 10
	done
fi
echo "  VM joignable : SSH par clé, sudo sans mot de passe"
# Le disque suit la table des machines (stacks/common/lib.sh). Une VM plus
# petite grandit sur place, sans interruption : son disque virtuel, puis — dans
# la VM — la partition chiffrée, le volume physique et le système de fichiers
# (scripts/vm-growdisk.sh). Une taille plus petite dans la table ne change rien :
# un disque ne rapetisse pas.
if [ -n "${actuel:-}" ]; then
	if [ "$DISK" -gt "$actuel" ]; then
		etape "Disque : ${actuel} Gio → ${DISK} Gio (agrandissement sur place, VM en marche)"
		qm resize "$VMID" scsi0 "+$((DISK - actuel))G" >/dev/null
	fi
	# Dans la VM, à chaque passage : le script est idempotent et, sans place à
	# gagner, ne change rien. Il termine aussi un agrandissement que Proxmox a
	# déjà fait et que la VM n'a pas reçu (vu au rodage : disque virtuel agrandi,
	# volume logique resté petit, plus de place dès le retrait des images).
	sortie=$(vm_ssh "bash -s" <"$REPO_DIR/scripts/vm-growdisk.sh") ||
		die "agrandissement du disque refusé dans la VM (voir « ERREUR » ci-dessus)"
	if /usr/bin/grep -q '  OK  ' <<<"$sortie"; then
		etape "Disque : agrandi dans la VM"
		echo "$sortie"
	fi
fi
# Démarrage automatique : après un redémarrage ou un retour de courant de
# l'hôte, chaque VM revient seule — son disque est déverrouillé par Clevis
# auprès du Tang de l'hôte, qui est levé avant les machines (pve.sh). L'ordre
# suit les dépendances : qui sert (proxy), qui identifie (keycloak, puis vpn),
# les applications, la supervision en dernier ; dix secondes avant la suivante
# (documentation Proxmox, « Startup and Shutdown Order » : à ordre égal, les VM
# partent par numéro croissant).
case "$ROLE" in
proxy) ordre=10 ;;
keycloak) ordre=20 ;;
vpn) ordre=30 ;;
frappe | drupal | sfu) ordre=40 ;;
frappe-int | drupal-int) ordre=50 ;;
monitoring) ordre=60 ;;
poste) ordre=70 ;;
esac
if [ "$(qm config "$VMID" | awk '$1 == "onboot:" { print $2 }')" != 1 ]; then
	etape "Démarrage automatique activé (ordre $ordre) : la VM revient après un redémarrage de l'hôte"
fi
qm set "$VMID" --onboot 1 --startup "order=$ordre,up=10" >/dev/null
# Au premier démarrage, cloud-init puis les mises à jour automatiques peuvent
# encore tenir les verrous d'apt : on les attend plutôt que d'échouer dessus.
vm_ssh "sh -c 'timeout 420 cloud-init status --wait >/dev/null 2>&1 || true; timeout 600 apt-get -qq -o DPkg::Lock::Timeout=540 update >/dev/null 2>&1 || true'"

# --- 2. Durcissement ------------------------------------------------------------
# Pare-feu de la VM : SSH depuis l'hôte et la supervision ; node_exporter (9100)
# depuis la supervision ; ports publiés par Docker réservés à leurs sources,
# cadvisor (8081) compris ; « * » pour les rôles aux ports publics par conception.
etape "Durcissement de la VM"
DOCKER_SOURCES=$(fidfh_docker_sources "$ROLE")
if [ "$DOCKER_SOURCES" != "*" ]; then
	DOCKER_SOURCES="${DOCKER_SOURCES:+$DOCKER_SOURCES }8081@$(fidfh_ip monitoring)/32"
fi
# L'adresse d'administration — celle que le pare-feu de l'hôte admet vers SSH
# et sa console (scripts/pve.sh : règle « dport 8006 », hors adresses du VPN)
# — n'est jamais soupçonnée par CrowdSec : un faux positif, ou une console
# ouverte hors VPN, ne doit pas couper l'administrateur de ses propres sites
# pendant quatre heures.
admin_ip=$(grep -E '^(\|[a-f0-9]+ +)?IN ACCEPT -source [0-9.]+/32 -p tcp -dport 8006$' /etc/pve/firewall/cluster.fw 2>/dev/null |
	awk '{print $4}' | grep -v '^10\.' | head -n 1 || true)
admin_ip=${admin_ip%/32}
blancs_crowdsec="$(fidfh_ip vpn) $(fidfh_ip vpn-dmz) $(fidfh_ip monitoring)${admin_ip:+ $admin_ip}"
# La VM du VPN est le pair de routage NetBird de la zone interne : son pare-feu
# admet le tunnel. Une machine que les pairs du VPN servent sans traduction
# d'adresses reçoit la route de retour vers eux (fidfh_route_vpn).
route_vpn=$(fidfh_route_vpn "$ROLE")
vm_ssh "env FIDFH_SSH_FROM='$(fidfh_ssh_from "$ROLE")' FIDFH_INPUT_TCP='$(fidfh_input_tcp "$ROLE")' \
	FIDFH_INPUT_UDP='$(fidfh_input_udp "$ROLE")' FIDFH_DOCKER_SOURCES='$DOCKER_SOURCES' \
	FIDFH_CROWDSEC_BLANCS='$blancs_crowdsec' FIDFH_NAT='$(fidfh_nat "$ROLE")' FIDFH_IP_PUBLIQUE='$(fidfh_ip_publique)' \
	FIDFH_VPN_ROUTEUR='$([ "$ROLE" = vpn ] && echo 1 || true)' FIDFH_ROUTE_VPN='$route_vpn' bash -s" \
	<"$REPO_DIR/scripts/vm-hardening.sh"
echo "  pare-feu, sshd par clé, fail2ban, CrowdSec, node_exporter : appliqués"

# --- 3. Briques communes : Docker, cadvisor --------------------------------------
etape "Docker et briques communes"
vm_ssh "sh -c 'mkdir -p /opt/fidfh && chmod 700 /opt/fidfh'"
# La pile arrive par un tar sur l'entrée standard de SSH. Trois précautions,
# d'un arrêt franc six secondes après une copie — la batterie le fait (S4 : Tang
# coupé, la VM sfu éteinte durement) et le 2026-12-12 il a laissé quatre
# fichiers VIDES dans la VM : compose.yaml, install.sh, check.sh. Vides,
# install.sh ne faisait rien et check.sh ne trouvait rien à redire : « ROLE sfu
# test : OK ». Seuls étaient intacts les fichiers posés par renommage (.env).
#   - « sync -f » pousse sur le disque ce qui vient d'être écrit avant d'aller
#     plus loin : plus rien à perdre à un arrêt franc ;
#   - chaque fichier copié doit porter le somme de contrôle de sa source :
#     vide, tronqué ou manquant, la commande s'arrête en le disant ;
#   - un contrôle qui ne dit rien n'est pas un contrôle (controler_pile).
tar -C "$REPO_DIR/stacks" -cf - common "${PILES[@]}" | vm_ssh "sh -c 'tar -xf - -C /opt/fidfh && sync -f /opt/fidfh'"
( cd "$REPO_DIR/stacks" && find common "${PILES[@]}" -type f -print0 | LC_ALL=C sort -z | xargs -0 -r sha256sum ) |
	vm_ssh "sh -c 'cd /opt/fidfh && sha256sum --quiet -c -'" ||
	die "les fichiers de la pile copiés dans la VM diffèrent du dépôt (vide, tronqué ou manquant — voir ci-dessus) ; relancer la commande"
echo "  pile copiée dans la VM, sur le disque, et conforme au dépôt (sommes de contrôle)"
vm_ssh "sh -c 'cd /opt/fidfh/common && bash install-commun.sh'"

# --- 4. Secrets partagés et faisceau de confiance ---------------------------------
# Les secrets que d'autres piles ont déclarés (clients SSO) sont apportés de
# l'hôte dans /opt/fidfh/.secrets.env (0600) par l'entrée standard de SSH.
# Le jeton Cloudflare (cloudflare.env) ne sert qu'à émettre les certificats
# (défis DNS-01) : il n'est apporté qu'aux deux piles qui le font, et à aucune
# autre machine.
secrets_a_apporter=()
for fichier in "$SECRETS_DIR"/*.env; do
	[ -f "$fichier" ] || continue
	case "$fichier" in
	*/cloudflare.env)
		case "$ROLE" in proxy | vpn) ;; *) continue ;; esac
		;;
	*/pour-*.env)
		# Un secret destiné à une seule machine (« pour-<rôle>.env ») ne lui va
		# qu'à elle : la clé de mise en route du VPN va à la VM « poste », et à
		# aucune machine de la DMZ ni de l'interne.
		[ "$fichier" = "$SECRETS_DIR/pour-$ROLE.env" ] || continue
		;;
	esac
	secrets_a_apporter+=("$fichier")
done
if [ "${#secrets_a_apporter[@]}" -gt 0 ]; then
	etape "Secrets partagés apportés à la VM (${#secrets_a_apporter[@]} fichier(s), non affichés)"
	vm_ssh "sh -c 'umask 077; cat > /opt/fidfh/.secrets.env'" < <(cat "${secrets_a_apporter[@]}")
else
	vm_ssh "rm -f /opt/fidfh/.secrets.env"
fi

# Sans jeton Cloudflare, les piles « proxy » et « vpn » servent un TLS émis par
# une autorité locale de Caddy. Chacune écrit sa racine dans
# /opt/fidfh/common/ca-root.crt de sa VM ; role.sh la relève, puis compose un
# faisceau — autorités publiques du système de l'hôte, puis ces racines —
# apporté à chaque VM au même chemin. Les conteneurs qui appellent un nom de
# la zone montrent ce fichier. Avec de vrais certificats, il n'y a rien à
# relever et le faisceau vaut les autorités publiques seules.
# Deux commandes de machine peuvent passer en même temps : l'une lit un de ces
# fichiers pendant que l'autre l'écrit. Chacun est donc terminé avant d'être
# rangé sous son nom (écrit sur place, il serait lu à moitié : un faisceau ou
# un secret tronqué dans une VM, sans autre signe qu'un TLS ou un SSO refusé).
relever_racine() {
	case "$ROLE" in
	proxy | vpn) ;;
	*) return 0 ;;
	esac
	mkdir -p "$SECRETS_DIR"; chmod 700 "$SECRETS_DIR"
	# Seule une pile à autorité locale a une racine à relever : son fragment
	# conf/tls.caddy vaut alors « tls internal » (install.sh). Avec de vrais
	# certificats, la racine relevée à un passage précédent n'a plus cours — et
	# le fichier de la VM est alors le faisceau apporté ici, pas une racine.
	if ! vm_ssh "grep -qx 'tls internal' /opt/fidfh/$PILE_PRINCIPALE/conf/tls.caddy"; then
		rm -f "$SECRETS_DIR/ca-root-$ROLE.crt"
		return 0
	fi
	mkdir -p "$SECRETS_DIR"; chmod 700 "$SECRETS_DIR"
	vm_ssh "cat /opt/fidfh/common/ca-root.crt" > "$SECRETS_DIR/ca-root-$ROLE.crt.nouveau"
	mv -f "$SECRETS_DIR/ca-root-$ROLE.crt.nouveau" "$SECRETS_DIR/ca-root-$ROLE.crt"
}

composer_faisceau() {
	local fichiers=()
	local f
	[ -f /etc/ssl/certs/ca-certificates.crt ] && fichiers+=(/etc/ssl/certs/ca-certificates.crt)
	for f in "$SECRETS_DIR"/ca-root-*.crt; do
		[ -f "$f" ] && fichiers+=("$f")
	done
	[ "${#fichiers[@]}" -gt 0 ] || return 0
	# Deux rôles à autorité locale (proxy, vpn) peuvent composer en même
	# temps : chaque écriture va à son fichier provisoire — le dernier
	# renommé l'emporte, avec toutes les racines alors présentes.
	cat "${fichiers[@]}" > "$SECRETS_DIR/ca-bundle.crt.nouveau.$$"
	mv -f "$SECRETS_DIR/ca-bundle.crt.nouveau.$$" "$SECRETS_DIR/ca-bundle.crt"
}

# Le faisceau est apporté à chaque VM dès qu'il a été composé (après le premier
# passage d'une pile à autorité locale). Avant cela, le fichier vaut les
# autorités publiques du système de la VM : il existe toujours, car des
# conteneurs le montent. Il est écrasé sur place : un conteneur qui le monte
# voit le contenu nouveau (un fichier recréé lui laisserait l'ancien).
apporter_faisceau() {
	if [ -f "$SECRETS_DIR/ca-bundle.crt" ]; then
		vm_ssh "sh -c 'mkdir -p /opt/fidfh/common; [ ! -d /opt/fidfh/common/ca-root.crt ] || rm -rf /opt/fidfh/common/ca-root.crt; umask 022; cat > /opt/fidfh/common/ca-root.crt'" \
			< "$SECRETS_DIR/ca-bundle.crt"
	else
		vm_ssh "sh -c 'mkdir -p /opt/fidfh/common; [ -f /opt/fidfh/common/ca-root.crt ] || { rm -rf /opt/fidfh/common/ca-root.crt; cp /etc/ssl/certs/ca-certificates.crt /opt/fidfh/common/ca-root.crt; }'"
	fi
}
apporter_faisceau

# Le magasin de certificats de Caddy des piles « proxy » et « vpn » (volume
# fidfh-<pile>_caddy_data, monté en /data) survit à la machine : relevé sur
# l'hôte à la fin d'un passage (relever_magasin), remis à un magasin vide
# avant l'installation. Let's Encrypt ne donne que cinq certificats d'un même
# jeu de noms par 168 h : une machine recréée — un Caddy au magasin vide — en
# demande un nouveau, et au sixième elle attend une semaine (vu le 2026-12-11
# sur une VM vpn de test neuve : « too many certificates (5) already issued
# for this exact set of identifiers in the last 168h0m0s » ; plus aucun nom
# interne ne répondait). Avec son magasin, Caddy sert le certificat relevé et
# ne le renouvelle qu'à l'échéance. L'archive tient des clés privées : elle
# vit avec les secrets de l'environnement, en 0600, et ne s'affiche pas.
MAGASIN="/var/lib/docker/volumes/fidfh-${PILE_PRINCIPALE}_caddy_data/_data/caddy"
# Trois niveaux sous « certificates » : l'émetteur, le nom, le fichier
# (« certificates/acme-v02…-directory/wildcard_.fidfh.org/wildcard_.fidfh.org.crt »).
magasin_plein() { vm_ssh "sh -c 'ls $MAGASIN/certificates/*/*/*.crt >/dev/null 2>&1'"; }
remettre_magasin() {
	case "$ROLE" in proxy | vpn) ;; *) return 0 ;; esac
	[ -f "$SECRETS_DIR/caddy-$ROLE.tgz" ] || return 0
	if magasin_plein; then return 0; fi
	etape "Magasin de certificats de Caddy : remis à la VM (relevé d'un passage précédent ; non affiché)"
	# Le volume naît du premier « docker compose up » : son dossier est posé
	# d'avance, avec son contenu, et Docker le prend tel quel. Un magasin mal
	# remis n'arrête pas la commande : Caddy en demanderait un certificat, et
	# les contrôles de la pile diraient s'il ne l'a pas obtenu.
	vm_ssh "sh -c 'mkdir -p $MAGASIN && tar -C $MAGASIN -xzf -'" < "$SECRETS_DIR/caddy-$ROLE.tgz" ||
		etape "Magasin de certificats de Caddy : NON remis (voir ci-dessus) — Caddy demandera un certificat"
}
remettre_magasin

# --- 5. Piles ---------------------------------------------------------------------
# L'adresse d'administration de l'hôte (lue plus haut du pare-feu de l'hôte,
# pour CrowdSec) va aussi aux install.sh : les piles qui ont une console —
# Keycloak Public sur le proxy, Keycloak Interne et NetBird sur le VPN — ne la
# servent qu'à elle et aux pairs du VPN. Elle est vide avant le premier
# pve.sh : les consoles y sont alors réservées aux seuls pairs du VPN.
for pile in "${PILES[@]}"; do
	etape "Installation de la pile $pile (install.sh, dans la VM)"
	vm_ssh "sh -c 'cd /opt/fidfh/$pile && FIDFH_ADMIN_IP=${admin_ip:-} bash install.sh'"
done

# Racine de l'autorité locale de cette pile, s'il y en a une : relevée avant
# les contrôles, le faisceau recomposé, puis rapporté à la VM. Les contrôles
# (et les conteneurs) montrent ainsi le faisceau entier — autorités publiques
# et toutes les racines locales — et non la seule racine de cette pile.
relever_racine
composer_faisceau
apporter_faisceau

for pile in "${PILES[@]}"; do
	etape "Contrôles de la pile $pile (check.sh, dans la VM)"
	controler_pile "$pile"
done

# Les secrets que cette pile déclare pour les autres (clients SSO) : rapportés
# sur l'hôte, en 0600, sans sortie. Les piles qui en ont besoin les reçoivent
# au prochain passage (étape 4).
if vm_ssh "test -f /opt/fidfh/.secrets-export.env"; then
	mkdir -p "$(dirname "$SECRETS_DIR")" "$SECRETS_DIR"
	chmod 700 "$(dirname "$SECRETS_DIR")" "$SECRETS_DIR"
	vm_ssh "cat /opt/fidfh/.secrets-export.env" > "$SECRETS_DIR/$ROLE.env.nouveau"
	chmod 600 "$SECRETS_DIR/$ROLE.env.nouveau"
	mv -f "$SECRETS_DIR/$ROLE.env.nouveau" "$SECRETS_DIR/$ROLE.env"
	echo "  secrets partagés déclarés par $ROLE : rapportés sur l'hôte ($SECRETS_DIR/$ROLE.env)"
fi
# Un secret destiné à une seule machine suit le même chemin, à part : la pile
# l'écrit dans /opt/fidfh/.secrets-export-pour-<rôle>.env, l'hôte le range sous
# « pour-<rôle>.env », et l'étape 4 ne l'apporte qu'à cette machine. Seul le
# rôle qui le déclare le gère : la clé de mise en route du VPN, née dans la
# pile « vpn », va ainsi à la seule VM « poste » — et le fichier est retiré de
# l'hôte quand la pile ne le déclare plus.
if [ "$ROLE" = vpn ]; then
	pour="$SECRETS_DIR/pour-poste.env"
	if vm_ssh "test -f /opt/fidfh/.secrets-export-pour-poste.env"; then
		mkdir -p "$(dirname "$SECRETS_DIR")" "$SECRETS_DIR"
		chmod 700 "$(dirname "$SECRETS_DIR")" "$SECRETS_DIR"
		vm_ssh "cat /opt/fidfh/.secrets-export-pour-poste.env" > "$pour.nouveau"
		chmod 600 "$pour.nouveau"
		mv -f "$pour.nouveau" "$pour"
		echo "  clé de mise en route des appareils de test : rapportée sur l'hôte ($pour), pour la seule VM « poste »"
	else
		rm -f "$pour"
	fi
fi
# Le magasin de certificats de Caddy (piles « proxy » et « vpn »), pour que le
# certificat survive à la machine (voir remettre_magasin). Sans certificat en
# magasin — autorité locale encore vide, émission en cours —, le relevé
# précédent reste.
relever_magasin() {
	case "$ROLE" in proxy | vpn) ;; *) return 0 ;; esac
	magasin_plein || return 0
	mkdir -p "$SECRETS_DIR"; chmod 700 "$SECRETS_DIR"
	if ! vm_ssh "sh -c 'tar -C $MAGASIN -czf - .'" > "$SECRETS_DIR/caddy-$ROLE.tgz.nouveau"; then
		rm -f "$SECRETS_DIR/caddy-$ROLE.tgz.nouveau"
		return 0
	fi
	chmod 600 "$SECRETS_DIR/caddy-$ROLE.tgz.nouveau"
	mv -f "$SECRETS_DIR/caddy-$ROLE.tgz.nouveau" "$SECRETS_DIR/caddy-$ROLE.tgz"
	echo "  magasin de certificats de Caddy : relevé sur l'hôte ($SECRETS_DIR/caddy-$ROLE.tgz)"
}
relever_magasin

# La mémoire et les processeurs de la table ne s'appliquent qu'au démarrage :
# la commande ne rend la main qu'avec une machine conforme — redémarrage
# propre, puis les contrôles de nouveau. Les piles reprennent seules (Docker
# relance leurs conteneurs ; le disque est déverrouillé par Clevis → Tang).
if [ "${redemarrage:-0}" = 1 ]; then
	# L'identifiant du démarrage courant change au redémarrage : c'est lui qui
	# dit « redémarrée ». Une VM qui s'arrête puis revient en moins de deux
	# sondes n'est jamais vue arrêtée (vu : revenue en quarante secondes, et la
	# commande en échec alors que tout avait marché).
	avant=$(vm_ssh "cat /proc/sys/kernel/random/boot_id")
	etape "Redémarrage de la VM : la mémoire ou les processeurs de la table des machines s'appliquent au démarrage"
	qm reboot "$VMID" >/dev/null
	apres=""
	n=0
	while [ "$apres" = "$avant" ] || [ -z "$apres" ]; do
		apres=$(vm_ssh "cat /proc/sys/kernel/random/boot_id" 2>/dev/null || true)
		n=$((n + 1))
		[ "$n" -lt 60 ] || die "la VM n a pas répondu depuis son redémarrage (7 min) : déverrouillage ou cloud-init en cause. Console : qm terminal $VMID"
		sleep 7
	done
	# Ce qui tourne maintenant doit être ce que dit la table.
	memoire=$(( $(qm status "$VMID" --verbose | awk '$1 == "maxmem:" { print $2 }') / 1048576 ))
	coeurs=$(qm status "$VMID" --verbose | awk '$1 == "cpus:" { print $2 }')
	[ "$memoire" = "$MEM" ] && [ "$coeurs" = "$CORES" ] ||
		die "après son redémarrage, la VM tourne avec ${coeurs} processeur(s) et ${memoire} Mio ; la table en prévoit ${CORES} et ${MEM} (qm config $VMID)"
	echo "  VM redémarrée : ${coeurs} processeur(s), ${memoire} Mio, conformes à la table des machines"
	for pile in "${PILES[@]}"; do
		etape "Contrôles de la pile $pile après le redémarrage (check.sh, dans la VM)"
		if ! controler_pile "$pile"; then
			# Les conteneurs reprennent encore : un second essai.
			etape "Contrôles de $pile : nouvel essai dans 30 s, le temps que les conteneurs reprennent"
			sleep 30
			controler_pile "$pile"
		fi
	done
fi

# Les fichiers de relais ne vivent que le temps d'une commande. Apportés en
# étape 4 (.secrets.env) ou écrits par une pile pour les autres
# (.secrets-export*.env), ils portent des secrets qui ont chacun une autre
# demeure — le .env de leur pile, et le dossier de l'environnement sur l'hôte.
# Rapportés et contrôlés, ils sont détruits ici (écrasés, puis retirés) : entre
# deux commandes, les secrets d'une machine tiennent dans le .env de sa pile,
# nulle part ailleurs. Une commande arrêtée en chemin les laisse en place :
# son prochain passage les réécrit.
vm_ssh "sh -c 'cd /opt/fidfh && find . -maxdepth 1 -name \".secrets*.env\" -type f -exec shred -u {} +'" ||
	die "les fichiers de relais de secrets n ont pas pu être retirés de la VM (/opt/fidfh/.secrets*.env)"
echo "  fichiers de relais de secrets retirés de la VM (/opt/fidfh/.secrets*.env)"

etape "Terminé : $NAME ($VMID, $IP) — $(fidfh_apps "$ROLE")"
for app in $(fidfh_apps "$ROLE"); do
	echo "  https://$(fidfh_fqdn "$app")"
done
echo "ROLE $ROLE $ENV : OK"
