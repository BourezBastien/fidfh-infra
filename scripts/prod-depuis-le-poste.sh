#!/usr/bin/env bash
#
# FIDFH — les gestes de fin de production, depuis le poste de l'administrateur
# (Git Bash, Windows compris).
#
#   bash scripts/prod-depuis-le-poste.sh <sous-commande>
#
# Sous-commandes :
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
# Il n'y a pas de feuille des identifiants : celle-ci a servi une seule fois,
# à la mise en service (2026-12-12), puis a été retirée, avec les fichiers de
# l'hôte qui la nourrissaient. Un identifiant se lit désormais sur sa machine,
# clé par clé, par SSH — jamais un .env en entier.
#
# Chaque valeur saisie ici l'est, masquée, et ne voyage que par l'entrée
# standard de SSH : jamais en argument d'une commande (où « ps » la lirait),
# jamais dans un fichier du poste. Un seul écran montre une valeur à dessein —
# la clé d'inscription NetBird : ne pas l'enregistrer, ne pas la coller dans
# une conversation.
#
# La table des machines vient de la copie locale de ce dépôt
# (stacks/common/lib.sh). Le dépôt sur l'hôte (/root/fidfh/fidfh-infra :
# public, aucun secret) n'y est posé que le temps d'un geste qui relance une
# machine, comme le font les commandes de machine.
#
# Variables d'environnement (facultatives) :
#   FIDFH_HOTE         l'hôte Proxmox (défaut 213.246.57.151)
#   FIDFH_UTILISATEUR  le compte SSH de l'hôte (défaut bastien)
#   FIDFH_CLE_SSH      la clé privée (défaut ~/.ssh/fidfh_ed25519)
#   FIDFH_ENV          prod par défaut ; test ne sert qu'à un essai sur les
#                      machines de test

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
LIB="$(cd "$(dirname "${BASH_SOURCE[0]}")/../stacks/common" && pwd)/lib.sh"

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

# assurer_depot : le dépôt public sur l'hôte (aucun secret n'y figure), là où
# les commandes de machine le posent. Il n'y reste pas d'un geste à l'autre
# (l'hôte ne garde pas de copie) : absent, il est cloné ; présent, mis à jour.
assurer_depot() {
	sur_hote bash -s <<'MOTEUR' >/dev/null
set -eu
DEPOT=/root/fidfh/fidfh-infra
if [ ! -d "$DEPOT/.git" ]; then
	mkdir -p /root/fidfh && chmod 700 /root/fidfh
	git clone --quiet https://github.com/BourezBastien/fidfh-infra.git "$DEPOT"
else
	git -C "$DEPOT" pull --quiet --ff-only
fi
MOTEUR
}

# table_des_machines : « rôle vmid nom ip » des neuf machines de
# l'environnement, lues de la table du dépôt d'où ce script est lancé (une
# seule source : stacks/common/lib.sh). La bibliothèque est chargée en sous-coqille,
# ses arrêts sur erreur désarmés : une ligne manque, rien n'arrête le geste.
table_des_machines() {
	[ -r "$LIB" ] || { echo "erreur : table des machines introuvable : $LIB" >&2; exit 1; }
	(
		export FIDFH_ENV="$ENVIRON"
		set +e
		set +E
		set +o pipefail
		trap - ERR
		# shellcheck disable=SC1090
		. "$LIB"
		trap - ERR
		for role in proxy keycloak frappe drupal sfu vpn frappe-int drupal-int monitoring; do
			read -r vmid nom _ ip _ <<< "$(fidfh_params "$role")"
			printf '%s %s %s %s\n' "$role" "$vmid" "$nom" "$ip"
		done
	)
}

# adresses : « rôle ip » des neuf machines.
adresses() {
	table_des_machines | awk '{print $1, $4}'
}

# ip_de RÔLE : l'adresse de la machine, de la table du dépôt.
ip_de() {
	local role=$1 ip ligne_role ligne_ip
	while read -r ligne_role ligne_ip; do
		[ "$ligne_role" = "$role" ] && ip=$ligne_ip
	done <<< "$(adresses)"
	[ -n "${ip:-}" ] || { echo "erreur : adresse de $role introuvable (table du dépôt)" >&2; exit 1; }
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

# en_tete_secret : l'avertissement de l'écran qui montre une valeur.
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
	echo "dépôt sur l'hôte (public) posé à jour, relance de la pile monitoring…"
	assurer_depot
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
	echo "     monitoring) et l'hôte Proxmox (SSH et console)."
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
	assurer_depot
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
alertes) alertes ;;
netbird) netbird ;;
cloudflare) cloudflare ;;
*)
	echo "usage : bash scripts/prod-depuis-le-poste.sh <alertes|netbird|cloudflare>" >&2
	echo "  l'ordre des gestes de fin est dans docs/production.md" >&2
	exit 2
	;;
esac
