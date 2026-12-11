#!/usr/bin/env bash
#
# Pile Frappe — installation et mise à jour, en root DANS la VM (rôles
# « frappe » : formations, chat ; « frappe-int » : messagerie, le chat interne),
# par scripts/role.sh ; répertoire /opt/fidfh/frappe).
#
#   1. .env : adresses calculées, secrets propres tirés au hasard, secret du
#      client SSO apporté par l'hôte (généré par keycloak, ou par vpn) ;
#   2. image tirée du registre à chaque passage (la CI la reconstruit sous le
#      même tag), pile levée ;
#   3. un site par nom public (create-site.sh) : connexion obligatoire par
#      Keycloak, de toute page ; un site existant migre quand l'image change ;
#   4. contrôles : chaque site renvoie un visiteur non connecté vers Keycloak.
#
# La visio (Suite, Meet) n'est pas sur ce banc : Suite exige la branche de
# développement de Frappe, elle a la pile « suite » (stacks/suite), déployée
# juste après celle-ci sur la même VM.
#
# Aucun secret n'est affiché. Idempotent : un site existe n'est pas recréé,
# ses réglages sont remis aux valeurs attendues.

. /opt/fidfh/common/lib.sh

if [ "$FIDFH_ROLE" = frappe-int ]; then
	INTERNE=1
else
	INTERNE=0
fi

etape "Pile Frappe ($FIDFH_ROLE) : préparation du .env"
fidfh_secrets_partages
env_init
# Le nom du projet Compose (conteneurs, volumes, réseau) : ce dossier porte le
# banc de la branche stable. « frappe-dmz » est son nom d'origine ; il vaut
# dans les deux zones, et le changer renommerait les volumes (les sites).
env_set COMPOSE_PROJECT_NAME frappe-dmz
env_set COMPOSE_FILE "compose.yaml:compose.caddy.yaml"
env_set CUSTOM_IMAGE ghcr.io/bourezbastien/fidfh-frappe
env_set CUSTOM_TAG v16.64.0
env_set PULL_POLICY missing
env_set HTTP_BIND_ADDRESS "$FIDFH_IP"
env_set FRAPPE_BIND_ADDRESS "$FIDFH_IP"
env_set HTTP_PUBLISH_PORT 8080
env_set NGINX_LISTEN_PORT 8080
env_set SITE_SUFFIX "$FIDFH_DOMAIN"
env_set SITE_SCHEME https
env_set KEYCLOAK_SIGNUPS Allow
env_set DISABLE_PASSWORD_LOGIN 1
env_set SSO_AUTO_REDIRECT 1
# Tout visiteur part vers Keycloak, de toute page, et revient à la page demandée
# après la connexion ; à sa déconnexion, la session Keycloak se ferme aussi.
env_set SSO_REDIRECT_ALL 1
env_set SSO_LOGOUT_END_SESSION 1
# Les Role Profile que les sites donnent (create-site.sh les crée), et les
# rôles de chacun : un compte qui en porte un n'a que leurs rôles réunis.
env_set SSO_ROLE_PROFILES_DEFS '{"FIDFH Student": ["LMS Student"], "FIDFH Member": ["Raven User"], "FIDFH Staff": ["Raven User"]}'
if [ "$INTERNE" = 1 ]; then
	# Zone interne : l'inverseur est celui de la VM VPN, l'émetteur le Keycloak
	# Interne qu'elle porte. Le chat interne (Raven) et son nom propre : la
	# Suite, elle, a son banc à part.
	env_set UPSTREAM_REAL_IP_ADDRESS "$(fidfh_ip vpn)"
	env_set PROXY_IP "$(fidfh_ip vpn)"
	env_set KEYCLOAK_HOST "$(fidfh_fqdn vpn)"
	env_set KEYCLOAK_BASE_URL "https://$(fidfh_fqdn vpn)/auth/realms/fidfh-interne"
	env_set KEYCLOAK_CLIENT_ID frappe_interne
	env_set SSO_ROLE_PROFILES_MESSAGERIE '{"formations": "FIDFH Staff", "supervision": "FIDFH Staff"}'
	env_set SSO_REQUIRED_GROUPS_MESSAGERIE '["formations", "supervision"]'
	# Les réglages de l'ancien site « suite » de ce banc (avant la pile Suite).
	sed -i '/^SSO_ROLE_PROFILES_SUITE=/d; /^SSO_REQUIRED_GROUPS_SUITE=/d' .env
	secret=${SSO_INTERNE_FRAPPE:-}
	[ -n "$secret" ] || die "SSO_INTERNE_FRAPPE manque : lancer d'abord « role.sh vpn $FIDFH_ENV », puis « role.sh frappe-int »"
else
	env_set UPSTREAM_REAL_IP_ADDRESS "$(fidfh_ip proxy)"
	env_set PROXY_IP "$(fidfh_ip proxy)"
	env_set KEYCLOAK_HOST "$(fidfh_fqdn id)"
	env_set KEYCLOAK_BASE_URL "https://$(fidfh_fqdn id)/realms/fidfh-public"
	env_set KEYCLOAK_CLIENT_ID frappe_public
	# Zone publique : chaque site exige l'un des deux groupes du realm Public.
	# Ils donnent leur rôle sur formations (FIDFH Student) et sur chat (FIDFH
	# Member) ; la visio, elle, est sur la pile Suite.
	env_set SSO_ROLE_PROFILES_FORMATIONS '{"lms-student": "FIDFH Student"}'
	env_set SSO_REQUIRED_GROUPS_FORMATIONS '["lms-student", "formations"]'
	env_set SSO_ROLE_PROFILES_CHAT '{"lms-student": "FIDFH Member", "formations": "FIDFH Member"}'
	env_set SSO_REQUIRED_GROUPS_CHAT '["lms-student", "formations"]'
	# Les réglages de l'ancien site « visio » de ce banc (avant la pile Suite).
	sed -i '/^SSO_.*_VISIO=/d; /^SFU_URL=/d' .env
	secret=${SSO_PUBLIC_FRAPPE:-}
	[ -n "$secret" ] || die "SSO_PUBLIC_FRAPPE manque : lancer d'abord « role.sh keycloak $FIDFH_ENV », puis « role.sh frappe »"
fi
env_set KEYCLOAK_CLIENT_SECRET "$secret"
unset secret
env_secret DB_PASSWORD
env_secret ADMIN_PASSWORD
echo "  .env prêt"

etape "Image et démarrage de la pile"
# La CI reconstruit l'image sous le même tag : il faut la reprendre à chaque
# passage. La politique « missing » de la pile (PULL_POLICY) sauterait une
# image déjà présente (vu au rodage : la nouvelle image n'arrivait jamais).
docker compose pull --policy always --quiet 2>/dev/null || docker compose pull --policy always
compose_up
# La base doit être saine et le configurateur terminé : les sites en dépendent.
n=0
until docker compose exec -T backend grep -q db_host sites/common_site_config.json >/dev/null 2>&1; do
	n=$((n + 1))
	[ "$n" -lt 60 ] || { docker compose ps --all >&2; docker compose logs --tail 30 >&2; die "le configurateur ne termine pas"; }
	sleep 5
done
wait_healthy 180 >/dev/null || { docker compose ps --all >&2; die "des conteneurs de la pile ne tournent pas"; }
echo "  pile levée"

etape "Sites (connexion obligatoire par Keycloak)"
# « nom public|applications installées ».
if [ "$INTERNE" = 1 ]; then
	SITES=("$(fidfh_fqdn messagerie)|raven")
else
	SITES=("$(fidfh_fqdn formations)|payments lms" "$(fidfh_fqdn chat)|raven")
fi
# Un ancien site « visio » (ou « suite ») de ce banc n'a plus lieu d'y être :
# Suite n'y est plus dans l'image. Il est retiré — la pile Suite recrée le
# sien sur son propre banc (les sites de test ne portent rien à garder).
if [ "$INTERNE" = 1 ]; then
	ancien=$(fidfh_fqdn suite)
else
	ancien=$(fidfh_fqdn visio)
fi
if docker compose exec -T backend test -d "sites/$ancien" 2>/dev/null; then
	# Sans sauvegarde (rien à garder d'un site retiré), et avec le mot de passe
	# root de la base (DB_PASSWORD : compose.yaml le donne à MariaDB), passé
	# comme à « bench new-site » (create-site.sh). Frappe le demande sinon au
	# terminal : sans terminal, la commande échouait d'un EOF sans que le rôle
	# dise pourquoi (vu au rodage). Les dernières lignes de sa sortie sont donc
	# gardées pour l'arrêt.
	sortie=$(docker compose exec -T backend bench --site "$ancien" drop-site "$ancien" \
		--no-backup --db-root-username root --db-root-password "$(env_get DB_PASSWORD)" 2>&1) || {
		echo "$sortie" | tail -n 6 >&2
		die "l ancien site $ancien n a pas pu être retiré du banc"
	}
	unset sortie
	echo "  ancien site $ancien retiré de ce banc (la visio a sa pile)"
fi
# Frappe ne supprime pas le dossier d'un site retiré : il le déplace vers
# « archived/sites », dans le conteneur. Rien n'est à garder : la copie est
# retirée à chaque passage (le joker s'étend dans le conteneur : Frappe
# numérote une seconde archive du même nom).
docker compose exec -T backend sh -c 'rm -rf "/home/frappe/frappe-bench/archived/sites/$1"*' _ "$ancien" >/dev/null 2>&1 ||
	die "la copie archivée de $ancien n a pas pu être retirée"
for entree in "${SITES[@]}"; do
	nom=${entree%%|*}
	# shellcheck disable=SC2086
	bash ./create-site.sh "${nom%%.$FIDFH_DOMAIN}" ${entree#*|}
done
# Les processus web gardent la configuration d'un site en mémoire pendant 60 s :
# on les relance, les réglages s'appliquent dès maintenant.
docker compose restart -t 20 backend >/dev/null
n=0
until docker compose exec -T backend curl -s --fail -H "Host: ${nom%%|*}" http://127.0.0.1:8000/api/method/ping >/dev/null 2>&1; do
	n=$((n + 1))
	[ "$n" -lt 30 ] || die "backend sans réponse après son relancement"
	sleep 2
done

etape "Contrôles"
for entree in "${SITES[@]}"; do
	nom=${entree%%|*}
	# Un visiteur non connecté demande la page d'accueil : il part vers Keycloak.
	reponse=$(curl -s -o /dev/null -m 30 -D - -H "Host: $nom" -H "X-Forwarded-Proto: https" "http://$FIDFH_IP:8080/")
	code=$(head -n 1 <<< "$reponse" | tr -d '\r' | awk '{print $2}')
	ou=$(awk 'tolower($1) == "location:" { print $2; exit }' <<< "$reponse" | tr -d '\r')
	if [ "$code" = 302 ] && [[ $ou == https://* ]]; then
		ok "$nom : non connecté → $ou"
	else
		ko "$nom : réponse inattendue (code $code, location « $ou »)"
	fi
	# Une page profonde aussi : le renvoi est de toute page (fidfh_sso).
	code=$(curl -s -o /dev/null -m 30 -H "Host: $nom" -H "X-Forwarded-Proto: https" -w '%{http_code}' "http://$FIDFH_IP:8080/app")
	[ "$code" = 302 ] || ko "$nom : une page profonde répond $code à un visiteur (302 attendu)"
done
fidfh_resume
echo "== Pile Frappe installée : $(for entree in "${SITES[@]}"; do printf '%s ' "${entree%%|*}"; done)"
