#!/usr/bin/env bash
#
# Point d'entrée de l'image FIDFH Drupal (PHP-FPM 8.3 + nginx).
#
# À chaque démarrage :
#   1. settings.php est écrit depuis l'environnement du conteneur (base,
#      hash_salt, hôte de confiance, proxy inverse) : rien à persister de ce
#      côté, le fichier est recréé à l'identique ;
#   2. au PREMIER démarrage seulement, et seulement si la base est vide, la
#      distribution Open Intranet est installée (drush site:install), puis les
#      modules openid_connect et fidfh_sso_drupal sont activés. Les volumes
#      (base, fichiers publics, fichiers privés, bibliothèques) font la durée ;
#   3. PHP-FPM et nginx démarrent ; nginx reste au premier plan.
#
# Une base non vide sans marqueur d'installation arrête le conteneur : jamais
# d'installation automatique par-dessus un site existant ou interrompu.
#
# Les réglages SSO ne viennent pas d'ici : stacks/drupal/install.sh les écrit
# (drush config:set) une fois le conteneur sain.
#
# Les appels sortants en TLS (vers Keycloak) reconnaissent les autorités du
# système, plus la racine de l'autorité locale de l'infrastructure si la pile en
# apporte une (/etc/fidfh/autorite-locale.crt, non vide) : le proxy de la DMZ
# peut émettre son TLS avec elle.
#
# Aucun secret à l'écran : la sortie de l'installation passe par un filtre qui
# remplace les secrets de l'environnement par « [masqué] ».

set -euo pipefail

WEB=/opt/drupal/web
ETAT=/var/lib/fidfh-drupal
MARQUEUR=$ETAT/installe
PID_FPM=/run/php-fpm/php-fpm.pid

# Les fichiers que Drupal écrit en dormant, dans ses volumes.
FICHIERS_PUBLICS=$WEB/sites/default/files
FICHIERS_PRIVES=$WEB/sites/private_files
BIBLIOTHEQUES=$WEB/libraries

die() { echo "ERREUR : $*" >&2; exit 1; }
etape() { echo "== $*"; }

# masquer : stdin vers stdout, chaque secret remplacé par « [masqué] ».
masquer() {
	php -r '
		$secrets = [];
		foreach (["DRUPAL_ADMIN_PASSWORD", "DRUPAL_DB_PASSWORD", "DRUPAL_HASH_SALT"] as $nom) {
			$valeur = getenv($nom);
			if (is_string($valeur) && $valeur !== "") { $secrets[$valeur] = "[masqué]"; }
		}
		echo strtr(stream_get_contents(STDIN), $secrets);
	'
}

# drupal_drush : drush exécuté comme le service web (www-data, 33), pour que
# les fichiers et caches qu'il crée lui appartiennent. Son dossier personnel
# est jetable : rien de sa session ne reste dans les volumes. Plus de mémoire
# qu'au service web (512 Mio au lieu de 256) : l'installation charge la
# distribution entière ; ce réglage ne vaut que pour ces appels.
# Le point d'entrée est le PHP de drush. « vendor/bin/drush » (et
# « vendor/drush/drush/drush ») sont des procurations de shell : données à
# « php », elles s'impriment et rendent 0 sans rien faire. Vu au premier
# rodage : « installation » sans erreur, base vide, et le marqueur écrit.
drupal_drush() {
	setpriv --reuid=33 --regid=33 --init-groups env HOME=/tmp/fidfh-home \
		php -d memory_limit=512M /opt/drupal/vendor/drush/drush/drush.php "$@"
}

[ "$(id -u)" = 0 ] || die "le point d'entrée s'exécute en root (maîtres PHP-FPM et nginx)"
for variable in DRUPAL_DB_PASSWORD DRUPAL_HASH_SALT DRUPAL_ADMIN_PASSWORD DRUPAL_SITE_NAME DRUPAL_PROXY_ADDRESSES DRUPAL_SITE_MAIL; do
	[ -n "${!variable:-}" ] || die "$variable manquant dans l'environnement : réglé par stacks/drupal/install.sh"
done

etape "Répertoires durables"
# Les volumes existent déjà au nom du service web (image) ; install -d remet
# seulement propriétaire et droits s'ils ont changé.
install -d -o 33 -g 33 -m 0775 "$FICHIERS_PUBLICS" "$BIBLIOTHEQUES"
install -d -o 33 -g 33 -m 0770 "$FICHIERS_PRIVES" "$ETAT/config-sync"
install -d -o 33 -g 33 -m 0755 /run/php-fpm /tmp/fidfh-home

etape "settings.php depuis l'environnement"
php /usr/local/lib/fidfh/generer-settings.php

etape "Certificats des appels sortants"
# Le proxy de la DMZ peut servir un TLS d'autorité locale (sans jeton
# Cloudflare) : sa racine est apportée par la pile (autorite-locale.crt, monté
# dans /etc/fidfh ; vide s'il n'y en a pas). Elle est ajoutée, et non
# substituée, à celles du système : PHP (curl, openssl) ne vérifie rien de moins
# qu'avant. Les réglages valent pour drush comme pour le service web.
if [ -f /etc/fidfh/autorite-locale.crt ] && [ -s /etc/fidfh/autorite-locale.crt ]; then
	cat /etc/ssl/certs/ca-certificates.crt /etc/fidfh/autorite-locale.crt >/etc/ssl/certs/ca-certificates-fidfh.crt
	chmod 0644 /etc/ssl/certs/ca-certificates-fidfh.crt
	printf '%s\n' \
		"; Autorité locale de l'infrastructure, ajoutée aux autorités du système (entrypoint.sh)." \
		"curl.cainfo = /etc/ssl/certs/ca-certificates-fidfh.crt" \
		"openssl.cafile = /etc/ssl/certs/ca-certificates-fidfh.crt" \
		>/usr/local/etc/php/conf.d/zzz-fidfh-ca.ini
	echo "  racine de l'autorité locale ajoutée aux appels sortants"
else
	echo "  autorités du système seules"
fi

etape "Attente de MariaDB"
n=0
until etat_base=$(php /usr/local/lib/fidfh/etat-base.php 2>/dev/null); do
	n=$((n + 1))
	[ "$n" -lt 60 ] || die "MariaDB ne répond pas après 5 minutes (service db de la pile)"
	sleep 5
done

if [ -e "$MARQUEUR" ]; then
	etape "Site déjà installé"
else
	# L'installation n'a lieu que sur une base vide. Une base remplie sans
	# marqueur est un site existant ou une installation interrompue : c'est à
	# l'administrateur d'en décider, jamais à un démarrage.
		[ "$etat_base" = vide ] ||
			die "la base contient des tables sans marqueur d'installation : site existant, ou installation interrompue (cause dans les journaux du conteneur : docker compose logs drupal). Rien n'est écrasé. Pour réinstaller de zéro : docker compose down --volumes, puis relancer l'installation."

	etape "Installation d'Open Intranet (premier démarrage : plusieurs minutes)"
	# Le mot de passe de l'utilisateur 1 vient de l'environnement : sans lui,
	# Drush en tirerait un au hasard et l'afficherait.
	if ! drupal_drush site:install openintranet \
		--sites-subdir=default \
		--site-name="$DRUPAL_SITE_NAME" \
		--account-name=admin \
		--account-mail="$DRUPAL_SITE_MAIL" \
		--site-mail="$DRUPAL_SITE_MAIL" \
		--account-pass="$DRUPAL_ADMIN_PASSWORD" \
		--locale=en \
		--yes 2>&1 | masquer; then
		die "l'installation d'Open Intranet a échoué (détails ci-dessus)"
	fi
	# Le code de sortie ne suffit pas (voir drupal_drush) : la base doit avoir
	# reçu ses tables.
	[ "$(php /usr/local/lib/fidfh/etat-base.php)" = pleine ] ||
		die "l'installation s'est annoncée terminée sans écrire une seule table dans la base"

	etape "Activation d'openid_connect et de fidfh_sso_drupal"
	# Jusqu'à ce que la pile écrive les réglages SSO (install.sh), le module
	# répond « 503, SSO non configuré » aux visiteurs anonymes : il laisse
	# passer, mais ne laisse rien voir.
	if ! drupal_drush pm:enable --yes openid_connect fidfh_sso_drupal 2>&1 | masquer; then
		die "l'activation d'openid_connect et de fidfh_sso_drupal a échoué (détails ci-dessus)"
	fi
	if ! drupal_drush cache:rebuild 2>&1 | masquer; then
		die "la reconstruction des caches a échoué (détails ci-dessus)"
	fi
	# Même contrôle que pour l'installation : les deux modules sont activés.
	modules_actifs=$(drupal_drush pm:list --status=enabled --type=module --field=name 2>/dev/null || true)
	for module in openid_connect fidfh_sso_drupal; do
		/usr/bin/grep -qx "$module" <<< "$modules_actifs" ||
			die "le module $module n'est pas activé après l'installation"
	done

	touch "$MARQUEUR"
	etape "Site installé"
fi

etape "Démarrage de PHP-FPM et nginx"
# PHP-FPM en arrière-plan (l'image PHP officielle fixe « daemonize = no » dans
# sa configuration : c'est l'option -D qui le force), nginx au premier plan.
php-fpm --daemonize --pid "$PID_FPM"
nginx -g 'daemon off;' &
nginx_pid=$!

# SIGQUIT : arrêt en douceur des deux (requêtes en cours menées à leur terme).
arreter() {
	kill -QUIT "$nginx_pid" 2>/dev/null || true
	if [ -s "$PID_FPM" ]; then
		kill -QUIT "$(cat "$PID_FPM")" 2>/dev/null || true
	fi
}
trap arreter TERM INT

wait "$nginx_pid" && code=0 || code=$?
arreter
wait || true
exit "$code"
