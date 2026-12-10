#!/usr/bin/env bash
#
# FIDFH — la machine « keycloak » : Keycloak Public (id.fidfh.org), la connexion
# unique de tout ce qui est public. Crée la VM si elle manque (Debian 13
# chiffré, déverrouillée par le Tang de l'hôte), la durcit, installe la pile et
# la contrôle. Relancée, met à jour sans recréer la VM.
#
# Sur l'hôte Proxmox, en root, deux lignes (télécharger, puis lancer) :
#   curl -fsSL -o /tmp/keycloak.sh https://raw.githubusercontent.com/BourezBastien/fidfh-infra/main/keycloak.sh
#   bash /tmp/keycloak.sh
#
# Argument facultatif : « test » (machines et noms de test, par défaut) ou
# « prod ». Le déroulé s'affiche.
# Ordre conseillé : pve.sh (l'hôte), puis keycloak.sh, proxy.sh, et les autres.

set -euo pipefail

[ "$(id -u)" = 0 ] || { echo "erreur : à lancer en root sur l'hôte Proxmox (sudo bash /tmp/keycloak.sh)" >&2; exit 1; }
ROLE=keycloak
DEPOT=/root/fidfh/fidfh-infra

# Le dépôt public (aucun secret n'y figure) : cloné une fois, mis à jour ensuite.
if [ ! -d "$DEPOT/.git" ]; then
	mkdir -p /root/fidfh && chmod 700 /root/fidfh
	git clone --quiet https://github.com/BourezBastien/fidfh-infra.git "$DEPOT"
else
	git -C "$DEPOT" pull --quiet --ff-only
fi

exec bash "$DEPOT/scripts/role.sh" "$ROLE" "${1:-test}"
