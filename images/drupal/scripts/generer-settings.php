<?php

/**
 * @file
 * Écrit sites/default/settings.php depuis l'environnement du conteneur.
 *
 * Lancé à chaque démarrage du conteneur par le point d'entrée de l'image
 * (entrypoint.sh). Le modèle est /usr/local/lib/fidfh/settings.modele.php :
 * ses repères « __NOM__ » reçoivent les valeurs de l'environnement, écrites en
 * PHP par var_export() : aucune valeur ne peut sortir de sa chaîne.
 *
 * Le fichier est remplacé d'un bloc (écriture puis renommage), lisible par le
 * service web seulement (root:www-data, 0640). Rien à en persister : il est
 * recréé à l'identique à chaque démarrage.
 *
 * Variables (toutes écrites par stacks/drupal/install.sh) :
 *   DRUPAL_SITE_NAME        nom public du site : nom du site et seul hôte cru
 *   DRUPAL_PROXY_ADDRESSES  adresses, séparées par des espaces, de l'inverseur
 *                           dont les en-têtes X-Forwarded-* sont crus
 *   DRUPAL_DB_PASSWORD      mot de passe de la base (secret)
 *   DRUPAL_HASH_SALT        clé de salage (secret)
 *   DRUPAL_DB_HOST, DRUPAL_DB_PORT, DRUPAL_DB_NAME, DRUPAL_DB_USER (défauts de l'image)
 *
 * N'affiche aucun secret.
 */

declare(strict_types=1);

const MODELE = '/usr/local/lib/fidfh/settings.modele.php';
const SORTIE = '/opt/drupal/web/sites/default/settings.php';

function obligatoire(string $nom): string {
	$valeur = getenv($nom);
	if (!is_string($valeur) || $valeur === '') {
		fwrite(STDERR, "ERREUR : $nom manquant dans l'environnement (réglé par stacks/drupal/install.sh)\n");
		exit(1);
	}
	return $valeur;
}

function arret(string $message): never {
	fwrite(STDERR, "ERREUR : $message\n");
	exit(1);
}

function facultatif(string $nom, string $defaut): string {
	$valeur = getenv($nom);
	return is_string($valeur) && $valeur !== '' ? $valeur : $defaut;
}

$hote = obligatoire('DRUPAL_SITE_NAME');
// Un nom de domaine : lettres, chiffres, tirets, un point au moins.
if (!preg_match('/^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)+$/i', $hote)) {
	arret("DRUPAL_SITE_NAME n'est pas un nom de domaine : $hote");
}

$proxies = preg_split('/\s+/', trim(obligatoire('DRUPAL_PROXY_ADDRESSES')), -1, PREG_SPLIT_NO_EMPTY);
if ($proxies === FALSE || $proxies === []) {
	arret('DRUPAL_PROXY_ADDRESSES est vide : adresse de l\'inverseur de proxy attendue');
}
foreach ($proxies as $adresse) {
	if (filter_var($adresse, FILTER_VALIDATE_IP) === FALSE) {
		arret('DRUPAL_PROXY_ADDRESSES contient une adresse IP invalide');
	}
}

foreach (['DRUPAL_DB_PORT' => facultatif('DRUPAL_DB_PORT', '3306')] as $nom => $valeur) {
	if (!ctype_digit($valeur)) {
		arret("$nom n'est pas un numéro de port");
	}
}

$contenu = strtr(file_get_contents(MODELE) ?: arret('modèle de settings.php illisible'), [
	'__DB_HOST__' => facultatif('DRUPAL_DB_HOST', 'db'),
	'__DB_PORT__' => facultatif('DRUPAL_DB_PORT', '3306'),
	'__DB_NAME__' => facultatif('DRUPAL_DB_NAME', 'drupal'),
	'__DB_USER__' => facultatif('DRUPAL_DB_USER', 'drupal'),
	'__DB_PASSWORD__' => var_export(obligatoire('DRUPAL_DB_PASSWORD'), TRUE),
	'__HASH_SALT__' => var_export(obligatoire('DRUPAL_HASH_SALT'), TRUE),
	// Motif d'hôte de confiance, SANS délimiteurs d'expression rationnelle :
	// « ^exemple\.com$ », comme dans l'exemple de DrupalKernel::setupTrustedHosts().
	// Drupal le remet à Request::setTrustedHosts(), qui l'encadre lui-même
	// (« {…}i ») : écrit « /^…$/ », le motif exigerait des barres obliques dans
	// le nom, et tout hôte était refusé (« The provided host name is not valid
	// for this server ») — vu au rodage.
	'__TRUSTED_HOST_PATTERN__' => var_export('^' . preg_quote($hote, '/') . '$', TRUE),
	'__REVERSE_PROXY_ADDRESSES__' => var_export($proxies, TRUE),
]);

$temporaire = SORTIE . '.nouveau';
if (file_put_contents($temporaire, $contenu) === FALSE) {
	arret('impossible d\'écrire ' . $temporaire);
}
chmod($temporaire, 0640);
chown($temporaire, 'root');
chgrp($temporaire, 'www-data');
if (!rename($temporaire, SORTIE)) {
	@unlink($temporaire);
	arret('impossible de remplacer ' . SORTIE);
}

echo "  settings.php écrit : hôte cru $hote, " . count($proxies) . " proxy(x) déclaré(s)\n";
