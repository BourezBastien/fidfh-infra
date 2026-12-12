#!/usr/bin/env bash
#
# Keycloak Public — contrôles, en root DANS la VM (rôle « keycloak »), sans
# rien modifier. Sort en erreur si un contrôle échoue.
#
#   docker compose exec keycloak bash /opt/keycloak/scripts/configure-realm.sh
#
# contrôle à part le contenu du realm ; ici : la pile et l'émetteur.

. /opt/fidfh/common/lib.sh

export FIDFH_A_GARDER=keycloak-config
etat=$(compose_ps | python3 -c '
import json, sys
bruts = sys.stdin.read().strip()
try:
	d = json.loads(bruts)
	d = [d] if isinstance(d, dict) else d
except json.JSONDecodeError:
	d = [json.loads(l) for l in bruts.splitlines() if l.strip()]
print(",".join(sorted(c.get("Service", "?") for c in d if c.get("State") != "running" and c.get("Service") != "keycloak-config")))
' 2>/dev/null)
[ -z "$etat" ] && ok "conteneurs en cours d exécution" || ko "conteneurs arrêtés : $etat"
[ "$(docker inspect -f '{{.State.ExitCode}}' fidfh-keycloak-keycloak-config-1 2>/dev/null)" = 0 ] &&
	ok "keycloak-config terminé sans erreur" || ko "keycloak-config absent ou en échec"
code=$(code_http "http://$FIDFH_IP:8080/realms/$(env_get KEYCLOAK_REALM)/.well-known/openid-configuration")
[ "$code" = 200 ] && ok "émetteur joignable par le proxy (code 200)" || ko "émetteur injoignable (code $code)"
# Le fichier des secrets exportés n'existe que le temps d'une commande de
# machine : role.sh le rapporte sur l'hôte, puis le détruit (écrasé). Entre
# deux commandes, son absence est la règle.
if [ -e /opt/fidfh/.secrets-export.env ]; then
	[ -s /opt/fidfh/.secrets-export.env ] && ok "secrets des clients déclarés (export)" || ko "export des secrets vide"
else
	ok "aucun fichier de relais de secrets entre deux commandes (.secrets-export.env)"
fi
fidfh_resume
