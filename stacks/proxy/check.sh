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
# Caddy, configuration en service : la directive timeouts (lecture en pause une
# journée) précède chaque inverseur en h2c — le gRPC de NetBird. Sans elle,
# Caddy ≥ 2.11 coupe un corps de requête muet depuis une minute : chaque flux
# tombait à 60,0 s (vu au rodage). Les routes se suivent dans l'ordre du
# Caddyfile ; un délai lu dans une route, ou dans une route qui l'entoure, vaut
# pour celles qui suivent.
flux_gRPC=$(docker compose exec -T caddy cat /config/caddy/autosave.json </dev/null | python3 -c '
import json, sys

vus = []
def parcourir(routes, delai):
    for r in routes or []:
        for h in r.get("handle") or []:
            if h.get("handler") == "timeouts":
                delai = max(delai, h.get("read_timeout") or 0)
            if h.get("handler") == "reverse_proxy" and "h2c" in ((h.get("transport") or {}).get("versions") or []):
                vus.append(delai > 0)
            if h.get("handler") == "subroute":
                parcourir(h.get("routes"), delai)
try:
    d = json.load(sys.stdin)
    for s in d["apps"]["http"]["servers"].values():
        parcourir(s.get("routes"), 0)
except ValueError:
    print("illisible")
else:
    print("oui" if vus and all(vus) else "non")
' 2>/dev/null || echo "sans-réponse")
[ "$flux_gRPC" = oui ] && ok "flux gRPC : délai de lecture posé avant chaque inverseur en h2c (Caddy en service)" ||
	ko "flux gRPC : un inverseur en h2c n est pas précédé de la directive timeouts ($flux_gRPC)"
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

# Le nom public du VPN, vu d'aucune source d'administration : le demandeur
# est ici la VM du proxy elle-même (127.0.0.1). Un appareil NetBird doit
# pouvoir s'inscrire et tenir son tunnel de partout : ses routes gRPC
# répondent (le refus d'une requête sans jeton vient du service, en HTTP 200).
# Le tableau de bord et l'API de gestion de NetBird ne répondent qu'aux
# sources d'administration de la pile « vpn » : 404 ailleurs. Pour l'API, la
# route demandée existe (401 sans jeton, servie) : son 404 dit le refus de
# l'écouteur, non une route inconnue de NetBird. La console de Keycloak
# Interne est refusée (403) ; sa porte de connexion reste ouverte (302).
nom=$(fidfh_fqdn vpn)
for paire in "/:404" "/api/users:404" "/auth/admin/:403" "/auth/:302"; do
	code=$(requete "https://$nom${paire%:*}" -o /dev/null -w '%{http_code}' --resolve "$nom:443:127.0.0.1")
	[ "$code" = "${paire##*:}" ] &&
		ok "$nom${paire%:*} hors administration : code $code (attendu)" ||
		ko "$nom${paire%:*} hors administration : attendu « ${paire##*:} », obtenu « $code »"
done
for service in management.ManagementService/Sync signalexchange.SignalExchange/Send; do
	code=$(requete "https://$nom/$service" -o /dev/null -w '%{http_code}' --http2 \
		-H 'content-type: application/grpc' -H 'te: trailers' -X POST --resolve "$nom:443:127.0.0.1")
	[ "$code" = 200 ] && ok "$nom : route gRPC de ${service%%/*} ouverte (refus sans jeton = 200)" ||
		ko "$nom : route gRPC de ${service%%/*}, attendu « 200 », obtenu « $code »"
done
# Les sources d'administration en .env portent l'adresse que le pare-feu de
# l'hôte admet vers SSH et sa console — role.sh la transmet (FIDFH_ADMIN_IP,
# par l'environnement). Un premier passage l'a écrite sans elle, lue dans le
# .env au lieu de l'environnement : la console en restait fermée à
# l'administrateur. Hors d'une commande de machine, rien à comparer.
if [ -n "${FIDFH_ADMIN_IP:-}" ]; then
	case " $(env_get KEYCLOAK_ADMIN_CIDRS) " in
	*" ${FIDFH_ADMIN_IP}/32 "*)
		ok "sources d'administration : l'adresse de l'hôte (${FIDFH_ADMIN_IP}) y figure (console de Keycloak Public)" ;;
	*)
		ko "sources d'administration : l'adresse de l'hôte (${FIDFH_ADMIN_IP}) manque de KEYCLOAK_ADMIN_CIDRS : relancer la commande de la machine" ;;
	esac
fi

# Le trajet réel d'un visiteur, quand les certificats sont réels : le nom
# public tel qu'il est résolu partout, par Cloudflare, jusqu'ici. C'est le seul
# contrôle qui voie la règle « Cloudflare seul » du bon côté (vu au rodage :
# elle comparait l'adresse du visiteur, et refusait tout le monde).
# Ce trajet ne mène ici que si les traductions de ports de l'hôte pointent cet
# environnement : dans l'autre, la réponse (404 du bloc fourre-tout) vient de
# l'autre inverseur. En production non encore basculée, c'est signalé sans
# faire échouer le rôle ; le contrôle se rejoue après la bascule
# (bash /opt/fidfh/proxy/check.sh). En test publié, un autre code reste un
# échec : le nom y est censé mener ici.
avertissement() { echo "  ATTENTION  $*" >&2; }
if [ "$(env_get TLS_MODE)" = dns-01 ]; then
	nom=$(fidfh_fqdn id)
	code=$(code_http "https://$nom/")
	case "$code" in
	2?? | 3??) ok "$nom par Cloudflare : servi (code $code)" ;;
	404)
		if [ "$FIDFH_ENV" = prod ]; then
			avertissement "$nom par Cloudflare : code 404 — la réponse vient de l'autre inverseur : les traductions de ports de l'hôte ne pointent pas encore ici (la pile est en service ; le trajet réel se contrôle après la bascule, en rejouant ce check)."
		else
			ko "$nom par Cloudflare : code 404 (attendu : une réponse du service)"
		fi
		;;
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
en_liste() { bash crowdsec-interdits.sh --liste | tr ' ' '\n' | sed '/^$/d' | sort | tr '\n' ' ' | sed 's/ $//'; }
servie() { sed -n 's/^@interdit client_ip //p' conf/interdits.caddy | tr ' ' '\n' | sed '/^$/d' | sort | tr '\n' ' ' | sed 's/ $//'; }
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
