#!/usr/bin/env bash
#
# Proxy de la DMZ — décisions de CrowdSec appliquées par Caddy.
#
# Lancé chaque minute par systemd (fidfh-interdits.timer), en root dans la VM.
#
# Le bouncer nftables de CrowdSec bloque une adresse interdite au pare-feu de
# la VM : efficace pour le trafic direct (sfu, vpn : leurs noms ne passent pas
# par Cloudflare), sans effet sur ce qui arrive par Cloudflare — les paquets
# viennent alors des adresses de Cloudflare, jamais de celle du visiteur.
# Caddy, lui, connaît l'adresse réelle du visiteur (client_ip_headers, lu par
# les plages de Cloudflare seules) : les adresses qui ont une décision
# d'interdiction active sont écrites dans un fragment de configuration
# (conf/interdits.caddy) que le Caddyfile importe, et il répond 403 à chacune
# de leurs requêtes, sur tous les noms du joker.
#
# Le fragment n'est réécrit, et Caddy rechargé, que si la liste change. Une
# liste illisible ne change rien ; un fragment refusé par Caddy (validate)
# n'est jamais chargé. Une décision levée disparaît au passage suivant.
#
# Aucun secret lu ni affiché.
#
#   crowdsec-interdits.sh           écrit la liste, recharge Caddy si elle a changé
#   crowdsec-interdits.sh --liste   n'écrit que les adresses (contrôles)

set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")" || exit 1
FRAGMENT=conf/interdits.caddy
umask 022

# Adresses (ou plages) qui ont une décision d'interdiction active. La sortie de
# cscli est une liste d'alertes, chacune portant ses décisions (CrowdSec 1.8.3).
# Les alertes en simulation n'ont pas de décision ; une sortie illisible ne
# change rien.
interdits=$(cscli decisions list -o json 2>/dev/null | python3 -c '
import ipaddress, json, sys
try:
    alertes = json.load(sys.stdin)
except ValueError:
    sys.exit(3)
if not isinstance(alertes, list):
    sys.exit(3)
adresses = set()
for alerte in alertes:
    for decision in alerte.get("decisions") or []:
        if decision.get("simulated") or decision.get("type") != "ban":
            continue
        if decision.get("scope") not in ("Ip", "Range"):
            continue
        valeur = (decision.get("value") or "").strip()
        try:
            reseau = ipaddress.ip_network(valeur, strict=False)
        except ValueError:
            continue
        adresses.add(str(reseau) if reseau.num_addresses > 1 else str(reseau.network_address))
print(" ".join(sorted(adresses)))
') || exit 0
[ "${1:-}" != --liste ] || { echo "$interdits"; exit 0; }

{
	echo "# Écrit par crowdsec-interdits.sh (timer fidfh-interdits) : ne rien y écrire."
	if [ -n "$interdits" ]; then
		echo "# Adresses ayant une décision d interdiction de CrowdSec."
		echo "@interdit client_ip $interdits"
		echo "handle @interdit {"
		echo "	respond 403"
		echo "}"
	fi
} > "$FRAGMENT.nouveau"

if cmp -s "$FRAGMENT.nouveau" "$FRAGMENT"; then
	rm -f "$FRAGMENT.nouveau"
	exit 0
fi
[ ! -f "$FRAGMENT" ] || cp -p "$FRAGMENT" "$FRAGMENT.ancien"
mv -f "$FRAGMENT.nouveau" "$FRAGMENT"

# La configuration est contrôlée avant son rechargement : un fragment refusé
# ne remplace jamais la liste en service.
if docker compose exec -T caddy caddy validate --config /etc/caddy/Caddyfile >/dev/null 2>&1 &&
	docker compose exec -T caddy caddy reload --config /etc/caddy/Caddyfile >/dev/null 2>&1; then
	rm -f "$FRAGMENT.ancien"
	echo "$(date '+%H:%M:%S') : liste chargée par Caddy — $(wc -w <<< "$interdits") adresse(s) interdite(s)"
else
	[ ! -f "$FRAGMENT.ancien" ] || mv -f "$FRAGMENT.ancien" "$FRAGMENT"
	echo "ERREUR : fragment refusé par Caddy, la liste en service est inchangée" >&2
	exit 1
fi
