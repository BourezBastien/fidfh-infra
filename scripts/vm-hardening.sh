#!/usr/bin/env bash
#
# FIDFH — durcissement commun, exécuté DANS chaque VM (root, par scripts/role.sh
# juste après sa création par la fabrique). Idempotent : le relancer remet
# tout aux valeurs attendues.
#
#   FIDFH_SSH_FROM="10.30.0.1/32 10.10.0.204/32" \
#   FIDFH_INPUT_TCP="9100@10.10.0.204/32" \
#   FIDFH_INPUT_UDP="40000-40003@0.0.0.0/0" \
#   FIDFH_DOCKER_SOURCES="8080@10.30.0.101/32" \
#       bash vm-hardening.sh
#
#   FIDFH_SSH_FROM       sources autorisées en SSH (défaut : la passerelle de
#                        la VM, c'est-à-dire l'hôte)
#   FIDFH_INPUT_TCP      paires « port@source » TCP ouvertes en entrée, hors
#                        Docker (ex. 9100 pour node_exporter)
#   FIDFH_INPUT_UDP      idem en UDP (ex. le SFU de la visio, ouvert à tous)
#   FIDFH_DOCKER_SOURCES ports publiés par Docker et leurs seules sources.
#                        Vide : aucun port publié n'est joignable de l'extérieur.
#                        « * » : tous publics, par conception (proxy, SFU, VPN).
#
# Applique : nftables (table fidfh : entrée en refus par défaut, ports publiés
# par Docker réservés à leurs sources, la VM ne route que ses conteneurs, sans
# toucher aux chaînes de Docker), sshd aux clés seulement, fail2ban, CrowdSec +
# bouncer nftables, node_exporter (9100, réservé à la supervision par le
# pare-feu), deux serveurs de noms, sysctl, mises à jour de sécurité
# automatiques, auditd, lynis.
#
# Aucun secret : tout vient de l'environnement.

set -euo pipefail

[ "$(id -u)" = 0 ] || { echo "erreur : à lancer en root dans la VM" >&2; exit 1; }
command -v systemctl >/dev/null || { echo "erreur : systemd requis" >&2; exit 1; }
export DEBIAN_FRONTEND=noninteractive

die() { echo "erreur : $*" >&2; exit 1; }
etape() { echo "== $*"; }

IP=$(ip -4 -o addr show scope global | awk '{print $4}' | cut -d/ -f1 | head -n 1)
GATEWAY="${IP%.*}.1"
SSH_FROM=${FIDFH_SSH_FROM:-"$GATEWAY/32"}
INPUT_TCP=${FIDFH_INPUT_TCP:-}
INPUT_UDP=${FIDFH_INPUT_UDP:-}
DOCKER_SOURCES=${FIDFH_DOCKER_SOURCES:-}

# Une source se écrit « adresse/masque » ; un port « 8080 » ou « 40000-40003 ».
SOURCE_RX='^[0-9]{1,3}(\.[0-9]{1,3}){3}/[0-9]{1,2}$'
for source in $SSH_FROM; do
	[[ $source =~ $SOURCE_RX ]] || die "source SSH invalide (attendu adresse/masque) : $source"
done
valide_paires() {
	local paire
	for paire in $1; do
		[[ ${paire%%@*} =~ ^[0-9]+(-[0-9]+)?$ ]] || die "port invalide : $paire"
		[[ ${paire#*@} =~ $SOURCE_RX ]] || die "source invalide (attendu adresse/masque) : $paire"
	done
}
valide_paires "$INPUT_TCP"
valide_paires "$INPUT_UDP"
[ "$DOCKER_SOURCES" = "*" ] || valide_paires "$DOCKER_SOURCES"

# Les autres verrous d'apt (fin d'installation, mises à jour automatiques du
# premier démarrage) sont attendus jusqu'à 10 min plutôt que d'être une erreur.
apt_attendre() { apt-get -o DPkg::Lock::Timeout=600 "$@"; }
apt_attendre update -qq
apt_attendre install -y -qq nftables fail2ban unattended-upgrades auditd lynis \
	prometheus-node-exporter >/dev/null

# openipmi (recommandé par les collecteurs de node_exporter, via ipmitool) n'a
# aucun matériel à piloter dans une VM : son service échoue au démarrage et met
# le système en « degraded ». Masqué, il ne démarre plus.
if systemctl list-unit-files openipmi.service >/dev/null 2>&1; then
	systemctl disable --now openipmi.service >/dev/null 2>&1 || true
	systemctl mask openipmi.service >/dev/null 2>&1 || true
fi

etape "sysctl (/etc/sysctl.d/60-fidfh.conf)"
cat > /etc/sysctl.d/60-fidfh.conf <<'CONF'
# Filtre inverse en mode souple (2), pas strict : les ponts de Docker et la
# seconde carte du VPN rendent le mode strict source de pertes de paquets.
net.ipv4.conf.all.rp_filter = 2
net.ipv4.conf.default.rp_filter = 2
net.ipv4.conf.all.accept_redirects = 0
net.ipv4.conf.default.accept_redirects = 0
net.ipv4.conf.all.send_redirects = 0
net.ipv4.conf.all.accept_source_route = 0
net.ipv4.conf.all.log_martians = 1
net.ipv4.tcp_syncookies = 1
net.ipv4.icmp_echo_ignore_broadcasts = 1
vm.swappiness = 10
# Tampons maximaux des sockets : demandés par le serveur SFU de la visio
# (README du dépôt : 8 Mio), sans effet gênant ailleurs.
net.core.rmem_max = 8388608
net.core.wmem_max = 8388608
CONF
sysctl --system >/dev/null
echo "  appliqué"

etape "Serveurs de noms (/etc/resolv.conf) : deux résolveurs"
# L'installateur n'en déclare qu'un (la ligne de noyau de la fabrique n'admet
# qu'une valeur) : lynis le signale (NETW-2705), et la panne du seul résolveur
# prive la VM de tout nom. Le fichier est statique — adresses fixes, aucun
# client DHCP, systemd-resolved inactif — et pris chez deux opérateurs.
if ! awk '/^nameserver/ { n++ } END { exit !(n >= 2) }' /etc/resolv.conf; then
	printf 'nameserver 1.1.1.1\nnameserver 9.9.9.9\noptions timeout:2 attempts:2\n' > /etc/resolv.conf
fi
echo "  $(awk '/^nameserver/ { printf "%s ", $2 }' /etc/resolv.conf)"

etape "nftables : table fidfh (entrée en refus par défaut, la VM ne route que ses conteneurs)"
# /etc/nftables.conf est le seul fichier que nftables.service charge au
# démarrage. Notre table y est écrite seule, SANS « flush ruleset » : les
# règles de Docker survivent ainsi à chaque chargement. L'original est gardé.
[ -f /etc/nftables.conf.orig ] || cp -n /etc/nftables.conf /etc/nftables.conf.orig 2>/dev/null || true
{
	cat <<CONF
#!/usr/sbin/nft -f
# FIDFH — pare-feu de la VM. Table dédiée : elle coexiste avec les tables de
# Docker ; un paquet est perdu si CETTE table le refuse.
#   entree          : ce que la VM accepte pour elle-même (refus par défaut) ;
#   publies         : ce qu'elle laisse passer (transit), refus par défaut :
#                     de et vers les réseaux de ses conteneurs, et par ses
#                     cartes seulement du trafic translaté (ports publiés).
#                     Une VM ne sert jamais de routeur entre ses cartes : un
#                     voisin de la DMZ ne gagne pas l'interne en la prenant
#                     pour passerelle (c'est le pare-feu de l'hôte qui sépare
#                     les zones), ni un réseau de conteneurs en visant une
#                     adresse de conteneur ;
#   filtre_publies  : les ports publiés par Docker (trafic translaté), réservés
#                     à leurs sources.
# Les trois premières lignes rendent le fichier rejouable sans doublon : la
# table est vidée puis reconstruite en une seule transaction.
table inet fidfh
flush table inet fidfh
table inet fidfh {
	chain entree {
		type filter hook input priority filter; policy drop;
		ct state established,related accept
		ct state invalid drop
		iifname "lo" accept
		icmp type echo-request accept
		icmpv6 type { nd-neighbor-solicit, nd-router-advert, nd-neighbor-advert } accept
CONF
	for source in $SSH_FROM; do
		echo "		ip saddr $source tcp dport 22 accept"
	done
	for paire in $INPUT_TCP; do
		echo "		ip saddr ${paire#*@} tcp dport ${paire%%@*} accept"
	done
	for paire in $INPUT_UDP; do
		echo "		ip saddr ${paire#*@} udp dport ${paire%%@*} accept"
	done
	cat <<'CONF'
	}
	chain publies {
		type filter hook forward priority filter; policy drop;
		ct state established,related accept
		ct state invalid drop
		iifname != "docker0" iifname != "br-*" ct status & dnat == 0 drop
CONF
	# Plusieurs cartes (la VM du VPN) : ce qui entre par une carte ne rejoint
	# que les ports publiés sur une adresse de son réseau. Sans cette règle, un
	# voisin de la DMZ atteignait l'écouteur interne de la VM du VPN en prenant
	# son adresse DMZ pour routeur (vu le 2026-12-10) : le trafic restait sur le
	# pont, sous la règle de l'hôte qui sépare les zones.
	cartes=$(ip -o -4 addr show scope global | awk '$2 !~ /^(docker0|br-|veth)/ { print $2 }')
	for carte in $cartes; do
		reseau=$(ip -o -4 route show dev "$carte" | awk '$1 ~ /\// { print $1; exit }')
		[ -n "$reseau" ] || die "réseau de la carte $carte introuvable"
		echo "		iifname \"$carte\" ct original ip daddr != $reseau drop"
	done
	if [ "$DOCKER_SOURCES" != "*" ]; then
		cat <<CONF
		iifname != "docker0" iifname != "br-*" jump filtre_publies
CONF
	fi
	cat <<'CONF'
		oifname "docker0" accept
		oifname "br-*" accept
		iifname "docker0" accept
		iifname "br-*" accept
	}
	chain filtre_publies {
CONF
	if [ "$DOCKER_SOURCES" != "*" ]; then
		for paire in $DOCKER_SOURCES; do
			echo "		ct original proto-dst ${paire%%@*} ip saddr ${paire#*@} accept"
		done
		echo "		drop"
	fi
	cat <<'CONF'
	}
}
CONF
} > /etc/nftables.conf
chmod 644 /etc/nftables.conf
nft -c -f /etc/nftables.conf || die "règles nftables invalides"

# Filet de secours : si les règles venaient à couper l'accès, la table disparaît
# d'elle-même trois minutes plus tard. Le minuteur n'est arrêté qu'à la fin,
# contrôles passés. En cas d'échec du script, il reste armé.
systemctl stop fidfh-nft-secours.timer fidfh-nft-secours.service >/dev/null 2>&1 || true
systemctl reset-failed fidfh-nft-secours.service fidfh-nft-secours.timer >/dev/null 2>&1 || true
systemd-run --quiet --unit=fidfh-nft-secours --on-active=180 nft delete table inet fidfh ||
	die "filet de secours impossible à armer : rien n'est appliqué"
if systemctl is-active nftables >/dev/null 2>&1; then
	nft -f /etc/nftables.conf
else
	# Premier passage : le service charge le fichier et devient « actif » (il
	# l'est aussi après chaque démarrage). Jamais de « restart » ni de « stop »
	# sur un service actif : son arrêt vide TOUTES les règles, celles de Docker
	# comprises (ExecStop du fichier d'unité).
	systemctl start nftables
fi
systemctl enable nftables >/dev/null 2>&1 || true
nft list table inet fidfh >/dev/null || die "la table fidfh n'est pas chargée"
echo "  table fidfh chargée : SSH depuis ${SSH_FROM} ; ports publiés : $(
	[ "$DOCKER_SOURCES" = "*" ] && echo "publics" || { [ -n "$DOCKER_SOURCES" ] && echo "réservés à leurs sources" || echo "aucun joignable"; }
)"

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
systemctl reload sshd 2>/dev/null || systemctl reload ssh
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
systemctl enable fail2ban >/dev/null 2>&1 || true
systemctl restart fail2ban
n=0
until fail2ban-client status sshd >/dev/null 2>&1; do
	n=$((n + 1))
	[ "$n" -lt 10 ] || die "jail sshd inactive après 30 s : $(fail2ban-client status 2>&1 | tail -n 2)"
	sleep 3
done
echo "  jail sshd active"

etape "CrowdSec : agent + bouncer nftables (dépôt signé)"
if [ ! -f /etc/apt/sources.list.d/crowdsec.list ]; then
	curl -fsSL -o /usr/share/keyrings/crowdsec-archive-keyring.gpg \
		https://packagecloud.io/crowdsec/crowdsec/gpgkey
	if ! gpg --show-keys /usr/share/keyrings/crowdsec-archive-keyring.gpg >/dev/null 2>&1; then
		gpg --dearmor -o /usr/share/keyrings/crowdsec-archive-keyring.gpg.tmp \
			< /usr/share/keyrings/crowdsec-archive-keyring.gpg
		mv /usr/share/keyrings/crowdsec-archive-keyring.gpg.tmp \
			/usr/share/keyrings/crowdsec-archive-keyring.gpg
	fi
	# Suite bookworm : CrowdSec ne publie pas de suite trixie (vérifié le
	# 2026-12-09) ; les paquets sont des binaires autonomes.
	echo "deb [signed-by=/usr/share/keyrings/crowdsec-archive-keyring.gpg] https://packagecloud.io/crowdsec/crowdsec/debian bookworm main" \
		> /etc/apt/sources.list.d/crowdsec.list
	apt_attendre update -qq
fi
apt_attendre install -y -qq crowdsec crowdsec-firewall-bouncer-nftables >/dev/null
cscli hub update >/dev/null 2>&1 || true
cscli collections install crowdsecurity/ssh >/dev/null 2>&1 || true
BOUNCER_CONFIG=/etc/crowdsec/bouncers/crowdsec-firewall-bouncer.yaml
[ -f "$BOUNCER_CONFIG" ] || BOUNCER_CONFIG=/etc/crowdsec-firewall-bouncer/bouncers.yaml
[ -f "$BOUNCER_CONFIG" ] || die "configuration du bouncer introuvable"
# La clé du bouncer n'est montrée qu'à sa création : on la relit dans sa
# configuration lors des passages suivants, et seulement si elle en a l'air.
# Lecture par awk : une lecture « sed … p » peut rendre vide par erreur sur une
# machine chargée (stacks/common/lib.sh, env_ligne) — une clé crue absente en
# ferait créer une autre à chaque passage.
# valeur_yaml FICHIER CHAMP : valeur du premier « champ: valeur » du fichier.
valeur_yaml() { awk -v champ="$2" 'index($0, champ ":") == 1 { sub("^" champ ":[[:space:]]*", ""); print; exit }' "$1" 2>/dev/null; }
BOUNCER_KEY=$(valeur_yaml "$BOUNCER_CONFIG" api_key || true)
if ! [[ ${BOUNCER_KEY:-} =~ ^[A-Za-z0-9+/=_-]{20,}$ ]]; then
	BOUNCER_KEY=$(cscli bouncers add vm-bouncer -o raw)
fi
[[ $BOUNCER_KEY =~ ^[A-Za-z0-9+/=_-]{20,}$ ]] || die "cscli n'a pas rendu de clé de bouncer"
sed -i "s#^api_key:.*#api_key: $BOUNCER_KEY#" "$BOUNCER_CONFIG"
# Jamais soupçonnés : l'hôte (ses deux adresses de passerelle), la supervision
# (ses sondes), la VM du VPN (ses deux adresses : NetBird et les noms internes
# y font passer tous leurs utilisateurs) et les pairs du VPN. Un faux positif à
# leur égard couperait l'infrastructure d'elle-même. Les adresses viennent de
# role.sh (FIDFH_CROWDSEC_BLANCS), elles-mêmes de stacks/common/lib.sh.
blancs=(10.10.0.1 10.30.0.1)
for ip in ${FIDFH_CROWDSEC_BLANCS:-}; do
	[[ $ip =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || die "FIDFH_CROWDSEC_BLANCS : adresse IPv4 attendue (lu : $ip)"
	blancs+=("$ip")
done
{
	# Champs d'une liste blanche CrowdSec (documentation officielle, « Whitelist
	# format ») : « reason », obligatoire, puis « ip » (adresses seules),
	# « cidr » (plages, obligatoirement « adresse/préfixe ») ou « expression ».
	# Le passage du 2026-12-11 avait écrit « reasoning » et « ips » : l'agent a
	# refusé sa configuration et n'a plus démarré ; une adresse seule sous
	# « cidr » est refusée aussi (« no '/' »).
	echo "name: fidfh/reseaux"
	echo "description: \"Réseaux de l infrastructure et pairs du VPN : jamais soupçonnés\""
	echo "whitelist:"
	echo "  reason: \"Réseau de l infrastructure ou pair du VPN\""
	echo "  ip:"
	for ip in "${blancs[@]}"; do
		echo "    - $ip"
	done
	echo "  cidr:"
	echo "    - 100.64.0.0/10"
} > /etc/crowdsec/parsers/s02-enrich/fidfh-reseaux.yaml
# La configuration est contrôlée avant le redémarrage : un fichier refusé
# arrête ici, au lieu de laisser l'agent dans une boucle de redémarrage.
if ! crowdsec -c /etc/crowdsec/config.yaml -t -error >/dev/null 2>/tmp/fidfh-crowdsec-test.txt; then
	rm -f /etc/crowdsec/parsers/s02-enrich/fidfh-reseaux.yaml
	die "configuration CrowdSec refusée : $(head -n 3 /tmp/fidfh-crowdsec-test.txt)"
fi
rm -f /tmp/fidfh-crowdsec-test.txt
# L'agent lit le journal des conteneurs par le démon Docker (proxy : journal
# d'accès de Caddy) : il démarre après lui, sans quoi son premier essai
# échoue au démarrage de la VM et il ne revient qu'une minute plus tard.
mkdir -p /etc/systemd/system/crowdsec.service.d
cat > /etc/systemd/system/crowdsec.service.d/10-docker.conf <<'CONF'
[Unit]
Wants=docker.service
After=docker.service
CONF
systemctl daemon-reload
systemctl enable crowdsec >/dev/null 2>&1 || true
systemctl restart crowdsec
systemctl enable crowdsec-firewall-bouncer >/dev/null 2>&1 || true
systemctl restart crowdsec-firewall-bouncer
systemctl is-active crowdsec >/dev/null || die "l'agent CrowdSec ne tourne pas"
systemctl is-active crowdsec-firewall-bouncer >/dev/null || die "le bouncer CrowdSec ne tourne pas"
# Les contrôleurs lisent une sortie capturée, pas un tube : avec « pipefail »,
# un « cmd | grep -q » qui trouve tôt sa ligne ferme le tube et fait mourir la
# commande en SIGPIPE (code 141), prise pour un contrôle en échec.
cscli bouncers list >/tmp/fidfh-bouncers.txt 2>/dev/null || true
/usr/bin/grep -q vm-bouncer /tmp/fidfh-bouncers.txt || die "bouncer vm-bouncer absent"
rm -f /tmp/fidfh-bouncers.txt
echo "  agent actif, bouncer nftables branché (vm-bouncer)"

etape "node_exporter (9100) : réservé à la supervision par le pare-feu"
systemctl enable prometheus-node-exporter >/dev/null 2>&1 || true
systemctl restart prometheus-node-exporter
# Le service est déclaré « simple » : le redémarrage rend la main avant que le
# port soit lié. La socket est attendue (jusqu'à 20 s), pas supposée.
n=0
until /usr/bin/grep -q ':9100 ' < <(ss -ltn); do
	n=$((n + 1))
	[ "$n" -lt 10 ] || die "node_exporter n'écoute pas sur 9100 : $(systemctl is-active prometheus-node-exporter)"
	sleep 2
done
echo "  actif"

etape "Mises à jour de sécurité automatiques"
cat > /etc/apt/apt.conf.d/52-fidfh-unattended <<'CONF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
Unattended-Upgrade::Remove-Unused-Dependencies "true";
CONF
systemctl enable unattended-upgrades >/dev/null 2>&1 || true
echo "  actives"

etape "auditd : règles minimales (identité, sudo, sshd)"
cat > /etc/audit/rules.d/60-fidfh.rules <<'CONF'
-w /etc/passwd -p wa -k identite
-w /etc/group -p wa -k identite
-w /etc/shadow -p wa -k identite
-w /etc/sudoers -p wa -k sudo
-w /etc/ssh/sshd_config -p wa -k sshd
CONF
augenrules --load >/dev/null 2>&1 || true
systemctl enable auditd >/dev/null 2>&1 || true
# auditd refuse un « systemctl restart » (RefuseManualStop) : les règles sont
# chargées dans le démon qui tourne, c'est le résultat qui compte.
regles_audit=$(auditctl -l 2>/dev/null || true)
/usr/bin/grep -q 'identite' <<< "$regles_audit" || die "règles d'audit non chargées"
echo "  actif"

etape "Contrôles"
regles_nft=$(nft list table inet fidfh 2>/dev/null || true)
/usr/bin/grep -q 'policy drop' <<< "$regles_nft" || die "politique d'entrée non en refus"
# Le transit est en refus par défaut lui aussi : sans lui, une VM à deux cartes
# fait passer la DMZ vers l'interne (vu le 2026-12-10 sur la VM du VPN).
/usr/bin/grep -A1 'chain publies' <<< "$regles_nft" | /usr/bin/grep -q 'policy drop' || die "politique de transit non en refus"
[ "$(systemctl is-active nftables)" = active ] || die "le service nftables n'est pas actif : les règles ne reviendraient pas au démarrage"
config_sshd=$(sshd -T)
/usr/bin/grep -Eq '^passwordauthentication no$' <<< "$config_sshd" || die "sshd accepte encore les mots de passe"
/usr/bin/grep -Eq '^permitrootlogin no$' <<< "$config_sshd" || die "sshd accepte encore root"
/usr/bin/grep -Eq '^kbdinteractiveauthentication no$' <<< "$config_sshd" || die "sshd accepte encore l'authentification interactive"
systemctl is-active fail2ban >/dev/null || die "fail2ban inactif"
systemctl is-active crowdsec >/dev/null || die "CrowdSec inactif"
systemctl is-enabled nftables >/dev/null 2>&1 || die "nftables n'est pas activé au démarrage"
systemctl stop fidfh-nft-secours.timer >/dev/null 2>&1 || true
echo "  nftables, sshd, fail2ban, CrowdSec, node_exporter : conformes"
echo "== durcissement terminé"
