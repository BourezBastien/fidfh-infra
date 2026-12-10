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
fidfh_resume
