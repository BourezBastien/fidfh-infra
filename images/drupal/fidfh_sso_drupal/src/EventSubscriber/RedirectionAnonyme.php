<?php

/**
 * @file
 * Redirection forcée vers Keycloak de tout visiteur anonyme, et fermeture des
 * formulaires locaux de connexion.
 */

declare(strict_types=1);

namespace Drupal\fidfh_sso_drupal\EventSubscriber;

use Drupal\Core\Entity\EntityTypeManagerInterface;
use Drupal\Core\Routing\LocalRedirectResponse;
use Drupal\Core\Session\AccountProxyInterface;
use Drupal\openid_connect\OpenIDConnectClaims;
use Drupal\openid_connect\OpenIDConnectClientEntityInterface;
use Drupal\openid_connect\OpenIDConnectSessionInterface;
use Symfony\Component\EventDispatcher\EventSubscriberInterface;
use Symfony\Component\HttpFoundation\Request;
use Symfony\Component\HttpFoundation\Response;
use Symfony\Component\HttpFoundation\Session\SessionInterface;
use Symfony\Component\HttpKernel\Event\RequestEvent;
use Symfony\Component\HttpKernel\KernelEvents;

/**
 * Renvoie tout visiteur anonyme vers Keycloak, et ferme les contournements.
 *
 * La décision est prise sur kernel.request, AVANT le routage (priorité 101 :
 * au-dessus de l'abonné du module anonymous_redirect, 100, et du
 * LogoutSubscriber d'openid_connect, 33). Les chemins seuls décident, et la
 * réponse posée met fin aux abonnés suivants de l'événement.
 *
 * Dans l'ordre :
 *   1. /user/register et /user/password répondent 403 à tous, connectés
 *      compris (un 403 levé par le cœur renverrait l'anonyme vers /user/login :
 *      la réponse est posée ici directement) ;
 *   2. /user/login, pour un visiteur connecté, renvoie à la page d'accueil ;
 *   3. les chemins dispensés passent (rappel d'openid_connect, cron, point de
 *      santé, fichiers et ressources, liens de connexion à usage unique) ;
 *   4. toute autre demande anonyme part vers Keycloak par le client
 *      « keycloak » d'openid_connect : même appel que le formulaire de
 *      connexion du module (autorisation, état anti-falsification, adresse de
 *      retour mémorisée).
 *
 * Aucun formulaire de mot de passe local n'est atteignable : ni par
 * /user/login, ni par le paramètre « showcore » d'openid_connect.
 *
 * Si le client n'est pas configuré, la réponse est « 503, SSO non configuré » :
 * rien n'est montré, personne n'est renvoyé dans une boucle. Une connexion
 * refusée ou échouée s'affiche de même en 403, sans nouvelle tentative.
 */
final class RedirectionAnonyme implements EventSubscriberInterface {

	/**
	 * Priorité sur kernel.request : avant le routage (32) et avant l'abonné
	 * d'anonymous_redirect (100). Un entier : le cœur exige un entier strict.
	 */
	private const PRIORITE = 101;

	/**
	 * Machine name du client OpenID Connect de Keycloak (réglé par la pile).
	 */
	public const CLIENT = 'keycloak';

	/**
	 * Chemins fermés à tous : expressions rationnelles, ancrées, sur le chemin.
	 */
	private const FERMES = [
		'#^/user/register$#',
		'#^/user/password$#',
	];

	/**
	 * Chemins dispensés de la connexion obligatoire.
	 */
	private const DISPENSES = [
		// Le rappel de Keycloak (échange du code) et l'entrée SSO côté fournisseur.
		'#^/openid-connect/#',
		// Le point de santé de la pile.
		'#^/fidfh-sante$#',
		// La tâche planifiée, appelée par une adresse à clé.
		'#^/cron(/|$)#',
		// Liens de connexion à usage unique (drush user:login) : la voie
		// d'accès de secours à l'administration, hors Keycloak. Personne ne peut
		// en demander un : /user/password est fermé.
		'#^/user/reset/#',
		// Fichiers et ressources générés à la demande : agrégats CSS et JS,
		// dérivés d'images. Les fichiers statiques sont servis par nginx, sans
		// passer par ici.
		'#^/sites/[^/]+/files/(?:css|js|styles)/#',
		'#^/(?:core|modules|profiles|themes|libraries)/.+\.(?:css|js|mjs|map|png|jpe?g|gif|ico|svg|webp|avif|eot|ttf|otf|woff2?|mp3|mp4|ogg|webm|wav)$#',
		'#^/(?:favicon\.ico|robots\.txt)$#',
	];

	/**
	 * Chemin de la page de connexion locale.
	 */
	private const CONNEXION = '#^/user/login$#';

	/**
	 * En-têtes des réponses posées ici : du texte brut, rien à mettre en cache.
	 */
	private const ENTETES = [
		'Content-Type' => 'text/plain; charset=UTF-8',
		'Cache-Control' => 'no-store',
	];

	public function __construct(
		private readonly AccountProxyInterface $currentUser,
		private readonly EntityTypeManagerInterface $entityTypeManager,
		private readonly OpenIDConnectClaims $claims,
		private readonly OpenIDConnectSessionInterface $oidcSession,
		private readonly SessionInterface $session,
	) {
	}

	/**
	 * {@inheritdoc}
	 */
	public static function getSubscribedEvents(): array {
		$events[KernelEvents::REQUEST][] = ['onKernelRequest', self::PRIORITE];
		return $events;
	}

	/**
	 * Décide, pour chaque requête principale, ce qu'il en est.
	 */
	public function onKernelRequest(RequestEvent $event): void {
		// Drush, les scripts : pas de visiteur à renvoyer.
		if (PHP_SAPI === 'cli' || !$event->isMainRequest()) {
			return;
		}

		$chemin = $event->getRequest()->getPathInfo();

		// 1. Les formulaires fermés : 403 à tous.
		if ($this->correspond($chemin, self::FERMES)) {
			$event->setResponse(new Response('Interdit.', 403, self::ENTETES));
			return;
		}

		// 2. Un visiteur connecté n'a pas de formulaire de connexion à voir.
		if ($this->currentUser->isAuthenticated()) {
			if (preg_match(self::CONNEXION, $chemin) === 1) {
				$event->setResponse(new LocalRedirectResponse('/'));
			}
			return;
		}

		// 3. Les chemins dispensés.
		if ($this->correspond($chemin, self::DISPENSES)) {
			return;
		}

		// 4. Tout visiteur anonyme part vers Keycloak.
		$event->setResponse($this->reponse($event->getRequest()));
	}

	/**
	 * La réponse à un visiteur anonyme : la redirection vers le fournisseur.
	 */
	private function reponse(Request $request): Response {
		// Une erreur de connexion attend d'être montrée (compte refusé par le
		// module, échec de l'échange du code au rappel) : repartir vers Keycloak
		// bouclerait — le fournisseur, qui tient déjà sa session, renverrait
		// aussitôt. Le message est montré, puis effacé.
		// Les messages du cœur sont ceux du Messenger : le sac de messages flash
		// de la session, et non une clé « messages ». Ils se lisent sans être
		// consommés (« peek ») ; le sac est effacé ensuite : rien d'autre n'est
		// à montrer à un visiteur qui n'a pas de session.
		// (Vu au rodage : lu sous « messages », le refus n'était jamais vu, et
		// un compte sans groupe bouclait entre le site et le fournisseur.)
		$sac = $this->session->getFlashBag();
		$erreurs = array_map('strval', $sac->peek('error'));
		if ($erreurs !== []) {
			$sac->clear();
			return new Response(
				"Connexion impossible : " . implode(' ', $erreurs) . " Si cela persiste, prévenir l'administrateur du site.",
				403,
				self::ENTETES
			);
		}

		try {
			/** @var \Drupal\openid_connect\OpenIDConnectClientEntityInterface|null $client */
			$client = $this->entityTypeManager->getStorage('openid_connect_client')
				->load(self::CLIENT);
			if (!$client instanceof OpenIDConnectClientEntityInterface || !$client->status()) {
				throw new \RuntimeException('client absent ou désactivé');
			}
			$plugin = $client->getPlugin();
			if (empty($plugin->getEndpoints()['authorization'])) {
				throw new \RuntimeException("point d'accès d'autorisation non configuré");
			}

			// L'adresse de retour : la page demandée, pour y revenir après la
			// connexion. À cette hauteur le routage n'a pas eu lieu : Drupal
			// prendrait la page d'accueil pour la page courante. Un « destination »
			// apporté par le visiteur n'est repris que s'il reste interne : un
			// renvoi vers un autre site après la connexion serait un abus de
			// confiance.
			$retour = $request->query->get('destination');
			if (!$this->interne($retour)) {
				$retour = $request->getRequestUri();
			}
			if ($this->interne($retour)) {
				$request->query->set('destination', $retour);
			}
			$this->oidcSession->saveDestination();
			$this->oidcSession->saveOp('login');

			return $plugin->authorize($this->claims->getScopes($plugin));
		}
		catch (\Throwable $e) {
			\Drupal::logger('fidfh_sso_drupal')->error('SSO non configuré ou injoignable pour le client @client : @message', [
				'@client' => self::CLIENT,
				'@message' => $e->getMessage(),
			]);
			return new Response(
				"Connexion indisponible : le SSO n'est pas configuré (lancer stacks/drupal/install.sh).",
				503,
				self::ENTETES
			);
		}
	}

	/**
	 * Une adresse interne au site : un chemin absolu, ni « //hôte » ni « /\hôte »
	 * (que les navigateurs lisent comme un changement d'hôte).
	 */
	private function interne(mixed $valeur): bool {
		return is_string($valeur)
			&& str_starts_with($valeur, '/')
			&& !str_starts_with($valeur, '//')
			&& !str_starts_with($valeur, '/\\');
	}

	/**
	 * Le chemin correspond-il à l'une de ces expressions ?
	 */
	private function correspond(string $chemin, array $expressions): bool {
		foreach ($expressions as $expression) {
			if (preg_match($expression, $chemin) === 1) {
				return TRUE;
			}
		}
		return FALSE;
	}

}
