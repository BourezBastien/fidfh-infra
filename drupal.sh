#!/usr/bin/env bash
#
# FIDFH — la machine « drupal » : l'extranet (Open Intranet), le portail des
# clients. Crée la VM si elle manque (Debian 13 chiffré, déverrouillée par le
# Tang de l'hôte), la durcit, installe la pile et la contrôle. Relancée, met à
# jour.
#
# Sur l'hôte Proxmox, en root, deux lignes (télécharger, puis lancer) :
#   curl -fsSL -o /tmp/drupal.sh https://raw.githubusercontent.com/BourezBastien/fidfh-infra/main/drupal.sh
#   bash /tmp/drupal.sh
#
# Argument facultatif : « test » (machines et noms de test, par défaut) ou
# « prod ». Après keycloak.sh (elle génère le secret qu'elle lit).

set -euo pipefail

[ "$(id -u)" = 0 ] || { echo "erreur : à lancer en root sur l'hôte Proxmox (sudo bash /tmp/drupal.sh)" >&2; exit 1; }
ROLE=drupal
DEPOT=/root/fidfh/fidfh-infra

# Le dépôt public (aucun secret n'y figure) : cloné une fois, mis à jour ensuite.
if [ ! -d "$DEPOT/.git" ]; then
	mkdir -p /root/fidfh && chmod 700 /root/fidfh
	git clone --quiet https://github.com/BourezBastien/fidfh-infra.git "$DEPOT"
else
	git -C "$DEPOT" pull --quiet --ff-only
fi

exec bash "$DEPOT/scripts/role.sh" "$ROLE" "${1:-test}"
