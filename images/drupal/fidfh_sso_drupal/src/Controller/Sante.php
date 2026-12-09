<?php

/**
 * @file
 * Point de santé de la pile Drupal : 200 en texte brut, sans session.
 */

declare(strict_types=1);

namespace Drupal\fidfh_sso_drupal\Controller;

use Symfony\Component\HttpFoundation\Response;

/**
 * Répond à /fidfh-sante.
 *
 * Une réponse simple, pas une page : Drupal ne la met pas en cache et n'ouvre
 * aucune session. Elle n'existe que si Drupal démarre (base comprise) : c'est
 * le point de contrôle du conteneur (healthcheck de compose.yaml).
 */
final class Sante {

	public function page(): Response {
		return new Response("FIDFH Drupal : en service\n", 200, [
			'Content-Type' => 'text/plain; charset=UTF-8',
			'Cache-Control' => 'no-store',
		]);
	}

}
