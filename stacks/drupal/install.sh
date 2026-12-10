#!/usr/bin/env bash
#
# Drupal — installation et mise à jour de la pile, en root DANS la VM (rôles
# « drupal » et « drupal-int », par scripts/role.sh ; répertoire
# /opt/fidfh/drupal). Idempotent : le relancer met à jour, sans perdre les
# secrets ni les données.
#
# Une seule pile, deux rôles. FIDFH_ROLE choisit :
#   drupal      extranet : nom public de « extranet » ; Keycloak Public (realm
#               fidfh-public), client drupal_extranet, secret SSO_PUBLIC_DRUPAL ;
#               joint par le nom public de Keycloak, résolu vers le proxy de
#               la DMZ ;
#   drupal-int  intranet : nom public de « intranet » ; Keycloak Interne (realm
#               fidfh-interne), client drupal_intranet, secret SSO_INTERNE_DRUPAL ;
#               joint par le nom public du VPN, résolu vers le VPN.
#
#   1. .env : valeurs calculées d'après le rôle, secrets tirés au hasard s'ils
#      manquent ;
#   2. image tirée, pile levée : au premier démarrage, l'image installe Open
#      Intranet (plusieurs minutes), puis active openid_connect et
#      fidfh_sso_drupal ;
#   3. mises à jour de la base de données d'une image nouvelle (drush updatedb) ;
#   4. réglages SSO écrits dans Drupal (drush config:set) : émetteur, points
#      d'accès, client, vérification du id_token. L'image ne les contient pas ;
#   5. caches reconstruits.
#
# S'arrête, avec un message, s'il manque le secret du client SSO : c'est la
# pile qui le déclare qui le génère (keycloak, ou vpn).
#
# Aucun secret n'est affiché : le secret du client passe par l'entrée standard
# de drush, jamais par la ligne de commande ni une sortie.

. /opt/fidfh/common/lib.sh

CLIENT_OIDC=openid_connect.client.keycloak

[ "$(id -u)" = 0 ] || die "à lancer en root dans la VM"
command -v docker >/dev/null || die "docker est requis dans la VM"
[ -d /opt/fidfh ] || die "/opt/fidfh absent : la pile n'est pas à sa place"
for fichier in .env.example compose.yaml; do
	[ -f "$fichier" ] || die "$fichier introuvable dans $(pwd)"
done

# compose_up manque aux premières versions de lib.sh : même commande, en local.
# Une version apportée par lib.sh l'emporte.
if ! declare -F compose_up >/dev/null; then
	compose_up() { docker compose up -d --remove-orphans; }
fi

# drupal_drush : drush dans le conteneur, comme le service web (www-data), pour
# que les caches qu'il écrit lui appartiennent. Dossier personnel jetable.
drupal_drush() {
	docker compose exec -T -u www-data -e HOME=/tmp/fidfh-home drupal drush "$@"
}

# regler OBJET CLEF VALEUR FORMAT : écrit une clé de configuration. FORMAT
# vaut « string » (valeur prise telle quelle : adresses, identifiants) ou
# « yaml » (booléens, listes). Rien n'est affiché ; un échec arrête.
regler() {
	drupal_drush config:set --yes "--input-format=$4" "$1" "$2" "$3" >/dev/null ||
		die "drush config:set $1 $2 a échoué"
}

# regler_liste OBJET CLEF [ÉLÉMENT…] : écrit une liste, vide ou non. drush 13
# ne prend pas une liste vide par config:set (« TypeError … Parser::parse():
# Argument #1 must be of type string, array given ») — vu au rodage. Les
# éléments sont des mots fixes, écrits ici sans secret.
regler_liste() {
	local objet=$1 clef=$2
	shift 2
	local -a elements=()
	local e
	for e in "$@"; do elements+=("'${e//\'/''}'"); done
	drupal_drush php:eval "\Drupal::configFactory()->getEditable('$objet')->set('$clef', [$(IFS=, ; echo "${elements[*]}")])->save();" >/dev/null ||
		die "écriture de la liste $objet $clef refusée par drush"
}

# attendre_site DÉLAI : attend que le conteneur « drupal » soit sain. Rend faux
# dès que son point d'entrée renonce (arrêts ou redémarrages en boucle), ou qu'il
# est déclaré malsain : inutile d'attendre la fin du délai pour lire son erreur.
# Seuls trois états attendent : créé, en cours de démarrage (« starting », tant
# que dure le délai de grâce du point de contrôle), sain.
attendre_site() {
	local delai=${1:-1800} debut=$SECONDS id etat
	while [ $((SECONDS - debut)) -lt "$delai" ]; do
		id=$({ docker compose ps --all --quiet drupal 2>/dev/null || true; } | head -n 1)
		if [ -n "$id" ]; then
			etat=$(docker inspect --format '{{.State.Status}} {{if .State.Health}}{{.State.Health.Status}}{{end}} {{.RestartCount}}' "$id" 2>/dev/null || true)
			case "$etat" in
				"running healthy "*) return 0 ;;
				"running starting "* | created\ *) ;;
				*) return 1 ;;
			esac
		fi
		sleep 10
	done
	return 1
}

# --- 1. Paramètres du rôle ------------------------------------------------------
etape "Paramètres"
case "${FIDFH_ROLE:-}" in
	drupal)
		APPLICATION=extranet
		NOM_KEYCLOAK=$(fidfh_fqdn id)
		EMETTEUR="https://${NOM_KEYCLOAK}/realms/fidfh-public"
		CLIENT=drupal_extranet
		SECRET=SSO_PUBLIC_DRUPAL
		PILE_SOURCE=keycloak
		ADRESSE_SSO=$(fidfh_ip proxy)
		# Groupes du realm Public qui ouvrent l'extranet.
		GROUPES_SSO="lms-student formations"
		;;
	drupal-int)
		APPLICATION=intranet
		NOM_KEYCLOAK=$(fidfh_fqdn vpn)
		EMETTEUR="https://${NOM_KEYCLOAK}/auth/realms/fidfh-interne"
		CLIENT=drupal_intranet
		SECRET=SSO_INTERNE_DRUPAL
		PILE_SOURCE=vpn
		ADRESSE_SSO=$(fidfh_ip vpn)
		# Groupes du realm Interne qui ouvrent l'intranet.
		GROUPES_SSO="formations supervision"
		;;
	*)
		die "FIDFH_ROLE doit valoir « drupal » ou « drupal-int » (lu : « ${FIDFH_ROLE:-vide} ») : lancer par scripts/role.sh"
		;;
esac

# Le secret du client SSO : connu de Keycloak et de Drupal, apporté par role.sh.
fidfh_secrets_partages
secret_client=${!SECRET:-}
[ -n "$secret_client" ] ||
	die "le secret $SECRET manque : lancer d'abord « role.sh $PILE_SOURCE $FIDFH_ENV » (la pile $PILE_SOURCE génère les secrets des clients SSO)"

env_init
env_set FIDFH_ENV "$FIDFH_ENV"
env_set FIDFH_IP "${FIDFH_IP:-$(fidfh_ip "$FIDFH_ROLE")}"
env_set DRUPAL_SITE_NAME "$(fidfh_fqdn "$APPLICATION")"
# Drupal joint Keycloak par son nom public (extra_hosts), résolu vers la machine
# qui le sert. C'est la même qui lui transmet les visiteurs : la seule dont il
# croie les en-têtes X-Forwarded-*.
env_set DRUPAL_SSO_HOST "$NOM_KEYCLOAK"
env_set DRUPAL_SSO_HOST_IP "$ADRESSE_SSO"
env_set DRUPAL_PROXY_ADDRESSES "$ADRESSE_SSO"
# Mémoire de la pile : écrits dans Drupal à l'étape 4.
env_set SSO_ISSUER "$EMETTEUR"
env_set SSO_CLIENT_ID "$CLIENT"
for cle in DRUPAL_DB_PASSWORD DRUPAL_DB_ROOT_PASSWORD DRUPAL_HASH_SALT DRUPAL_ADMIN_PASSWORD; do
	env_secret "$cle"
done
ok ".env prêt : $(fidfh_fqdn "$APPLICATION"), SSO $EMETTEUR"

# Racine de l'autorité locale de l'infrastructure, s'il y en a une : le proxy de
# la DMZ en émet une quand il n'a pas de jeton Cloudflare, et l'exporte dans
# ca-root.crt de SA VM. Copiée dans /opt/fidfh/common de celle-ci, elle est
# apportée au conteneur pour ses appels à Keycloak. Le fichier existe toujours :
# vide, il ne change rien. Il est écrit à même (jamais remplacé) : le conteneur
# en cours le garde monté et voit la version nouvelle.
if [ -s /opt/fidfh/common/ca-root.crt ]; then
	cat /opt/fidfh/common/ca-root.crt >autorite-locale.crt
	chmod 0644 autorite-locale.crt
	echo "  racine de l'autorité locale apportée au conteneur"
else
	: >autorite-locale.crt
fi

# --- 2. Image et démarrage ------------------------------------------------------
etape "Image et démarrage de la pile"
# L'étiquette de l'image peut être reconstruite (correctifs du module, de
# l'image) : on la tire à chaque passage pour recevoir la version publiée.
docker compose pull --quiet drupal ||
	die "tirage de ghcr.io/bourezbastien/fidfh-drupal impossible : vérifier que le flux de travail images-drupal a construit et publié l'image"
compose_up || die "docker compose up a échoué (messages ci-dessus)"
# Au premier démarrage, le conteneur installe le site avant d'ouvrir nginx : le
# point de contrôle ne réussit qu'ensuite. Un point d'entrée qui renonce est vu
# tout de suite, sans attendre la fin du délai.
if ! attendre_site 1800; then
	docker compose ps --all >&2
	docker compose logs --tail 60 drupal >&2
	die "Drupal ne devient pas sain (installation interrompue ? journaux ci-dessus)"
fi
wait_healthy 120 || {
	docker compose ps --all >&2
	die "conteneurs non sains après le démarrage de Drupal (docker compose ps ci-dessus)"
}
ok "conteneurs sains (première installation faite si c'était la première fois)"

# --- 3. Base de données d'une image nouvelle ------------------------------------
# Sans effet sur le site qui vient d'être installé ou sur une image inchangée.
# Les réglages d'openid_connect s'écrivent après : une mise à jour peut en
# changer le schéma.
etape "Mises à jour de la base de données"
drupal_drush updatedb --yes >/dev/null || die "drush updatedb a échoué (mises à jour de la base)"
ok "base à jour du code de l'image"

# --- 4. Réglages SSO ------------------------------------------------------------
# Les réglages de la recette « openintranet_sso_keycloak » de la distribution,
# adaptés à la connexion forcée :
#   override_registration_settings  l'inscription locale est fermée
#                                   (user.settings : admin_only) : sans ceci,
#                                   aucun compte ne serait créé au premier
#                                   passage ;
#   always_save_userinfo            nom et adresse mis à jour à chaque connexion ;
#   connect_existing_users = false  un compte Keycloak ne prend jamais la place
#                                   d'un compte Drupal préexistant (par son
#                                   adresse) : tous les comptes viennent de
#                                   Keycloak ;
#   autostart_login = false         inutile : fidfh_sso_drupal renvoie avant lui ;
#   end_session_enabled             se déconnecter ferme aussi la session
#                                   Keycloak Interne ou Public.
etape "Réglages SSO dans Drupal ($EMETTEUR, client $CLIENT)"
regler openid_connect.settings override_registration_settings true yaml
regler openid_connect.settings always_save_userinfo true yaml
regler openid_connect.settings connect_existing_users false yaml
regler openid_connect.settings autostart_login false yaml
regler openid_connect.settings end_session_enabled true yaml
regler openid_connect.settings user_login_display hidden string

regler "$CLIENT_OIDC" settings.client_id "$CLIENT" string
regler "$CLIENT_OIDC" settings.issuer_url "$EMETTEUR" string
regler "$CLIENT_OIDC" settings.authorization_endpoint "$EMETTEUR/protocol/openid-connect/auth" string
regler "$CLIENT_OIDC" settings.token_endpoint "$EMETTEUR/protocol/openid-connect/token" string
regler "$CLIENT_OIDC" settings.userinfo_endpoint "$EMETTEUR/protocol/openid-connect/userinfo" string
regler "$CLIENT_OIDC" settings.end_session_endpoint "$EMETTEUR/protocol/openid-connect/logout" string
# Vérification stricte du id_token (signature par les clés du realm, émetteur,
# audience, nonce) : refus de la connexion si l'un manque.
regler "$CLIENT_OIDC" settings.issuer "$EMETTEUR" string
regler "$CLIENT_OIDC" settings.jwks_uri "$EMETTEUR/protocol/openid-connect/certs" string
regler "$CLIENT_OIDC" settings.verify_id_token strict yaml
regler_liste "$CLIENT_OIDC" settings.id_token_signing_algorithms RS256
# Pas de « prompt=login » (réglage par défaut du module) : Keycloak réutilise
# sa session SSO quand elle existe.
regler_liste "$CLIENT_OIDC" settings.prompt
regler_liste "$CLIENT_OIDC" settings.scopes openid email profile
regler "$CLIENT_OIDC" status true yaml

# Le secret par l'entrée standard (« - ») : ni dans la ligne de commande, ni
# dans une sortie, même en cas d'échec.
if ! printf '%s' "$secret_client" |
	drupal_drush config:set --yes --input-format=string "$CLIENT_OIDC" settings.client_secret - >/dev/null 2>&1; then
	unset secret_client
	die "écriture du secret du client refusée par drush (config:set $CLIENT_OIDC settings.client_secret)"
fi
unset secret_client

# La distribution active aussi « anonymous_redirect », qui renonce à la page
# demandée pour renvoyer tout visiteur anonyme vers /user/login — le rappel de
# Keycloak (/openid-connect/…) compris, d'où une boucle de connexion, et la page
# de santé. fidfh_sso_drupal assure déjà cette redirection, avec ses dispenses :
# celle de la distribution est coupée, pour qu'une seule décide.
regler anonymous_redirect.settings enable_redirect false yaml

# Seuls les comptes d'au moins un de ces groupes entrent (point d'entrée
# « openid_connect_pre_authorize » de fidfh_sso_drupal) : un compte sans aucun
# n'a ni session, ni compte créé.
regler_liste fidfh_sso_drupal.settings groupes_exiges $GROUPES_SSO

# --- 5. Caches ------------------------------------------------------------------
drupal_drush cache:rebuild >/dev/null || die "drush cache:rebuild a échoué"
ok "réglages SSO écrits : $EMETTEUR, client $CLIENT, id_token vérifié strictement"

fidfh_resume
