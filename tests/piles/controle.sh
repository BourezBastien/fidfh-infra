#!/usr/bin/env bash
#
# Chaque rôle de la table des machines a de quoi se déployer : sa pile
# (install.sh, check.sh — l'intranet et la Suite interne réutilisent une pile
# existante) et sa commande à la racine du dépôt. Sans la CI, le défaut ne
# se voit qu'au premier passage de la machine : « pile « frappe-int »
# incomplète : stacks/frappe-int/install.sh manque » (vu au rodage).
#
#   bash tests/piles/controle.sh

set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."

# Les noms calculés dépendent de l'environnement (préfixe des noms publics,
# adresses) : la table est contrôlée dans les deux.
for environnement in test prod; do
	(
		export FIDFH_ENV=$environnement
		# shellcheck disable=SC1091
		. stacks/common/lib.sh
		n=0
		for role in proxy keycloak frappe drupal sfu vpn frappe-int drupal-int monitoring; do
			n=$((n + 1))
			pile=$(fidfh_stack "$role")
			for fichier in install.sh check.sh; do
				[ -f "stacks/$pile/$fichier" ] ||
					{ echo "$environnement, rôle $role : stacks/$pile/$fichier manque" >&2; exit 1; }
			done
			[ -f "$role.sh" ] || { echo "rôle $role : $role.sh manque à la racine du dépôt" >&2; exit 1; }
			# Chaque machine a ses paramètres, et son adresse est unique.
			fidfh_params "$role" >/dev/null
		done
		[ "$n" = 9 ] || { echo "9 rôles attendus dans ce contrôle (lu : $n)" >&2; exit 1; }
	)
done
echo "les 9 rôles ont leur pile et leur commande, en test comme en production"
