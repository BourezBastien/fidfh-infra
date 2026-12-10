#!/usr/bin/env bash
#
# FIDFH — la machine « sfu » : le serveur du flux vidéo de la visio publique
# (Suite Meet ; UDP 40000 à 40003). Crée la VM si elle manque (Debian 13
# chiffré, déverrouillée par le Tang de l'hôte), la durcit, installe la pile et
# la contrôle. Relancée, met à jour.
#
# Sur l'hôte Proxmox, en root, deux lignes (télécharger, puis lancer) :
#   curl -fsSL -o /tmp/sfu.sh https://raw.githubusercontent.com/BourezBastien/fidfh-infra/main/sfu.sh
#   bash /tmp/sfu.sh
#
# Argument facultatif : « test » (machines et noms de test, par défaut) ou
# « prod ». Avant frappe.sh (elle génère le secret que la visio lit).

set -euo pipefail

[ "$(id -u)" = 0 ] || { echo "erreur : à lancer en root sur l'hôte Proxmox (sudo bash /tmp/sfu.sh)" >&2; exit 1; }
ROLE=sfu
DEPOT=/root/fidfh/fidfh-infra

# Le dépôt public (aucun secret n'y figure) : cloné une fois, mis à jour ensuite.
if [ ! -d "$DEPOT/.git" ]; then
	mkdir -p /root/fidfh && chmod 700 /root/fidfh
	git clone --quiet https://github.com/BourezBastien/fidfh-infra.git "$DEPOT"
else
	git -C "$DEPOT" pull --quiet --ff-only
fi

exec bash "$DEPOT/scripts/role.sh" "$ROLE" "${1:-test}"
