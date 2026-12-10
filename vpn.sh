#!/usr/bin/env bash
#
# FIDFH — la machine « vpn » : le VPN NetBird, Keycloak Interne (la connexion
# unique de l'interne) et la résolution des noms internes. Une VM aux deux
# zones (interne et DMZ). Crée la VM si elle manque (Debian 13 chiffré,
# déverrouillée par le Tang de l'hôte), la durcit, installe la pile et la
# contrôle. Relancée, met à jour.
#
# Sur l'hôte Proxmox, en root, deux lignes (télécharger, puis lancer) :
#   curl -fsSL -o /tmp/vpn.sh https://raw.githubusercontent.com/BourezBastien/fidfh-infra/main/vpn.sh
#   bash /tmp/vpn.sh
#
# Argument facultatif : « test » (machines et noms de test, par défaut) ou
# « prod ». Avant les machines internes (elle génère les secrets qu'elles
# lisent). Reste à faire ensuite, dans un navigateur : la première connexion
# d'un administrateur au tableau de bord NetBird, puis stacks/vpn/setup-key.sh.

set -euo pipefail

[ "$(id -u)" = 0 ] || { echo "erreur : à lancer en root sur l'hôte Proxmox (sudo bash /tmp/vpn.sh)" >&2; exit 1; }
ROLE=vpn
DEPOT=/root/fidfh/fidfh-infra

# Le dépôt public (aucun secret n'y figure) : cloné une fois, mis à jour ensuite.
if [ ! -d "$DEPOT/.git" ]; then
	mkdir -p /root/fidfh && chmod 700 /root/fidfh
	git clone --quiet https://github.com/BourezBastien/fidfh-infra.git "$DEPOT"
else
	git -C "$DEPOT" pull --quiet --ff-only
fi

exec bash "$DEPOT/scripts/role.sh" "$ROLE" "${1:-test}"
