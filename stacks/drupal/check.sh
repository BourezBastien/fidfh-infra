#!/usr/bin/env bash
#
# Drupal — contrôles, en root DANS la VM (rôles « drupal », « drupal-int »), sans
# rien modifier. Sort en erreur si un contrôle échoue.
#
# Les requêtes partent de la VM vers http://<adresse de la VM>:8080, avec
# l'en-tête Host du nom public : c'est ce que voit l'inverseur de proxy. Les
# attentes (émetteur, client) sont recalculées d'après le rôle, et non lues dans
# le .env : un .env faux ne peut pas faire réussir son propre contrôle.
#
# Contrôles :
#   conteneurs sains ;
#   GET /                         302 vers le point d'autorisation de Keycloak ;
#   /user/login                   302 vers Keycloak, sans formulaire local, avec
#                                 ou sans le paramètre « showcore » ;
#   /user/register, /user/password  403 ;
#   /fidfh-sante                  200 en texte brut, sans cookie de session ;
#   émetteur joint                depuis le conteneur, par PHP : nom résolu,
#                                 TLS reconnu, Keycloak répond (l'échange du
#                                 code d'autorisation se fait de là) ;
#   réglages SSO en base           émetteur, client, secret présent.

. /opt/fidfh/common/lib.sh

case "${FIDFH_ROLE:-}" in
	drupal)
		APPLICATION=extranet
		NOM_KEYCLOAK=$(fidfh_fqdn id)
		ADRESSE_SSO=$(fidfh_ip proxy)
		EMETTEUR="https://${NOM_KEYCLOAK}/realms/fidfh-public"
		CLIENT=drupal_extranet
		;;
	drupal-int)
		APPLICATION=intranet
		NOM_KEYCLOAK=$(fidfh_fqdn vpn)
		ADRESSE_SSO=$(fidfh_ip vpn)
		EMETTEUR="https://${NOM_KEYCLOAK}/auth/realms/fidfh-interne"
		CLIENT=drupal_intranet
		;;
	*)
		die "FIDFH_ROLE doit valoir « drupal » ou « drupal-int » (lu : « ${FIDFH_ROLE:-vide} »)"
		;;
esac

BASE="http://${FIDFH_IP:-$(fidfh_ip "$FIDFH_ROLE")}:8080"
HOTE=$(fidfh_fqdn "$APPLICATION")
AUTHORISATION="$EMETTEUR/protocol/openid-connect/auth?"

# Curl ne coupe jamais le script (lib.sh fixe « -e » et « pipefail ») : sans
# réponse, il affiche lui-même « 000 », et les contrôles disent « ECHEC ».
# code CHEMIN [options curl] : code HTTP d'un GET, sans suivre la redirection.
code() {
	local chemin=$1
	shift
	curl -s -o /dev/null -m 15 -w '%{http_code}' -H "Host: $HOTE" \
		${FIDFH_CACERT:+--cacert "$FIDFH_CACERT"} "$@" "$BASE$chemin" 2>/dev/null || true
}
# corps CHEMIN : corps de la réponse.
corps() {
	curl -s -m 15 -H "Host: $HOTE" ${FIDFH_CACERT:+--cacert "$FIDFH_CACERT"} "$BASE$1" || true
}
# lieu CHEMIN : valeur de l'en-tête Location (vide si absent).
lieu() {
	{ curl -s -o /dev/null -m 15 -D - -H "Host: $HOTE" ${FIDFH_CACERT:+--cacert "$FIDFH_CACERT"} "$BASE$1" || true; } |
		awk 'tolower($1) == "location:" { sub(/\r$/, "", $2); trouve = $2 } END { print trouve }'
}
# entetes CHEMIN : les en-têtes de la réponse, en minuscules.
entetes() {
	{ curl -s -o /dev/null -m 15 -D - -H "Host: $HOTE" ${FIDFH_CACERT:+--cacert "$FIDFH_CACERT"} "$BASE$1" || true; } |
		tr 'A-Z' 'a-z'
}
# vers_keycloak CHEMIN : vrai si la réponse est un 302 vers l'autorisation du client attendu.
vers_keycloak() {
	local code_recu lieu_recu
	code_recu=$(code "$1")
	lieu_recu=$(lieu "$1")
	[ "$code_recu" = 302 ] && [[ "$lieu_recu" == "$AUTHORISATION"*"client_id=$CLIENT"* ]]
}

# --- Conteneurs -----------------------------------------------------------------
if wait_healthy 60; then
	ok "conteneurs sains"
else
	ko "conteneurs non sains (docker compose ps)"
fi

# --- Redirection obligatoire ----------------------------------------------------
code_recu=$(code /)
lieu_recu=$(lieu /)
if [ "$code_recu" = 302 ] && [[ "$lieu_recu" == "$AUTHORISATION"*"client_id=$CLIENT"* ]]; then
	ok "GET / : 302 vers Keycloak (client $CLIENT)"
else
	ko "GET / : code $code_recu, Location « ${lieu_recu:-aucun} » (attendu : 302 vers $AUTHORISATION…)"
fi

# --- Formulaire local de connexion ----------------------------------------------
# Le corps est capturé avant d'être cherché : sous « pipefail », un tube fermé
# par un grep qui a déjà trouvé (SIGPIPE) vaudrait un contrôle en échec.
for chemin in /user/login "/user/login?showcore=1"; do
	corps_recu=$(corps "$chemin")
	if vers_keycloak "$chemin" && ! /usr/bin/grep -qiE '<form|name="pass"' <<< "$corps_recu"; then
		ok "$chemin : 302 vers Keycloak, sans formulaire local"
	else
		ko "$chemin : code $(code "$chemin"), Location « $(lieu "$chemin") », formulaire local : $(/usr/bin/grep -ciE '<form|name="pass"' <<< "$corps_recu")"
	fi
done

# --- Inscription et réinitialisation : fermées ---------------------------------
for chemin in /user/register /user/password; do
	code_recu=$(code "$chemin")
	corps_recu=$(corps "$chemin")
	if [ "$code_recu" = 403 ] && ! /usr/bin/grep -qi '<form' <<< "$corps_recu"; then
		ok "$chemin : 403"
	else
		ko "$chemin : code $code_recu (attendu : 403)"
	fi
done

# --- Point de santé --------------------------------------------------------------
code_recu=$(code /fidfh-sante)
entetes_recus=$(entetes /fidfh-sante)
if [ "$code_recu" = 200 ] &&
	[[ "$entetes_recus" == *"content-type: text/plain"* ]] &&
	! /usr/bin/grep -qi '^set-cookie:' <<<"$entetes_recus"; then
	ok "/fidfh-sante : 200 en texte brut, sans session"
else
	ko "/fidfh-sante : code $code_recu, en-têtes « $(tr '\n' ';' <<<"$entetes_recus" | cut -c1-200) »"
fi

# --- Rappel de Keycloak -----------------------------------------------------------
# Appelé sans les paramètres d'un retour d'authentification, il ne doit jamais
# repartir vers Keycloak (ce serait une boucle de connexion) ni vers /user/login
# (que fidfh_sso_drupal renvoie vers Keycloak). Une telle boucle vient d'un
# second module de redirection, celui que la distribution active.
chemin=/openid-connect/keycloak
code_recu=$(code "$chemin")
lieu_recu=$(lieu "$chemin")
if [[ "$lieu_recu" != "$AUTHORISATION"* ]] && [[ "$lieu_recu" != */user/login* ]]; then
	ok "$chemin sans code : code $code_recu, sans renvoi vers Keycloak ni /user/login"
else
	ko "$chemin : renvoi « $lieu_recu » (boucle de connexion : un second module de redirection est actif)"
fi

# --- Émetteur joint depuis le conteneur ------------------------------------------
# C'est depuis le conteneur, par PHP, que l'échange du code d'autorisation et la
# vérification des jetons se font. Son nom public doit y être résolu
# (extra_hosts), son TLS reconnu (autorité locale apportée, s'il y a lieu) et
# Keycloak répondre. Sans cela, la redirection est bonne et la connexion échoue.
emetteur_depuis_conteneur() {
	docker compose exec -T drupal php -r '
		$h = curl_init($argv[1]);
		curl_setopt_array($h, [CURLOPT_RETURNTRANSFER => TRUE, CURLOPT_CONNECTTIMEOUT => 5, CURLOPT_TIMEOUT => 15]);
		if (curl_exec($h) === FALSE) {
			fwrite(STDERR, trim(curl_error($h)) . " ; ");
			echo "000";
		}
		else {
			echo curl_getinfo($h, CURLINFO_HTTP_CODE);
		}
	' "$EMETTEUR/.well-known/openid-configuration" 2>&1 || true
}
reponse_emetteur=$(emetteur_depuis_conteneur)
if [ "$reponse_emetteur" = 200 ]; then
	ok "émetteur joint depuis le conteneur Drupal (TLS reconnu) : $EMETTEUR"
else
	ko "émetteur non joint depuis le conteneur Drupal ($reponse_emetteur). Attendu : $NOM_KEYCLOAK résolu vers $ADRESSE_SSO dans le conteneur, TLS reconnu de PHP (racine de l'autorité locale dans /opt/fidfh/common/ca-root.crt de cette VM si le proxy de la DMZ en émet une), et l'inverseur qui sert Keycloak sur ce nom (en intranet : /auth/* sur l'écouteur TLS du VPN)"
fi

# --- Réglages SSO en base --------------------------------------------------------
# reglage CLEF : valeur lue en base par drush config:get (JSON), comme une
# chaîne : vide si absente. La valeur d'un secret ne s'affiche jamais.
reglage() {
	{ docker compose exec -T -u www-data -e HOME=/tmp/fidfh-home drupal drush config:get --format=json "$@" 2>/dev/null || true; } |
		python3 -c '
import json, sys
try:
    valeur = json.load(sys.stdin)
except ValueError:
    valeur = None
if isinstance(valeur, dict):
    valeur = next(iter(valeur.values()), None)
print(valeur if isinstance(valeur, str) else "")
'
}
emetteur_lu=$(reglage openid_connect.client.keycloak settings.issuer_url)
client_lu=$(reglage openid_connect.client.keycloak settings.client_id)
if [ "$emetteur_lu" = "$EMETTEUR" ] && [ "$client_lu" = "$CLIENT" ]; then
	ok "émetteur et client en base : $EMETTEUR, client $CLIENT"
else
	ko "réglages SSO absents ou faux en base : émetteur « ${emetteur_lu:-aucun} », client « ${client_lu:-aucun} » (attendus : $EMETTEUR, $CLIENT) — relancer install.sh"
fi
longueur_secret=$(reglage openid_connect.client.keycloak settings.client_secret | tr -d '\n' | wc -c)
if [ "$longueur_secret" -ge 20 ]; then
	ok "secret du client présent en base ($longueur_secret caractères, non affiché)"
else
	ko "secret du client absent ou trop court en base ($longueur_secret caractères)"
fi

fidfh_resume
