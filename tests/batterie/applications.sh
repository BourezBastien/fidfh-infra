# shellcheck shell=bash
#
# tests/batterie/applications.sh — tests A1 à A9 (connexion unique et
# applications) et V1 à V5 (visio) de la batterie. Chargé par batterie.sh, qui
# fournit les fonctions d'accès (code_chemin, ou_chemin, se_connecter, demande,
# kcadmin…) et les quatre façons de noter un test.

EMETTEUR_PUBLIC="https://$(fidfh_fqdn id)/realms/fidfh-public/protocol/openid-connect/auth"
EMETTEUR_INTERNE="https://$(fidfh_fqdn vpn)/auth/realms/fidfh-interne/protocol/openid-connect/auth"
REALM_PUBLIC=fidfh-public
REALM_INTERNE=fidfh-interne

# --- Groupes des comptes de test (kcadm.sh, Keycloak 26.8.2) -----------------------
# L'outil n'a pas de commande « add-element » : il rend « Unmatched arguments »
# et le compte reste hors de son groupe (vu au rodage : alice sans aucun groupe,
# refusée par les sites, et le test A6 qui le lui retirait sans le lui rendre).
# L'appartenance s'écrit par « update users/<id>/groups/<id> » — la forme que
# la pile « vpn » utilise —, se lit par « get » du même lien et se retire par
# « delete users/<id>/groups/<id> ». Il n'y a pas de commande « remove » non
# plus (vu au rodage : « Unmatched arguments », le groupe jamais retiré).
# compte_dans_groupe RÔLE UID GID [REALM]
compte_dans_groupe() {
	local realm=${4:-$([ "$1" = keycloak ] && echo "$REALM_PUBLIC" || echo "$REALM_INTERNE")}
	[ -n "$(kcadmin "$1" get "users/$2/groups/$3" -r "$realm" --fields id 2>/dev/null | identifiants)" ]
}
# compte_entre_dans_groupe RÔLE UTILISATEUR GID [REALM] : y entre, s'il n'y est pas.
compte_entre_dans_groupe() {
	local role=$1 compte=$2 gid=$3 uid realm=${4:-$([ "$1" = keycloak ] && echo "$REALM_PUBLIC" || echo "$REALM_INTERNE")}
	uid=$(kcadmin "$role" get users -r "$realm" -q "username=$compte" --fields id | identifiants | head -n 1)
	[ -n "$uid" ] || return 1
	compte_dans_groupe "$role" "$uid" "$gid" "$realm" && return 0
	kcadmin "$role" update "users/$uid/groups/$gid" -r "$realm" -s "realm=$realm" -s "userId=$uid" -s "groupId=$gid" -n >/dev/null
}
# identifiant_groupe RÔLE NOM [REALM]
identifiant_groupe() {
	local realm=${3:-$([ "$1" = keycloak ] && echo "$REALM_PUBLIC" || echo "$REALM_INTERNE")}
	kcadmin "$1" get groups -r "$realm" --fields id,name | python3 -c '
import json, sys
bruts = sys.stdin.read().strip()
try:
    d = json.loads(bruts)
    d = d if isinstance(d, list) else [d]
except ValueError:
    d = [json.loads(ligne) for ligne in bruts.splitlines() if ligne.strip()]
print(next((o["id"] for o in d if o.get("name") == sys.argv[1]), ""))' "$2"
}
# groupes_du_compte_de_test : rend à alice, dans Keycloak Public, les groupes que
# sa pile lui donne — un essai interrompu a pu les lui retirer. Sans effet
# s'ils y sont déjà.
groupes_du_compte_de_test() {
	local chemin nom gid
	for chemin in $(texte_vm "$(fidfh_ip keycloak)" "sed -n 's/^KEYCLOAK_TEST_GROUPS=//p' /opt/fidfh/keycloak/.env | tail -n 1" | tr -d '\r"' | tr '/' ' '); do
		gid=$(identifiant_groupe keycloak "$chemin")
		[ -n "$gid" ] && compte_entre_dans_groupe keycloak alice "$gid"
	done
}

# vers_fournisseur NOM ÉMETTEUR CLIENT [ADRESSE] : un visiteur de l'application
# est-il renvoyé vers le fournisseur d'identité, avec l'identifiant du client ?
# Rend « 302 CLIENT » si oui, sinon ce qui a été reçu (jamais la chaîne
# complète du renvoi, qui porte l'état de la requête).
vers_fournisseur() {
	local nom=$1 emetteur=$2 client=$3 adresse=${4:-} code localisation
	code=$(code_chemin "https://$nom/" ${adresse:+--resolve "$nom:443:$adresse"})
	localisation=$(ou_chemin "https://$nom/" ${adresse:+--resolve "$nom:443:$adresse"})
	if [ "$code" = 302 ] && [[ "$localisation" == "$emetteur?"*"client_id=$client"* ]]; then
		echo "302 $client"
	else
		echo "code $code, renvoi « ${localisation%%\?*} »"
	fi
}

t_A1() {
	local r
	r=$(vers_fournisseur "$(fidfh_fqdn formations)" "$EMETTEUR_PUBLIC" frappe_public)
	[[ "$r" == "302 frappe_public" ]] && ok_test A1 "formations : un visiteur est renvoyé vers Keycloak Public (client frappe_public)" || echec A1 "formations : $r"
}

t_A2() {
	local r
	r=$(vers_fournisseur "$(fidfh_fqdn chat)" "$EMETTEUR_PUBLIC" frappe_public)
	[[ "$r" == "302 frappe_public" ]] && ok_test A2 "chat : un visiteur est renvoyé vers Keycloak Public (client frappe_public)" || echec A2 "chat : $r"
}

t_A3() {
	local r
	r=$(vers_fournisseur "$(fidfh_fqdn extranet)" "$EMETTEUR_PUBLIC" drupal_extranet)
	[[ "$r" == "302 drupal_extranet" ]] && ok_test A3 "extranet : un visiteur est renvoyé vers Keycloak Public (client drupal_extranet)" || echec A3 "extranet : $r"
}

t_A4() {
	local r1 r2 r3 r4 r5
	r1=$(vers_fournisseur "$(fidfh_fqdn intranet)" "$EMETTEUR_INTERNE" drupal_intranet "$(fidfh_ip vpn)")
	r2=$(vers_fournisseur "$(fidfh_fqdn suite)" "$EMETTEUR_INTERNE" frappe_interne "$(fidfh_ip vpn)")
	r3=$(vers_fournisseur "$(fidfh_fqdn visio)" "$EMETTEUR_PUBLIC" frappe_public)
	r4=$(vers_fournisseur "$(fidfh_fqdn messagerie)" "$EMETTEUR_INTERNE" frappe_interne "$(fidfh_ip vpn)")
	# La visio interne n'admet aucun invité extérieur : son lien d'invité
	# part vers Keycloak, comme toute autre page.
	r5=$(code_chemin "https://$(fidfh_fqdn suite)/meet/une-salle" --resolve "$(fidfh_fqdn suite):443:$(fidfh_ip vpn)")
	[[ "$r1" == "302 drupal_intranet" && "$r2" == "302 frappe_interne" ]] || { echec A4 "intranet : $r1 ; suite : $r2"; return; }
	[[ "$r4" == "302 frappe_interne" ]] || { echec A4 "intranet et suite conformes ; messagerie interne : $r4"; return; }
	[[ "$r5" == 302 ]] || { echec A4 "intranet, suite et messagerie conformes ; lien d invité de la visio interne : code $r5 (302 attendu)"; return; }
	[[ "$r3" == "302 frappe_public" ]] || { echec A4 "zone interne conforme ; visio publique : $r3"; return; }
	ok_test A4 "intranet, suite et messagerie interne : renvoyés vers Keycloak Interne, lien d invité de la visio interne compris ; visio publique : renvoyée vers Keycloak Public"
}

# connecte_extranet POT : la session porte-t-elle un compte de l'extranet ? Un
# visiteur connecté qui demande la page de compte est renvoyé, sur le site, à
# sa propre page (« /users/<nom> » sous Open Intranet) ; sans session, il en
# part vers Keycloak.
connecte_extranet() {
	local r
	r=$(demande "$1" "https://$(fidfh_fqdn extranet)/user" FIDFH_SUIVRE=non)
	[[ "$r" == *'"code": 30'* && "$r" == *'"location_hote": "'"$(fidfh_fqdn extranet)"'"'* && "$r" == *'"location_chemin": "/user'* ]]
}

t_A5() {
	local mdp r mauvais=""
	mdp=$(mot_de_passe_test keycloak)
	[ -n "$mdp" ] && [ "$mdp" != injoignable ] || { echec A5 "mot de passe du compte de test alice introuvable dans la pile keycloak"; return; }
	# Le compte de test a les groupes que sa pile lui donne (A6 les retire et
	# les rend ; un essai interrompu a pu le laisser sans).
	groupes_du_compte_de_test
	effacer_pots
	# formations : une seule saisie, retour à la page demandée, session d'alice
	# (le catalogue du LMS est /lms/courses : /courses y renvoie).
	r=$(se_connecter "$POT_A" "https://$(fidfh_fqdn formations)/lms/courses" alice "$mdp")
	[[ "$r" == *'"code": 200'* && "$r" == *'"chemin": "/lms/courses"'* && "$r" == *'"saisies": 1'* ]] || mauvais="$mauvais formations(${r:0:200})"
	connecte_comme "$POT_A" "$(fidfh_fqdn formations)" alice@fidfh.org || mauvais="$mauvais formations(sans session)"
	# chat et extranet : plus aucune saisie, la session Keycloak sert ; une session par site.
	r=$(se_connecter "$POT_A" "https://$(fidfh_fqdn chat)/app" alice "$mdp")
	[[ "$r" == *'"saisies": 0'* && "$r" == *'"hote": "'"$(fidfh_fqdn chat)"'"'* ]] || mauvais="$mauvais chat(${r:0:200})"
	connecte_comme "$POT_A" "$(fidfh_fqdn chat)" alice@fidfh.org || mauvais="$mauvais chat(sans session)"
	r=$(se_connecter "$POT_A" "https://$(fidfh_fqdn extranet)/" alice "$mdp")
	[[ "$r" == *'"saisies": 0'* && "$r" == *'"hote": "'"$(fidfh_fqdn extranet)"'"'* ]] || mauvais="$mauvais extranet(${r:0:200})"
	# extranet : un visiteur connecté qui demande une page de compte reste sur le site.
	connecte_extranet "$POT_A" || mauvais="$mauvais extranet(sans session)"
	effacer_pots
	[ -z "$mauvais" ] && ok_test A5 "alice : une seule saisie ouvre formations (retour à la page demandée), puis chat et extranet (session unique)" || echec A5 "$mauvais"
}

# profils_frappe SITE : Role Profile d'alice sur un site Frappe, séparés par des
# virgules (le nom du site est un argument du script, jamais dans son texte).
profils_frappe() {
	dans_vm_args "$(fidfh_ip frappe)" "$1" 2>/dev/null <<'PROFILS' | tr -d "[]'" | tr '\n' ',' || echo injoignable
cd /opt/fidfh/frappe || exit 1
docker compose exec -T backend bench --site "$1" execute frappe.get_all --kwargs '{"doctype": "User Role Profile", "filters": {"parent": "alice@fidfh.org"}, "pluck": "role_profile"}' 2>/dev/null | tail -n 1
PROFILS
}

# reglage_frappe SITE DOCTYPE CHAMP : valeur d'un réglage d'un site Frappe.
reglage_frappe() {
	dans_vm_args "$(fidfh_ip frappe)" "$1" "$2" "$3" 2>/dev/null <<'FRAPPE' | tail -n 1 || echo injoignable
cd /opt/fidfh/frappe || exit 1
docker compose exec -T backend bench --site "$1" execute frappe.db.get_single_value --kwargs "{\"doctype\": \"$2\", \"fieldname\": \"$3\"}" 2>/dev/null
FRAPPE
}

# supprimer_compte_test UID : retire un compte de test de Keycloak Public.
supprimer_compte_test() { kcadmin keycloak delete "users/$1" -r "$REALM_PUBLIC" >/dev/null; }
# supprimer_utilisateur_frappe SITE NOM : retire un compte de test d'un site.
supprimer_utilisateur_frappe() {
	dans_vm_args "$(fidfh_ip frappe)" "$1" "$2" <<'FRAPPE' >/dev/null 2>&1 || true
cd /opt/fidfh/frappe || exit 1
docker compose exec -T backend bench --site "$1" execute frappe.delete_doc --kwargs "{\"doctype\": \"User\", \"name\": \"$2\"}" >/dev/null 2>&1 || true
docker compose exec -T backend bench --site "$1" execute frappe.db.commit >/dev/null 2>&1 || true
FRAPPE
}

t_A6() {
	local mdp uid gid avant apres reapres mauvais=""
	mdp=$(mot_de_passe_test keycloak)
	uid=$(kcadmin keycloak get users -r "$REALM_PUBLIC" -q username=alice --fields id | identifiants | head -n 1)
	gid=$(identifiant_groupe keycloak lms-student)
	[ -n "$uid" ] && [ -n "$gid" ] || { echec A6 "alice ou le groupe lms-student introuvable dans Keycloak Public"; return; }
	effacer_pots
	se_connecter "$POT_A" "https://$(fidfh_fqdn formations)/courses" alice "$mdp" >/dev/null
	avant=$(profils_frappe "$(fidfh_fqdn formations)")
	# Le groupe est retiré ; une nouvelle connexion (autre navigateur) doit
	# retirer le profil, puis le rendre quand le groupe revient. Le retour du
	# groupe est déclaré dès le retrait : il se joue à la sortie de la batterie
	# si l'essai s'interrompt entre les deux.
	remise compte_entre_dans_groupe keycloak alice "$gid"
	kcadmin keycloak delete "users/$uid/groups/$gid" -r "$REALM_PUBLIC" >/dev/null
	compte_dans_groupe keycloak "$uid" "$gid" && mauvais="$mauvais retrait-du-groupe-refusé(kcadm)"
	se_connecter "$POT_B" "https://$(fidfh_fqdn formations)/courses" alice "$mdp" >/dev/null
	apres=$(profils_frappe "$(fidfh_fqdn formations)")
	compte_entre_dans_groupe keycloak alice "$gid" || mauvais="$mauvais groupe-non-rendu(kcadm)"
	remise_faite compte_entre_dans_groupe keycloak alice "$gid"
	effacer_pots
	se_connecter "$POT_A" "https://$(fidfh_fqdn formations)/courses" alice "$mdp" >/dev/null
	reapres=$(profils_frappe "$(fidfh_fqdn formations)")
	effacer_pots
	[[ "$avant" == *"FIDFH Student"* ]] || mauvais="$mauvais groupe présent → profils « $avant »"
	[[ "$apres" != *"FIDFH Student"* ]] || mauvais="$mauvais groupe retiré → profils « $apres »"
	[[ "$reapres" == *"FIDFH Student"* ]] || mauvais="$mauvais groupe rendu → profils « $reapres »"
	[ -z "$mauvais" ] && ok_test A6 "groupes Keycloak → Role Profile Frappe : donné, retiré à la connexion suivant le retrait, rendu" || echec A6 "$mauvais"
}

t_A7() {
	local site chemin code corps mauvais="" mdp page
	# Toute page d'un visiteur part vers Keycloak, le paramètre de
	# contournement compris. Une seule exception, voulue (fidfh_sso,
	# should_redirect) : avec « sso_redirect_all », il garde la page de
	# connexion. Elle n'offre alors aucun moyen d'entrer : le mot de passe
	# local est désactivé (contrôlé ci-dessous), il n'y a pas de formulaire de
	# mot de passe — contrôlé ici — et il ne reste que le fournisseur.
	for site in formations chat; do
		for chemin in "/?no_sso=1" "/login" "/courses" "/about" "/app" "/meet/une-salle"; do
			code=$(code_chemin "https://$(fidfh_fqdn "$site")$chemin")
			[ "$code" = 302 ] || mauvais="$mauvais $site$chemin($code)"
		done
		page=$(curl -s -m 15 "https://$(fidfh_fqdn "$site")/login?no_sso=1&redirect-to=/app")
		grep -q 'type="password"' <<<"$page" && mauvais="$mauvais $site(formulaire-de-mot-de-passe-sur-la-page-gardée)"
	done
	# Le mot de passe local est refusé par réglage du site, et ne suffit pas.
	for site in formations chat; do
		[ "$(reglage_frappe "$(fidfh_fqdn "$site")" "System Settings" disable_user_pass_login)" = 1 ] || mauvais="$mauvais $site(mot de passe local non désactivé)"
		[ "$(reglage_frappe "$(fidfh_fqdn "$site")" "Website Settings" disable_signup)" = 1 ] || mauvais="$mauvais $site(inscription locale non désactivée)"
	done
	mdp=$(mot_de_passe_test keycloak)
	effacer_pots
	# Le refus doit venir d'un vrai envoi du mot de passe (un GET sur cette
	# adresse est refusé de la même façon, et ne prouvait rien).
	corps=$(demande "$POT_A" "https://$(fidfh_fqdn formations)/api/method/login" FIDFH_METHODE=POST FIDFH_CORPS="usr=alice@fidfh.org&pwd=$mdp" FIDFH_SUIVRE=non)
	[[ "$corps" == *'"code": 4'* && "$corps" == *'"methode": "POST"'* && "$corps" == *'"corps_envoye": true'* ]] || mauvais="$mauvais mot-de-passe-local(${corps:0:160})"
	connecte_comme "$POT_A" "$(fidfh_fqdn formations)" alice@fidfh.org && mauvais="$mauvais mot-de-passe-local(session ouverte)"
	effacer_pots
	# L'extranet : inscription, mot de passe oublié, départs vers Keycloak et
	# retour de rappel sans session, tous fermés à un visiteur. Le rappel de
	# Keycloak est « /openid-connect/keycloak » (route d'openid_connect :
	# /openid-connect/{openid_connect_client}).
	for chemin in /user/register /user/password /openid-connect/keycloak "/openid-connect/keycloak?code=x&state=y"; do
		code=$(code_chemin "https://$(fidfh_fqdn extranet)$chemin")
		[ "$code" = 403 ] || mauvais="$mauvais extranet$chemin($code)"
	done
	code=$(code_chemin "https://$(fidfh_fqdn extranet)/user/login")
	[ "$code" = 302 ] || mauvais="$mauvais extranet/user/login($code)"
	[ -z "$mauvais" ] && ok_test A7 "contournements fermés : paramètre de contournement, pages profondes, mot de passe local, inscription, formulaires et rappel de l'extranet" || echec A7 "$mauvais"
}

t_A8() {
	local mdp_bob nom=batterie-sans-groupe uid r mauvais=""
	mdp_bob=$(openssl rand -hex 16)
	# Un compte sans aucun groupe, créé le temps du test dans Keycloak Public.
	kcadmin keycloak create users -r "$REALM_PUBLIC" -s "username=$nom" -s enabled=true -s emailVerified=true -s firstName=Batterie -s lastName=SansGroupe -s "email=$nom@fidfh.org" >/dev/null || { echec A8 "création du compte de test refusée par Keycloak"; return; }
	uid=$(kcadmin keycloak get users -r "$REALM_PUBLIC" -q "username=$nom" --fields id | identifiants | head -n 1)
	[ -n "$uid" ] && remise supprimer_compte_test "$uid"
	printf '%s\n' "$mdp_bob" | kcadmin keycloak set-password -r "$REALM_PUBLIC" --username "$nom" --new-password @secret >/dev/null || { echec A8 "mot de passe du compte de test refusé par Keycloak"; return; }
	effacer_pots
	r=$(se_connecter "$POT_A" "https://$(fidfh_fqdn formations)/courses" "$nom" "$mdp_bob")
	[[ "$r" == *'"refus": true'* ]] || mauvais="$mauvais formations(${r:0:160})"
	connecte_comme "$POT_A" "$(fidfh_fqdn formations)" "$nom@fidfh.org" && mauvais="$mauvais formations(session ouverte)"
	r=$(se_connecter "$POT_A" "https://$(fidfh_fqdn chat)/app" "$nom" "$mdp_bob")
	[[ "$r" == *'"refus": true'* ]] || mauvais="$mauvais chat(${r:0:160})"
	connecte_comme "$POT_A" "$(fidfh_fqdn chat)" "$nom@fidfh.org" && mauvais="$mauvais chat(session ouverte)"
	# L'extranet refuse la connexion avant d'ouvrir une session : le compte
	# lit le refus (403), sans boucle entre le site et le fournisseur.
	r=$(se_connecter "$POT_A" "https://$(fidfh_fqdn extranet)/" "$nom" "$mdp_bob")
	[[ "$r" == *'"code": 403'* && "$r" == *'"refus": true'* && "$r" == *'"inacheve": false'* ]] || mauvais="$mauvais extranet(${r:0:200})"
	connecte_extranet "$POT_A" && mauvais="$mauvais extranet(session ouverte)"
	effacer_pots
	unset mdp_bob
	[ -n "$uid" ] && supprimer_compte_test "$uid" && remise_faite supprimer_compte_test "$uid"
	supprimer_utilisateur_frappe "$(fidfh_fqdn formations)" "$nom@fidfh.org"
	supprimer_utilisateur_frappe "$(fidfh_fqdn chat)" "$nom@fidfh.org"
	[ -z "$mauvais" ] && ok_test A8 "un compte sans groupe requis : connexion refusée sur formations, chat et extranet, sans session" || echec A8 "$mauvais"
}

t_A9() {
	local mdp r1 r2 r3 site id mauvais=""
	mdp=$(mot_de_passe_test keycloak)
	site=$(fidfh_fqdn formations)
	id=$(fidfh_fqdn id)
	effacer_pots
	se_connecter "$POT_A" "https://$site/courses" alice "$mdp" >/dev/null
	connecte_comme "$POT_A" "$site" alice@fidfh.org || { effacer_pots; echec A9 "la connexion préalable a échoué"; return; }
	# Frappe ferme la session du site et répond par un objet ; la page de
	# connexion, ensuite, part une fois fermer celle de Keycloak (fidfh_sso),
	# qui demande un clic. Sans cela, la session de Keycloak resterait ouverte
	# et rouvrirait une session sans mot de passe.
	r1=$(deconnecter "$POT_A" "https://$site/courses")
	[[ "$r1" == *'"trouve": true'* && "$r1" == *'"code": 200'* && "$r1" == *'"formulaire_confirmlogout": true'* ]] || mauvais="$mauvais déconnexion(${r1:0:220})"
	[[ "$(demande "$POT_A" "https://$site/api/method/frappe.auth.get_logged_user" FIDFH_CHERCHER='Guest')" == *'"cherche": true'* ]] || mauvais="$mauvais session-du-site(ouverte)"
	r2=$(envoie_formulaire "$POT_A" "https://$id/realms/$REALM_PUBLIC/protocol/openid-connect/logout?client_id=frappe_public&post_logout_redirect_uri=https%3A%2F%2F$site%2Flogin" confirmLogout)
	[[ "$r2" == *'"trouve": true'* && "$r2" == *'"hote": "'"$site"'"'* ]] || mauvais="$mauvais confirmation-Keycloak(${r2:0:200})"
	# La session de Keycloak est fermée : sa console de compte redemande le compte.
	r3=$(demande "$POT_A" "https://$id/realms/$REALM_PUBLIC/account")
	[[ "$r3" == *'"formulaire_connexion": true'* && "$r3" == *'"boucle": false'* ]] || mauvais="$mauvais session-Keycloak(rouverte : ${r3:0:200})"
	# Cas limites : un retour sans état valable est refusé, sans boucle ; la
	# page de connexion d'un visiteur finit sur le formulaire de Keycloak.
	r3=$(demande "$POT_B" "https://$site/api/method/frappe.integrations.oauth2_logins.login_via_keycloak?code=x&state=y")
	[[ "$r3" == *'"code": 4'* && "$r3" == *'"boucle": false'* ]] || mauvais="$mauvais retour-falsifié(${r3:0:160})"
	r3=$(demande "$POT_B" "https://$site/login")
	[[ "$r3" == *'"boucle": false'* && "$r3" == *'"formulaire_connexion": true'* ]] || mauvais="$mauvais visiteur-à-la-connexion(${r3:0:200})"
	effacer_pots
	[ -z "$mauvais" ] && ok_test A9 "déconnexion : session du site fermée, puis celle de Keycloak (confirmation donnée), le compte est redemandé ; retours falsifiés refusés sans boucle" || echec A9 "$mauvais"
}

# === Visio ========================================================================
# livree_visio : le site de la visio répond-il (plus d'erreur « site inconnu ») ?
livree_visio() { [ "$(code_chemin "https://$(fidfh_fqdn visio)/meet/une-salle")" != 404 ]; }

t_V1() {
	local r
	livree_visio || { absent V1 "le site de la visio (Frappe Suite) n'est pas déployé"; return; }
	# Un visiteur qui demande la racine part vers Keycloak ; le lien d'invité
	# d'une salle reste ouvert.
	r=$(vers_fournisseur "$(fidfh_fqdn visio)" "$EMETTEUR_PUBLIC" frappe_public)
	[[ "$r" == "302 frappe_public" ]] || { echec V1 "visio : $r"; return; }
	code=$(code_chemin "https://$(fidfh_fqdn visio)/meet/une-salle")
	case "$code" in
	200) ok_test V1 "visio : visiteur renvoyé vers Keycloak ; le lien d'invité d'une salle est servi sans compte" ;;
	*) echec V1 "lien d'invité /meet/une-salle : code $code" ;;
	esac
}

t_V2() { livree_visio && echec V2 "site livré : admission d'un invité par son prénom à écrire" || absent V2 "le site de la visio (Frappe Suite) n'est pas déployé"; }
t_V3() { livree_visio && echec V3 "site livré : salle d'attente à écrire" || absent V3 "le site de la visio (Frappe Suite) n'est pas déployé"; }
t_V4() { livree_visio && echec V4 "site livré : création de réunion refusée à un visiteur à écrire" || absent V4 "le site de la visio (Frappe Suite) n'est pas déployé"; }
t_V5() { livree_visio && echec V5 "site livré : visio interne sous VPN à écrire" || absent V5 "le site de la visio (Frappe Suite) n'est pas déployé"; }
