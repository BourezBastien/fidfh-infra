#!/usr/bin/env bash
#
# FIDFH — traductions de ports de l'hôte Proxmox (adresse publique → VM).
#
#   scripts/host-nat.sh <test|prod> [plan]
#
# Rendus joignables depuis Internet, et écrits pour le prochain démarrage :
#   80/tcp, 443/tcp, 443/udp  → proxy de la DMZ (HTTP, HTTPS, HTTP/3)
#   40000-40003/udp           → SFU de la visio (flux média)
# Les anciennes traductions vers des VM disparues sont retirées.
#
# Sans effet sur l'accès à l'hôte lui-même (SSH, interface Proxmox) : seules
# les chaînes de traduction (nat) sont touchées, jamais les chaînes d'entrée.
# La règle de filtrage entre zones (aucune connexion nouvelle de la DMZ vers
# l'interne) reste celle de /etc/network/interfaces.
#
#   plan : montrer les règles, sans rien changer.
#
# L'adresse de l'hôte n'est jamais destination : rien ici ne peut couper
# l'accès à l'hôte. Le fichier /etc/network/interfaces est recopié avant
# modification, puis relu par ifquery (analyse seule) : en cas d'erreur de
# syntaxe, l'original est remis.

set -euo pipefail

[ "$(id -u)" = 0 ] || { echo "erreur : à lancer en root sur l'hôte Proxmox" >&2; exit 1; }
die() { echo "erreur : $*" >&2; exit 1; }

ENV=${1:-}
MODE=${2:-appliquer}
[ "$ENV" = test ] || [ "$ENV" = prod ] || die "usage : $0 <test|prod> [plan]"

REPO_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
export FIDFH_ENV="$ENV"
# shellcheck disable=SC1091
. "$REPO_DIR/stacks/common/lib.sh"

PROXY=$(fidfh_ip proxy)
SFU=$(fidfh_ip sfu)
IFACE_PUBLIQUE=$(ip -o -4 route show default | awk '{print $5; exit}')
[ -n "$IFACE_PUBLIQUE" ] || die "interface de la route par défaut introuvable"
INTERFACES=/etc/network/interfaces

# Une règle par ligne : « protocole port destination ».
regles() {
	cat <<REGLES
tcp 80 $PROXY:80
tcp 443 $PROXY:443
udp 443 $PROXY:443
udp 40000:40003 $SFU:40000-40003
REGLES
}

appliquer_regles() {
	local proto port cible
	# Chaîne dédiée : reprendre le script ne cumule rien.
	iptables -t nat -N FIDFH_DNAT 2>/dev/null || true
	iptables -t nat -F FIDFH_DNAT
	while read -r proto port cible; do
		iptables -t nat -A FIDFH_DNAT -i "$IFACE_PUBLIQUE" -p "$proto" --dport "$port" -j DNAT --to-destination "$cible"
	done < <(regles)
	# En tête de PREROUTING : ces règles l'emportent sur toute ancienne.
	iptables -t nat -C PREROUTING -i "$IFACE_PUBLIQUE" -j FIDFH_DNAT 2>/dev/null ||
		iptables -t nat -I PREROUTING 1 -i "$IFACE_PUBLIQUE" -j FIDFH_DNAT
}

# Retire les traductions restées vers des VM qui n'existent plus (adresses
# des anciennes machines, hors table actuelle) : règle par règle, par son numéro.
# Les numéros comptent les règles seules : la ligne de politique (-P) que
# liste aussi « -S » n'en est pas une. Une recherche vide n'est pas une erreur.
retirer_anciennes() {
	local numero
	while true; do
		numero=$(iptables -t nat -S PREROUTING | /usr/bin/grep -v -- '^-P' |
			/usr/bin/grep -n -- '--to-destination' |
			/usr/bin/grep -v 'FIDFH_DNAT' |
			/usr/bin/grep -vE -- "--to-destination ($PROXY|$SFU):" | head -n 1 | cut -d: -f1 || true)
		[ -n "$numero" ] || break
		iptables -t nat -D PREROUTING "$numero"
	done
}

if [ "$MODE" = plan ]; then
	echo "Interface publique : $IFACE_PUBLIQUE"
	regles | awk '{printf "  %s %s → %s\n", $1, $2, $3}'
	iptables -t nat -S PREROUTING | sed 's/^/  actuel : /'
	exit 0
fi

echo "== Traductions de ports ($ENV) sur $IFACE_PUBLIQUE"
appliquer_regles
retirer_anciennes

# --- Écriture pour le prochain démarrage --------------------------------------
[ -f "$INTERFACES" ] || die "$INTERFACES introuvable"

# La commande d'un seul post-up (chaque post-up n'admet qu'une commande) :
# recréer la chaîne, la remplir, placer le renvoi en tête de PREROUTING. Ses
# valeurs viennent de la table des machines et du nom de l'interface.
commande="iptables -t nat -N FIDFH_DNAT 2>/dev/null; iptables -t nat -F FIDFH_DNAT;"
while read -r proto port cible; do
	commande+=" iptables -t nat -A FIDFH_DNAT -i $IFACE_PUBLIQUE -p $proto --dport $port -j DNAT --to-destination $cible;"
done < <(regles)
commande+=" iptables -t nat -I PREROUTING 1 -i $IFACE_PUBLIQUE -j FIDFH_DNAT;"
printf '%s\n' "$commande" | sh -n || die "commande de traduction mal formée : rien n'est écrit"

cp -p "$INTERFACES" "$INTERFACES.avant-fidfh-$(date +%Y%m%d-%H%M%S)"
{
	# Le fichier sans les traductions de destination (les siennes et les
	# anciennes), ni leurs titres, ni le bloc FIDFH d'un passage précédent.
	# Rien à retirer n'est pas une erreur : le fichier passe tel quel. Le titre
	# de l'ancienne section de traductions part avec ses règles.
	{ /usr/bin/grep -vE '^[[:space:]]*(post-up|post-down)[[:space:]].*(-t nat -[AD] PREROUTING|-j DNAT)|^# [12]\. Ports |^# --- REDIRECTION DU TRAFIC ENTRANT' "$INTERFACES" || true; } |
		awk '/^# --- FIDFH : traductions de ports/ { sauter = 1 } /^# --- fin FIDFH/ { sauter = 0; next } !sauter'
	echo '# --- FIDFH : traductions de ports (scripts/host-nat.sh <test|prod>) ---'
	printf "post-up sh -c '%s'\n" "$commande"
	echo '# --- fin FIDFH ---'
} > "$INTERFACES.nouveau"

# Analyse seule, sur le fichier proposé : le réseau n'est pas rechargé (une
# erreur de syntaxe ne doit se découvrir qu'ici, jamais au prochain démarrage).
# ifquery exige soit une liste d'interfaces, soit « -a » (toutes celles du
# fichier) ; il rend 90 s'il n'a ni l'un ni l'autre.
if command -v ifquery >/dev/null 2>&1; then
	ifquery -a -i "$INTERFACES.nouveau" --format=json >/dev/null 2>&1 ||
		die "syntaxe refusée par ifquery : $INTERFACES n'est pas modifié (voir $INTERFACES.nouveau)"
fi
grep -qE '^iface .*' "$INTERFACES.nouveau" || die "aucune interface dans le fichier proposé : $INTERFACES n'est pas modifié"
cat "$INTERFACES.nouveau" > "$INTERFACES"
rm -f "$INTERFACES.nouveau"
echo "  règles appliquées ; $INTERFACES mis à jour pour le prochain démarrage (analyse ifquery : OK)"
iptables -t nat -S FIDFH_DNAT | sed 's/^/  /'
