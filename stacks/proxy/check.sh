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
for paire in "id:keycloak" "extranet:drupal" "formations:frappe" "chat:frappe" "visio:frappe" "vpn:vpn"; do
	nom=$(fidfh_fqdn "${paire%%:*}")
	code=$(requete "https://$nom/" -o /dev/null -w '%{http_code}' --resolve "$nom:443:127.0.0.1")
	case "$code" in
	000) ko "$nom : pas de réponse TLS" ;;
	*) ok "$nom : TLS servi (code $code sans Cloudflare : refus attendu pour un nom proxifié)" ;;
	esac
done
fidfh_resume
