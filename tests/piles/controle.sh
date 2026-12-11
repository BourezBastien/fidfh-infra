#!/usr/bin/env bash
#
# Chaque rôle de la table des machines a de quoi se déployer : sa pile
# (install.sh, check.sh — l'intranet et la Suite interne réutilisent une pile
# existante) et sa commande à la racine du dépôt. Sans la CI, le défaut ne
# se voit qu'au premier passage de la machine : « pile « frappe-int »
# incomplète : stacks/frappe-int/install.sh manque » (vu au rodage).
#
# La machine de test du VPN (rôle « poste », un appareil inscrit, d'où la
# batterie éprouve le réseau interne) est contrôlée à part : elle a sa pile
# mais pas de commande à la racine, et n'existe qu'en test.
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
		adresses=""
		# adresse_prise ADRESSE : une machine de la table la porte-t-elle déjà ?
		adresse_prise() { case " $adresses " in *" $1 "*) return 0 ;; esac; return 1; }
		for role in proxy keycloak frappe drupal sfu vpn frappe-int drupal-int monitoring; do
			n=$((n + 1))
			pile=$(fidfh_stack "$role")
			for fichier in install.sh check.sh; do
				[ -f "stacks/$pile/$fichier" ] ||
					{ echo "$environnement, rôle $role : stacks/$pile/$fichier manque" >&2; exit 1; }
			done
			[ -f "$role.sh" ] || { echo "rôle $role : $role.sh manque à la racine du dépôt" >&2; exit 1; }
			# Chaque machine a ses paramètres ; la seconde carte du VPN a son adresse.
			fidfh_params "$role" >/dev/null
			adresses+=" $(fidfh_ip "$role") $(fidfh_net1 "$role" | awk '{print $2}')"
		done
		[ "$n" = 9 ] || { echo "9 rôles attendus dans ce contrôle (lu : $n)" >&2; exit 1; }
		# Deux machines d'une même zone ne sauraient partager une adresse.
		unes=""
		for adresse in $adresses; do
			case " $unes " in
			*" $adresse "*)
				echo "$environnement : l adresse $adresse est portée par deux machines (stacks/common/lib.sh)" >&2
				exit 1
				;;
			esac
			unes+=" $adresse"
		done
		# En test, la machine a sa pile et une adresse à elle. En production,
		# le rôle doit être refusé par la table (lib.sh) : « die » y sort du
		# shell, l'appel a donc lieu dans un sous-shell.
		if [ "$environnement" = test ]; then
			pile=$(fidfh_stack poste)
			for fichier in install.sh check.sh; do
				[ -f "stacks/$pile/$fichier" ] ||
					{ echo "rôle poste : stacks/$pile/$fichier manque" >&2; exit 1; }
			done
			fidfh_params poste >/dev/null
			adresse=$(fidfh_params poste | awk '{print $4}')
			if adresse_prise "$adresse"; then
				echo "rôle poste : son adresse $adresse est celle d une autre machine (stacks/common/lib.sh)" >&2
				exit 1
			fi
		elif (fidfh_params poste >/dev/null 2>&1); then
			echo "production : le rôle « poste » (machine de test) n a pas à exister" >&2
			exit 1
		fi
	)
done
echo "les 9 rôles ont leur pile, leur commande et une adresse chacun, en test comme en production ; la machine de test du VPN a sa pile en test seulement"
