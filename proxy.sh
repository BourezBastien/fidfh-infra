#!/usr/bin/env bash
#
# FIDFH — la machine « proxy » : l'entrée unique du public dans la DMZ (Caddy),
# qui sert le TLS des noms publics et répartit vers les piles. Crée la VM si
# elle manque (Debian 13 chiffré, déverrouillée par le Tang de l'hôte), la
# durcit, installe la pile et la contrôle. Relancée, met à jour.
#
# Sur l'hôte Proxmox, en root, deux lignes (télécharger, puis lancer) :
#   curl -fsSL -o /tmp/proxy.sh https://raw.githubusercontent.com/BourezBastien/fidfh-infra/main/proxy.sh
#   bash /tmp/proxy.sh
#
# Argument facultatif : « test » (machines et noms de test, par défaut) ou
# « prod ». Ordre conseillé : pve.sh (l'hôte), puis keycloak.sh, proxy.sh.

set -euo pipefail

[ "$(id -u)" = 0 ] || { echo "erreur : à lancer en root sur l'hôte Proxmox (sudo bash /tmp/proxy.sh)" >&2; exit 1; }
ROLE=proxy
DEPOT=/root/fidfh/fidfh-infra

# Le dépôt public (aucun secret n'y figure) : cloné une fois, mis à jour ensuite.
if [ ! -d "$DEPOT/.git" ]; then
	mkdir -p /root/fidfh && chmod 700 /root/fidfh
	git clone --quiet https://github.com/BourezBastien/fidfh-infra.git "$DEPOT"
else
	git -C "$DEPOT" pull --quiet --ff-only
fi

exec bash "$DEPOT/scripts/role.sh" "$ROLE" "${1:-test}"
