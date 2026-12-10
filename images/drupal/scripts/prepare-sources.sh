#!/bin/sh
#
# Prépare les sources d'Open Intranet pour l'installation, à la construction de
# l'image (Containerfile, étape « sources »), après « composer install ».
#
# Reprend les copies et les estampilles de launch-intranet.sh, le lanceur de la
# distribution (1.12.1) :
#   - le thème et le module de départ (starter-theme, starter-modules) sont
#     recopiés dans le site : ils sont, par conception d'Open Intranet, le code
#     du site, à jour de lui seul (pas de voie de mise à niveau) ;
#   - chaque extension recopiée reçoit la version de la distribution, sous
#     « starter_source », et le projet de traductions « openintranet » : sans
#     lui, le module locale ne télécharge pas ses traductions.
# Sans ces copies, l'installation échoue (« openintranet_theme » inconnu).
#
#   sh prepare-sources.sh /opt/drupal

set -eu

[ -d "$1/web/profiles/openintranet" ] || { echo "ERREUR : $1 n'est pas la racine d'Open Intranet" >&2; exit 1; }
cd "$1"

version=$(sed -n "s/^version: '\{0,1\}\([^']*\)'\{0,1\}$/\1/p" web/profiles/openintranet/openintranet.info.yml | head -n 1)
[ -n "$version" ] || { echo "ERREUR : version du profil introuvable" >&2; exit 1; }
traduction=${version#dev-}

mkdir -p web/themes/custom web/modules/openintranet_custom_modules
cp -R starter-theme/openintranet_theme web/themes/custom/
cp -R starter-modules/openintranet_core web/modules/openintranet_custom_modules/

# Texte ajouté à la fin de chaque .info.yml.
ajout=$(printf "\n# Starter code generated from Open Intranet %s - owned by this site,\n# not updated by Open Intranet releases.\nstarter_source: 'openintranet:%s'\n# Interface translations come from the openintranet project on\n# localize.drupal.org.\ninterface translation project: openintranet\nversion: '%s'\n" "$version" "$version" "$traduction")

# find passe chaque chemin tel quel à un shell unique (find -exec … {} +) : un
# « for » sur sa sortie découperait les chemins aux espaces. Le texte passe en
# premier argument, les chemins suivent.
find web/modules/openintranet_custom_modules/openintranet_core web/themes/custom/openintranet_theme \
	-name '*.info.yml' -not -path '*/tests/*' -not -path '*/node_modules/*' \
	-exec sh -c '
		set -eu
		texte=$1
		shift
		for info do
			grep -v "^version:" "$info" >"$info.tmp"
			mv "$info.tmp" "$info"
			printf "%s\n" "$texte" >>"$info"
		done
	' sh "$ajout" {} +

echo "Open Intranet ${version} : thème et module de départ recopiés et estampillés"
