#!/usr/bin/env bash
#
# FIDFH — les gestes de fin de production, depuis le poste de l'administrateur
# (Git Bash, Windows compris).
#
#   bash scripts/prod-depuis-le-poste.sh <sous-commande>
#
# Sous-commandes :
#   identifiants  la feuille des identifiants de production, affichée pour être
#                 rangée dans le gestionnaire de mots de passe (rien n'écrit) ;
#                 refuse tant que la production n'est pas déployée ;
#   alertes       SMTP (o2switch) et webhook Discord de la supervision : posés
#                 sur l'hôte, la pile monitoring relancée, une alerte d'essai
#                 envoyée (à chercher dans la boîte mail et sur Discord) ;
#   netbird       la clé d'inscription NetBird « fidfh » des appareils, et la
#                 marche pour l'utiliser ; l'amorçage du domaine (première
#                 connexion, clés, réseaux, politiques) est fait par la
#                 commande de la machine « vpn » ;
#   cloudflare    rotation du jeton Cloudflare : l'ancien gardé à part sur
#                 l'hôte, le nouveau posé, la zone relue, les deux piles à
#                 certificats (proxy, vpn) relancées ; puis l'ancien jeton se
#                 révoque dans le tableau de bord Cloudflare.
#
# Chaque valeur sensible est saisie ici, masquée, et ne voyage que par
# l'entrée standard de SSH : jamais en argument d'une commande (où « ps » la
# lirait), jamais dans un fichier du poste. Deux écrans montrent une valeur à
# dessein — la feuille des identifiants et la clé d'inscription NetBird :
# ne pas les enregistrer, ne pas les coller dans une conversation.
#
# Variables d'environnement (facultatives) :
#   FIDFH_HOTE         l'hôte Proxmox (défaut 213.246.57.151)
#   FIDFH_UTILISATEUR  le compte SSH de l'hôte (défaut bastien)
#   FIDFH_CLE_SSH      la clé privée (défaut ~/.ssh/fidfh_ed25519)
#   FIDFH_ENV          prod par défaut ; test ne sert qu'à un essai
#                      d'« identifiants » sur les machines de test
#   FIDFH_MASQUE       toute valeur : « identifiants » n'affiche que les
#                      longueurs (essai sans exposer les valeurs de test)

set -euo pipefail

HOTE=${FIDFH_HOTE:-213.246.57.151}
UTILISATEUR=${FIDFH_UTILISATEUR:-bastien}
CLE=${FIDFH_CLE_SSH:-$HOME/.ssh/fidfh_ed25519}
ENVIRON=${FIDFH_ENV:-prod}
DEPOT=/root/fidfh/fidfh-infra
SECRETS=/root/fidfh/secrets/$ENVIRON
CLE_AUTOM=/root/fidfh/factory/id_automation
KNOWN=/root/fidfh/factory/known_hosts
JOURNAUX=/root/fidfh/logs

command -v ssh >/dev/null || { echo "erreur : ssh introuvable (lancer depuis Git Bash)" >&2; exit 1; }
[ -f "$CLE" ] || { echo "erreur : clé SSH absente : $CLE (FIDFH_CLE_SSH pour la viser)" >&2; exit 1; }
case $ENVIRON in prod | test) ;; *) echo "erreur : FIDFH_ENV vaut prod ou test" >&2; exit 1 ;; esac

ssh_flags=(-i "$CLE" -o IdentitiesOnly=yes -o BatchMode=no -o ConnectTimeout=15 -o ServerAliveInterval=30)

# saisir_masque VARIABLE INVITE : la saisie masquée au terminal ; sans terminal
# (le script pompé), un repli en clair qui le dit.
saisir_masque() {
	local variable=$1 invite=$2 essai
	if [ -t 0 ]; then
		read -rs -p "$invite (rien ne s'affiche) : " essai
		printf '\n' >&2
	else
		echo "avertissement : pas de terminal ici, la saisie s'affichera en clair" >&2
		read -r -p "$invite : " essai
	fi
	[ -n "$essai" ] || { echo "erreur : saisie vide" >&2; exit 1; }
	printf -v "$variable" '%s' "$essai"
}

# sur_hote COMMANDE… : une commande simple (arguments séparés, jamais une
# chaîne à interpréter) en root sur l'hôte. L'entrée standard passe : c'est par
# elle que les valeurs sensibles arrivent, jamais en argument.
sur_hote() {
	ssh "${ssh_flags[@]}" "$UTILISATEUR@$HOTE" sudo -n "$@"
}

# vers_vm IP COMMANDE… : la même, jusqu'à une VM, par la clé d'automatisation
# de l'hôte. L'entrée standard passe aussi.
vers_vm() { # IP ARGUMENTS…
	local ip=$1
	shift
	ssh "${ssh_flags[@]}" "$UTILISATEUR@$HOTE" \
		sudo -n ssh -i "$CLE_AUTOM" -o IdentitiesOnly=yes -o BatchMode=yes \
		-o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new \
		-o UserKnownHostsFile="$KNOWN" \
		"bastien@$ip" sudo -n "$@"
}

# poser_secret CHEMIN : écrit l'entrée standard dans le fichier (root, 0600),
# sans le passer ni en argument ni dans un interpréteur distant. Le dossier
# parent est créé au besoin et tenu en 0700 : le temps du « tee » (droits par
# défaut), rien n'est lisible d'ailleurs.
poser_secret() { # CHEMIN
	sur_hote mkdir -p "${1%/*}"
	sur_hote chmod 700 "${1%/*}" 2>/dev/null || true
	sur_hote tee "$1" >/dev/null
	sur_hote chmod 600 "$1"
}

# table_des_machines : « rôle vmid nom ip » des neuf machines de
# l'environnement, lues de la table du dépôt sur l'hôte (une seule source).
table_des_machines() {
	ssh "${ssh_flags[@]}" "$UTILISATEUR@$HOTE" sudo -n env FIDFH_ENV="$ENVIRON" bash -s <<'MOTEUR'
. /root/fidfh/fidfh-infra/stacks/common/lib.sh
for role in proxy keycloak frappe drupal sfu vpn frappe-int drupal-int monitoring; do
	read -r vmid nom pont ip _ <<< "$(fidfh_params "$role")"
	printf '%s %s %s %s\n' "$role" "$vmid" "$nom" "$ip"
done
MOTEUR
}

# verifier_vm : refuser tant que les machines de l'environnement n'existent pas.
verifier_vm() {
	if ! ssh "${ssh_flags[@]}" "$UTILISATEUR@$HOTE" sudo -n env FIDFH_ENV="$ENVIRON" bash -s <<'MOTEUR'
. /root/fidfh/fidfh-infra/stacks/common/lib.sh
manquantes=0
for role in proxy keycloak frappe drupal sfu vpn frappe-int drupal-int monitoring; do
	read -r vmid nom _ <<< "$(fidfh_params "$role")"
	if ! qm status "$vmid" >/dev/null 2>&1; then
		echo "manquante : $nom (vmid $vmid)" >&2
		manquantes=$((manquantes + 1))
	fi
done
[ "$manquantes" -eq 0 ] || exit 1
MOTEUR
	then
		echo "erreur : des machines de $ENVIRON manquent (détail ci-dessus) : production non déployée ?" >&2
		return 1
	fi
	echo "les 9 machines de $ENVIRON sont là"
}

# adresses : « rôle ip » des neuf machines.
adresses() {
	table_des_machines | awk '{print $1, $4}'
}

# ip_de RÔLE : l'adresse de la machine, de la table de l'hôte.
ip_de() {
	local role=$1 ip ligne_role ligne_ip
	while read -r ligne_role ligne_ip; do
		[ "$ligne_role" = "$role" ] && ip=$ligne_ip
	done <<< "$(adresses)"
	[ -n "${ip:-}" ] || { echo "erreur : adresse de $role introuvable (table de l'hôte)" >&2; exit 1; }
	printf '%s' "$ip"
}

# nom_public_vpn : le nom public de la VM du VPN, selon l'environnement.
nom_public_vpn() {
	if [ "$ENVIRON" = prod ]; then
		printf '%s' 'vpn.fidfh.org'
	else
		printf '%s' 'test-vpn.fidfh.org'
	fi
}

# en_tete_secret : l'avertissement des deux écrans qui montrent une valeur.
en_tete_secret() {
	echo "ATTENTION — cet écran porte des valeurs sensibles : ne pas l'enregistrer,"
	echo "ne pas le coller dans une conversation. Ranger chaque valeur dans le"
	echo "gestionnaire de mots de passe, puis refermer le terminal."
	echo
}

# derniere_ligne_journal RÔLE : la dernière ligne du journal de la machine
# (« ROLE … : OK », ou où la commande s'est arrêtée).
derniere_ligne_journal() {
	sur_hote tail -n 1 "$JOURNAUX/$1-$ENVIRON.log" 2>/dev/null || echo "(journal absent)"
}

# attendre_role RÔLE [MINUTES] : la ligne d'avant la relance ne compte pas —
# une précédente exécution réussie ne fait pas celle-ci.
attendre_role() {
	local role=$1 minutes=${2:-20} avant ligne n=0
	avant=$(derniere_ligne_journal "$role")
	echo "attente de « ROLE $role : OK » dans le journal de l'hôte (jusqu'à ${minutes} min)…"
	while :; do
		sleep 10
		ligne=$(derniere_ligne_journal "$role")
		case $ligne in
		"ROLE $role $ENVIRON : OK")
			echo "  $role : OK"
			return 0
			;;
		ARRÊT*)
			echo "erreur : le déploiement de $role s'est arrêté : $ligne" >&2
			echo "  journal complet : $JOURNAUX/$role-$ENVIRON.log (sur l'hôte)" >&2
			return 1
			;;
		esac
		[ "$ligne" = "$avant" ] || avant=$ligne
		n=$((n + 1))
		[ "$n" -lt $((minutes * 6)) ] || {
			echo "erreur : toujours pas de « ROLE $role : OK » après ${minutes} min (dernière ligne : $ligne)" >&2
			return 1
		}
	done
}

# --- identifiants ----------------------------------------------------------------
# La feuille est assemblée par un moteur en root sur l'hôte : il sait lire les
# fichiers des VM (clés lues une par une, jamais un .env entier) et la table
# des machines. En essai masqué (FIDFH_MASQUE), il n'affiche que des longueurs.
identifiants() {
	verifier_vm
	en_tete_secret
	sur_hote env FIDFH_ENV="$ENVIRON" MASQUE="${FIDFH_MASQUE:-}" bash -s <<'MOTEUR'
. /root/fidfh/fidfh-infra/stacks/common/lib.sh
# Une lecture qui échoue (clé absente d'un .env) est affichée comme telle,
# pas une raison d'arrêter la feuille : le piège ERR de la bibliothèque et
# l'arrêt sur erreur n'ont pas cours ici.
trap - ERR
set +e
set +E
set +o pipefail
C_AUTOM=/root/fidfh/factory/id_automation
KNOWN=/root/fidfh/factory/known_hosts
# vm IP COMMANDE… : une commande simple (arguments séparés) en root DANS la VM,
# par la clé d'automatisation de l'hôte. L'entrée standard n'y sert à rien.
vm() {
	local ip=$1
	shift
	ssh -i "$C_AUTOM" -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=10 \
		-o StrictHostKeyChecking=accept-new -o UserKnownHostsFile="$KNOWN" \
		"bastien@$ip" sudo -n "$@" </dev/null
}
# cle_de PILE CLE IP : la valeur d'une seule clé du .env d'une pile — jamais le
# fichier entier.
cle_de() {
	local valeur
	valeur=$(vm "$3" sed -n "s/^$2=//p" "/opt/fidfh/$1/.env")
	printf '%s' "$valeur"
}
# montrer LIBELLÉ VALEUR : la valeur, ou sa seule longueur en essai masqué ; une
# valeur vide est une lecture qui n'a rien trouvé, dite comme telle.
montrer() {
	local libelle=$1 valeur=$2
	if [ -z "$valeur" ]; then
		printf '  %s : (absente : pile non déployée, ou clé absente du .env)\n' "$libelle"
	elif [ -n "${MASQUE:-}" ]; then
		printf '  %s : (%s caractères)\n' "$libelle" "${#valeur}"
	else
		printf '  %s : %s\n' "$libelle" "$valeur"
	fi
}
# machine NOM : les deux valeurs que la fabrique a écrites pour la VM (0600),
# lues clé par clé.
machine() {
	local nom=$1 luks console
	luks=$(sed -n 's/^luks_passphrase=//p' "/root/fidfh/vms/$nom.txt")
	console=$(sed -n 's/^bastien_password=//p' "/root/fidfh/vms/$nom.txt")
	montrer "[$nom] phrase de passe LUKS de secours" "$luks"
	montrer "[$nom] mot de passe console de bastien" "$console"
}
echo "== Feuille des identifiants de $FIDFH_ENV — à ranger dans le gestionnaire de mots de passe =="
echo
for role in proxy keycloak frappe drupal sfu vpn frappe-int drupal-int monitoring; do
	read -r _ nom _ <<< "$(fidfh_params "$role")"
	machine "$nom"
done
echo
ip_frappe=$(fidfh_ip frappe)
ip_frappe_int=$(fidfh_ip frappe-int)
ip_drupal=$(fidfh_ip drupal)
ip_drupal_int=$(fidfh_ip drupal-int)
ip_keycloak=$(fidfh_ip keycloak)
ip_vpn=$(fidfh_ip vpn)
ip_monitoring=$(fidfh_ip monitoring)
echo "[Keycloak Public — https://$(fidfh_fqdn id), VM $ip_keycloak]"
montrer "administrateur du realm master (login admin)" "$(cle_de keycloak KEYCLOAK_ADMIN_PASSWORD "$ip_keycloak")"
montrer "compte d'amorçage du realm fidfh-public (login bastien ; à changer à la première connexion)" "$(cle_de keycloak KEYCLOAK_AMORCAGE_PASSWORD "$ip_keycloak")"
echo
echo "[VPN, Keycloak Interne — https://$(fidfh_fqdn vpn), VM $ip_vpn]"
montrer "administrateur du realm master (login admin)" "$(cle_de vpn KEYCLOAK_ADMIN_PASSWORD "$ip_vpn")"
	montrer "compte d'amorçage du realm fidfh-interne (login bastien ; administrateur du domaine NetBird : la première connexion y est faite par la commande de la machine « vpn » ; mot de passe à changer quand vous le souhaitez)" "$(cle_de vpn KEYCLOAK_AMORCAGE_PASSWORD "$ip_vpn")"
echo
echo "[Frappe de la DMZ — VM $ip_frappe]"
montrer "compte Administrator du site $(fidfh_fqdn formations)" "$(cle_de frappe ADMIN_PASSWORD "$ip_frappe")"
montrer "compte Administrator du site $(fidfh_fqdn chat) (le même mot de passe)" "$(cle_de frappe ADMIN_PASSWORD "$ip_frappe")"
montrer "compte Administrator du site $(fidfh_fqdn visio) (banc Suite, dossier suite)" "$(cle_de suite ADMIN_PASSWORD "$ip_frappe")"
echo
echo "[Frappe de la zone interne — VM $ip_frappe_int]"
montrer "compte Administrator du site $(fidfh_fqdn messagerie)" "$(cle_de frappe ADMIN_PASSWORD "$ip_frappe_int")"
montrer "compte Administrator du site $(fidfh_fqdn suite) (banc Suite, dossier suite)" "$(cle_de suite ADMIN_PASSWORD "$ip_frappe_int")"
echo
echo "[Drupal extranet — VM $ip_drupal]"
montrer "utilisateur 1 du site $(fidfh_fqdn extranet)" "$(cle_de drupal DRUPAL_ADMIN_PASSWORD "$ip_drupal")"
echo
echo "[Drupal intranet — VM $ip_drupal_int]"
montrer "utilisateur 1 du site $(fidfh_fqdn intranet)" "$(cle_de drupal DRUPAL_ADMIN_PASSWORD "$ip_drupal_int")"
echo
echo "[Supervision — VM $ip_monitoring]"
montrer "administrateur de Grafana (login admin, https://$(fidfh_fqdn monitoring))" "$(cle_de monitoring GRAFANA_ADMIN_PASSWORD "$ip_monitoring")"
echo
echo "Notes : le mot de passe d'un compte d'amorçage de Keycloak Public ne vaut"
echo "qu'avant le changement forcé de sa première connexion (à la console) ; celui"
echo "du compte de Keycloak Interne vaut tel quel : la première connexion à NetBird"
echo "y est faite par la commande de la machine « vpn ». La voie de secours de chaque"
echo "Keycloak reste l'administrateur du realm master. Les autres secrets (bases,"
echo "clients SSO, relais NetBird) ne sont pas des comptes : ils vivent dans le .env"
echo "de leur pile, sur son disque chiffré, et ne s'affichent pas."
MOTEUR
}

# --- alertes --------------------------------------------------------------------
alertes() {
	local smtp_host smtp_port smtp_user smtp_pass smtp_from smtp_to discord corps code ip
	echo "Récepteurs des alertes de la supervision (SMTP o2switch, Discord)."
	saisir_masque smtp_host "Serveur SMTP (ex. nom-serveur.o2switch.net)"
	read -r -p "Port SMTP [465] : " smtp_port
	smtp_port=${smtp_port:-465}
	case $smtp_port in
	'' | *[!0-9]*) echo "erreur : port numérique attendu" >&2; exit 1 ;;
	esac
	saisir_masque smtp_user "Utilisateur SMTP (l'adresse e-mail complète)"
	saisir_masque smtp_pass "Mot de passe SMTP"
	saisir_masque smtp_from "Expéditeur des alertes (adresse complète)"
	saisir_masque smtp_to "Destinataire des alertes (plusieurs : séparés par des virgules)"
	saisir_masque discord "Webhook Discord (URL complète, vide pour ne rien envoyer sur Discord)"
	case $smtp_from in
	*@*) ;;
	*) echo "erreur : l'expéditeur doit être une adresse e-mail" >&2; exit 1 ;;
	esac
	case $smtp_to in
	*@*) ;;
	*) echo "erreur : le destinataire doit être une adresse e-mail" >&2; exit 1 ;;
	esac
	echo "écriture des récepteurs sur l'hôte ($SECRETS/monitoring.env, 0600, par l'entrée standard)…"
	{
		printf 'SMTP_HOST=%s\n' "$smtp_host"
		printf 'SMTP_PORT=%s\n' "$smtp_port"
		printf 'SMTP_USERNAME=%s\n' "$smtp_user"
		printf 'SMTP_PASSWORD=%s\n' "$smtp_pass"
		printf 'SMTP_FROM=%s\n' "$smtp_from"
		printf 'SMTP_TO=%s\n' "$smtp_to"
		printf 'SMTP_REQUIRE_TLS=true\n'
		printf 'DISCORD_WEBHOOK_URL=%s\n' "$discord"
	} | poser_secret "$SECRETS/monitoring.env"
	unset smtp_pass
	echo "relance de la pile monitoring…"
	sur_hote bash "$DEPOT/scripts/role.sh" monitoring "$ENVIRON" --arriere-plan
	attendre_role monitoring 20
	echo "envoi d'une alerte d'essai…"
	ip=$(ip_de monitoring)
	corps="[{\"labels\":{\"alertname\":\"EssaiEnvoi\",\"vm\":\"monitoring\",\"essai\":\"$ENVIRON\"},\"annotations\":{\"summary\":\"Alerte d essai de $ENVIRON : à retrouver dans la boîte mail et sur Discord\"},\"startsAt\":\"$(date -u +%Y-%m-%dT%H:%M:%SZ)\",\"endsAt\":\"$(date -u -d '+3 min' +%Y-%m-%dT%H:%M:%SZ)\"}]"
	code=$(printf '%s' "$corps" | vers_vm "$ip" curl -s -o /dev/null -m 10 -w '%{http_code}' \
		-X POST -H Content-Type:application/json --data-binary @- http://127.0.0.1:9093/api/v2/alerts)
	[ "$code" = 200 ] || { echo "erreur : Alertmanager n'a pas accepté l'alerte d'essai (code $code)" >&2; exit 1; }
	echo "  acceptée (code 200). Alertmanager groupe avant d'envoyer : cherche"
	echo "  l'e-mail (expéditeur $smtp_from, destinataire $smtp_to) et la notification"
	echo "  Discord dans la minute. Rien reçu après quelques minutes : relancer"
	echo "  le rôle monitoring sur l'hôte, puis lire son journal."
}

# --- netbird --------------------------------------------------------------------
# L'amorçage du domaine NetBird — première connexion au tableau de bord (compte
# d'amorçage, sans navigateur), clés de mise en route, réseaux, politiques,
# résolution des noms internes — est fait par la commande de la machine « vpn »
# (install.sh, jeton-admin.py, setup-key.sh). Reste ici, à la main : inscrire
# les appareils. La clé se lit dans le .env de la VM du VPN, et ne s'affiche
# qu'ici.
netbird() {
	local ip_vpn cle
	ip_vpn=$(ip_de vpn)
	cle=$(vers_vm "$ip_vpn" sed -n 's/^NETBIRD_ROUTEUR_KEY=//p' /opt/fidfh/vpn/.env)
	[ -n "$cle" ] || {
		echo "erreur : l'amorçage de NetBird n'est pas achevé (le pair de routage n'a pas sa clé) :" >&2
		echo "  relancer la commande de la machine (« vpn.sh $ENVIRON »), dont le journal dit pourquoi" >&2
		exit 1
	}
	unset cle
	echo "Le domaine NetBird est amorcé : la première connexion y a été faite par la commande"
	echo "de la machine « vpn », avec le compte d'amorçage — dont c'est l'administrateur."
	echo
	en_tete_secret
	echo "Inscription d'un appareil (PC, téléphone) :"
	echo "  1. installer le client NetBird (netbird.io/downloads) ;"
	echo "  2. choisir « Login with setup key » et coller la clé ci-dessous ;"
	echo "  3. l'appareil apparaît dans le tableau de bord (https://$(nom_public_vpn)) et"
	echo "     atteint alors les noms internes (suite, messagerie, intranet,"
	echo "     supervision) et l'hôte Proxmox (SSH et console)."
	cle=$(vers_vm "$ip_vpn" sed -n 's/^NETBIRD_SETUP_KEY=//p' /opt/fidfh/vpn/.env)
	[ -n "$cle" ] || { echo "erreur : aucune clé d'inscription « fidfh » dans le .env de la VM du VPN" >&2; exit 1; }
	echo
	echo "Clé de mise en route « fidfh » (réutilisable 30 jours) : $cle"
	echo
	echo "Pour la remplacer avant son terme : une clé se lit à sa création seule —"
	echo "c'est à demander à l'infrastructure (setup-key.sh, dans la pile « vpn »)."
}

# --- cloudflare -----------------------------------------------------------------
cloudflare() {
	if [ "$ENVIRON" != prod ]; then
		echo "erreur : la rotation du jeton ne se fait qu'en production (FIDFH_ENV=prod)" >&2
		exit 1
	fi
	local jeton
	echo "Rotation du jeton Cloudflare de production : crée d'abord le nouveau jeton"
	echo "dans le tableau de bord Cloudflare (« My profile → API tokens », portée"
	echo "« Zone : DNS : Edit » sur fidfh.org), puis colle-le ici. L'ancien est gardé"
	echo "à part sur l'hôte ; à la fin, il se révoque dans le tableau de bord."
	saisir_masque jeton "Nouveau jeton Cloudflare"
	if sur_hote test -f "$SECRETS/cloudflare.env"; then
		echo "l'ancien jeton est gardé à part (renommé, mêmes droits)…"
		sur_hote mv "$SECRETS/cloudflare.env" "$SECRETS/cloudflare.env.sauvegarde-$(date +%Y%m%d-%H%M%S)"
	fi
	echo "écriture du nouveau ($SECRETS/cloudflare.env, 0600, par l'entrée standard)…"
	printf 'CF_API_TOKEN=%s\n' "$jeton" | poser_secret "$SECRETS/cloudflare.env"
	unset jeton
	echo "lecture de la zone avec le nouveau jeton (plan : sans rien écrire)…"
	if ! sur_hote env FIDFH_ENV="$ENVIRON" bash -s <<'MOTEUR'
SECRETS=/root/fidfh/secrets/$FIDFH_ENV
env CF_API_TOKEN="$(sed -n 's/^CF_API_TOKEN=//p' $SECRETS/cloudflare.env)" \
	bash -s <<'DNSM'
cd /root/fidfh/fidfh-infra/dns && python3 ./cloudflare_dns.py plan
DNSM
MOTEUR
	then
		echo "erreur : la zone ne se lit pas avec ce jeton (portée, filtre d'adresse, faute de frappe ?)" >&2
		echo "  le fichier posé reste en place : corriger la valeur à la main sur l'hôte," >&2
		echo "  ou remettre l'ancien (sauvegarde à côté), puis refaire cette sous-commande." >&2
		exit 1
	fi
	echo "relance des piles à certificats (proxy, puis vpn : elles portent le jeton)…"
	sur_hote bash "$DEPOT/scripts/role.sh" proxy "$ENVIRON" --arriere-plan
	attendre_role proxy 20
	sur_hote bash "$DEPOT/scripts/role.sh" vpn "$ENVIRON" --arriere-plan
	attendre_role vpn 20
	echo "fait. L'ancien jeton peut maintenant être révoqué dans le tableau de bord"
	echo "Cloudflare (ses sauvegardes sur l'hôte : $SECRETS/cloudflare.env.sauvegarde-*)"
}

case ${1:-} in
identifiants) identifiants ;;
alertes) alertes ;;
netbird) netbird ;;
cloudflare) cloudflare ;;
*)
	echo "usage : bash scripts/prod-depuis-le-poste.sh <identifiants|alertes|netbird|cloudflare>" >&2
	echo "  l'ordre des gestes de fin est dans docs/production.md" >&2
	exit 2
	;;
esac
