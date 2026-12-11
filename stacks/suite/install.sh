#!/usr/bin/env bash
#
# Pile Suite — la visio Frappe Suite Meet, installation et mise à jour, en root
# DANS la VM par scripts/role.sh (rôle « frappe » : la visio publique, nom
# « visio » ; rôle « frappe-int » : la Suite interne, nom « suite », et sa
# visio). Répertoire /opt/fidfh/suite, sur la même VM que la pile Frappe.
#
# Suite v0.1.0 importe frappe.storage, un module que la branche de
# développement de Frappe a seul : il n'installe pas sur la v16. Cette pile a
# donc sa propre image (fidfh-suite : Frappe de développement épinglé par
# commit, cible backend_suite du Containerfile). Tout le reste est celui de la
# pile Frappe voisine : ses deux fichiers Compose, recopiés ici à chaque
# passage, et son script create-site.sh, appelé dans ce dossier. Seuls diffèrent
# le .env (image, port, site) et le banc : projet Compose, volumes, réseau et
# conteneurs propres.
#
#   1. fichiers Compose de la pile Frappe ;
#   2. .env : image, port 8090, adresses, secrets propres, secret du client SSO
#      et du SFU (apportés par l'hôte, ou par la pile « sfu » de cette VM) ;
#   3. image tirée du registre à chaque passage, pile levée ;
#   4. le site (create-site.sh) : connexion obligatoire par Keycloak, de toute
#      page. En zone publique, le lien d'invité d'une salle reste ouvert au
#      visiteur ; en zone interne, rien ne l'est (aucun invité extérieur) ;
#   5. contrôles.
#
# Ordre des piles sur la VM (fidfh_piles, stacks/common/lib.sh) : « frappe »,
# puis « sfu » (zone interne seulement : le SFU de la visio interne tourne sur
# cette VM et tire SFU_SECRET), puis « suite ». En zone publique, SFU_SECRET
# vient de la VM du SFU par l'hôte : « role.sh sfu » passe en premier.
#
# Aucun secret n'est affiché. Idempotent : un site existant n'est pas recréé,
# ses réglages sont remis aux valeurs attendues.

. /opt/fidfh/common/lib.sh

if [ "$FIDFH_ROLE" = frappe-int ]; then
	INTERNE=1
else
	INTERNE=0
fi
# Port publié de ce banc ; dans le conteneur, nginx garde son 8080.
PORT=8090
# Le Python du banc, seul à connaître les applications installées (editable).
PY=/home/frappe/frappe-bench/env/bin/python

etape "Pile Suite ($FIDFH_ROLE) : fichiers Compose de la pile Frappe"
for fichier in compose.yaml compose.caddy.yaml; do
	[ -f "../frappe/$fichier" ] ||
		die "../frappe/$fichier manque : role.sh copie les piles de la VM ensemble (fidfh_piles, stacks/common/lib.sh)"
	if ! cmp -s "../frappe/$fichier" "$fichier"; then
		cp "../frappe/$fichier" "${fichier}.nouveau"
		chmod 644 "${fichier}.nouveau"
		mv -f "${fichier}.nouveau" "$fichier"
	fi
done
ok "compose.yaml et compose.caddy.yaml : ceux de la pile Frappe"

etape "Pile Suite : préparation du .env"
fidfh_secrets_partages
# Zone interne : le SFU est sur cette même VM (pile « sfu », passée juste
# avant, qui exporte son secret dans /opt/fidfh/.secrets-export.env). Le
# seul SFU que le site interne puisse joindre est celui-là : son secret
# vient de CETTE ligne, même si l'environnement porte déjà celui du SFU
# public — apporté par l'hôte (fidfh_secrets_partages) pour la zone
# publique, et seul bon là-bas (vu le 2026-12-11 : le site interne signait
# avec le secret du SFU public, que le SFU interne refusait).
if [ "$INTERNE" = 1 ]; then
	SFU_SECRET=$(grep "^SFU_SECRET=..*" /opt/fidfh/.secrets-export.env 2>/dev/null | head -n 1 | cut -d= -f2- | tr -d "\r" || true)
	[ -n "$SFU_SECRET" ] ||
		die "SFU_SECRET manque dans /opt/fidfh/.secrets-export.env : lancer d'abord « role.sh frappe-int $FIDFH_ENV » (la pile « sfu » de cette VM l'y exporte au même passage)"
	export SFU_SECRET
else
	[ -n "${SFU_SECRET:-}" ] ||
		die "SFU_SECRET manque (secret du SFU public) : lancer d'abord « role.sh sfu $FIDFH_ENV », puis « role.sh frappe $FIDFH_ENV »"
fi
# Empreinte du secret du SFU de ce passage : les contrôles la confrontent à
# celle que le site connaît, sans afficher les valeurs.
empreinte_sfu=$(printf '%s' "$SFU_SECRET" | sha256sum | cut -c1-16)
env_init
env_set COMPOSE_PROJECT_NAME fidfh-suite
env_set COMPOSE_FILE "compose.yaml:compose.caddy.yaml"
env_set CUSTOM_IMAGE ghcr.io/bourezbastien/fidfh-suite
env_set CUSTOM_TAG v0.1.0
env_set PULL_POLICY missing
env_set HTTP_BIND_ADDRESS "$FIDFH_IP"
env_set FRAPPE_BIND_ADDRESS "$FIDFH_IP"
env_set HTTP_PUBLISH_PORT "$PORT"
env_set FRAPPE_HTTP_PORT "$PORT"
env_set NGINX_LISTEN_PORT 8080
env_set SITE_SUFFIX "$FIDFH_DOMAIN"
env_set SITE_SCHEME https
env_set KEYCLOAK_SIGNUPS Allow
env_set DISABLE_PASSWORD_LOGIN 1
# Tout visiteur part vers Keycloak, de toute page, et revient à la page demandée
# après la connexion ; à sa déconnexion, la session Keycloak se ferme aussi.
env_set SSO_AUTO_REDIRECT 1
env_set SSO_REDIRECT_ALL 1
env_set SSO_LOGOUT_END_SESSION 1
if [ "$INTERNE" = 1 ]; then
	# Zone interne : l'inverseur est celui de la VM VPN, l'émetteur le Keycloak
	# Interne qu'elle porte. Même client que le chat interne (pile Frappe).
	env_set UPSTREAM_REAL_IP_ADDRESS "$(fidfh_ip vpn)"
	env_set PROXY_IP "$(fidfh_ip vpn)"
	env_set KEYCLOAK_HOST "$(fidfh_fqdn vpn)"
	env_set KEYCLOAK_BASE_URL "https://$(fidfh_fqdn vpn)/auth/realms/fidfh-interne"
	env_set KEYCLOAK_CLIENT_ID frappe_interne
	# Les groupes des équipes seuls. Aucun chemin ouvert : un visiteur sans
	# session part vers Keycloak, lien d'invité d'une salle compris.
	env_set SSO_REQUIRED_GROUPS_SUITE '["formations", "supervision"]'
	sed -i '/^SSO_.*_VISIO=/d' .env
	env_set SFU_URL "https://$(fidfh_fqdn sfu-interne)"
	# Et aucun invité sans compte : le réglage du site Suite les exclut
	# (create-site.sh, VISIO_INVITES), pas seulement la page de la salle.
	env_set VISIO_INVITES 0
	secret=${SSO_INTERNE_FRAPPE:-}
	[ -n "$secret" ] || die "SSO_INTERNE_FRAPPE manque : lancer d'abord « role.sh vpn $FIDFH_ENV », puis « role.sh frappe-int »"
else
	env_set UPSTREAM_REAL_IP_ADDRESS "$(fidfh_ip proxy)"
	env_set PROXY_IP "$(fidfh_ip proxy)"
	env_set KEYCLOAK_HOST "$(fidfh_fqdn id)"
	env_set KEYCLOAK_BASE_URL "https://$(fidfh_fqdn id)/realms/fidfh-public"
	env_set KEYCLOAK_CLIENT_ID frappe_public
	# Zone publique : le site exige l'un des deux groupes du realm Public. De
	# lui, le visiteur n'atteint que le lien d'invité d'une salle (/meet/<salle>).
	env_set SSO_REQUIRED_GROUPS_VISIO '["lms-student", "formations"]'
	env_set SSO_OPEN_PATHS_VISIO '["/meet"]'
	sed -i '/^SSO_.*_SUITE=/d' .env
	env_set SFU_URL "https://$(fidfh_fqdn sfu)"
	env_set VISIO_INVITES 1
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
# image déjà présente (vu au rodage sur la pile Frappe : la nouvelle image
# n'arrivait jamais).
docker compose pull --policy always --quiet 2>/dev/null || docker compose pull --policy always
compose_up
# La base doit être saine et le configurateur terminé : le site en dépend.
n=0
until docker compose exec -T backend grep -q db_host sites/common_site_config.json >/dev/null 2>&1; do
	n=$((n + 1))
	[ "$n" -lt 60 ] || { docker compose ps --all >&2; docker compose logs --tail 30 >&2; die "le configurateur ne termine pas"; }
	sleep 5
done
wait_healthy 180 >/dev/null || { docker compose ps --all >&2; die "des conteneurs de la pile ne tournent pas"; }
echo "  pile levée"
# Suite importe frappe.storage : le module est là, ou ce n'est pas la bonne
# image (l'image de la branche stable, par exemple). Le banc a son propre
# Python (env/bin), seul à connaître les applications : « python » seul est
# celui de l'image (vu au rodage : « No module named frappe »).
docker compose exec -T backend "$PY" -c 'import frappe.storage.url' >/dev/null 2>&1 ||
	die "frappe.storage manque à l image : la pile Suite exige l image fidfh-suite (Frappe de développement)"
version=$(docker compose exec -T backend "$PY" -c 'import frappe; print(frappe.__version__)' 2>/dev/null | tail -n 1 | tr -d '[:space:]' || true)
ok "image : Frappe de développement ($version), frappe.storage présent"

etape "Site (connexion obligatoire par Keycloak)"
# Le script de la pile Frappe, lu dans ce dossier (FIDFH_BENCH_DIR) : même
# .env, même projet Compose. Le secret du SFU lui vient de l'environnement.
if [ "$INTERNE" = 1 ]; then
	nom=$(fidfh_fqdn suite)
else
	nom=$(fidfh_fqdn visio)
fi
FIDFH_BENCH_DIR="$PWD" SFU_SECRET="$SFU_SECRET" bash ../frappe/create-site.sh "${nom%%.$FIDFH_DOMAIN}" suite
# Les processus web gardent la configuration d'un site en mémoire pendant 60 s :
# on les relance, les réglages s'appliquent dès maintenant.
docker compose restart -t 20 backend >/dev/null
n=0
until docker compose exec -T backend curl -s --fail -H "Host: $nom" http://127.0.0.1:8000/api/method/ping >/dev/null 2>&1; do
	n=$((n + 1))
	[ "$n" -lt 30 ] || die "backend sans réponse après son relancement"
	sleep 2
done

if [ "$FIDFH_ENV" = test ]; then
	etape "Limites de débit des essais (batterie : plusieurs salles et invités par passe)"
	# Suite limite la création de salle et l'entrée d'un invité à 10 par heure
	# et par IP, la prévision d'une salle à 10 par minute et l'accès d'un
	# invité à 10 par cinq minutes (documents Rate Limit posés à l'installation
	# de l'application). La batterie crée trois salles, fait entrer trois
	# invités et charge leurs pages à ce rythme, depuis l'unique appareil de
	# test : en test seulement, ces quatre limites passent à 60 par fenêtre.
	# En production, les valeurs de l'application restent.
	docker compose exec -T backend "$PY" - "$nom" <<'PY'
import sys

import frappe

frappe.init(site=sys.argv[1], sites_path="sites")
frappe.connect()
for chemin in (
	"suite.meet.api.meeting.create",
	"suite.meet.api.meeting.join_meeting_as_guest",
	"suite.meet.api.meeting.get_public_meeting_preview",
	"suite.meet.api.meeting.check_meeting_access",
):
	for nom in frappe.get_all("Rate Limit", filters={"method_path": chemin}, pluck="name"):
		doc = frappe.get_doc("Rate Limit", nom)
		if doc.limit != 60:
			doc.limit = 60
			doc.save(ignore_permissions=True)
			print(nom, "->", 60)
frappe.db.commit()
frappe.destroy()
PY
	ok "limites de débit des essais : 60 par fenêtre (création, invités, prévision, accès)"
fi

etape "Contrôles"
# Le site signe les jetons du SFU avec le secret que ce SFU vérifie.
site_sfu=$(docker compose exec -T backend "$PY" - "$nom" <<'PY'
import hashlib, sys

import frappe

frappe.init(site=sys.argv[1], sites_path="sites")
frappe.connect()
print(hashlib.sha256((frappe.conf.sfu_secret or "").encode()).hexdigest()[:16])
frappe.destroy()
PY
) || site_sfu=""
if [ "$site_sfu" = "$empreinte_sfu" ]; then
	ok "secret du SFU partagé avec le site (empreinte $site_sfu)"
else
	ko "secret du SFU : le site et le SFU ne partagent pas le même (empreintes $empreinte_sfu / ${site_sfu:-aucune})"
fi
# Un visiteur non connecté demande la page d'accueil : il part vers Keycloak.
reponse=$(curl -s -o /dev/null -m 30 -D - -H "Host: $nom" -H "X-Forwarded-Proto: https" "http://$FIDFH_IP:$PORT/")
code=$(head -n 1 <<< "$reponse" | tr -d '\r' | awk '{print $2}')
ou=$(awk 'tolower($1) == "location:" { print $2; exit }' <<< "$reponse" | tr -d '\r')
if [ "$code" = 302 ] && [[ $ou == https://* ]]; then
	ok "$nom : non connecté → $ou"
else
	ko "$nom : réponse inattendue (code $code, location « $ou »)"
fi
# Une page profonde aussi : le renvoi est de toute page (fidfh_sso).
code=$(curl -s -o /dev/null -m 30 -H "Host: $nom" -H "X-Forwarded-Proto: https" -w '%{http_code}' "http://$FIDFH_IP:$PORT/app")
[ "$code" = 302 ] || ko "$nom : une page profonde répond $code à un visiteur (302 attendu)"
code=$(curl -s -o /dev/null -m 30 -H "Host: $nom" -H "X-Forwarded-Proto: https" -w '%{http_code}' "http://$FIDFH_IP:$PORT/meet/une-salle")
if [ "$INTERNE" = 1 ]; then
	[ "$code" = 302 ] && ok "$nom : visio interne — le lien d invité d une salle part vers Keycloak" ||
		ko "$nom : le lien d invité d une salle répond $code à un visiteur (302 attendu : aucun invité hors VPN)"
else
	[ "$code" = 200 ] && ok "$nom : lien d invité d une salle servi au visiteur" ||
		ko "$nom : lien d invité d une salle (code $code, 200 attendu)"
fi
fidfh_resume
echo "== Pile Suite installée : $nom"
