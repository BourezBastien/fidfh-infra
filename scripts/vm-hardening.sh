#!/usr/bin/env bash
#
# FIDFH — durcissement commun, exécuté DANS chaque VM (root, via SSH depuis
# l'hôte après sa création par la fabrique). Idempotent.
#
#   FIDFH_SSH_FROM="10.30.0.1/32 10.10.0.30/32" \
#   FIDFH_INPUT_TCP="8080@10.30.0.2/32" \
#       bash vm-hardening.sh
#
#   FIDFH_SSH_FROM   sources autorisées en SSH (défaut : la passerelle de la
#                    VM, c'est-à-dire l'hôte, et la VM monitoring 10.10.0.30)
#   FIDFH_INPUT_TCP  paires « port@source » TCP ouvertes en entrée (ex. le port
#                    applicatif d'une VM, autorisé au seul inverseur de proxy)
#
# Applique : nftables (table dédiée fidfh, INPUT en refus par défaut, sans
# toucher aux chaînes de Docker), sshd aux clés seulement, fail2ban, CrowdSec
# + bouncer nftables (avec DOCKER-USER si Docker est présent), sysctl,
# unattended-upgrades, auditd, lynis. Le pare-feu de la VM ne remplace pas
# DOCKER-USER : les ports publiés par Docker restent filtrés par la chaîne
# Docker elle-même, où le bouncer CrowdSec s'insère (docs/decisions.md).
#
# Aucun secret : tout vient de l'environnement ou est tiré au hasard.

set -euo pipefail

[ "$(id -u)" = 0 ] || { echo "erreur : à lancer en root dans la VM" >&2; exit 1; }
command -v systemctl >/dev/null || { echo "erreur : systemd requis" >&2; exit 1; }
export DEBIAN_FRONTEND=noninteractive

IP=$(ip -4 -o addr show scope global | head -1 | awk '{print $4}' | cut -d/ -f1)
GATEWAY="${IP%.*}.1"
SSH_FROM=${FIDFH_SSH_FROM:-"$GATEWAY/32 10.10.0.30/32"}
INPUT_TCP=${FIDFH_INPUT_TCP:-}

die() { echo "erreur : $*" >&2; exit 1; }
etape() { echo "== $*"; }

apt-get update -qq
apt-get install -y -qq nftables fail2ban crowdsec unattended-upgrades auditd lynis gnupg curl >/dev/null

etape "sysctl (/etc/sysctl.d/60-fidfh.conf)"
cat > /etc/sysctl.d/60-fidfh.conf <<'CONF'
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

etape "nftables : table fidfh, entrée en refus par défaut (chaînes Docker intactes)"
# /etc/nftables.conf est le seul fichier que nftables.service charge au
# démarrage : notre table y est écrite seule, SANS « flush ruleset » pour que
# les tables de Docker survivent. L'original est conservé en .orig.
[ -f /etc/nftables.conf.orig ] || cp -n /etc/nftables.conf /etc/nftables.conf.orig
cat > /etc/nftables.conf <<CONF
#!/usr/sbin/nft -f
# FIDFH — pare-feu de la VM. Chaîne dédiée, priorité filter : elle coexiste
# avec les tables de Docker ; un paquet est perdu si CETTE chaîne le refuse.
# Les ports publiés par Docker restent régis par DOCKER-USER (bouncer
# CrowdSec). Le transfert (forward) n'est pas filtré ici.
table inet fidfh {
	chain entree {
		type filter hook input priority filter; policy drop;
		ct state established,related accept
		ct state invalid drop
		iifname lo accept
		icmp type echo-request accept
		icmpv6 type { nd-neighbor-solicit, nd-router-advert, nd-neighbor-advert } accept
		tcp dport 22 ${SSH_FROM} accept
CONF
	for paire in ${INPUT_TCP}; do
		port=${paire%%@*}
		source=${paire#*@}
		[[ $port =~ ^[0-9]+$ ]] || die "port invalide dans FIDFH_INPUT_TCP : $paire"
		echo "		tcp dport $port $source accept" >> /etc/nftables.conf
	done
	cat >> /etc/nftables.d/60-fidfh.nft <<'CONF'
	}
}
CONF
nft -c -f /etc/nftables.conf || die "règles nftables invalides"
nft -f /etc/nftables.conf
systemctl enable --now nftables >/dev/null 2>&1 || true
nft list table inet fidfh >/dev/null 2>&1 || die "la table fidfh n'est pas chargée"
echo "  table fidfh chargée : SSH depuis ${SSH_FROM}, ICMP et boucle locale"

etape "sshd : clés seulement (/etc/ssh/sshd_config.d/60-fidfh.conf)"
cat > /etc/ssh/sshd_config.d/60-fidfh.conf <<'CONF'
# FIDFH : clés seulement. Avec UsePAM yes, couper PasswordAuthentication ET
# KbdInteractiveAuthentication (doc OpenSSH).
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitRootLogin no
MaxAuthTries 3
LoginGraceTime 30
ClientAliveInterval 300
ClientAliveCountMax 2
CONF
	sshd -t || die "sshd -t refuse la configuration"
	systemctl reload sshd
	echo "  valide (sshd -t) et appliqué"

etape "fail2ban : sshd"
cat > /etc/fail2ban/jail.local <<CONF
[DEFAULT]
banaction = nftables-multiport
banaction_allports = nftables-allports
bantime = 1h
bantime.increment = true
bantime.factor = 2
findtime = 10m
maxretry = 5
ignoreip = 127.0.0.1/8 ::1 ${GATEWAY}/32 10.10.0.0/24 10.30.0.0/24

[sshd]
enabled = true
backend = systemd
CONF
	systemctl enable --now fail2ban >/dev/null 2>&1 || systemctl restart fail2ban
	fail2ban-client status sshd >/dev/null || die "jail sshd inactive"
	echo "  jail sshd active"

etape "CrowdSec : agent + bouncer nftables"
if [ ! -f /etc/apt/sources.list.d/crowdsec.list ]; then
	curl -fsSL -o /usr/share/keyrings/crowdsec-archive-keyring.gpg \
		https://packagecloud.io/crowdsec/crowdsec/gpgkey
	if ! gpg --show-keys /usr/share/keyrings/crowdsec-archive-keyring.gpg >/dev/null 2>&1; then
		gpg --dearmor -o /usr/share/keyrings/crowdsec-archive-keyring.gpg.tmp \
			< /usr/share/keyrings/crowdsec-archive-keyring.gpg
		mv /usr/share/keyrings/crowdsec-archive-keyring.gpg.tmp \
			/usr/share/keyrings/crowdsec-archive-keyring.gpg
	fi
	# Suite bookworm : pas de trixie chez CrowdSec (vérifié le 2026-12-09).
	echo "deb [signed-by=/usr/share/keyrings/crowdsec-archive-keyring.gpg] https://packagecloud.io/crowdsec/crowdsec/debian bookworm main" \
		> /etc/apt/sources.list.d/crowdsec.list
	apt-get update -qq
fi
apt-get install -y -qq crowdsec crowdsec-firewall-bouncer-nftables >/dev/null
cscli hub update >/dev/null 2>&1 || true
cscli collections install crowdsecurity/ssh >/dev/null 2>&1 || true
local_bouncer_key() {
	cscli bouncers list -o raw 2>/dev/null | /usr/bin/grep -F 'vm-bouncer' | cut -d: -f2 | tr -d ' ' || true
}
BOUNCER_KEY=$(local_bouncer_key)
[ -n "$BOUNCER_KEY" ] || BOUNCER_KEY=$(cscli bouncers add vm-bouncer -o raw)
BOUNCER_CONFIG=/etc/crowdsec/bouncers/crowdsec-firewall-bouncer.yaml
[ -f "$BOUNCER_CONFIG" ] || BOUNCER_CONFIG=/etc/crowdsec-firewall-bouncer/bouncers.yaml
[ -f "$BOUNCER_CONFIG" ] || die "config du bouncer introuvable"
sed -i "s#^api_key:.*#api_key: $BOUNCER_KEY#" "$BOUNCER_CONFIG"
sed -i 's#^mode:.*#mode: nftables#' "$BOUNCER_CONFIG"
if command -v docker >/dev/null; then
	# Les ports publiés par Docker se filtrent dans DOCKER-USER.
	sed -i 's/^iptables_chains:.*$/iptables_chains:\n  - INPUT\n  - DOCKER-USER/' "$BOUNCER_CONFIG" \
		|| printf 'iptables_chains:\n  - INPUT\n  - DOCKER-USER\n' >> "$BOUNCER_CONFIG"
	echo "  Docker détecté : DOCKER-USER ajouté aux chaînes du bouncer"
fi
systemctl enable --now crowdsec >/dev/null 2>&1 || true
systemctl enable --now crowdsec-firewall-bouncer >/dev/null 2>&1 || systemctl restart crowdsec-firewall-bouncer
systemctl is-active crowdsec >/dev/null || die "l'agent CrowdSec ne tourne pas"
bouncers=$(cscli bouncers list 2>/dev/null || true)
/usr/bin/grep -q vm-bouncer <<< "$bouncers" || die "bouncer vm-bouncer absent"
echo "  agent actif, bouncer nftables branché (vm-bouncer)"

etape "Mises à jour de sécurité automatiques"
cat > /etc/apt/apt.conf.d/52-fidfh-unattended <<'CONF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
Unattended-Upgrade::Remove-Unused-Dependencies "true";
CONF
systemctl enable --now unattended-upgrades >/dev/null 2>&1 || true
echo "  actives"

etape "auditd : règles minimales (identité et sudo)"
cat > /etc/audit/rules.d/60-fidfh.rules <<'CONF'
-w /etc/passwd -p wa -k identite
-w /etc/group -p wa -k identite
-w /etc/shadow -p wa -k identite
-w /etc/sudoers -p wa -k sudo
-w /etc/ssh/sshd_config -p wa -k sshd
CONF
	augenrules --load >/dev/null 2>&1 || true
systemctl enable --now auditd >/dev/null 2>&1 || systemctl restart auditd
echo "  actif (rapport lynis à la batterie S6)"

etape "Contrôles"
regles_nft=$(nft list table inet fidfh 2>/dev/null || true)
/usr/bin/grep -q 'policy drop' <<< "$regles_nft" || die "politique d'entrée non en refus"
sshd -T | /usr/bin/grep -E '^passwordauthentication no$' >/dev/null || die "sshd accepte encore les mots de passe"
systemctl is-active fail2ban >/dev/null
systemctl is-active crowdsec >/dev/null
echo "  nftables, sshd, fail2ban, CrowdSec : conformes"
echo "== durcissement terminé"
