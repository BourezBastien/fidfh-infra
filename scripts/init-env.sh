#!/usr/bin/env bash
#
# Crée le .env de la maquette à partir de .env.example, en tirant les secrets
# au hasard.
#
# Usage :
#   ./init-env.sh            crée .env s'il n'existe pas encore
#   ./init-env.sh --force    remplace le .env existant
#
# Après un remplacement, recréer la pile : docker compose down -v. Le mot de
# passe root de MariaDB est fixé à la première initialisation de son volume,
# et le secret du client Keycloak est importé au démarrage de Keycloak.
#
# Les identifiants de test sont dans .env : mot de passe Administrator du site,
# utilisateur de test Keycloak et son mot de passe.

set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/../stacks/frappe"

die() {
	echo "erreur : $*" >&2
	exit 1
}

[ -f .env.example ] || die ".env.example introuvable"
command -v openssl >/dev/null || die "openssl est requis pour tirer les secrets au hasard"
case "${1:-}" in
	"") [ ! -e .env ] || die ".env existe déjà. Pour le remplacer : $0 --force" ;;
	--force) ;;
	*) die "usage : $0 [--force]" ;;
esac

# Secrets tirés au hasard : 48 caractères hexadécimaux, sans espace ni #.
SECRET_KEYS=(DB_PASSWORD ADMIN_PASSWORD KEYCLOAK_ADMIN_PASSWORD KEYCLOAK_CLIENT_SECRET KEYCLOAK_TEST_PASSWORD)

{
	while IFS= read -r line || [ -n "$line" ]; do
		line=${line%$'\r'}
		for key in "${SECRET_KEYS[@]}"; do
			if [[ $line == "$key="* ]]; then
				line="$key=$(openssl rand -hex 24)"
			fi
		done
		printf '%s\n' "$line"
	done <.env.example
} >.env

echo ".env créé depuis .env.example."
echo "Secrets tirés au hasard : ${SECRET_KEYS[*]}"
echo "Mot de passe Administrator du site, utilisateur de test Keycloak et son mot de passe : voir .env"
