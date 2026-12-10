#!/usr/bin/env bash
#
# FIDFH — l'hôte Proxmox : dépôts, durcissement, Tang (le serveur de clés des
# disques chiffrés), outils de la fabrique de VM, redirection du trafic entrant
# vers la DMZ, et pare-feu armé avec un minuteur de retour arrière. À lancer en
# premier, avant toute machine. Idempotent.
#
#   bash pve.sh                     tout appliquer, pare-feu armé pour 3 min
#   bash pve.sh pare-feu            (re)poser les règles et armer le minuteur
#   bash pve.sh pare-feu-confirme   lever le minuteur : les règles restent
#
# Sur l'hôte, en root, deux lignes (télécharger, puis lancer) :
#   curl -fsSL -o /tmp/pve.sh https://raw.githubusercontent.com/BourezBastien/fidfh-infra/main/pve.sh
#   bash /tmp/pve.sh
#
# L'adresse d'administration autorisée est prise dans la session SSH (ou dans
# FIDFH_ADMIN_IP). Détail : scripts/pve.sh et docs/decisions.md du dépôt.

set -euo pipefail

[ "$(id -u)" = 0 ] || { echo "erreur : à lancer en root sur l'hôte Proxmox (sudo bash /tmp/pve.sh)" >&2; exit 1; }
DEPOT=/root/fidfh/fidfh-infra

# Le dépôt public (aucun secret n'y figure) : cloné une fois, mis à jour ensuite.
command -v git >/dev/null || { export DEBIAN_FRONTEND=noninteractive; apt-get update -qq; apt-get install -y -qq git >/dev/null; }
if [ ! -d "$DEPOT/.git" ]; then
	mkdir -p /root/fidfh && chmod 700 /root/fidfh
	git clone --quiet https://github.com/BourezBastien/fidfh-infra.git "$DEPOT"
else
	git -C "$DEPOT" pull --quiet --ff-only
fi

exec bash "$DEPOT/scripts/pve.sh" "$@"
