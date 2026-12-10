<?php

/**
 * @file
 * Contrôle à la construction de l'image : le module fidfh_sso_drupal doit
 * charger, et ce dont il dépend dans openid_connect et le cœur doit exister.
 *
 * Lancé par le Containerfile (étape « runtime »), après la copie du module.
 * Une classe qui ne charge pas, une méthode ou un service disparu, un chemin de
 * route déplacé : la construction s'arrête ici. Sans cela, l'échec ne
 * paraîtrait qu'à la première requête d'un visiteur.
 *
 * Ici, pas de noyau Drupal : les classes viennent de l'autoloadeur de Composer
 * et, pour les deux modules, de l'espace de noms ajouté à la main au chargeur
 * (voir plus bas).
 *
 *   php /usr/local/lib/fidfh/check-oidc-api.php
 */

declare(strict_types=1);

use Drupal\Core\Entity\EntityTypeManagerInterface;
use Drupal\Core\Session\AccountProxyInterface;
use Drupal\fidfh_sso_drupal\Controller\Sante;
use Drupal\fidfh_sso_drupal\EventSubscriber\RedirectionAnonyme;
use Drupal\openid_connect\OpenIDConnectClaims;
use Drupal\openid_connect\OpenIDConnectClientEntityInterface;
use Drupal\openid_connect\OpenIDConnectSessionInterface;
use Drupal\openid_connect\Plugin\OpenIDConnectClientInterface;
use Symfony\Component\Yaml\Yaml;

const RACINE = '/opt/drupal';
const MODULE = RACINE . '/web/modules/custom/fidfh_sso_drupal';
const OPENID_CONNECT = RACINE . '/web/modules/contrib/openid_connect';

$chargeur = require RACINE . '/vendor/autoload.php';
// L'autoloadeur de Composer ne connaît ni fidfh_sso_drupal ni openid_connect :
// openid_connect ne déclare aucun espace de noms à Composer (sa section
// « autoload » est absente de son composer.json), et le module FIDFH est hors
// Composer (web/modules/custom). C'est Drupal qui ajoute à l'exécution celui de
// chaque module installé, sur son dossier « src » (cœur :
// DrupalKernel::classLoaderAddMultiplePsr4()). Sans noyau, même ajout ici.
// Avant toute recherche : PHP retient, pour tout le processus, l'échec de
// chargement d'une classe ; cherchée avant cette ligne, elle resterait
// introuvable même une fois son espace de noms enregistré.
foreach ([
	'fidfh_sso_drupal' => MODULE,
	'openid_connect' => OPENID_CONNECT,
] as $module => $dossier) {
	$chargeur->addPsr4('Drupal\\' . $module . '\\', "$dossier/src");
}

$erreurs = [];

// --- 1. Les classes et interfaces employées, chargées une à une ---------------
foreach ([
	Sante::class,
	RedirectionAnonyme::class,
	EntityTypeManagerInterface::class,
	AccountProxyInterface::class,
	OpenIDConnectClaims::class,
	OpenIDConnectClientEntityInterface::class,
	OpenIDConnectClientInterface::class,
	OpenIDConnectSessionInterface::class,
	\Symfony\Component\HttpFoundation\Session\SessionInterface::class,
	\Drupal\Core\Routing\LocalRedirectResponse::class,
] as $nom) {
	if (!class_exists($nom) && !interface_exists($nom)) {
		$erreurs[] = "introuvable, ou l'une de ses dépendances l'est : $nom";
	}
}

// --- 2. Les méthodes appelées --------------------------------------------------
foreach ([
	[OpenIDConnectClientInterface::class, 'authorize'],
	[OpenIDConnectClientInterface::class, 'getEndpoints'],
	[OpenIDConnectClientInterface::class, 'getClientScopes'],
	[OpenIDConnectClientEntityInterface::class, 'getPlugin'],
	[OpenIDConnectSessionInterface::class, 'saveDestination'],
	[OpenIDConnectSessionInterface::class, 'saveOp'],
	[OpenIDConnectClaims::class, 'getScopes'],
] as [$classe, $methode]) {
	if (!method_exists($classe, $methode)) {
        $erreurs[] = "méthode absente : $classe::$methode()";
    }
}

// --- 2b. Le point d'entrée d'autorisation que le module implémente -------------
// fidfh_sso_drupal.module refuse, par « openid_connect_pre_authorize », la
// connexion d'un compte sans groupe requis : il lit $context['userinfo'] et
// rend FAUX pour refuser. Les deux doivent rester vrais dans openid_connect.
$api = '';
foreach (glob(OPENID_CONNECT . '/*.api.php') ?: [] as $fichier) {
	$api .= (string) file_get_contents($fichier);
}
if (preg_match('/function hook_openid_connect_pre_authorize\s*\(/', $api) !== 1) {
	$erreurs[] = "point d'entrée absent d'openid_connect : hook_openid_connect_pre_authorize()";
}
elseif (preg_match('/^function hook_openid_connect_pre_authorize\s*\([^)]*array\s+\$context/im', $api) !== 1) {
	$erreurs[] = "hook_openid_connect_pre_authorize() ne reçoit plus le contexte en second argument";
}
$lire_source = static function (string $chemin): string {
	$contenu = file_get_contents($chemin);
	return is_string($contenu) ? $contenu : '';
};
$autorisation = $lire_source(OPENID_CONNECT . '/src/OpenIDConnect.php');
// Motifs entre simples guillemets : dans une chaîne PHP à doubles guillemets,
// « \$ » rend un dollar sans sa barre oblique inverse — une ancre de fin, dans
// le motif, qui ne trouve rien (vu à la première construction).
foreach ([
	"le contexte porte « userinfo »" => '/\x27userinfo\x27\s*=>\s*\$userinfo/',
	"FAUX, rendu par un module, refuse la connexion" => '/in_array\(FALSE,\s*\$results,\s*TRUE\)/',
] as $attente => $motif) {
	if (preg_match($motif, $autorisation) !== 1) {
		$erreurs[] = "OpenIDConnect.php : $attente (fidfh_sso_drupal.module le suppose)";
	}
}
$module_fonctions = $lire_source(MODULE . '/fidfh_sso_drupal.module');
if (preg_match('/^function fidfh_sso_drupal_openid_connect_pre_authorize\s*\([^)]*array\s+\$context/m', $module_fonctions) !== 1) {
	$erreurs[] = "fidfh_sso_drupal.module : point d'entrée openid_connect_pre_authorize mal déclaré";
}

// --- 3. Les chemins de routes que le module reconnaît --------------------------
$lire = function (string $fichier, array $routes) use (&$erreurs): array {
	$chemins = array_fill_keys($routes, NULL);
	if (!is_file(RACINE . $fichier)) {
		$erreurs[] = "fichier de routes absent : $fichier";
		return $chemins;
	}
	try {
		$yaml = Yaml::parseFile(RACINE . $fichier, Yaml::PARSE_CUSTOM_TAGS);
	}
	catch (Throwable $e) {
		$erreurs[] = "fichier de routes illisible : $fichier";
		return $chemins;
	}
	foreach ($routes as $route) {
		$chemins[$route] = is_array($yaml) && isset($yaml[$route]['path']) && is_string($yaml[$route]['path'])
			? $yaml[$route]['path'] : NULL;
	}
	return $chemins;
};

$attendus = [
	'/web/modules/contrib/openid_connect/openid_connect.routing.yml' => [
		// Le rappel de Keycloak : dispensé de connexion par « /openid-connect/ ».
		'openid_connect.redirect_controller_redirect' => '/openid-connect/{openid_connect_client}',
	],
	'/web/core/modules/user/user.routing.yml' => [
		// Fermés par le module.
		'user.register' => '/user/register',
		'user.pass' => '/user/password',
		// Renvoyés vers Keycloak.
		'user.login' => '/user/login',
	],
];
foreach ($attendus as $fichier => $routes) {
	foreach ($lire($fichier, array_keys($routes)) as $route => $chemin) {
		if ($chemin !== $routes[$route]) {
			$erreurs[] = "la route $route n'a plus le chemin attendu ($routes[$route]) : "
				. var_export($chemin, TRUE);
		}
	}
}

// --- 4. Les fichiers YAML du module --------------------------------------------
$fichiers = [
	'fidfh_sso_drupal.info.yml',
	'fidfh_sso_drupal.routing.yml',
	'fidfh_sso_drupal.services.yml',
	'config/install/openid_connect.client.keycloak.yml',
];
$yaml_module = [];
foreach ($fichiers as $fichier) {
	try {
		$yaml_module[$fichier] = Yaml::parseFile(MODULE . '/' . $fichier, Yaml::PARSE_CUSTOM_TAGS);
	}
	catch (Throwable $e) {
		$erreurs[] = "$fichier illisible : " . $e->getMessage();
	}
}

$info = $yaml_module['fidfh_sso_drupal.info.yml'] ?? [];
if (($info['type'] ?? NULL) !== 'module' || !in_array('openid_connect:openid_connect', $info['dependencies'] ?? [], TRUE)) {
	$erreurs[] = "fidfh_sso_drupal.info.yml : type ou dépendance openid_connect absent";
}
if ((($yaml_module['fidfh_sso_drupal.routing.yml']['fidfh_sso_drupal.sante']['path'] ?? NULL)) !== '/fidfh-sante') {
	$erreurs[] = 'fidfh_sso_drupal.routing.yml : route fidfh_sso_drupal.sante absente';
}
$client = $yaml_module['config/install/openid_connect.client.keycloak.yml'] ?? [];
if (($client['id'] ?? NULL) !== RedirectionAnonyme::CLIENT || ($client['plugin'] ?? NULL) !== 'generic') {
	$erreurs[] = 'config/install/openid_connect.client.keycloak.yml : squelette du client inattendu';
}
// Le squelette est vide de réglages : la pile les écrit.
foreach (['client_id', 'client_secret', 'issuer_url', 'authorization_endpoint', 'token_endpoint', 'userinfo_endpoint'] as $clef) {
	if (($client['settings'][$clef] ?? NULL) !== '') {
		$erreurs[] = "config/install/openid_connect.client.keycloak.yml : $clef doit être vide dans l'image";
	}
}

// --- 5. Les services que le module injecte ------------------------------------
// Chaque « @service » de ses arguments doit être déclaré par le cœur ou par
// un module installé (openid_connect). Les fichiers qui ne se lisent pas sont
// sautés : ils ne sont pas en cause.
$declares = static function (): array {
	$trouves = [];
	$fichiers_yml = array_merge(
		[RACINE . '/web/core/core.services.yml'],
		glob(RACINE . '/web/core/modules/*/*.services.yml') ?: [],
		glob(RACINE . '/web/modules/contrib/*/*.services.yml') ?: [],
		glob(RACINE . '/web/profiles/*/*.services.yml') ?: []
	);
	sort($fichiers_yml);
	foreach (array_unique($fichiers_yml) as $fichier) {
		try {
			// Les fichiers de services du cœur portent des étiquettes propres à
		// Symfony (!tagged_iterator, !tagged_locator) : sans l'option qui les
		// admet, la lecture échoue et le fichier serait sauté.
		$yaml = Yaml::parseFile($fichier, Yaml::PARSE_CUSTOM_TAGS);
		}
		catch (Throwable $e) {
			continue;
		}
		foreach ($yaml['services'] ?? [] as $nom => $definition) {
			if (is_string($nom)) {
				$trouves[$nom] = TRUE;
			}
		}
	}
	return $trouves;
};
$services = $declares();
foreach ($yaml_module['fidfh_sso_drupal.services.yml']['services'] ?? [] as $nom => $definition) {
	foreach ($definition['arguments'] ?? [] as $argument) {
		if (is_string($argument) && str_starts_with($argument, '@') && !isset($services[substr($argument, 1)])) {
			$erreurs[] = "service injecté déclaré nulle part : $argument (dans $nom)";
		}
	}
}

if ($erreurs !== []) {
	fwrite(STDERR, "ERREUR : le module fidfh_sso_drupal ne s'accorde plus à openid_connect ni au cœur\n");
	foreach ($erreurs as $erreur) {
		fwrite(STDERR, "  - $erreur\n");
	}
	exit(1);
}

echo "fidfh_sso_drupal : classes, méthodes, services et chemins de routes vérifiés\n";
