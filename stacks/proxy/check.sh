#!/usr/bin/env bash
#
# Proxy de la DMZ — contrôles, en root DANS la VM (rôle « proxy »), sans rien
# modifier. Sort en erreur si un contrôle échoue.

. /opt/fidfh/common/lib.sh

# Autorité locale : les contrôles présentent sa racine (aucune vérification
# désactivée : sans elle, un « OK » ne prouverait rien).
if [ "$(env_get TLS_MODE)" = interne ]; then
	export FIDFH_CACERT=/opt/fidfh/common/ca-root.crt
fi

etat=$(compose_ps | python3 -c '
import json, sys
bruts = sys.stdin.read().strip()
try:
	d = json.loads(bruts)
	d = [d] if isinstance(d, dict) else d
except json.JSONDecodeError:
	d = [json.loads(l) for l in bruts.splitlines() if l.strip()]
print(",".join(sorted(c.get("Service", "?") for c in d if c.get("State") != "running" or c.get("Health") in ("starting", "unhealthy"))))
' 2>/dev/null)
[ -z "$etat" ] && ok "conteneur sain" || ko "conteneur non sain : $etat"
docker compose exec -T caddy caddy validate --config /etc/caddy/Caddyfile >/dev/null 2>&1 &&
	ok "Caddyfile valide" || ko "Caddyfile refusé"
ss -ltn | /usr/bin/grep -q ':443 ' && ok "écoute 443" || ko "rien n écoute sur 443"
ss -ltn | /usr/bin/grep -q ':80 ' && ok "écoute 80" || ko "rien n écoute sur 80"
# Sans jeton Cloudflare, l'environnement de test sert les noms proxifiés en
# direct (ACCES_DIRECT_CIDRS) : le refus n'y est pas attendu.
acces_direct=$(env_get ACCES_DIRECT_CIDRS)
for paire in "id:keycloak" "extranet:drupal" "formations:frappe" "chat:frappe" "visio:frappe" "sfu:sfu" "vpn:vpn"; do
	nom=$(fidfh_fqdn "${paire%%:*}")
	# Noms servis par Cloudflare (enregistrement proxifié) : id, extranet,
	# formations, chat, visio. Noms directs (sans proxy) : sfu, vpn.
	case "${paire%%:*}" in sfu | vpn) proxifie=0 ;; *) proxifie=1 ;; esac
	code=$(requete "https://$nom/" -o /dev/null -w '%{http_code}' --resolve "$nom:443:127.0.0.1")
	if [ "$code" = 000 ]; then
		ko "$nom : pas de réponse TLS"
	elif [ "$proxifie" = 1 ] && [ -n "$acces_direct" ] && [ "$code" = 403 ]; then
		ko "$nom : refusé (403) alors que l'accès direct est ouvert ($acces_direct)"
	elif [ "$proxifie" = 1 ] && [ -z "$acces_direct" ]; then
		# Avec de vrais certificats, un nom proxifié n'est servi qu'à Cloudflare.
		[ "$code" = 403 ] && ok "$nom : refusé hors Cloudflare (403), nom proxifié" ||
			ko "$nom : servi hors Cloudflare (code $code) : un nom proxifié doit être refusé"
	else
		ok "$nom : TLS servi (code $code, nom direct)"
	fi
done

# Le trajet réel d'un visiteur, quand les certificats sont réels : le nom
# public tel qu'il est résolu partout, par Cloudflare, jusqu'ici. C'est le seul
# contrôle qui voie la règle « Cloudflare seul » du bon côté (vu au rodage :
# elle comparait l'adresse du visiteur, et refusait tout le monde).
if [ "$(env_get TLS_MODE)" = dns-01 ]; then
	nom=$(fidfh_fqdn id)
	code=$(code_http "https://$nom/")
	case "$code" in
	2?? | 3??) ok "$nom par Cloudflare : servi (code $code)" ;;
	*) ko "$nom par Cloudflare : code $code (attendu : une réponse du service)" ;;
	esac
fi
# --- CrowdSec : le journal d'accès de Caddy est lu -----------------------------
# Le tableau des compteurs d'acquisition a une ligne par source ; les colonnes
# 3 et 4 sont les lignes lues et les lignes analysées (« - » : 0).
compteurs_crowdsec() {
	cscli metrics show acquisition 2>/dev/null |
		awk -F'|' '/docker:/ { l += $3; a += $4 } END { print l + 0, a + 0 }'
}
systemctl is-active crowdsec >/dev/null 2>&1 && ok "agent CrowdSec actif" || ko "agent CrowdSec inactif"
[ -f /etc/crowdsec/acquis.d/caddy.yaml ] && ok "lecture du journal de Caddy déclarée" || ko "lecture du journal de Caddy non déclarée"
cscli collections list -o raw 2>/dev/null | /usr/bin/grep -q 'crowdsecurity/caddy' &&
	ok "scénarios HTTP du hub installés (crowdsecurity/caddy)" || ko "scénarios HTTP du hub absents"
# Contrôle réel : une requête de plus doit être lue, puis analysée.
nom=$(fidfh_fqdn id)
read -r avant_lus avant_analyses <<<"$(compteurs_crowdsec)"
requete "https://$nom/fidfh-essai-journal" --resolve "$nom:443:127.0.0.1"
n=0
until read -r lus analyses <<<"$(compteurs_crowdsec)" && [ "$lus" -gt "$avant_lus" ] && [ "$analyses" -gt "$avant_analyses" ]; do
	n=$((n + 1))
	[ "$n" -lt 8 ] || break
	sleep 2
done
if [ "$n" -lt 8 ]; then
	ok "requête d'essai lue et analysée par CrowdSec ($lus lue, $analyses analysée)"
else
	ko "la requête d'essai n est pas lue ni analysée par CrowdSec (lues : $avant_lus → $lus, analysées : $avant_analyses → $analyses)"
fi
# --- Décisions de CrowdSec appliquées par Caddy ---------------------------------
# Ce qui arrive par Cloudflare vient des adresses de Cloudflare : seul Caddy
# connaît l'adresse réelle du visiteur. La liste qu'il sert (fragment importé
# par le Caddyfile) doit être celle des décisions actives, au minuteur près.
systemctl is-active fidfh-interdits.timer >/dev/null 2>&1 &&
	ok "minuteur des décisions CrowdSec actif (fidfh-interdits.timer)" ||
	ko "minuteur des décisions CrowdSec inactif (fidfh-interdits.timer : install.sh)"
/usr/bin/grep -q 'crowdsecurity/http-crawl-non_statics' /etc/crowdsec/simulation.yaml 2>/dev/null &&
	ok "scénario de parcours en simulation (alertes sans interdiction : bureau Frappe)" ||
	ko "scénario de parcours « http-crawl-non_statics » hors simulation (install.sh : cscli simulation enable)"
# Les deux listes sont lues et rangées sans « sed » : une lecture « sed … p »
# peut rendre vide par erreur sur une machine chargée (stacks/common/lib.sh,
# env_ligne), et la liste servie paraissait alors différente des décisions.
en_liste() { bash crowdsec-interdits.sh --liste | tr ' ' '\n' | awk 'NF' | sort | paste -sd' ' -; }
servie() { awk 'index($0, "@interdit client_ip ") == 1 { print substr($0, 21) }' conf/interdits.caddy | awk 'NF' | sort | paste -sd' ' -; }
n=0
until [ "$(en_liste)" = "$(servie)" ]; do
	n=$((n + 1))
	[ "$n" -lt 10 ] || break
	sleep 10
done
if [ "$n" -lt 10 ]; then
	ok "liste servie par Caddy = décisions de CrowdSec actives ($(servie | wc -w) adresse(s) ; Caddyfile valide : $(docker compose exec -T caddy caddy validate --config /etc/caddy/Caddyfile >/dev/null 2>&1 && echo oui || echo non))"
else
	ko "la liste servie par Caddy (« $(servie) ») n est pas celle des décisions (« $(en_liste) ») : relancer install.sh (journal : systemctl status fidfh-interdits)"
fi
fidfh_resume
