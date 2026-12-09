<?php

/**
 * @file
 * État de la base de données : « vide », « pleine », ou une erreur.
 *
 * Lancé par le point d'entrée de l'image (entrypoint.sh) pour décider, au
 * premier démarrage, s'il faut installer le site. L'installation n'a lieu que
 * sur une base vide ; une base qui contient déjà des tables n'est jamais
 * reinstallée par-dessus.
 *
 * Affiche « vide » si la base ne contient aucune table, « pleine » sinon.
 * Sort en erreur (code 1), sans rien afficher de la connexion, si la base est
 * injoignable : l'attente du point d'entrée recommence alors.
 *
 *   php /usr/local/lib/fidfh/etat-base.php
 */

declare(strict_types=1);

function valeur(string $nom, string $defaut): string {
	$valeur = getenv($nom);
	return is_string($valeur) && $valeur !== '' ? $valeur : $defaut;
}

$dsn = sprintf(
	'mysql:host=%s;port=%s;dbname=%s',
	valeur('DRUPAL_DB_HOST', 'db'),
	valeur('DRUPAL_DB_PORT', '3306'),
	valeur('DRUPAL_DB_NAME', 'drupal'),
);

try {
	$pdo = new PDO($dsn, valeur('DRUPAL_DB_USER', 'drupal'), valeur('DRUPAL_DB_PASSWORD', ''), [
		PDO::ATTR_TIMEOUT => 5,
		PDO::ATTR_ERRMODE => PDO::ERRMODE_EXCEPTION,
	]);
	$tables = (int) $pdo->query('SELECT COUNT(*) FROM information_schema.tables WHERE table_schema = DATABASE()')->fetchColumn();
}
catch (PDOException $e) {
	fwrite(STDERR, 'ERREUR : base de données injoignable (code ' . $e->getCode() . ")\n");
	exit(1);
}

echo $tables === 0 ? 'vide' : 'pleine';
