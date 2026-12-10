#!/usr/bin/env bash
#
# FIDFH — la machine « frappe » : formations (Frappe LMS et ses paiements),
# chat (Raven) et visio (Suite Meet), publics. Crée la VM si elle manque
# (Debian 13 chiffré, déverrouillée par le Tang de l'hôte), la durcit, installe
# la pile et la contrôle. Relancée, met à jour.
#
# Sur l'hôte Proxmox, en root, deux lignes (télécharger, puis lancer) :
#   curl -fsSL -o /tmp/frappe.sh https://raw.githubusercontent.com/BourezBastien/fidfh-infra/main/frappe.sh
#   bash /tmp/frappe.sh
#
# Argument facultatif : « test » (machines et noms de test, par défaut) ou
# « prod ». Après keycloak.sh et sfu.sh (elles génèrent les secrets qu'elle lit).

set -euo pipefail

[ "$(id -u)" = 0 ] || { echo "erreur : à lancer en root sur l'hôte Proxmox (sudo bash /tmp/frappe.sh)" >&2; exit 1; }
ROLE=frappe
DEPOT=/root/fidfh/fidfh-infra

# Le dépôt public (aucun secret n'y figure) : cloné une fois, mis à jour ensuite.
if [ ! -d "$DEPOT/.git" ]; then
	mkdir -p /root/fidfh && chmod 700 /root/fidfh
	git clone --quiet https://github.com/BourezBastien/fidfh-infra.git "$DEPOT"
else
	git -C "$DEPOT" pull --quiet --ff-only
fi

exec bash "$DEPOT/scripts/role.sh" "$ROLE" "${1:-test}"
