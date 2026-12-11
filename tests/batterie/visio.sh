# shellcheck shell=bash
#
# tests/batterie/visio.sh — tests V1 à V5 (visio) de la batterie. Chargé par
# batterie.sh, qui fournit les accès et les quatre façons de noter un test.
#
# Les scénarios tournent dans le conteneur « navigateur » de l'appareil de
# test (VM « poste », rôle « poste », test seulement) : de vrais navigateurs
# Chromium, pilotés par stacks/poste/navigateur/visio.py. Le mot de passe du
# compte de test va au conteneur par son environnement : il passe à la VM par
# l'entrée standard de SSH, une ligne lue dans la VM — jamais en argument,
# jamais dans une sortie. Les salles créées par les scénarios sont supprimées
# par eux.

# Trajets que Chromium ne trouve pas tout seul, donnés à visio.py par --regles :
# regles_visio_public : le nom du SFU public est publié sur l'adresse de
# l'hôte, et la traduction de l'hôte ne prend que ce qui arrive par sa carte
# publique — depuis une VM, Chromium résout ce nom vers l'inverseur de la DMZ.
regles_visio_public() { printf 'MAP %s %s' "$(fidfh_fqdn sfu)" "$(fidfh_ip proxy)"; }
# regles_visio_interne : les noms internes ne sont connus que du résolveur du
# VPN, que le conteneur n'utilise pas — Chromium les résout vers la porte.
regles_visio_interne() {
	local porte
	porte=$(fidfh_ip vpn)
	printf 'MAP %s %s,MAP %s %s,MAP %s %s' \
		"$(fidfh_fqdn suite)" "$porte" "$(fidfh_fqdn sfu-interne)" "$porte" "$(fidfh_fqdn vpn)" "$porte"
}

# Le scénario, tel qu'il tourne DANS la VM « poste ». Les comptes de test des
# deux zones ne sont pas les mêmes (Keycloak Public : alice ; interne : le
# compte des équipes de la pile « vpn ») : l'utilisateur est un argument.
FIDFH_NAV_SCRIPT=$(cat <<'NAV'
cd /opt/fidfh/poste || exit 1
action=$1
site=$2
utilisateur=$3
shift 3
IFS= read -r mdp || mdp=""
docker compose --profile navigateur run --rm -T \
	-e FIDFH_NAV_UTILISATEUR="$utilisateur" -e FIDFH_NAV_MDP="$mdp" \
	navigateur python3 /scenarios/visio.py "$action" --site "$site" "$@" 2>&1 |
	grep -E '^(RESULTAT|visio : )' || true
NAV
)
# navigateur_visio ACTION SITE UTILISATEUR MOT_DE_PASSE [OPTION…] : la sortie
# du scénario (sa ligne RESULTAT et son journal « visio : »), rien d'autre.
navigateur_visio() {
	local action=$1 site=$2 utilisateur=$3 mdp=$4
	shift 4
	printf '%s\n' "$mdp" | "${SSH_VM[@]}" "bastien@$(poste_ip)" \
		"sudo -n bash -c $(printf '%q' "$FIDFH_NAV_SCRIPT") nav $(printf '%q ' "$action" "$site" "$utilisateur" "$@")"
}
# resultat_visio SORTIE : le compte rendu du scénario (sa ligne RESULTAT), une
# relation clé valeur par ligne ; « erreur aucun-compte-rendu » s'il n'en a pas
# rendu (le conteneur n'a pas tourné, ou son lancement a échoué).
resultat_visio() {
	python3 -c '
import json, sys
for ligne in reversed(sys.stdin.read().splitlines()):
	if ligne.startswith("RESULTAT "):
		try:
			d = json.loads(ligne[len("RESULTAT "):])
		except ValueError:
			continue
		for cle, valeur in d.items():
			if isinstance(valeur, bool):
				valeur = "vrai" if valeur else "faux"
			print(cle, valeur)
		sys.exit()
print("erreur aucun-compte-rendu")' <<<"$1"
}
# champ_visio SORTIE CHAMP : valeur d'un champ du compte rendu (en entier pour
# un message), vide si absent.
champ_visio() { resultat_visio "$1" | awk -v c="$2" '$1 == c { $1 = ""; sub(/^ /, ""); print; exit }'; }
# journal_visio SORTIE : les dernières lignes du journal du scénario (« visio :
# … »), pour dire dans un échec ce que le scénario a vu.
journal_visio() { grep "^visio : " <<<"$1" | tail -n 3 | cut -c1-200; }

# livree_visio : le site de la visio répond-il (plus d'erreur « site inconnu ») ?
livree_visio() { [ "$(code_chemin "https://$(fidfh_fqdn visio)/meet/une-salle")" != 404 ]; }

# V1. Un visiteur non connecté est renvoyé vers Keycloak Public ; un compte
# connecté crée une réunion ouverte aux invités et obtient son lien ; le lien
# d'invité d'une salle est servi sans compte.
t_V1() {
	livree_visio || { absent V1 "le site de la visio (Frappe Suite) n'est pas déployé"; return; }
	local code mdp r salle
	r=$(vers_fournisseur "$(fidfh_fqdn visio)" "$EMETTEUR_PUBLIC" frappe_public)
	[[ "$r" == "302 frappe_public" ]] || { echec V1 "visiteur : $r"; return; }
	poste_present || { absent V1 "aucune VM « poste » (rôle « poste », test seulement)"; return; }
	mdp=$(mot_de_passe_test keycloak)
	[ -n "$mdp" ] || { echec V1 "mot de passe du compte de test alice introuvable dans la pile keycloak"; return; }
	r=$(navigateur_visio creer "https://$(fidfh_fqdn visio)" alice "$mdp")
	salle=$(champ_visio "$r" salle)
	if [ -z "$salle" ] || [ "$(champ_visio "$r" apercu)" != vrai ]; then
		echec V1 "création par alice : $(resultat_visio "$r" | tr '\n' ' ')"
		return
	fi
	code=$(code_chemin "https://$(fidfh_fqdn visio)/meet/une-salle")
	[ "$code" = 200 ] &&
		ok_test V1 "visio : visiteur renvoyé vers Keycloak Public ; alice crée une réunion ouverte aux invités (prévision « Ready to join? », salle $salle) ; le lien d'invité d'une salle est servi sans compte" ||
		echec V1 "lien d'invité /meet/une-salle : code $code (200 attendu)"
}

# V2. Un invité sans compte entre avec son prénom ; la vidéo passe entre deux
# navigateurs (image décodée, temps de lecture qui avance — critère de la
# suite de tests de Suite).
t_V2() {
	livree_visio || { absent V2 "le site de la visio (Frappe Suite) n'est pas déployé"; return; }
	poste_present || { absent V2 "aucune VM « poste » (rôle « poste », test seulement)"; return; }
	poste_connecte || { echec V2 "appareil de test : $(poste_etat)"; return; }
	local mdp r
	mdp=$(mot_de_passe_test keycloak)
	[ -n "$mdp" ] || { echec V2 "mot de passe du compte de test alice introuvable dans la pile keycloak"; return; }
	r=$(navigateur_visio conference "https://$(fidfh_fqdn visio)" alice "$mdp" --regles "$(regles_visio_public)")
	if [ -n "$(champ_visio "$r" erreur)" ]; then
		echec V2 "le scénario s'est interrompu : $(champ_visio "$r" erreur) ; $(journal_visio "$r")"
		return
	fi
	[ "$(champ_visio "$r" hote_rejoint)" = vrai ] && [ "$(champ_visio "$r" invite_rejoint)" = vrai ] &&
		[ "$(champ_visio "$r" hote_voit_invite)" = vrai ] && [ "$(champ_visio "$r" invite_voit_hote)" = vrai ] &&
		ok_test V2 "visio : un invité sans compte entre avec son prénom ; la vidéo passe dans les deux sens entre les deux navigateurs" ||
		echec V2 "conférence : $(resultat_visio "$r" | tr '\n' ' ')"
}

# V3. Réunion à admission : un invité attend, l'hôte l'admet ; un second
# attend, l'hôte le refuse ; le premier est banni et ne peut plus entrer.
t_V3() {
	livree_visio || { absent V3 "le site de la visio (Frappe Suite) n'est pas déployé"; return; }
	poste_present || { absent V3 "aucune VM « poste » (rôle « poste », test seulement)"; return; }
	poste_connecte || { echec V3 "appareil de test : $(poste_etat)"; return; }
	local mdp r
	mdp=$(mot_de_passe_test keycloak)
	[ -n "$mdp" ] || { echec V3 "mot de passe du compte de test alice introuvable dans la pile keycloak"; return; }
	r=$(navigateur_visio salle_attente "https://$(fidfh_fqdn visio)" alice "$mdp" --regles "$(regles_visio_public)")
	if [ -n "$(champ_visio "$r" erreur)" ]; then
		echec V3 "le scénario s'est interrompu : $(champ_visio "$r" erreur) ; $(journal_visio "$r")"
		return
	fi
	[ "$(champ_visio "$r" en_attente)" = vrai ] && [ "$(champ_visio "$r" admise)" = vrai ] &&
		[ "$(champ_visio "$r" refusee)" = vrai ] && [ "$(champ_visio "$r" banni)" = vrai ] &&
		ok_test V3 "visio : réunion à admission — un invité attend et est admis, le suivant est refusé, le premier banni ne peut plus entrer" ||
		echec V3 "salle d'attente : $(resultat_visio "$r" | tr '\n' ' ')"
}

# V4. Un visiteur ne crée pas de réunion : l'API le refuse (4xx) ; le lien
# d'une salle inconnue le renvoie vers Keycloak.
t_V4() {
	livree_visio || { absent V4 "le site de la visio (Frappe Suite) n'est pas déployé"; return; }
	poste_present || { absent V4 "aucune VM « poste » (rôle « poste », test seulement)"; return; }
	poste_connecte || { echec V4 "appareil de test : $(poste_etat)"; return; }
	local creation mdp r
	mdp=$(mot_de_passe_test keycloak)
	[ -n "$mdp" ] || { echec V4 "mot de passe du compte de test alice introuvable dans la pile keycloak"; return; }
	r=$(navigateur_visio visiteur "https://$(fidfh_fqdn visio)" alice "$mdp" --regles "$(regles_visio_public)")
	if [ -n "$(champ_visio "$r" erreur)" ]; then
		echec V4 "le scénario s'est interrompu : $(champ_visio "$r" erreur) ; $(journal_visio "$r")"
		return
	fi
	creation=$(champ_visio "$r" creation)
	[[ "$creation" == 4* ]] && [ "$(champ_visio "$r" renvoie)" = vrai ] &&
		ok_test V4 "visio : un visiteur sans compte ne crée pas de réunion (API en $creation) et le lien d'une salle inconnue le renvoie vers Keycloak Public" ||
		echec V4 "visiteur : création → ${creation:-absente} (4xx attendu), renvoi → $(champ_visio "$r" renvoie) ; $(journal_visio "$r")"
}

# V5. La visio interne, par le VPN : un compte des équipes y tient une réunion,
# son média part au serveur de flux interne ; un invité extérieur en est
# exclu ; sans le VPN, rien n'y mène (les sondes des tests I).
t_V5() {
	livree_visio || { absent V5 "le site de la visio interne (Frappe Suite) n'est pas déployé"; return; }
	poste_present || { absent V5 "aucune VM « poste » (rôle « poste », test seulement)"; return; }
	poste_connecte || { echec V5 "appareil de test : $(poste_etat)"; return; }
	local compte fermees="" mdp ouverts porte res
	compte=$(reglage_env vpn vpn TEST_ALICE_EMAIL)
	mdp=$(mot_de_passe_test vpn)
	[ -n "$compte" ] && [ -n "$mdp" ] || { echec V5 "compte de test interne introuvable dans la pile vpn (TEST_ALICE_EMAIL, TEST_ALICE_PASSWORD)"; return; }
	# Sans le VPN, rien n'y mène : le client arrêté, la porte (HTTPS, DNS) et
	# le SFU interne ne répondent plus de l'appareil.
	porte="$(fidfh_ip vpn):443 $(fidfh_ip vpn):53 $(fidfh_ip frappe-int):443"
	poste_client stop
	if ! attendre_que poste_coupe 60; then
		poste_client start
		echec V5 "le client arrêté, le tunnel reste monté : $(poste_etat)"
		return
	fi
	ouverts=$(sonde "$(poste_ip)" "$porte")
	[ "$ouverts" = aucun ] || fermees=" sans VPN →$ouverts"
	poste_client start
	attendre_que poste_connecte 180 || { echec V5 "le client relancé, l'appareil ne se reconnecte pas : $(poste_etat)$fermees"; return; }
	res=$(navigateur_visio interne "https://$(fidfh_fqdn suite)" "$compte" "$mdp" --regles "$(regles_visio_interne)")
	if [ -n "$(champ_visio "$res" erreur)" ]; then
		echec V5 "le scénario s'est interrompu : $(champ_visio "$res" erreur) ; $(journal_visio "$res")$fermees"
		return
	fi
	if [ "$fermees" ] ||
		[ "$(champ_visio "$res" hote_rejoint)" != vrai ] || [ "$(champ_visio "$res" media_vers_sfu)" != vrai ] ||
		[ "$(champ_visio "$res" page_invite_renvoie)" != vrai ] || [ "$(champ_visio "$res" acces_invite)" != faux ] ||
		[[ "$(champ_visio "$res" api_invite)" != 4* ]]; then
		echec V5 "interne : hôte $(champ_visio "$res" hote_rejoint), média vers le SFU $(champ_visio "$res" media_vers_sfu), page d'invité $(champ_visio "$res" page_invite_renvoie), accès d'invité $(champ_visio "$res" acces_invite), API d'invité $(champ_visio "$res" api_invite) ; $(journal_visio "$res")$fermees"
		return
	fi
	ok_test V5 "visio interne sous VPN : le compte des équipes tient une réunion et son média part au serveur de flux interne ; un invité extérieur en est exclu (accès refusé, API d'invité en $(champ_visio "$res" api_invite), page renvoyée vers Keycloak Interne) ; sans VPN, la porte et le SFU interne ne répondent plus"
}
