<?php

/**
 * @file
 * Modèle de settings.php du site FIDFH (extranet ou intranet).
 *
 * À ne pas modifier pour un site donné : le point d'entrée de l'image
 * (scripts/generer-settings.php) remplace les repères « __NOM__ » par les
 * valeurs de l'environnement du conteneur et écrit le résultat dans
 * web/sites/default/settings.php, à chaque démarrage. Un réglage de site se
 * change par l'environnement de la pile (stacks/drupal/compose.yaml), pas ici.
 *
 * Ce fichier doit rester du PHP valide : il est contrôlé à la construction.
 */

// --- Base de données -----------------------------------------------------------
// Drupal 11 recommande l'isolement READ-COMMITTED : la pile le règle côté
// serveur (mariadb, --transaction-isolation=READ-COMMITTED).
$databases['default']['default'] = [
	'driver' => 'mysql',
	'database' => '__DB_NAME__',
	'username' => '__DB_USER__',
	'password' => __DB_PASSWORD__,
	'host' => '__DB_HOST__',
	'port' => '__DB_PORT__',
	'prefix' => '',
	'collation' => 'utf8mb4_general_ci',
];

// --- Clé de salage -------------------------------------------------------------
$settings['hash_salt'] = __HASH_SALT__;

// --- Fichiers ------------------------------------------------------------------
// Fichiers privés : chemin relatif à la racine de Drupal, l'emplacement que
// retient Open Intranet (launch-intranet.sh et son profil). Le serveur HTTP
// (conf/nginx-drupal.conf) refuse tout accès direct à ce dossier : ils ne
// passent que par Drupal (/system/files/…), qui vérifie les droits.
$settings['file_private_path'] = 'sites/private_files';

// Export et import de la configuration : hors racine web, dans le volume d'état.
$settings['config_sync_directory'] = '/var/lib/fidfh-drupal/config-sync';

// --- Derrière l'inverseur de proxy ---------------------------------------------
// Le TLS est terminé en amont (Caddy de la DMZ, ou Caddy du VPN). Drupal ne croit
// les en-têtes X-Forwarded-* que venant d'un inverseur déclaré : sans adresse
// déclarée, il ne les croit pas du tout (ReverseProxyMiddleware, cœur).
$settings['reverse_proxy'] = TRUE;
$settings['reverse_proxy_addresses'] = __REVERSE_PROXY_ADDRESSES__;

// Un seul hôte accepté : le nom public du site. Une requête qui en porte un
// autre est refusée avant d'atteindre Drupal. Le motif est écrit par
// scripts/generer-settings.php : sans délimiteurs (« ^exemple\.com$ »), comme
// l'entend Request::setTrustedHosts().
$settings['trusted_host_patterns'] = [__TRUSTED_HOST_PATTERN__];

// --- Installation et mises à jour par HTTP : fermées ---------------------------
// Elles se font par drush, dans le conteneur.
$settings['update_free_access'] = FALSE;

// --- Erreurs -------------------------------------------------------------------
// Jamais de détails d'erreur aux visiteurs (chemins, requêtes).
$config['system.logging']['error_level'] = 'hide';
