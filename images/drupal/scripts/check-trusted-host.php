<?php

/**
 * @file
 * Éprouve le motif d'hôte de confiance que génère settings.php.
 *
 * Lancé à la construction de l'image (Containerfile), après le modèle et le
 * script qui l'écrivent. Le motif se donne à Request::setTrustedHosts() sans
 * délimiteurs (« ^exemple\.com$ ») : la classe l'encadre elle-même. Écrit avec
 * des délimiteurs, il exige une barre oblique dans le nom, tout hôte est
 * refusé et le site entier répond 400 (« The provided host name is not valid
 * for this server ») — vu au rodage.
 *
 * Le motif est celui de generer-settings.php : même expression, à changer là
 * et ici ensemble.
 */

declare(strict_types=1);

require '/opt/drupal/vendor/autoload.php';

use Symfony\Component\HttpFoundation\Exception\SuspiciousOperationException;
use Symfony\Component\HttpFoundation\Request;

$hote = 'extranet.fidfh.org';
$motif = '^' . preg_quote($hote, '/') . '$';

Request::setTrustedHosts([$motif]);

$lu = Request::create("http://$hote/fidfh-sante")->getHost();
if ($lu !== $hote) {
	fwrite(STDERR, "motif « $motif » : l'hôte attendu est lu « $lu »\n");
	exit(1);
}

$refuse = FALSE;
try {
	Request::create('http://autre.fidfh.org/')->getHost();
}
catch (SuspiciousOperationException $e) {
	$refuse = TRUE;
}
if (!$refuse) {
	fwrite(STDERR, "motif « $motif » : un hôte hors du motif a été accepté\n");
	exit(1);
}

echo "motif d'hôte de confiance : hôte attendu accepté, autre refusé\n";
