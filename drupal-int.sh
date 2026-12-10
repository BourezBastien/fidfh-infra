#!/usr/bin/env bash
#
# FIDFH — la machine « drupal-int » : l'intranet (Open Intranet) des équipes,
# réservé au VPN. Crée la VM si elle manque (Debian 13 chiffré, déverrouillée
# par le Tang de l'hôte), la durcit, installe la pile et la contrôle. Relancée,
# met à jour.
#
# Sur l'hôte Proxmox, en root, deux lignes (télécharger, puis lancer) :
#   curl -fsSL -o /tmp/drupal-int.sh https://raw.githubusercontent.com/BourezBastien/fidfh-infra/main/drupal-int.sh
#   bash /tmp/drupal-int.sh
#
# Argument facultatif : « test » (machines et noms de test, par défaut) ou
# « prod ». Après vpn.sh (elle génère le secret qu'elle lit).

set -euo pipefail

[ "$(id -u)" = 0 ] || { echo "erreur : à lancer en root sur l'hôte Proxmox (sudo bash /tmp/drupal-int.sh)" >&2; exit 1; }
ROLE=drupal-int
DEPOT=/root/fidfh/fidfh-infra

# Le dépôt public (aucun secret n'y figure) : cloné une fois, mis à jour ensuite.
if [ ! -d "$DEPOT/.git" ]; then
	mkdir -p /root/fidfh && chmod 700 /root/fidfh
	git clone --quiet https://github.com/BourezBastien/fidfh-infra.git "$DEPOT"
else
	git -C "$DEPOT" pull --quiet --ff-only
fi

exec bash "$DEPOT/scripts/role.sh" "$ROLE" "${1:-test}"
