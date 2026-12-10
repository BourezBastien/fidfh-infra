#!/usr/bin/env bash
#
# FIDFH — toutes les machines, dans l'ordre de leurs dépendances : keycloak,
# proxy, sfu, frappe, drupal, vpn, frappe-int, drupal-int, monitoring. Chacune
# est créée si elle manque, durcie, mise à jour et contrôlée ; une machine qui
# échoue n'arrête pas les autres, et le bilan final liste les échecs.
#
# Sur l'hôte Proxmox, en root, deux lignes (télécharger, puis lancer) :
#   curl -fsSL -o /tmp/tout.sh https://raw.githubusercontent.com/BourezBastien/fidfh-infra/main/tout.sh
#   bash /tmp/tout.sh
#
# Argument facultatif : « test » (machines et noms de test, par défaut) ou
# « prod ». Après pve.sh (l'hôte). Durée : une dizaine de minutes par machine
# à créer. Pour une seule machine : son propre script (keycloak.sh, etc.).

set -euo pipefail

[ "$(id -u)" = 0 ] || { echo "erreur : à lancer en root sur l'hôte Proxmox (sudo bash /tmp/tout.sh)" >&2; exit 1; }
DEPOT=/root/fidfh/fidfh-infra

# Le dépôt public (aucun secret n'y figure) : cloné une fois, mis à jour ensuite.
if [ ! -d "$DEPOT/.git" ]; then
	mkdir -p /root/fidfh && chmod 700 /root/fidfh
	git clone --quiet https://github.com/BourezBastien/fidfh-infra.git "$DEPOT"
else
	git -C "$DEPOT" pull --quiet --ff-only
fi

exec bash "$DEPOT/scripts/role-tout.sh" "${1:-test}"
