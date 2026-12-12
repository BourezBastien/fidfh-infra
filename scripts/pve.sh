#!/usr/bin/env bash
#
# FIDFH v2 — préparation de l'hôte Proxmox (213.246.57.151, Ikoula).
#
#   bash pve.sh                     tout appliquer, avec pare-feu armé pour 3 min
#   bash pve.sh pare-feu            (re)poser les règles et armer le minuteur
#   bash pve.sh pare-feu-confirme   lever le minuteur : les règles restent
#
# Idempotent : chaque étape ne fait rien si c'est déjà conforme. Aucun secret
# n'est affiché. Le seul que pose ce script — le mot de passe PAM de
# l'interface (bastien@pam) — l'est une fois, à la création de l'utilisateur,
# dans /root/fidfh/secrets.txt, lisible par root seul : à ranger dans ton
# gestionnaire de mots de passe, puis à détruire (shred -u). Passé ce fichier,
# le mot de passe n'est plus touché.
#
# Sécurité d'accès : le pare-feu de l'hôte est armé avec un minuteur de retour
# arrière ; si ta session SSH tombe et que tu ne confirmes pas dans les
# 3 minutes, les règles repassent à « enable: 0 ». L'adresse d'administration
# est l'adresse fixe de l'administrateur (ADMIN_IP_PAR_DEFAUT, ci-dessous ;
# FIDFH_ADMIN_IP en désigne une autre) — jamais la source de la session : par
# le VPN, ce serait l'adresse de la VM du VPN, et les règles perdraient
# l'adresse fixe.
#
# Détails et sources : docs/decisions.md.

set -euo pipefail

[ "$(id -u)" = 0 ] || { echo "erreur : à lancer en root sur l'hôte Proxmox" >&2; exit 1; }
command -v pveversion >/dev/null || { echo "erreur : ce n'est pas l'hôte Proxmox" >&2; exit 1; }

ACTION=${1:-tout}
FIDFH_DIR=/root/fidfh
SECRETS="$FIDFH_DIR/secrets.txt"
FIREWALL=/etc/pve/firewall/cluster.fw
DISARM_TIMER=fidfh-firewall-disarm.timer
export DEBIAN_FRONTEND=noninteractive

mkdir -p "$FIDFH_DIR"
chmod 700 "$FIDFH_DIR"

die() { echo "erreur : $*" >&2; exit 1; }
etape() { echo; echo "== $*"; }

# IP d'administration : l'adresse fixe de l'administrateur (décision du
# 2026-12-12) — la seule adresse publique admise vers SSH, la console (8006) et
# le proxy des consoles SPICE (3128), avec la VM du VPN pour les pairs du
# tunnel. Elle figure dans ce dépôt public par choix : c'est un droit d'accès,
# pas un secret — et le pare-feu de l'hôte ne l'ouvre qu'à elle.
ADMIN_IP_PAR_DEFAUT=81.49.164.105
ADMIN_IP=${FIDFH_ADMIN_IP:-$ADMIN_IP_PAR_DEFAUT}
case $ADMIN_IP in
	'' | *[!0-9.]*) die "IP d'administration invalide : « $ADMIN_IP » (FIDFH_ADMIN_IP : une adresse IPv4)" ;;
esac

section_repos() {
	etape "Dépôts APT : hors dépôt entreprise, mises à jour de sécurité automatiques"
	for f in /etc/apt/sources.list.d/pve-enterprise.list /etc/apt/sources.list.d/pve-enterprise.sources \
		/etc/apt/sources.list.d/ceph.list /etc/apt/sources.list.d/ceph.sources; do
		[ -f "$f" ] && [ ! -f "$f.disabled" ] && mv "$f" "$f.disabled" && echo "  dépôt désactivé : $f"
	done
	apt-get update -qq
	apt-get install -y -qq unattended-upgrades gnupg >/dev/null
	cat > /etc/apt/apt.conf.d/52-fidfh-unattended <<'CONF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
Unattended-Upgrade::Remove-Unused-Dependencies "true";
CONF
	echo "  unattended-upgrades actif (origine security)"
}

section_sysctl() {
	etape "Réglages noyau (/etc/sysctl.d/60-fidfh.conf)"
	cat > /etc/sysctl.d/60-fidfh.conf <<'CONF'
# FIDFH : durcissement réseau et swap discret (l'hôte garde son swap de 94 Go,
# peu utilisé ; celui des VM est petit et dans leur volume chiffré).
net.ipv4.conf.all.rp_filter = 1
net.ipv4.conf.default.rp_filter = 1
net.ipv4.conf.all.accept_redirects = 0
net.ipv4.conf.default.accept_redirects = 0
net.ipv4.conf.all.send_redirects = 0
net.ipv4.conf.all.accept_source_route = 0
net.ipv4.conf.all.log_martians = 1
net.ipv4.tcp_syncookies = 1
net.ipv4.icmp_echo_ignore_broadcasts = 1
vm.swappiness = 10
CONF
	sysctl --system >/dev/null
	echo "  appliqué"
}

section_services() {
	etape "Services superflus coupés, postfix réduit à la boucle locale"
	for unit in rpcbind.service rpcbind.socket nfs-blkmap.service ceph-crash.service AutoconfDownloader.service openvswitch-switch.service; do
		if systemctl list-unit-files "$unit" >/dev/null 2>&1; then
			systemctl disable --now "$unit" >/dev/null 2>&1 || true
			echo "  coupé : $unit"
		fi
	done
	if systemctl is-enabled postfix >/dev/null 2>&1; then
		postconf -e 'inet_interfaces = loopback-only'
		systemctl restart postfix
		echo "  postfix : écoute en boucle locale seulement (les notifications PVE restent locales)"
	fi
}

section_utilisateur() {
	etape "Utilisateur PVE bastien@pam (interface web, avec TOTP à activer par toi)"
	# La liste est une table Unicode : le nom est entre bordures, sans ancre possible.
	users_pve=$(pveum user list 2>/dev/null || true)
	if /usr/bin/grep -q 'bastien@pam' <<< "$users_pve"; then
		existant=1
	else
		pveum user add bastien@pam --comment "FIDFH : administration"
		echo "  utilisateur créé"
		existant=0
	fi
	pveum acl modify / --users bastien@pam --roles Administrator >/dev/null
	echo "  rôle Administrator sur / confirmé"
	# Le mot de passe de l'interface est posé une seule fois, à la création, et
	# écrit dans $SECRETS. Passé ce fichier, il n'est plus touché : détruit
	# (identifiant rangé dans le gestionnaire de mots de passe) ou non, il ne
	# doit pas coûter un mot de passe neuf à chaque passage — c'était le cas,
	# le test portant sur le fichier et non sur l'utilisateur (vu le
	# 2026-12-12, avant la destruction demandée du fichier).
	if [ "$existant" = 0 ]; then
		local password
		password=$(openssl rand -base64 18)
		# Format chpasswd : utilisateur:motdepasse, sans espace autour des deux-points.
		printf 'bastien:%s\n' "$password" | chpasswd
		{
			echo "# Valeur à lire une fois, à conserver dans ton gestionnaire de mots de passe, puis à détruire (shred -u)."
			echo "# Généré le $(date '+%Y-%m-%d %H:%M')."
			echo "interface_web_password=$password"
		} > "$SECRETS"
		chmod 600 "$SECRETS"
		echo "  mot de passe PAM posé, écrit dans $SECRETS"
	elif /usr/bin/grep -q '^interface_web_password=' "$SECRETS" 2>/dev/null; then
		echo "  mot de passe PAM : inchangé ; sa copie est toujours dans $SECRETS (à ranger dans le gestionnaire de mots de passe, puis : shred -u $SECRETS)"
	else
		echo "  mot de passe PAM : inchangé (posé à la création ; plus aucun fichier ne le porte)"
	fi
	echo "  POUR LE TOTP : connecte-toi à https://213.246.57.151:8006 en bastien@pam"
	echo "  (mot de passe du fichier), puis bouton « TFA » de la liste des utilisateurs → TOTP,"
	echo "  et ajoute aussi des clés de récupération. Ajoute ta clé publique SSH à"
	echo "  /root/.ssh/authorized_keys seulement si tu veux du root en SSH clé."
}

section_tang() {
	etape "Tang : serveur de déverrouillage des disques des VM"
	apt-get install -y -qq tang >/dev/null
	systemctl enable --now tangd.socket >/dev/null 2>&1 || true
	systemctl is-active tangd.socket >/dev/null || die "tangd.socket ne démarre pas"
	if ! curl -fsS http://127.0.0.1/adv >/dev/null 2>&1; then
		die "l'annonce Tang ne répond pas sur la boucle locale"
	fi
	if [ ! -f "$FIDFH_DIR/tang-keys-backup.tar" ]; then
		tar -C / -cf "$FIDFH_DIR/tang-keys-backup.tar" var/db/tang 2>/dev/null \
			|| tar -C / -cf "$FIDFH_DIR/tang-keys-backup.tar" var/lib/tang 2>/dev/null \
			|| echo "  ATTENTION : sauvegarde des clés Tang à faire à la main"
		chmod 600 "$FIDFH_DIR/tang-keys-backup.tar" 2>/dev/null || true
		echo "  clés Tang sauvegardées dans $FIDFH_DIR/tang-keys-backup.tar"
	fi
	# Dix secondes entre le démarrage de l'hôte et celui de sa première VM
	# (documentation Proxmox, « Configure the Startup Delay ») : le temps que
	# le réseau et Tang soient prêts, eux dont dépend le déverrouillage.
	pvenode config set --startall-onboot-delay 10 >/dev/null
	echo "  tangd actif sur le port 80 (joignable des bridges 10.10.0.1 et 10.30.0.1 ;"
	echo "  l'entrant public 80 part en DNAT vers la DMZ avant d'atteindre l'hôte ;"
	echo "  les VM démarrent seules, dix secondes après l'hôte)"
}

section_fail2ban() {
	etape "fail2ban : sshd"
	apt-get install -y -qq fail2ban >/dev/null
	cat > /etc/fail2ban/jail.local <<CONF
[DEFAULT]
banaction = nftables-multiport
banaction_allports = nftables-allports
bantime = 1h
bantime.increment = true
bantime.factor = 2
findtime = 10m
maxretry = 5
ignoreip = 127.0.0.1/8 ::1 $ADMIN_IP/32 10.10.0.0/24 10.30.0.0/24

[sshd]
enabled = true
backend = systemd
CONF
	systemctl enable --now fail2ban >/dev/null 2>&1 || systemctl restart fail2ban
	fail2ban-client status sshd >/dev/null || die "jail sshd inactive"
	echo "  jail sshd active (ignoreip : $ADMIN_IP, 10.10.0.0/24, 10.30.0.0/24)"
}

section_crowdsec() {
	etape "CrowdSec : agent + bouncer nftables (dépôt ajouté par fichier signé, sans exécution distante)"
	if [ ! -f /etc/apt/sources.list.d/crowdsec.list ]; then
		apt-get install -y -qq gnupg >/dev/null
		curl -fsSL -o /usr/share/keyrings/crowdsec-archive-keyring.gpg \
			https://packagecloud.io/crowdsec/crowdsec/gpgkey
		if ! gpg --show-keys /usr/share/keyrings/crowdsec-archive-keyring.gpg >/dev/null 2>&1; then
			gpg --dearmor -o /usr/share/keyrings/crowdsec-archive-keyring.gpg.tmp \
				< /usr/share/keyrings/crowdsec-archive-keyring.gpg
			mv /usr/share/keyrings/crowdsec-archive-keyring.gpg.tmp \
				/usr/share/keyrings/crowdsec-archive-keyring.gpg
		fi
		# Pas de suite trixie chez CrowdSec (vérifié 2026-12-09) : la suite
		# bookworm est utilisée, les paquets CrowdSec sont des binaires Go.
		echo "deb [signed-by=/usr/share/keyrings/crowdsec-archive-keyring.gpg] https://packagecloud.io/crowdsec/crowdsec/debian bookworm main" \
			> /etc/apt/sources.list.d/crowdsec.list
		apt-get update -qq
	fi
	apt-get install -y -qq crowdsec >/dev/null
	cscli hub update >/dev/null 2>&1 || true
	cscli collections install crowdsecurity/ssh >/dev/null 2>&1 || true
	if ! apt-get install -y -qq crowdsec-firewall-bouncer-nftables >/dev/null 2>&1; then
		die "installation du bouncer nftables échouée"
	fi
	local key config
	key=$(cscli bouncers list -o raw 2>/dev/null | /usr/bin/grep -F 'pve-bouncer' | cut -d: -f2 | tr -d ' ' || true)
	if [ -z "$key" ]; then
		key=$(cscli bouncers add pve-bouncer -o raw)
	fi
	config=/etc/crowdsec/bouncers/crowdsec-firewall-bouncer.yaml
	[ -f "$config" ] || config=/etc/crowdsec-firewall-bouncer/bouncers.yaml
	if [ -f "$config" ]; then
		sed -i "s#^api_key:.*#api_key: $key#" "$config"
		sed -i 's#^mode:.*#mode: nftables#' "$config"
		systemctl enable --now crowdsec-firewall-bouncer >/dev/null 2>&1 || systemctl restart crowdsec-firewall-bouncer
	fi
	systemctl is-active crowdsec >/dev/null || die "l'agent CrowdSec ne tourne pas"
	bouncers=$(cscli bouncers list 2>/dev/null || true)
	/usr/bin/grep -q pve-bouncer <<< "$bouncers" || die "bouncer pve-bouncer absent"
	echo "  agent actif, bouncer nftables branché (pve-bouncer)"
	echo "  pour bloquer aussi les ports publiés des VM Docker : ajouter DOCKER-USER"
	echo "  à iptables_chains du bouncer (fait par le durcissement de chaque VM)"
}

# adresses_vpn : adresse interne de la VM du VPN de production. Les pairs du
# VPN y sont masqués : c'est elle qui joint SSH et la console. La VM du VPN de
# test ne s'y ajoute que si FIDFH_ENV=test (machines de test recréées) : une
# règle vers l'adresse qu'elle avait, pour une machine détruite, n'ouvre ce
# droit à personne — et l'ouvrirait à la machine qui la recevrait un jour (vu
# le 2026-12-12).
adresses_vpn() {
	local lib environnement
	lib="$(cd "$(dirname "${BASH_SOURCE[0]}")/../stacks/common" && pwd)/lib.sh"
	[ -r "$lib" ] || return 0
	case ${FIDFH_ENV:-prod} in
	prod) environnements=(prod) ;;
	test) environnements=(test prod) ;;
	*) die "FIDFH_ENV vaut « prod » (défaut) ou « test »" ;;
	esac
	for environnement in "${environnements[@]}"; do
		(
			export FIDFH_ENV=$environnement
			set +e
			# shellcheck disable=SC1090
			. "$lib"
			fidfh_ip vpn
		) 2>/dev/null || true
	done
}

write_firewall_rules() {
	# Écrit les règles avec le pare-feu désactivé : l'armement ne se fait
	# qu'après la validation de compilation. Paramètres standards seuls :
	# -comment avec guillemets et espaces fait échouer le parseur (vu le
	# 2026-12-09, cinq règles rejetées d'un coup).
	local vpn
	cat > "$FIREWALL" <<CONF
# FIDFH v2 — pare-feu de l'hôte. Géré par scripts/pve.sh, ne pas éditer à la main.
# policy_in DROP : l'hôte n'accepte que ce qui est listé. Les VM ne sont pas
# filtrées par Proxmox (pas de firewall=1 sur leurs NIC) : elles portent leur
# propre nftables. Le trafic NAT des zones (forward) n'est pas touché.
[OPTIONS]
enable: 0
policy_in: DROP
policy_out: ACCEPT
log_ratelimit: enable=1,rate=3/second,burst=5

# Le jeu d'adresses « management » de Proxmox : ses règles propres y admettent
# la console (8006), VNC (5900-5999), SPICE (3128), SSH et la migration
# (60000-60050). Il reçoit toujours le réseau local de l'hôte (PVE::Firewall,
# compile_ruleset : alias local_network) — ici le sous-réseau public de
# l'hébergeur, partagé avec les serveurs des voisins (vu le 2026-12-12 :
# 213.246.57.0/24). Ramené à la boucle locale, déjà admise : ces ports ne
# s'ouvrent que par les règles de ce fichier.
[ALIASES]
local_network 127.0.0.0/8

[RULES]
# Administration : SSH, console (8006) et proxy des consoles SPICE (3128),
# depuis l'adresse d'administration.
IN SSH(ACCEPT) -source $ADMIN_IP/32
IN ACCEPT -source $ADMIN_IP/32 -p tcp -dport 8006
IN ACCEPT -source $ADMIN_IP/32 -p tcp -dport 3128
CONF
	# … et par le VPN, pour ses pairs.
	for vpn in $(adresses_vpn); do
		cat >> "$FIREWALL" <<CONF
IN SSH(ACCEPT) -source $vpn/32
IN ACCEPT -source $vpn/32 -p tcp -dport 8006
IN ACCEPT -source $vpn/32 -p tcp -dport 3128
CONF
	done
	# Les VM ne joignent l'hôte que pour Tang (déverrouillage de leurs disques)
	# et, pendant leur fabrication, pour le service du préseed de la fabrique
# (un port par numéro de VM, 10101 à 10299 ; une plage s'écrit « 10100:10300 »,
# le tiret est refusé — vu au premier armement). Ni SSH, ni la console : une
# machine compromise de la DMZ n'atteint pas l'hôte (vu le 2026-12-10 : les
# deux réseaux étaient admis sans réserve, SSH et console compris).
cat >> "$FIREWALL" <<CONF
IN ACCEPT -source 10.10.0.0/24 -p tcp -dport 80
IN ACCEPT -source 10.30.0.0/24 -p tcp -dport 80
IN ACCEPT -source 10.10.0.0/24 -p tcp -dport 10100:10300
IN ACCEPT -source 10.30.0.0/24 -p tcp -dport 10100:10300
IN ACCEPT -p icmp
CONF
}

arm_disarm_timer() {
	# Retour arrière automatique : si le minuteur n'est pas arrêté avant
	# l'échéance, le pare-feu repasse à enable: 0. Le minuteur est obligatoire :
	# sans lui, on ne s'arme pas.
	systemctl stop "$DISARM_TIMER" 2>/dev/null || true
	systemd-run --on-active="${FIDFH_ARM_MIN:-3}min" --unit="${DISARM_TIMER%.timer}" \
		bash -c 'sed -i "s/^enable: 1/enable: 0/" /etc/pve/firewall/cluster.fw' >/dev/null
	minuteurs=$(systemctl list-timers --no-legend 2>/dev/null || true)
	/usr/bin/grep -q fidfh-firewall-disarm <<< "$minuteurs" \
		|| die "le minuteur de retour arrière n'a pas été créé : armement refusé"
}

section_parefeu() {
	etape "Pare-feu Proxmox : DROP à l'entrée, armé ${FIDFH_ARM_MIN:-3} min"
	# Les règles en service sont gardées : celles qui ne compilent pas ne
	# doivent pas laisser l'hôte sans pare-feu. Le fichier se lit toujours
	# entier, et pve-firewall le recharge dès qu'il change — un fichier écrit
	# « enable: 0 » puis refusé l'aurait désarmé (constaté le 2026-12-12, en
	# resserrant le jeu « management »).
	if [ -f "$FIREWALL" ]; then cp -a "$FIREWALL" "$FIREWALL.avant-essai"; fi
	write_firewall_rules
	# Validation avant armement : le fichier reste désactivé si une règle
	# ne compile pas. La sortie est capturée (grosse, et grep -q en pipe
	# sous pipefail donnerait un faux échec).
	compile_out=$(pve-firewall compile 2>&1 || true)
	if /usr/bin/grep -qiE 'unable to parse|error' <<< "$compile_out"; then
		printf '%s\n' "$compile_out" | /usr/bin/grep -iE 'unable to parse|error' | head -5
		# Les règles d'avant reprennent leur place, et le pare-feu repart avec.
		if [ -f "$FIREWALL.avant-essai" ]; then
			cp -a "$FIREWALL.avant-essai" "$FIREWALL"
			pve-firewall restart >/dev/null 2>&1 || true
		fi
		die "les règles ne compilent pas : les règles d'avant sont remises, le pare-feu est celui d'avant"
	fi
	rm -f "$FIREWALL.avant-essai"
	# Le filet avant l'armement, jamais après : un pare-feu armé sans retour
	# arrière programmé est une coupure possible.
	arm_disarm_timer
	sed -i 's/^enable: 0$/enable: 1/' "$FIREWALL"
	pve-firewall restart >/dev/null 2>&1 || systemctl restart pve-firewall
	etat_fw=$(pve-firewall status 2>/dev/null || true)
	if ! /usr/bin/grep -q enabled <<< "$etat_fw"; then
		# Il ne s'est pas armé : rien ne reste à demi-posé.
		systemctl stop "$DISARM_TIMER" 2>/dev/null || true
		sed -i 's/^enable: 1$/enable: 0/' "$FIREWALL"
		pve-firewall restart >/dev/null 2>&1 || true
		die "le pare-feu PVE ne s'arme pas : règles laissées désactivées"
	fi
	echo "  règles posées et compilées : SSH, console 8006 et proxy SPICE 3128 depuis $ADMIN_IP et depuis la VM du"
	echo "  VPN ($(adresses_vpn | tr '\n' ' ')), Tang et la fabrique depuis les réseaux des VM, icmp ;"
	echo "  retour arrière armé ${FIDFH_ARM_MIN:-3} min"
}

section_parefeu_confirme() {
	etape "Confirmation du pare-feu"
	minuteurs=$(systemctl list-timers "$DISARM_TIMER" --no-legend 2>/dev/null || true)
	if /usr/bin/grep -q . <<< "$minuteurs"; then
		systemctl stop "$DISARM_TIMER"
		echo "  minuteur de retour arrière arrêté : les règles restent actives"
	else
		echo "  pas de minuteur en attente : rien à faire"
	fi
}

section_sauvegardes() {
	etape "Sauvegardes vzdump nocturnes (02:30, zstd, 7 jours + 4 semaines)"
	if pvesh get /cluster/backup --output-format json 2>/dev/null | python3 -c 'import json,sys; sys.exit(0 if json.load(sys.stdin) else 1)' 2>/dev/null; then
		echo "  un job de sauvegarde existe déjà : inchangé"
		return 0
	fi
	# L'entrée est écrite dans /etc/pve/jobs.cfg, le format que lit
	# pvescheduler ; l'identifiant est un UUID, comme ceux de l'interface.
	local jobid
	jobid=$(cat /proc/sys/kernel/random/uuid)
	cat >> /etc/pve/jobs.cfg <<EOF
vzdump: $jobid
	schedule 02:30
	storage local
	mode snapshot
	compress zstd
	prune-backups keep-daily=7,keep-weekly=4
	mailnotification failure
EOF
	pvesh get /cluster/backup --output-format json 2>/dev/null | python3 -c 'import json,sys; d=json.load(sys.stdin); print("  job créé :", d[0].get("id", "?"))' 2>/dev/null \
		|| echo "  job écrit dans /etc/pve/jobs.cfg"
}

case "$ACTION" in
	tout)
		section_repos
		section_sysctl
		section_services
		section_utilisateur
		section_tang
		section_fail2ban
		section_crowdsec
		section_sauvegardes
		section_parefeu
		echo
		if /usr/bin/grep -q '^interface_web_password=' "$SECRETS" 2>/dev/null; then
			echo "== terminé. Un secret à ranger dans le gestionnaire de mots de passe, puis à détruire :"
			echo "   shred -u $SECRETS"
		else
			echo "== terminé. Aucun secret à lire : $SECRETS n'existe plus (attendu)."
		fi
		echo "   Prochaine étape : bash pve.sh pare-feu-confirme (après vérification de ta session)."
		;;
	pare-feu)
		section_parefeu
		;;
	pare-feu-confirme)
		section_parefeu_confirme
		;;
	*)
		die "usage : bash pve.sh [tout|pare-feu|pare-feu-confirme]"
		;;
esac
