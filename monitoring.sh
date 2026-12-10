#!/usr/bin/env bash
#
# FIDFH — la machine « monitoring » : la supervision (Prometheus, Grafana,
# Alertmanager), réservée au VPN. Crée la VM si elle manque (Debian 13
# chiffré, déverrouillée par le Tang de l'hôte), la durcit, installe la pile et
# la contrôle. Relancée, met à jour.
#
# Sur l'hôte Proxmox, en root, deux lignes (télécharger, puis lancer) :
#   curl -fsSL -o /tmp/monitoring.sh https://raw.githubusercontent.com/BourezBastien/fidfh-infra/main/monitoring.sh
#   bash /tmp/monitoring.sh
#
# Argument facultatif : « test » (machines et noms de test, par défaut) ou
# « prod ». En dernier : elle contrôle toutes les autres machines.

set -euo pipefail

[ "$(id -u)" = 0 ] || { echo "erreur : à lancer en root sur l'hôte Proxmox (sudo bash /tmp/monitoring.sh)" >&2; exit 1; }
ROLE=monitoring
DEPOT=/root/fidfh/fidfh-infra

# Le dépôt public (aucun secret n'y figure) : cloné une fois, mis à jour ensuite.
if [ ! -d "$DEPOT/.git" ]; then
	mkdir -p /root/fidfh && chmod 700 /root/fidfh
	git clone --quiet https://github.com/BourezBastien/fidfh-infra.git "$DEPOT"
else
	git -C "$DEPOT" pull --quiet --ff-only
fi

exec bash "$DEPOT/scripts/role.sh" "$ROLE" "${1:-test}"
