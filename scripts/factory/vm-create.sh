#!/usr/bin/env bash
#
# Fabrique FIDFH : crée une VM Debian 13 chiffrée (LVM sur LUKS2), avec
# cloud-init pour l'utilisateur et l'adresse, et Clevis lié au Tang de l'hôte.
#
#   vm-create.sh <vmid> <nom> <bridge> <ip> <cores> <mem-mib> <disk-gio>
#   vm-create.sh 110 test-factory vmbr2 10.30.0.99 2 2048 16
#
# Méthode (validée contre le guide d'installation Debian 13 et les docs Clevis,
# voir docs/decisions.md) :
#   1. le noyau et l'initrd d'installation Debian (netboot, téléchargés une
#      fois sur l'hôte) sont démarrés directement par la VM (ligne args: du
#      fichier de configuration de la VM), le préseed est servi par l'hôte sur
#      son adresse de bridge ;
#   2. le préseed partitionne en méthode « crypto » (/boot en clair, le reste
#      en LVM sur LUKS2, swap chiffré), installe cloud-init, lie Clevis au
#      Tang de l'hôte pendant l'installation, pose l'adresse statique dans
#      l'initramfs (IP= sur la ligne de noyau), puis éteint la VM ;
#   3. bascule sur cloud-init (disque cloudinit de Proxmox) : utilisateur
#      bastien, clés publiques, adresse statique ; démarrage ; la VM est
#      joignable en SSH dès qu'elle est déverrouillée.
#
# Secrets : la phrase de passe LUKS de secours et le mot de passe de bastien
# sont tirés au hasard et écrits dans /root/fidfh/vms/<nom>.txt (0600), jamais
# affichés ni jamais écrits dans Git. Ils restent tels quels, test compris :
# ce sont des phrases fortes, rangées par l'administrateur dans son gestionnaire
# (feuille des identifiants du poste) ; les fichiers restent en 0600 sur l'hôte
# — le chiffrement des VM protège du disque retiré, pas d'un hôte compromis.
# Clés SSH : les clés publiques autorisées pour bastien sur l'hôte sont
# injectées aux VM ; le poste de Bastien se connecte avec sa clé habituelle.

set -euo pipefail

[ "$(id -u)" = 0 ] || { echo "erreur : à lancer en root sur l'hôte Proxmox" >&2; exit 1; }
command -v pveversion >/dev/null || { echo "erreur : ce n'est pas l'hôte Proxmox" >&2; exit 1; }
command -v python3 >/dev/null || { echo "erreur : python3 requis sur l'hôte" >&2; exit 1; }
command -v curl >/dev/null || { echo "erreur : curl requis sur l'hôte" >&2; exit 1; }

if [ $# -ne 7 ]; then
	echo "usage : $0 <vmid> <nom> <bridge> <ip> <cores> <mem-mib> <disk-gio>" >&2
	exit 2
fi

VMID=$1
NAME=$2
BRIDGE=$3
IP=$4
CORES=$5
MEM=$6
DISK=$7

# --- Validation stricte des entrées : chaque valeur est contrainte à un
# --- alphabet sûr avant toute interpolation dans un fichier ou une commande.
need_num() { [[ $2 =~ ^[0-9]{1,9}$ ]] || die "$1 invalide (nombre attendu) : « $2 »"; }
need_ipv4() { [[ $2 =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || die "$1 invalide (IPv4 attendue) : « $2 »"; }
need_name() { [[ $2 =~ ^[a-z0-9]([a-z0-9-]{0,58}[a-z0-9])?$ ]] || die "$1 invalide (nom d'hôte : lettres, chiffres, tirets) : « $2 »"; }
need_bridge() { [[ $2 =~ ^vmbr[0-9]{1,3}$ ]] || die "$1 invalide (vmbr<N> attendu) : « $2 »"; }

die() { echo "erreur : $*" >&2; exit 1; }
etape() { echo "== $*"; }

need_num VMID "$VMID"
need_name NAME "$NAME"
need_bridge BRIDGE "$BRIDGE"
need_ipv4 IP "$IP"
need_num CORES "$CORES"
need_num MEM "$MEM"
need_num DISK "$DISK"
# Les adresses restent dans les zones FIDFH (interne ou DMZ). Chaque octet
# doit être ≤ 255 : le mot est éclaté (sans guillemets) après le remplacement.
[[ $IP =~ ^10\.(10|30)\.0\.[0-9]{1,3}$ ]] || die "IP hors des zones FIDFH (10.10.0.0/24, 10.30.0.0/24) : $IP"
for octet in ${IP//./ }; do
	[ "$octet" -le 255 ] || die "octet IPv4 invalide dans $IP"
done

# Seconde carte (facultative) : FIDFH_NET1="pont adresse" — la VM du VPN, qui
# a un pied dans chaque zone. Les deux cartes ont une adresse statique, écrites
# par l'installateur dans /etc/network/interfaces (preseed.cfg) ; la passerelle
# par défaut reste celle de la première carte, d'où Tang est joint au démarrage.
# cloud-init ne configure pas le réseau (la première carte l'est déjà dans
# l'initramfs, et ifupdown refuse de poser une adresse déjà en place).
NET1_BRIDGE=${FIDFH_NET1-}
NET1_BRIDGE=${NET1_BRIDGE%% *}
NET1_IP=${FIDFH_NET1-}
NET1_IP=${NET1_IP#* }
if [ -n "${FIDFH_NET1:-}" ]; then
	[[ $FIDFH_NET1 == *\ * ]] || die "FIDFH_NET1 : « pont adresse » attendu"
	need_bridge NET1_BRIDGE "$NET1_BRIDGE"
	need_ipv4 NET1_IP "$NET1_IP"
	[[ $NET1_IP =~ ^10\.(10|30)\.0\.[0-9]{1,3}$ ]] || die "FIDFH_NET1 : IP hors des zones FIDFH"
	for octet in ${NET1_IP//./ }; do
		[ "$octet" -le 255 ] || die "octet IPv4 invalide dans $NET1_IP"
	done
	[ "${NET1_IP%.*}" != "${IP%.*}" ] || die "FIDFH_NET1 : même réseau que la première carte"
	# Deux cartes : l'installateur demande laquelle configurer. Répondu sur la
	# ligne de noyau (le préseed arrive après, par le réseau) : la première
	# carte virtio de Proxmox est ens18. L'initramfs a la même question au
	# démarrage (adresse statique pour joindre Tang) : la carte y est nommée.
	NET1_ARGS="netcfg/choose_interface=ens18"
	NET1_IFACE="ens18"
	NET1_CREATE=(--net1 "virtio,bridge=$NET1_BRIDGE")
else
	NET1_IP=""
	NET1_ARGS=""
	NET1_IFACE=""
	NET1_CREATE=()
fi

FIDFH_DIR=/root/fidfh
FACTORY_DIR="$FIDFH_DIR/factory"
SECRETS_DIR="$FIDFH_DIR/vms"
SECRETS="$SECRETS_DIR/$NAME.txt"
KEYS_PUB="$FIDFH_DIR/vm-keys.pub"
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
GATEWAY="${IP%.*}.1"
TANG_URL="http://$GATEWAY:80"
# Un port de service par VM : plusieurs créations peuvent tourner en même
# temps, chacune avec son préseed et son serveur dédié.
SERVE_PORT=$((10000 + VMID % 50000))
AUTOMATION_KEY="$FACTORY_DIR/id_automation"
KNOWN_HOSTS="$FACTORY_DIR/known_hosts"
REPO_RAW=${FIDFH_REPO_URL:-https://raw.githubusercontent.com/BourezBastien/fidfh-infra/main}
NETBOOT_BASE="https://deb.debian.org/debian/dists/trixie/main/installer-amd64/current/images/netboot/debian-installer/amd64"
TIMEOUT_INSTALL=${FIDFH_INSTALL_TIMEOUT:-2400}
TIMEOUT_BOOT=${FIDFH_BOOT_TIMEOUT:-420}

mkdir -p "$FIDFH_DIR" "$FACTORY_DIR" "$SECRETS_DIR"
chmod 700 "$FIDFH_DIR" "$SECRETS_DIR" 2>/dev/null || true

# --- 0. Clés publiques injectées aux VM --------------------------------------
# Les clés autorisées pour bastien sur l'hôte, plus un fichier facultatif
# vm-keys.pub.extra (une clé par ligne) pour les autres postes.
if [ ! -s "$KEYS_PUB" ]; then
	{
		/usr/bin/grep -hE '^(ssh-(ed25519|rsa)|ecdsa-sha2-nistp[0-9]+) ' \
			/home/bastien/.ssh/authorized_keys 2>/dev/null || true
		/usr/bin/grep -hE '^(ssh-(ed25519|rsa)|ecdsa-sha2-nistp[0-9]+) ' \
			"$FIDFH_DIR/vm-keys.pub.extra" 2>/dev/null || true
	} > "$KEYS_PUB" || true
fi
[ -s "$KEYS_PUB" ] || die "aucune clé publique à injecter (cherché dans /home/bastien/.ssh/authorized_keys)"

# Clé d'automatisation de l'hôte : les scripts de rôle l'utilisent, en root
# sur l'hôte, pour administrer la VM (via bastien et sudo). Elle n'existe que
# sur l'hôte, dans un dossier en 0700. Sa partie publique est injectée aussi.
if [ ! -s "$AUTOMATION_KEY" ]; then
	ssh-keygen -q -t ed25519 -N '' -C fidfh-fabrique -f "$AUTOMATION_KEY"
fi
if ! /usr/bin/grep -qFf "$AUTOMATION_KEY.pub" "$KEYS_PUB"; then
	cat "$AUTOMATION_KEY.pub" >> "$KEYS_PUB"
fi
# Une VM recréée sur la même adresse a une nouvelle clé d'hôte : l'ancienne
# entrée est retirée pour que « accept-new » accepte la nouvelle.
ssh-keygen -R "$IP" -f "$KNOWN_HOSTS" >/dev/null 2>&1 || true

# Texte de la console, sans séquences de terminaux (un mot peut être coupé par
# une de ces séquences dans le journal brut).
console_sans_echappement() {
	sed 's/\x1b\[[0-9;?]*[a-zA-Z]//g; s/\x1b(0[^\x1b]*\x1b(B//g' "$CONSOLE_LOG" 2>/dev/null | tr -d '\r'
}

# Dernières lignes lisibles de la console : sans séquences de terminaux, et
# sans les valeurs que l'installateur recopie (il affiche la commande en échec).
console_tail() {
	console_sans_echappement | sed "s/printf '%s' '[^']*'/printf (valeur masquee)/g" |
		/usr/bin/grep -a -v 'echo "' | /usr/bin/grep -a -E "$1" | tail -n "${2:-20}"
}

# --- 1. Noyau et initrd d'installation (téléchargés une fois) ----------------
if [ ! -s "$FACTORY_DIR/linux" ] || [ ! -s "$FACTORY_DIR/initrd.gz" ]; then
	etape "Téléchargement du noyau et de l'initrd d'installation Debian 13 (netboot)"
	curl -fsSL -o "$FACTORY_DIR/linux" "$NETBOOT_BASE/linux"
	curl -fsSL -o "$FACTORY_DIR/initrd.gz" "$NETBOOT_BASE/initrd.gz"
fi
[ -s "$FACTORY_DIR/linux" ] || die "noyau d'installation manquant"
[ -s "$FACTORY_DIR/initrd.gz" ] || die "initrd d'installation manquant"

# --- 2. Modèle de préseed (du dépôt local, sinon du dépôt GitHub) ------------
TEMPLATE="$SCRIPT_DIR/preseed.cfg"
if [ ! -f "$TEMPLATE" ]; then
	curl -fsSL -o "$FACTORY_DIR/preseed.cfg" "$REPO_RAW/scripts/factory/preseed.cfg"
	TEMPLATE="$FACTORY_DIR/preseed.cfg"
fi
[ -f "$TEMPLATE" ] || die "modèle de préseed introuvable ($SCRIPT_DIR/preseed.cfg)"

# --- 3. Secrets tirés au hasard ----------------------------------------------
PASSPHRASE=$(openssl rand -base64 24)
BASTIEN_PASS=$(openssl rand -base64 18)
BASTIEN_HASH=$(printf '%s' "$BASTIEN_PASS" | openssl passwd -6 -stdin)

# --- 4. Rendu du préseed pour cette VM ---------------------------------------
# Les délimiteurs « | » évitent tout conflit avec « / » et « $ » des valeurs
# (base64 et hachage sha-crypt n'en contiennent pas).
#
# Le préseed contient la phrase de passe LUKS : il est servi par un serveur
# dédié (serve-preseed.py) qui ne répond qu'à des chemins à jeton, tiré au hasard
# (256 bits) et porté par la seule ligne de noyau de cette VM. Le fichier
# rendu est effacé dès que le serveur l'a lu en mémoire. Le même serveur remet
# la phrase de passe à la commande finale de l'installateur : elle n'a donc
# jamais à figurer dans cette commande, que l'installateur recopie à l'écran
# si elle échoue.
SERVE_TOKEN=$(openssl rand -hex 32)
PRESEED="$FACTORY_DIR/preseed-$VMID.cfg"
(umask 077
	sed -e "s|@HOSTNAME@|$NAME|g" \
		-e "s|@IP@|$IP|g" \
		-e "s|@GW@|$GATEWAY|g" \
		-e "s|@PASSPHRASE@|$PASSPHRASE|g" \
		-e "s|@BASTIEN_HASH@|$BASTIEN_HASH|g" \
		-e "s|@TANG_URL@|$TANG_URL|g" \
		-e "s|@IFACE@|$NET1_IFACE|g" \
		-e "s|@IP1@|$NET1_IP|g" \
		"$TEMPLATE" > "$PRESEED")

# --- 5. Serveur HTTP éphémère pour le préseed ---------------------------------
etape "Service du préseed sur $GATEWAY:$SERVE_PORT (chemins à jeton)"
[ -f "$SCRIPT_DIR/serve-preseed.py" ] || die "serve-preseed.py introuvable à côté de vm-create.sh"
{ printf '%s\n' "$PASSPHRASE"; cat "$PRESEED"; } |
	python3 "$SCRIPT_DIR/serve-preseed.py" "$SERVE_PORT" "$GATEWAY" "$SERVE_TOKEN" \
		>/dev/null 2> "$FACTORY_DIR/http-$VMID.log" &
HTTP_PID=$!
# Arrête un lecteur de console : son sous-shell et son processus Python (tuer
# le seul sous-shell laisserait le second lire le socket, indéfiniment).
arreter_lecteur() {
	local pid=$1 enfant
	[ -n "$pid" ] || return 0
	for enfant in $(pgrep -P "$pid"); do kill "$enfant" 2>/dev/null || true; done
	kill "$pid" 2>/dev/null || true
}
# Le lecteur du premier démarrage reste lié à une VM qui tourne : sans lui,
# il lui survit — du même nom de commande que la fabrique, qu'un attendant
# croit alors encore au travail (vu : six créations lancées trois à la fois,
# les trois suivantes jamais parties).
trap 'kill "$HTTP_PID" 2>/dev/null || true; arreter_lecteur "${LECTEUR_AMORCAGE:-}"; rm -f "$PRESEED"' EXIT
# Le fichier n'est effacé qu'une fois le serveur déclaré prêt (contenu lu).
n=0
until /usr/bin/grep -q 'prêt' "$FACTORY_DIR/http-$VMID.log" 2>/dev/null; do
	if ! kill -0 "$HTTP_PID" 2>/dev/null; then
		echo "--- http-$VMID.log ---"
		cat "$FACTORY_DIR/http-$VMID.log"
		die "le serveur de préseed n'a pas démarré (port $SERVE_PORT occupé ?)"
	fi
	n=$((n + 1))
	[ "$n" -lt 20 ] || die "le serveur de préseed ne se déclare pas prêt"
	sleep 0.5
done
rm -f "$PRESEED"

# --- 6. Création de la VM ------------------------------------------------------
if qm status "$VMID" >/dev/null 2>&1; then
	die "la VM $VMID existe déjà"
fi
etape "Création de la VM $VMID ($NAME, $CORES c / ${MEM}M / ${DISK}G sur $BRIDGE en $IP)"
# Une seule création à la fois. Proxmox fabrique l'image disque sous son
# verrou de stockage (cluster_lock_storage, sur /var/lock/pve-manager/
# pve-storage-local), qu'il garde jusqu'au bout — deux minutes pour 64 Go — et
# il n'attend ce verrou qu'une dizaine de secondes : lancée dans cet
# intervalle, une seconde fabrique meurt de « can't lock file
# '…/pve-storage-local' - got timeout » (vu le 2026-12-11 : dix machines
# espacées de 20 s, six refusées). Ce verrou à nous attend sans limite : les
# créations passent une à une — elles l'étaient déjà côté Proxmox — et les
# installations restent en parallèle. Il vit sur /run/lock (tmpfs) : flock
# n'existe pas sur pmxcfs. Le descripteur se ferme tout seul en cas d'échec.
exec 9>"/run/lock/fidfh-vm-create.lock"
flock 9
qm create "$VMID" \
	--name "$NAME" \
	--cores "$CORES" \
	--memory "$MEM" \
	--cpu host \
	--scsihw virtio-scsi-pci \
	--scsi0 "local:$DISK,format=qcow2" \
	--net0 "virtio,bridge=$BRIDGE" \
	"${NET1_CREATE[@]}" \
	--serial0 socket \
	--vga serial0 \
	--agent 1 \
	--ostype l26 \
	--boot 'order=scsi0'
flock -u 9
exec 9>&-
# Processeur de l'hôte, pas le défaut « kvm64 » : celui-ci n'a ni AES-NI (le
# chiffrement des disques s'en trouverait ralenti) ni les jeux d'instructions
# x86-64-v2 qu'exigent certaines images (Keycloak : « Fatal glibc error: CPU
# does not support x86-64-v2 »). Un seul hôte : aucune contrainte de migration.
qm create "$VMID" \
	--name "$NAME" \
	--cores "$CORES" \
	--memory "$MEM" \
	--cpu host \
	--scsihw virtio-scsi-pci \
	--scsi0 "local:$DISK,format=qcow2" \
	--net0 "virtio,bridge=$BRIDGE" \
	"${NET1_CREATE[@]}" \
	--serial0 socket \
	--vga serial0 \
	--agent 1 \
	--ostype l26 \
	--boot 'order=scsi0'

# Ligne de démarrage d'installation : écrite dans le fichier de configuration
# de la VM (pmxcfs). Toutes les valeurs ont été contraintes par les validations
# ci-dessus ; le contenu ne peut contenir que leurs alphabets sûrs.
cat >> "/etc/pve/qemu-server/$VMID.conf" <<EOF
args: -kernel $FACTORY_DIR/linux -initrd $FACTORY_DIR/initrd.gz -append 'priority=critical auto-install/enable=true debian-installer/locale=en_US.UTF-8 keyboard-configuration/xkb-keymap=fr console=ttyS0,115200n8 netcfg/disable_dhcp=true netcfg/get_ipaddress=$IP netcfg/get_netmask=255.255.255.0 netcfg/get_gateway=$GATEWAY netcfg/get_nameservers=1.1.1.1 netcfg/confirm_static=true $NET1_ARGS url=http://$GATEWAY:$SERVE_PORT/$SERVE_TOKEN/preseed.cfg'
EOF

# Capture de la console série : le socket QEMU ne livre que le flux à partir
# de la connexion, le lecteur s'y connecte donc avant le démarrage et
# journalise tout dans le fichier donné (diagnostics compris). Il s'arrête de
# lui-même quand la VM s'éteint. Affiche le numéro du lecteur.
lecteur_console() {
	(
		for _ in $(seq 1 40); do
			[ -S "/var/run/qemu-server/$VMID.serial0" ] && break
			sleep 1
		done
		python3 - "$1" "/var/run/qemu-server/$VMID.serial0" <<'PYREAD'
import socket, sys, time
sortie = open(sys.argv[1], "ab")
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.connect(sys.argv[2])
s.settimeout(2)
accu = b""
pressee = False
while True:
	try:
		morceau = s.recv(65536)
		if not morceau:
			break
		sortie.write(morceau)
		sortie.flush()
		# Chien de garde : presse <Continue> sur le dialogue final si la ligne
		# de préseed finish-install n'a pas suffi.
		if not pressee:
			accu += morceau
			if len(accu) > 30000:
				accu = accu[-30000:]
			if b"Installation is complete" in accu:
				time.sleep(2)
				s.send(b"\r")
				pressee = True
	except socket.timeout:
		continue
	except OSError:
		break
PYREAD
	) &
	echo $!
}

# Dernières lignes lisibles de la console du premier démarrage.
console_amorcage_tail() {
	sed 's/\x1b\[[0-9;?]*[a-zA-Z]//g' "$FACTORY_DIR/console-$VMID-boot.log" 2>/dev/null |
		tr -d '\r' | tr -s ' ' | /usr/bin/grep -avE '^[[:space:]]*$' | tail -n "${1:-30}" | cut -c1-200
}

etape "Installation Debian (préseed crypto + Clevis) ; la VM s'éteint à la fin"
CONSOLE_LOG="$FACTORY_DIR/console-$VMID.log"
rm -f "$CONSOLE_LOG" "$FACTORY_DIR/console-$VMID-boot.log"
: > "$CONSOLE_LOG"
lecteur_console "$CONSOLE_LOG" >/dev/null
qm start "$VMID"

# Attente avec compteur (SECONDS peut être hérité de l'environnement d'appel :
# un compteur explicite est inamovible).
ATTENTES=$((TIMEOUT_INSTALL / 10))
n=0
while true; do
	etat_vm=$(qm status "$VMID" 2>/dev/null || true)
	/usr/bin/grep -q 'status: stopped' <<< "$etat_vm" && break
	n=$((n + 1))
	# Échec déclaré par le préseed (late_command) : l'installateur affiche
	# « Failed to run preseeded command » et attend. On arrête tout de suite.
	# Seules les lignes de diagnostic sont montrées (la console recopie aussi
	# le texte de la commande).
	# Le texte est capturé avant d'être cherché : un « grep -q » qui sort
	# tuerait le sed d'un tuyau (SIGPIPE), et le test tournerait à faux.
	texte_console=$(console_sans_echappement || true)
	if /usr/bin/grep -aq 'Failed to run preseeded command' <<< "$texte_console"; then
		qm stop "$VMID" >/dev/null 2>&1 || true
		echo "--- diagnostic de l'installateur ---"
		console_tail 'FIDFH-DEBUG|ECHEC' 20
		die "l'installation a échoué (voir ECHEC ci-dessus) ; console complète : $CONSOLE_LOG (racine uniquement)"
	fi
	# Préseed non récupéré : l'installateur repart en mode manuel et attend.
	if /usr/bin/grep -aq 'could not be retrieved' <<< "$texte_console"; then
		qm stop "$VMID" >/dev/null 2>&1 || true
		echo "--- http-$VMID.log ---"
		cat "$FACTORY_DIR/http-$VMID.log" 2>/dev/null
		die "l'installateur n'a pas pu récupérer le préseed (voir ci-dessus)"
	fi
	if [ "$n" -ge "$ATTENTES" ]; then
		echo "--- console série (dernières lignes, valeurs masquées) ---"
		console_tail '.' 20
		die "installation trop longue (${TIMEOUT_INSTALL}s) ; console complète : $CONSOLE_LOG"
	fi
	sleep 10
done
qm wait "$VMID" --timeout 120 >/dev/null 2>&1 || true
echo "  installation terminée, VM éteinte"

# --- 7. Bascule sur cloud-init -------------------------------------------------
etape "Bascule sur cloud-init (utilisateur, clés)"
qm set "$VMID" --delete args
qm set "$VMID" --delete ide2 2>/dev/null || true
qm set "$VMID" --ide2 local:cloudinit
# Les adresses déclarées à cloud-init ne servent plus à configurer le réseau
# (coupé dans le système installé) : elles restent décrites ici pour la lecture
# de la configuration Proxmox, dans la forme de /etc/network/interfaces.
NET0_CONFIG="ip=$IP/24,gw=$GATEWAY"
NET1_CONFIG=()
if [ -n "${FIDFH_NET1:-}" ]; then
	NET1_CONFIG=(--net1 "virtio,bridge=$NET1_BRIDGE" --ipconfig1 "ip=$NET1_IP/24")
fi
qm set "$VMID" \
	--ipconfig0 "$NET0_CONFIG" \
	"${NET1_CONFIG[@]}" \
	--ciuser bastien \
	--sshkeys "$KEYS_PUB" \
	--nameserver "1.1.1.1 9.9.9.9" \
	--ciupgrade 0
# ciupgrade à 0 explicite : Proxmox écrit « package_upgrade: true » tant que
# l'option n'est pas définie (QemuServer/Cloudinit.pm). Avec dix VM en même
# temps, c'est de longues minutes de verrous d'apt sur chacune au premier
# démarrage. Les mises à jour automatiques sont posées par le durcissement.
qm set "$VMID" --boot 'order=scsi0'

etape "Démarrage et attente du déverrouillage (Clevis → Tang) puis de SSH"
# La console du premier démarrage est capturée elle aussi : sans elle, un
# démarrage qui s'arrête dans l'initramfs ne laisse aucune trace lisible.
LECTEUR_AMORCAGE=$(lecteur_console "$FACTORY_DIR/console-$VMID-boot.log" | head -n 1)
qm start "$VMID"
DEADLINE=$((SECONDS + TIMEOUT_BOOT))
until (exec 3<>"/dev/tcp/$IP/22") 2>/dev/null; do
	if [ "$SECONDS" -ge "$DEADLINE" ]; then
		echo "--- console du premier démarrage (dernières lignes) ---"
		console_amorcage_tail 40
		qm stop "$VMID" >/dev/null 2>&1 || true
		die "la VM ne répond pas en SSH après ${TIMEOUT_BOOT}s : déverrouillage ou cloud-init en cause. Console complète : $FACTORY_DIR/console-$VMID-boot.log"
	fi
	sleep 10
done
echo "  port SSH ouvert sur $IP"

# Connexion réelle : bastien par la clé d'automatisation, sudo sans mot de
# passe (ce dont les scripts de rôle ont besoin).
n=0
until ssh -i "$AUTOMATION_KEY" -o IdentitiesOnly=yes -o BatchMode=yes \
	-o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new \
	-o UserKnownHostsFile="$KNOWN_HOSTS" "bastien@$IP" 'sudo -n true' 2>/dev/null; do
	n=$((n + 1))
	if [ "$n" -ge 18 ]; then
		echo "--- console du premier démarrage (dernières lignes) ---"
		console_amorcage_tail 40
		die "SSH utilisable sur $IP, mais login par clé ou sudo sans mot de passe refusé après 3 min. Console complète : $FACTORY_DIR/console-$VMID-boot.log"
	fi
	sleep 10
done
echo "  VM déverrouillée, SSH par clé et sudo sans mot de passe : OK sur $IP"

# --- 8. Secrets consignés sur l'hôte -------------------------------------------
{
	echo "# VM $NAME (vmid $VMID) — créée le $(date '+%Y-%m-%d %H:%M')"
	echo "# Phrase de passe LUKS de secours (slot initial ; à ranger dans le"
	echo "# gestionnaire de mots de passe : feuille des identifiants du poste)."
	echo "luks_passphrase=$PASSPHRASE"
	echo "# Mot de passe du compte bastien (SSH est aux clés ; sert en console)."
	echo "bastien_password=$BASTIEN_PASS"
	echo "ip=$IP"
	echo "vmid=$VMID"
} > "$SECRETS"
chmod 600 "$SECRETS"

etape "Terminé : $NAME ($VMID) sur $IP"
echo "  secrets : $SECRETS (0600) — à lire, puis à conserver dans ton gestionnaire"
echo "  SSH : ssh bastien@$IP   (ta clé habituelle)"
