#!/usr/bin/env bash
#
# FIDFH — déploie ou met à jour toutes les machines, dans l'ordre de leurs
# dépendances, en root sur l'hôte Proxmox.
#
#   scripts/role-tout.sh <test|prod> [--arriere-plan]
#
# L'ordre compte : keycloak et sfu génèrent les secrets que frappe lit, vpn
# ceux que frappe-int, drupal-int et monitoring lisent. Une machine qui échoue
# n'arrête pas les autres ; le bilan final liste les échecs et le script sort
# en erreur s'il y en a un.
#
# --arriere-plan : détache le travail (il survit à une coupure de SSH) ; le
# journal est dans /root/fidfh/logs/tout-<environnement>.log, celui de chaque
# machine dans /root/fidfh/logs/<rôle>-<environnement>.log.
#
# Les VM manquantes sont créées par role.sh (≈ 10 min chacune, l'une après
# l'autre) ; pour les créer en parallèle, voir scripts/factory/vm-create.sh.

set -uo pipefail

[ "$(id -u)" = 0 ] || { echo "erreur : à lancer en root sur l'hôte Proxmox" >&2; exit 1; }

ENV=${1:-}
ARRIERE=${2:-}
[ "$ENV" = test ] || [ "$ENV" = prod ] || { echo "usage : $0 <test|prod> [--arriere-plan]" >&2; exit 2; }
[ -z "$ARRIERE" ] || [ "$ARRIERE" = "--arriere-plan" ] || { echo "argument inconnu : $ARRIERE" >&2; exit 2; }

REPO_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
ORDRE=(keycloak proxy sfu frappe drupal vpn frappe-int drupal-int monitoring)
# La machine de test du VPN — un appareil inscrit, pour la batterie — vient en
# dernier : elle lit la clé de mise en route que la pile « vpn » exporte pour
# elle. Elle n'existe qu'en test.
if [ "$ENV" = test ]; then
	ORDRE+=(poste)
fi

if [ "$ARRIERE" = "--arriere-plan" ]; then
	mkdir -p /root/fidfh/logs
	journal="/root/fidfh/logs/tout-$ENV.log"
	setsid nohup bash "$0" "$ENV" >"$journal" 2>&1 </dev/null &
	echo "lancé en arrière-plan ($ENV) ; journal : $journal"
	exit 0
fi

echo "== $(date '+%H:%M:%S') déploiement de toutes les machines ($ENV)"
echecs=()
for role in "${ORDRE[@]}"; do
	echo
	echo "######## $role ($ENV) — $(date '+%H:%M:%S')"
	if bash "$REPO_DIR/scripts/role.sh" "$role" "$ENV"; then
		echo "######## $role : OK"
	else
		echo "######## $role : ECHEC (voir /root/fidfh/logs/$role-$ENV.log s'il a été lancé en arrière-plan)"
		echecs+=("$role")
	fi
done

echo
echo "== $(date '+%H:%M:%S') bilan"
if [ "${#echecs[@]}" -eq 0 ]; then
	echo "TOUT OK : ${ORDRE[*]}"
else
	echo "ECHECS : ${echecs[*]}"
	echo "TOUT ECHEC"
	exit 1
fi
