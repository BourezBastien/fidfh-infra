#!/usr/bin/env bash
# shellcheck shell=bash
#
# Batterie des 39 tests du plan — DEPUIS l'HÔTE Proxmox, en root, dans le dépôt
# récupéré (/root/fidfh/fidfh-infra). Teste les machines d'un environnement
# (FIDFH_ENV=test par défaut) ; ce qu'un test arrête, bannit ou crée est remis
# en place avant le test suivant.
#
#   bash tests/batterie/batterie.sh                 les 39 tests
#   bash tests/batterie/batterie.sh S1 S5 A1 A2     ces tests seulement
#   bash tests/batterie/batterie.sh --sans-arret    sans arrêter de VM (les tests
#                                                   qui l'exigent comptent « non joués »)
#   bash tests/batterie/batterie.sh --armer-redemarrage    S3, premier temps : la
#                   cohérence est contrôlée, puis l'hôte redémarre une minute plus tard
#   bash tests/batterie/batterie.sh --suite-redemarrage    S3, second temps : toutes
#                   les VM sont revenues seules, et chaque pile passe ses contrôles
#
#   S4 : Tang coupé, la VM sfu est éteinte puis relancée — elle ne doit pas
#   revenir seule ; la demande de phrase de l'initramfs arrive sur la console
#   série (ttyS0, socket de la VM), la phrase de secours y est envoyée depuis
#   l'hôte par l'entrée standard, Tang est relancé quoi qu'il arrive, et la VM
#   revient seule de nouveau au redémarrage suivant.
#
# Les tests d'applications (A) sont dans applications.sh, ceux de la visio (V)
# dans visio.sh, ceux de l'interne et de la supervision (I, M) dans interne.sh.
#
# Un test se termine par l'un des quatre états :
#   OK      contrôlé, conforme ;
#   ECHEC   contrôlé, non conforme : le détail dit quoi ;
#   MANUEL  il faut une personne ou un appareil (scan du QR TOTP, inscription d'un
#           vrai poste, deux navigateurs), ou le test n'a pas été joué ;
#   ABSENT  le service que le test concerne n'est pas livré.
# « 39/39 » exige 39 OK. Le bilan compte chaque état, liste ce qui n'est pas OK,
# et sort en erreur s'il y en a. Chaque passage s'ajoute à
# /root/fidfh/logs/batterie/<environnement>/passe-<date>.txt : c'est ce qui
# prouve deux passes complètes de suite. Une passe est complète quand son
# fichier compte 39 lignes, toutes OK : un test raté puis passé dans le même
# fichier n'en fait pas une — la batterie entière repart dans un nouveau fichier.
# Un test déjà noté OK dans le fichier courant n'est pas rejoué (reprise après
# le redémarrage de l'hôte) ; FIDFH_PASSE désigne le fichier de résultats.
#
# Ce qui ne se joue pas d'ici a sa commande propre (tests/README.md) : le scan
# externe (R1) et le nom falsifié (R2), depuis le poste.
#
# Aucun secret à l'écran ni en argument de commande : les mots de passe et les
# jetons passent par l'entrée standard de SSH et par l'environnement d'un
# processus root.

set -Eeuo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
export FIDFH_ENV=${FIDFH_ENV:-test}
. stacks/common/lib.sh

# Un contrôle qui échoue note son test ; il n'arrête pas la batterie.
set +e
set +E
set +o pipefail
trap - ERR
shopt -s extglob

[ "$(id -u)" = 0 ] || die "à lancer en root sur l'hôte Proxmox"
[ -r /root/fidfh/factory/id_automation ] || die "clé d'automatisation absente : déployer d'abord par les commandes de machine"

TOUS=(S1 S2 S3 S4 S5 S6 S7 S8 S9 R1 R2 R3 R4 R5 R6 A1 A2 A3 A4 A5 A6 A7 A8 A9 V1 V2 V3 V4 V5 I1 I2 I3 I4 I5 M1 M2 M3 M4 M5)
ROLES=(proxy keycloak frappe drupal sfu vpn frappe-int drupal-int monitoring)
DMZ=(drupal proxy keycloak frappe sfu)
FACTORY=/root/fidfh/factory
SSH_VM=(ssh -i "$FACTORY/id_automation" -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=10 -o UserKnownHostsFile="$FACTORY/known_hosts")
SECRETS_DIR=/root/fidfh/secrets/$FIDFH_ENV
ICI=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
POT_A=/dev/shm/fidfh-batterie-A.json
POT_B=/dev/shm/fidfh-batterie-B.json

JEUX=()
ARRETS=1
MODE=tests
while [ $# -gt 0 ]; do
	case "$1" in
	--sans-arret) ARRETS=0 ;;
	--armer-redemarrage) MODE=armer ;;
	--suite-redemarrage) MODE=suite ;;
	-*) die "option inconnue : $1" ;;
	*) JEUX+=("$1") ;;
	esac
	shift
done
if [ "$MODE" = suite ]; then JEUX=(S3); fi
[ "$MODE" != tests ] || [ ${#JEUX[@]} -gt 0 ] || JEUX=("${TOUS[@]}")
for jeu in ${JEUX[@]+"${JEUX[@]}"}; do
	[[ " ${TOUS[*]} " == *" $jeu "* ]] || die "test inconnu : $jeu"
done

# --- Résultats -------------------------------------------------------------------
DOSSIER=/root/fidfh/logs/batterie/$FIDFH_ENV
mkdir -p "$DOSSIER"
chmod 700 /root/fidfh/logs
FICHIER=${FIDFH_PASSE:-$DOSSIER/passe-$(date +%Y%m%d-%H%M%S).txt}
declare -A RESULTAT=()
if [ -f "$FICHIER" ]; then
	while read -r id etat _; do RESULTAT[$id]=$etat; done <"$FICHIER"
fi
noter() {
	RESULTAT[$1]=$2
	printf '%-4s %-7s %s\n' "$1" "$2" "${3:-}" >>"$FICHIER"
	printf '  %-4s %-7s %s\n' "$1" "$2" "${3:-}"
}
ok_test() { noter "$1" OK "${2:-}"; }
echec() { noter "$1" ECHEC "${2:-}"; }
manuel() { noter "$1" MANUEL "${2:-}"; }
absent() { noter "$1" ABSENT "${2:-}"; }

# Remises en état : un test qui change durablement quelque chose (retirer un
# groupe à un compte de test, laisser une réunion ouverte) déclare ici la
# fonction de la batterie qui le rend, avec ses arguments, et l'efface quand il
# l'a rendu lui-même. Ce qui reste est joué à la sortie, même sur un arrêt
# forcé — un test interrompu ne laisse pas l'essai suivant partir d'un état
# faussé (vu au rodage : A6 interrompu, le compte de test sans son groupe, et
# A5, A6, A9 en échec derrière).
REMISES_NOM=() REMISES_ARGS=()
remise() { REMISES_NOM+=("$1"); REMISES_ARGS+=("${*:2}"); }
remise_faite() {
	local i
	for i in "${!REMISES_NOM[@]}"; do
		if [ "${REMISES_NOM[$i]}" = "$1" ] && [ "${REMISES_ARGS[$i]}" = "${*:2}" ]; then unset 'REMISES_NOM[i]' 'REMISES_ARGS[i]'; fi
	done
}
remises_en_etat() {
	local i
	for i in "${!REMISES_NOM[@]}"; do
		"${REMISES_NOM[$i]}" ${REMISES_ARGS[$i]} >/dev/null 2>&1 || echo "  ! remise en état échouée : ${REMISES_NOM[$i]} ${REMISES_ARGS[$i]}" >&2
	done
}
trap remises_en_etat EXIT

# --- Accès -----------------------------------------------------------------------
# dans_vm IP : exécute en root dans la VM le script lu sur l'entrée standard.
dans_vm() { "${SSH_VM[@]}" "bastien@$1" 'sudo -n bash -s'; }
# dans_vm_args IP [ARGUMENT…] : comme dans_vm, avec des arguments au script
# ($1, $2… dans la VM), cotés pour l'interpréteur distant. Un nom de site ou
# un réglage à passer à la VM va par là, jamais dans le texte du script.
dans_vm_args() {
	local ip=$1
	shift
	"${SSH_VM[@]}" "bastien@$ip" "sudo -n bash -s -- $(printf '%q ' "$@")"
}
# texte_vm IP SCRIPT : sortie d'un script d'une ligne, « injoignable » sinon.
texte_vm() { dans_vm "$1" <<<"${2:-true}" 2>/dev/null || echo injoignable; }
# joignable IP : la VM répond en SSH par la clé d'automatisation.
joignable() { "${SSH_VM[@]}" "bastien@$1" true </dev/null >/dev/null 2>&1; }
# sonde IP CIBLES : les cibles (« hôte:port », séparées par des espaces) qui
# acceptent une connexion TCP depuis la VM. Les essais vont en parallèle : un
# port filtré ne répond rien, et attend son délai.
sonde() {
	dans_vm_args "$1" "$2" 2>/dev/null <<'PROBE' || echo injoignable
tcp_ouvert() { timeout 4 bash -c 'exec 3<>/dev/tcp/$1/$2' fidfh "$1" "$2" 2>/dev/null; }
ouverts=$(
for cible in $1; do
	hote=${cible%:*}
	port=${cible#*:}
	( tcp_ouvert "$hote" "$port" && printf ' %s' "$cible" ) &
done
wait
)
echo "${ouverts:-aucun}"
PROBE
}
# sonde_detour IP ROUTEUR CIBLES : comme sonde, mais en passant par ROUTEUR —
# un voisin qui aurait une carte dans chaque zone pourrait faire passer le
# trajet sous le pare-feu de l'hôte. Les routes posées pour l'essai sont retirées.
sonde_detour() {
	dans_vm_args "$1" "$2" "$3" 2>/dev/null <<'DETOUR' || echo injoignable
tcp_ouvert() { timeout 4 bash -c 'exec 3<>/dev/tcp/$1/$2' fidfh "$1" "$2" 2>/dev/null; }
routeur=$1
carte=$(ip -o -4 route get "$routeur" | awk '{for (i = 1; i < NF; i++) if ($i == "dev") print $(i + 1); exit}')
for hote in $(printf '%s\n' $2 | cut -d: -f1 | sort -u); do
	ip route add "$hote/32" via "$routeur" dev "$carte" 2>/dev/null
done
ouverts=$(
for cible in $2; do
	hote=${cible%:*}
	port=${cible#*:}
	( tcp_ouvert "$hote" "$port" && printf ' %s' "$cible" ) &
done
wait
)
for hote in $(printf '%s\n' $2 | cut -d: -f1 | sort -u); do
	ip route del "$hote/32" via "$routeur" dev "$carte" 2>/dev/null
done
echo "${ouverts:-aucun}"
DETOUR
}
# code_chemin URL [options curl] : code HTTP, sans suivre les redirections.
code_chemin() {
	local url=$1
	shift
	curl -s -o /dev/null -m 15 "$@" -w '%{http_code}' "$url" || echo 000
}
# ou_chemin URL [options curl] : cible de l'en-tête Location.
ou_chemin() {
	local url=$1
	shift
	curl -s -o /dev/null -m 15 -D - "$@" "$url" | awk 'tolower($1) == "location:" { print $2; exit }' | tr -d '\r'
}
# naviguer ACTION : le jouet de navigateur (connexion.py), qui lit son environnement.
naviguer() { FIDFH_POT="${FIDFH_POT:-$POT_A}" python3 "$ICI/connexion.py" "$1" 2>&1; }
# se_connecter POT URL UTILISATEUR MOT_DE_PASSE [résolutions] : ouvre une session
# (mot de passe vide : le formulaire n'est pas envoyé).
se_connecter() {
	local -x FIDFH_POT="$1" FIDFH_URL="$2" FIDFH_UTILISATEUR="$3" FIDFH_MDP="$4" FIDFH_RESOLUTION="${5:-}" FIDFH_FORMULAIRE="" FIDFH_CHERCHER=""
	naviguer ouvrir
}
# demande POT URL [VARIABLE=VALEUR…] : une requête avec la session du pot.
# Les variables non données sont posées vides par un second « local » : dans un
# seul, elles étaient développées avant que la commande n'existe les valeurs
# reçues, et arrivaient toutes vides au jouet — plus de recherche de texte, plus
# de méthode ni de corps (A5, A7, A8, A9 en échec, et le refus du mot de passe
# local contrôlé sur un simple GET).
demande() {
	local -x FIDFH_POT="$1" FIDFH_URL="$2" FIDFH_RESOLUTION="" FIDFH_FORMULAIRE=""
	shift 2
	# Seul et sans nom, « local -x » énumère les variables exportées.
	[ $# -eq 0 ] || local -x "$@"
	local -x FIDFH_SUIVRE="${FIDFH_SUIVRE:-}" FIDFH_METHODE="${FIDFH_METHODE:-}" FIDFH_CORPS="${FIDFH_CORPS:-}" FIDFH_CHERCHER="${FIDFH_CHERCHER:-}"
	naviguer demande
}
# envoie_formulaire POT URL CHAMP : le formulaire qui porte ce champ est envoyé.
envoie_formulaire() {
	local -x FIDFH_POT="$1" FIDFH_URL="$2" FIDFH_FORMULAIRE="$3" FIDFH_RESOLUTION="" FIDFH_CHERCHER=""
	naviguer formulaire
}
# deconnecter POT URL [PAGE [SUITE]] : ferme la session d'un site Frappe comme
# son interface le fait, puis va à la page de connexion (PAGE : page du site qui
# porte son jeton anti-falsification ; SUITE : la page où aller ensuite).
deconnecter() {
	local -x FIDFH_POT="$1" FIDFH_URL="$2" FIDFH_PAGE="${3:-}" FIDFH_SUITE="${4:-}" FIDFH_RESOLUTION="" FIDFH_FORMULAIRE="" FIDFH_CHERCHER=""
	naviguer deconnexion
}
# connecte_comme POT NOM UTILISATEUR : la session porte-t-elle ce compte Frappe ?
connecte_comme() {
	[[ "$(demande "$1" "https://$2/api/method/frappe.auth.get_logged_user" FIDFH_SUIVRE=non FIDFH_CHERCHER="\"$3\"")" == *'"cherche": true'* ]]
}
effacer_pots() { rm -f "$POT_A" "$POT_B"; }

# kcadmin RÔLE action kcadm… : commande d'administration du realm de la pile
# « keycloak » ou « vpn », par kcadm.sh dans son conteneur. Le mot de passe de
# l'administrateur passe par l'entrée standard du conteneur ; la session est
# effacée ensuite. Dans les arguments, « @secret » prend la valeur d'une ligne
# de l'entrée standard de la fonction (un mot de passe de compte de test), dans
# l'ordre.
# Le script va à bash par un argument, et ces lignes seules par l'entrée
# standard de SSH : envoyé par elle, un script ne peut rien y lire — son
# « read » prend la ligne du script qui le suit (vu au rodage : le mot de passe
# d'un compte de test lisait une ligne de commande, restait vide, et la ligne
# du mot de passe s'exécutait comme une commande). Le texte du script ne porte
# aucun secret. L'outil est appelé par son chemin : le shell non interactif du
# conteneur n'a pas son dossier dans le PATH.
FIDFH_KCADM=$(cat <<'KC'
cd "/opt/fidfh/$1" || exit 1
shift
mdp=$(sed -n 's/^KEYCLOAK_ADMIN_PASSWORD=//p' .env | tail -n 1)
compte=$(sed -n 's/^KEYCLOAK_ADMIN_USERNAME=//p' .env | tail -n 1)
[ -n "$compte" ] || compte=admin
args=()
for argument in "$@"; do
	if [ "$argument" = "@secret" ]; then
		IFS= read -r secret || secret=""
		args+=("$secret")
	else
		args+=("$argument")
	fi
done
printf '%s\n' "$mdp" | docker compose exec -T keycloak bash -c 'read -r mdp; trap "rm -f /tmp/kcadm.batterie" EXIT; kcadm=/opt/keycloak/bin/kcadm.sh; "$kcadm" config credentials --server http://127.0.0.1:8080 --realm master --user "$1" --password "$mdp" --config /tmp/kcadm.batterie >/dev/null 2>&1 || { echo "administration-refusee" >&2; exit 1; }; shift; "$kcadm" "$@" --config /tmp/kcadm.batterie' kcadm-batterie "$compte" "${args[@]}"
KC
)
kcadmin() {
	local role=$1 lignes=""
	shift
	if [[ " $* " == *" @secret "* ]]; then lignes=$(cat); fi
	# shellcheck disable=SC2154
	printf '%s\n' "${lignes:-}" | "${SSH_VM[@]}" "bastien@$(fidfh_ip "$role")" \
		"sudo -n bash -c $(printf '%q' "$FIDFH_KCADM") kcadm $(printf '%q ' "$(fidfh_stack "$role")" "$@")"
}
# identifiants : les identifiants (un par ligne) que rend une commande.
identifiants() { grep -oE '[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}' | sort -u; }
# reglage_env VM RÔLE FICHIER VARIABLE : valeur d'une ligne d'un .env de pile,
# lue par la VM elle-même (un réglage ou un secret : jamais affichée par la batterie).
reglage_env() { texte_vm "$(fidfh_ip "$1")" "sed -n 's/^$3=//p' /opt/fidfh/$2/.env | tail -n 1" | tr -d '\r'; }

# mot_de_passe_test RÔLE : mot de passe du compte de test « alice » de la pile,
# lu dans son .env par la VM elle-même. Passe par une capture, jamais par un affichage.
mot_de_passe_test() {
	case $1 in
	keycloak) reglage_env keycloak keycloak KEYCLOAK_TEST_PASSWORD ;;
	vpn) reglage_env vpn vpn TEST_ALICE_PASSWORD ;;
	esac
}

# === Système et chiffrement =======================================================
t_S1() {
	local role etat mauvais=""
	for role in "${ROLES[@]}"; do
		etat=$(dans_vm "$(fidfh_ip "$role")" 2>/dev/null <<'VM' || echo injoignable
periph=$(lsblk -nro PATH,FSTYPE | awk '$2 == "crypto_LUKS" { print $1; exit }')
[ -n "$periph" ] || { echo "aucun-disque-chiffre"; exit; }
printf '%s;%s;%s' "$periph" "$(cryptsetup luksDump "$periph" | awk '/^Version:/ { print $2 }')" "$(lsblk -s -nro TYPE "$(findmnt -nro SOURCE /)" | tr '\n' ' ')"
VM
)
		case "$etat" in
		/dev/*';2;lvm crypt '*) ;;
		*) mauvais="$mauvais ${role}[$etat]" ;;
		esac
	done
	[ -z "$mauvais" ] || { echec S1 "disque, format ou racine non conformes :$mauvais"; return; }
	# Aucun secret des piles dans l'historique du dépôt. Les valeurs viennent
	# des .env de l'hôte et de chaque VM ; elles restent en mémoire, et ne
	# servent qu'à la liste de motifs de grep.
	local -a valeurs=()
	local ligne valeur
	while IFS= read -r ligne; do
		case "${ligne%%=*}" in
		*PASSWORD | *SECRET | *TOKEN | *_KEY)
			valeur=${ligne#*=}
			valeur=${valeur#\"}
			valeur=${valeur%\"}
			valeur=${valeur#\'}
			valeur=${valeur%\'}
			[ "${#valeur}" -ge 24 ] && valeurs+=("$valeur")
			;;
		esac
	done < <(grep -h -E '^[A-Z0-9_]*(PASSWORD|SECRET|TOKEN|_KEY)=' "$SECRETS_DIR"/*.env 2>/dev/null)
	for role in "${ROLES[@]}"; do
		while IFS= read -r valeur; do
			case "$valeur" in "" | injoignable) continue ;; esac
			[ "${#valeur}" -ge 16 ] && valeurs+=("$valeur")
		done < <(texte_vm "$(fidfh_ip "$role")" "grep -hE '^[A-Z0-9_]*(PASSWORD|SECRET|TOKEN|_KEY)=' /opt/fidfh/*/.env 2>/dev/null | cut -d= -f2- | tr -d '\r'")
	done
	local fuites=0
	if [ "${#valeurs[@]}" -gt 0 ]; then
		fuites=$(git log --all -p | /usr/bin/grep -c -F -f <(printf '%s\n' "${valeurs[@]}") || true)
	fi
	case "$fuites" in
	0) ok_test S1 "9 disques en LUKS2 sous LVM, racine dessus ; ${#valeurs[@]} secrets des piles absents de l'historique Git" ;;
	*) echec S1 "$fuites ligne(s) de l'historique Git contiennent un secret des piles" ;;
	esac
}

# arret_vm RÔLE DÉLAI : arrête la VM, la redémarre, attend SSH. Rend la durée en
# secondes, ou « refuse » / « muette ».
arret_vm() {
	local vmid ip n=0 debut
	read -r vmid ip <<<"$(fidfh_params "$1" | awk '{print $1, $4}')"
	qm stop "$vmid" >/dev/null 2>&1
	qm start "$vmid" >/dev/null 2>&1 || { echo refuse; return; }
	debut=$(date +%s)
	until joignable "$ip"; do
		n=$((n + 1))
		[ "$n" -lt $(($2 / 5)) ] || { echo muette; return; }
		sleep 5
	done
	echo $(( $(date +%s) - debut))
}

t_S2() {
	[ "$ARRETS" = 1 ] || { manuel S2 "non joué (--sans-arret) : il arrête la VM sfu"; return; }
	local duree etat sortie code derniere
	duree=$(arret_vm sfu 420)
	case "$duree" in
	refuse | muette) echec S2 "VM sfu arrêtée puis démarrée : $duree (console : qm terminal $(fidfh_params sfu | awk '{print $1}'))" ; return ;;
	esac
	# Personne n'a saisi de phrase : le volume a été ouvert par Clevis → Tang.
	etat=$(dans_vm "$(fidfh_ip sfu)" 2>/dev/null <<'VM'
periph=$(lsblk -nro PATH,FSTYPE | awk '$2 == "crypto_LUKS" { print $1; exit }')
echo "$(cryptsetup luksDump "$periph" 2>/dev/null | grep -c ': clevis') $(findmnt -nro SOURCE /)"
VM
)
	case "$etat" in
	[1-9]*' /dev/mapper/'*) ;;
	*) echec S2 "après redémarrage : liaison Clevis ou racine non conforme [$etat]"; return ;;
	esac
	sortie=$(bash scripts/role.sh sfu "$FIDFH_ENV" 2>&1)
	code=$?
	derniere=${sortie##*$'\n'}
	[ "$code" = 0 ] && [[ "$derniere" == *"ROLE sfu $FIDFH_ENV : OK"* ]] || { echec S2 "la pile sfu n'est pas revenue seule (code $code) : $derniere"; return; }
	[ "$duree" -le 300 ] || { echec S2 "revenue en ${duree} s (plus de 300 s)"; return; }
	ok_test S2 "VM sfu arrêtée durement : SSH en ${duree} s, déverrouillée par Clevis → Tang sans saisie, pile revenue seule"
}

t_S3() {
	case "$MODE" in
	tests) manuel S3 "se joue en deux temps : --armer-redemarrage, puis --suite-redemarrage après le retour de l'hôte" ;;
	armer)
		local role mauvais=""
		for role in "${ROLES[@]}"; do
			[ "$(qm config "$(fidfh_params "$role" | awk '{print $1}')" | awk '$1 == "onboot:" { print $2 }')" = 1 ] ||
				mauvais="$mauvais $role(sans démarrage automatique)"
		done
		# Tang déverrouille les disques au démarrage des VM : s'il n'est pas
		# levé, ou pas activé au démarrage de l'hôte, elles ne reviennent pas.
		systemctl is-active tangd.socket >/dev/null 2>&1 || mauvais="$mauvais tang(inactif)"
		[ "$(systemctl is-enabled tangd.socket 2>/dev/null)" = enabled ] || mauvais="$mauvais tang(sans démarrage automatique)"
		if [ -n "$mauvais" ] || [ "$ARRETS" = 0 ]; then
			echec S3 "redémarrage de l'hôte non armé :$mauvais"
			return
		fi
		if ! systemd-run --quiet --unit="fidfh-redemarrage-batterie-$(date +%s)" --on-active=60 systemctl reboot; then
			echec S3 "le redémarrage n'a pas pu être programmé (systemd-run)"
			return
		fi
		echo "  l'hôte redémarre dans une minute ; après son retour : bash tests/batterie/batterie.sh --suite-redemarrage"
		;;
	suite) S3_apres ;;
	esac
}

# Second temps de S3 : chaque VM revient seule, et sa pile passe ses contrôles.
# Les neuf VM sont attendues en parallèle : au retour de l'hôte elles démarrent
# toutes à la fois, et le temps du test est celui de la plus lente, pas leur
# somme.
#
# Deux leçons du premier redémarrage de l'hôte (2026-12-12) :
#   - les contrôles se lancent comme role.sh les lance, avec leur environnement
#     (rôle, environnement, adresse) : sans l'adresse, ceux de keycloak et de
#     frappe s'arrêtaient avant leur premier contrôle (« FIDFH_IP : unbound
#     variable »), et la pile passait pour mal revenue ;
#   - SSH répond avant que la pile soit levée : Docker relance ses conteneurs,
#     Keycloak met une minute à s'éveiller, et le contrôle du proxy va par
#     Cloudflare jusqu'à Keycloak. On attend donc que les conteneurs soient
#     levés, puis on laisse à la pile trois essais — ce qui reste en échec est
#     un défaut, pas une lenteur (ce premier redémarrage en a montré deux :
#     routeur du VPN sans son verrou d'iptables, Prometheus non relancé).
# Ce qui est compté : une ligne « ECHEC », un script « ARRÊT », une « ERREUR »
# fatale — ou un contrôle qui sort en erreur sans rien dire, et un contrôle qui
# ne dit rien du tout. Un check.sh VIDE passe toujours : vu le 2026-12-12 sur
# la VM sfu, où un arrêt franc six secondes après la copie de la pile avait
# laissé ses fichiers vides — et S3 comme S4 « OK ». Zéro ligne « OK » est donc
# un échec, nommé.
# Le script lu dans la VM : $1 la pile, puis le rôle, l'environnement, le
# préfixe des noms et l'adresse. Le code de sortie passe par la dernière ligne.
# L'entrée standard du contrôle est vide : le script arrive par elle, et une
# commande du contrôle qui la lit avalerait la fin du script (vu à l'essai à
# blanc : le contrôle de frappe, seul, ne rendait jamais son code).
S3_CONTROLE='
cd "/opt/fidfh/$1" || exit 3
shift
export FIDFH_ROLE="$1" FIDFH_ENV="$2" FIDFH_PREFIX="$3" FIDFH_IP="$4"
sortie=$(bash check.sh </dev/null 2>&1)
code=$?
printf "%s\n" "$sortie"
[ "$(printf "%s\n" "$sortie" | grep -c "  OK  ")" -ge 1 ] || echo "AUCUN_CONTROLE : check.sh n a rien contrôlé (vide ou interrompu)"
echo "CODE_DU_CONTROLE $code"
'
# s3_une_vm RÔLE DOSSIER : écrit « ok », ou le détail de l échec, dans DOSSIER/RÔLE.
s3_une_vm() {
	local role=$1 D=$2 ip n=0 sortie code essai
	ip=$(fidfh_ip "$role")
	until joignable "$ip"; do
		n=$((n + 1)); [ "$n" -lt 120 ] || { echo "non revenue" >"$D/$role"; return; }
		sleep 5
	done
	# La pile se lève tant que Docker ne répond pas, qu'un conteneur est encore
	# en création, en reprise, en pause, ou que sa vérification de santé n'a
	# pas conclu.
	n=0
	while true; do
		sortie=$(dans_vm_args "$ip" <<'ETAT' 2>/dev/null
docker ps -a --format '{{.State}} {{.Status}}' 2>&1
ETAT
		) || sortie="injoignable"
		grep -q -E 'injoignable|Cannot connect|is the docker daemon running|permission denied|^(created|restarting|paused) |healthstarting' <<<"$sortie" || break
		n=$((n + 1)); [ "$n" -lt 60 ] || break
		sleep 10
	done
	for essai in 1 2 3; do
		dans_vm_args "$ip" "$(fidfh_stack "$role")" "$role" "$FIDFH_ENV" "$FIDFH_PREFIX" "$ip" <<<"$S3_CONTROLE" >"$D/$role.sortie" 2>&1
		code=$(sed -n 's/^CODE_DU_CONTROLE //p' "$D/$role.sortie" | tail -n 1)
		if [ "${code:-sans}" = 0 ] && ! grep -q -E 'ECHEC|ARRÊT|^ERREUR|AUCUN_CONTROLE' "$D/$role.sortie"; then
			echo ok >"$D/$role"; return
		fi
		[ "$essai" -lt 3 ] || break
		# Un service qui vient de démarrer peut être lent : les essais s'espacent.
		sleep $((essai * 40))
	done
	{
		printf '%s ligne(s) en échec, code %s' "$(grep -c -E 'ECHEC|ARRÊT|AUCUN_CONTROLE' "$D/$role.sortie")" "${code:-inconnu}"
		grep -m 2 -E 'ECHEC|ARRÊT|^ERREUR|AUCUN_CONTROLE' "$D/$role.sortie" | sed 's/^ */ : /' | cut -c1-150 | tr '\n' ' '
		echo
	} >"$D/$role"
}
S3_apres() {
	local role D mauvais="" detail
	D=$(mktemp -d /dev/shm/fidfh-s3.XXXXXX)
	chmod 700 "$D"
	for role in "${ROLES[@]}"; do s3_une_vm "$role" "$D" & done
	wait
	for role in "${ROLES[@]}"; do
		detail=$(<"$D/$role")
		[ "$detail" = ok ] || mauvais="$mauvais $role($detail)"
	done
	rm -rf "$D"
	if [ -z "$mauvais" ]; then ok_test S3 "après le redémarrage de l'hôte : les 9 VM sont revenues seules (Clevis → Tang) et leurs piles passent leurs contrôles"
	else echec S3 "après le redémarrage de l'hôte :$mauvais"; fi
}

# === S4 : la phrase de secours, sur la console série ==============================
# Chaque VM déverrouille son disque dans l'initramfs par Clevis → Tang. Sans
# Tang, l'initramfs demande la phrase de secours sur la console — et le noyau
# est lancé avec console=ttyS0 (fabrique) : la demande arrive sur le socket
# série de la VM (/var/run/qemu-server/<vmid>.serial0), pas au clavier que
# « qm sendkey » pilote. La phrase de secours d'une VM de test est sur l'hôte
# (/root/fidfh/vms/<nom>.txt, 0600) : elle passe par l'entrée standard d'un
# processus root, jamais par un argument, une sortie ni un journal.
S4_PY=$(cat <<'PY'
import os, re, socket, sys, time

PROMPT = re.compile("please unlock disk|please enter passphrase|enter passphrase", re.I)

def brancher(chemin):
	for _ in range(30):
		if os.path.exists(chemin):
			break
		time.sleep(1)
	erreurs = 0
	while erreurs < 10:
		try:
			s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
			s.connect(chemin)
			s.settimeout(1)
			return s
		except OSError:
			erreurs += 1
			time.sleep(1)
	raise SystemExit("socket serie injoignable : " + chemin)

def lire(s, duree):
	buf = b""
	fin = time.monotonic() + duree
	while time.monotonic() < fin:
		try:
			morceau = s.recv(65536)
			if not morceau:
				break
			buf += morceau
			if len(buf) > 200000:
				buf = buf[-200000:]
		except socket.timeout:
			continue
	return buf

chemin, mode = sys.argv[1], sys.argv[2]
if mode == "lire":
	s = brancher(chemin)
	texte = lire(s, float(sys.argv[3])).decode("utf-8", "replace").replace("\r", "\n")
	print("".join(c for c in texte if 32 <= ord(c) < 127 or c == "\n")[-800:])
	sys.exit(0)
if mode == "deverrouiller":
	phrase = sys.stdin.readline().rstrip("\r\n")
	if not phrase:
		print("PHRASE_ABSENTE")
		sys.exit(1)
	s = brancher(chemin)
	buf = b""
	envoyes = 0
	dernier = 0.0
	debut = time.monotonic()
	# delai : secondes depuis la connexion avant d'écrire la phrase. La demande
	# paraît tôt et la console se tait ensuite ; elle est vue (preuve que la VM
	# attend) mais n'est servie qu'après le délai — le contrôle « pas revenue
	# seule » de la batterie se joue entre-temps, sans rien d'écrit.
	delai = float(sys.argv[4]) if len(sys.argv) > 4 else 0.0
	fin = debut + float(sys.argv[3])
	premiers = None
	while time.monotonic() < (fin if envoyes == 0 else dernier + 45):
		# Sans donnée pendant une seconde, on retombe quand même sur la
		# décision ci-dessous : la console se tait après la demande, et un
		# « continue » ici n'a jamais laissé passer le délai (vu le
		# 2026-12-11 : demande vue à la 11e seconde, jamais servie à 110 s).
		try:
			morceau = s.recv(65536)
			if not morceau:
				break
			if premiers is None:
				premiers = round(time.monotonic() - debut, 1)
			buf += morceau
			if len(buf) > 200000:
				buf = buf[-200000:]
		except socket.timeout:
			pass
		vus = len(PROMPT.findall(buf.decode("utf-8", "replace")))
		if vus > envoyes and time.monotonic() >= debut + delai:
			s.sendall(phrase.encode() + b"\r")
			envoyes = vus
			dernier = time.monotonic()
			time.sleep(1)
	s.close()
	print("LECTEUR premiers-octets=%s octets=%d demandes-vues=%d" % (premiers, len(buf), vus))
	if envoyes:
		print("PHRASE_ENVOYEE:%d" % envoyes)
		sys.exit(0)
	# Rien servi : la phrase n'a pas été écrite, la console lue ne la contient
	# donc pas — ses dernières lignes servent au diagnostic.
	print("PROMPT_INTROUVE")
	texte = buf.decode("utf-8", "replace").replace("\r", "\n")
	texte = "".join(c for c in texte if 32 <= ord(c) < 127 or c == "\n")
	for ligne in [l for l in texte.split("\n") if l.strip()][-6:]:
		print("  console : " + ligne[:150])
	sys.exit(3)
print("mode inconnu : %s (lire | deverrouiller)" % mode)
sys.exit(2)
PY
)

# Console série d'une VM de la table des machines.
s4_socket() { printf '/var/run/qemu-server/%s.serial0' "$(fidfh_params "$1" | awk '{print $1}')"; }
# Fin de l'écran de la console, pour le diagnostic d'un échec ; rien de ce que
# la console montre n'est secret, et l'appelant retire la phrase au cas où.
s4_console() { python3 -c "$S4_PY" "$1" lire "${2:-8}" 2>/dev/null | tail -n "${3:-6}"; }
# Retire les lignes qui contiennent la valeur reçue (jamais un argument : la
# valeur passe par l'entrée standard de grep via un descripteur).
sans_phrase() { /usr/bin/grep -a -v -F -f <(printf '%s' "$1") || true; }
# phrase_vm RÔLE : la phrase de secours LUKS, lue sur l'hôte (0600). Rien ne
# s'affiche ; la valeur reste dans la variable de l'appelant.
phrase_vm() { sed -n 's/^luks_passphrase=//p' "/root/fidfh/vms/test-$1.txt" 2>/dev/null | tail -n 1; }

# Remises de S4 : Tang relancé, puis la VM rendue joignable — quoi qu'il arrive
# au test, la batterie rejoue à sa sortie celles qui ne sont pas faites.
s4_tang() {
	systemctl start tangd.socket 2>/dev/null || true
	systemctl is-active tangd.socket >/dev/null 2>&1
}
# s4_lecteur SOCKET DÉLAI : démarre, AVANT la VM, le processus qui lira sa
# console et servira la phrase (variable « phrase » de l'appelant) à sa demande,
# après DÉLAI secondes. Le socket QEMU ne rejoue rien : branché après le
# démarrage, un lecteur ne voit jamais une demande déjà parue. Sa sortie va dans
# un fichier de /dev/shm (racine seule, 0600), lu par « s4_attendre ». Sans
# phrase, rien n'est lancé (lecteur_s4 vide).
s4_lecteur() {
	local socket=$1 delai=$2
	lecteur_s4=""
	sortie_s4=""
	[ -n "${phrase:-}" ] || return 0
	sortie_s4=$(mktemp /dev/shm/fidfh-s4.XXXXXX)
	chmod 600 "$sortie_s4"
	printf '%s\n' "$phrase" | python3 -c "$S4_PY" "$socket" deverrouiller "$((delai + 300))" "$delai" >"$sortie_s4" 2>/dev/null &
	lecteur_s4=$!
}
# s4_attendre : attend la fin du lecteur (10 min au plus) et rend ses dernières
# lignes ; le fichier de sortie est retiré.
s4_attendre() {
	local i=0
	[ -n "${lecteur_s4:-}" ] || return 0
	while kill -0 "$lecteur_s4" 2>/dev/null && [ "$i" -lt 600 ]; do i=$((i + 1)); sleep 1; done
	kill "$lecteur_s4" 2>/dev/null
	wait "$lecteur_s4" 2>/dev/null
	tail -n 8 "$sortie_s4" 2>/dev/null || true
	rm -f "$sortie_s4"
	lecteur_s4=""
	sortie_s4=""
}
# s4_liberer : termine un lecteur devenu inutile (la VM est revenue, ou le
# test s'arrête) — aucun processus ne garde une phrase en mémoire.
s4_liberer() {
	[ -n "${lecteur_s4:-}" ] || return 0
	kill "$lecteur_s4" 2>/dev/null
	wait "$lecteur_s4" 2>/dev/null
	rm -f "${sortie_s4:-}"
	lecteur_s4=""
	sortie_s4=""
}
s4_vm() {
	local role=$1 ip vmid socket phrase etat_vm n=0
	ip=$(fidfh_ip "$role")
	joignable "$ip" && return 0
	vmid=$(fidfh_params "$role" | awk '{print $1}')
	phrase=$(phrase_vm "$role")
	socket=$(s4_socket "$role")
	etat_vm=$(qm status "$vmid" 2>/dev/null || true)
	[ -n "$etat_vm" ] || return 1
	# Une VM muette attend sa phrase depuis l'essai : elle repart d'un arrêt
	# franc et d'un démarrage, un lecteur de console branché d'abord. Tang est
	# relancé : elle revient seule (le lecteur ne voit aucune demande) ; Tang
	# encore coupé, il sert la phrase à la demande.
	if [[ "$etat_vm" == *running* ]]; then
		qm stop "$vmid" >/dev/null 2>&1
		qm wait "$vmid" --timeout 60 >/dev/null 2>&1 || true
	fi
	s4_lecteur "$socket" 20
	qm start "$vmid" >/dev/null 2>&1
	while [ "$n" -lt 48 ] && ! joignable "$ip"; do n=$((n + 1)); sleep 5; done
	s4_liberer
	joignable "$ip"
}

t_S4() {
	[ "$ARRETS" = 1 ] || { manuel S4 "non joué (--sans-arret) : il coupe Tang et redémarre la VM sfu"; return; }
	remise s4_tang
	remise s4_vm sfu
	local role=sfu vmid ip socket phrase demande n revenu duree etat controle extrait ecoute
	read -r vmid ip <<<"$(fidfh_params "$role" | awk '{print $1, $4}')"
	socket=$(s4_socket "$role")
	[ -S "$socket" ] || { echec S4 "socket série absent : $socket"; return; }
	phrase=$(phrase_vm "$role")
	[ -n "$phrase" ] || { echec S4 "phrase de secours absente sur l'hôte (/root/fidfh/vms/test-$role.txt)"; return; }
	# Tang coupé, coupé prouvé : plus d'écoute sur le port où Clevis le joint.
	systemctl stop tangd.socket 2>/dev/null || true
	ecoute=$(ss -ltn 2>/dev/null || true)
	if systemctl is-active tangd.socket >/dev/null 2>&1 || [[ "$ecoute" == *":80 "* ]]; then
		echec S4 "Tang coupé mais encore actif à l'écoute"
		return
	fi
	# VM éteinte puis relancée : elle ne doit PAS revenir seule (90 s sans SSH :
	# le cœur du test — si elle revient, Clevis n'avait pas besoin de Tang).
	# Le lecteur de console se branche AVANT le démarrage (le socket ne rejoue
	# rien) et ne sert la phrase qu'après 110 s : le contrôle des 90 s ci-dessous
	# passe sans que rien soit écrit sur la console.
	qm stop "$vmid" >/dev/null 2>&1 || true
	qm wait "$vmid" --timeout 60 >/dev/null 2>&1 || true
	s4_lecteur "$socket" 110
	qm start "$vmid" >/dev/null 2>&1 || { s4_liberer; echec S4 "la VM ne démarre pas"; return; }
	revenu=non
	n=0
	while [ "$n" -lt 18 ] && ! joignable "$ip"; do n=$((n + 1)); sleep 5; done
	[ "$n" -lt 18 ] && revenu=oui
	if [ "$revenu" = oui ]; then
		s4_liberer
		echec S4 "la VM est revenue seule alors que Tang était coupé"
		return
	fi
	# La demande de phrase arrive sur la console série ; la phrase part par
	# l'entrée standard du processus root qui l'écrit sur la console.
	demande=$(s4_attendre)
	if [[ "$demande" != *PHRASE_ENVOYEE:[1-9]* ]]; then
		echec S4 "aucune phrase servie sur la console en 410 s ; lecture de la console : $(tr '\n' ';' <<<"$demande" | cut -c1-700)"
		return
	fi
	# Déverrouillée : SSH revient (5 minutes au plus), la pile passe ses contrôles.
	# Un contrôle qui ne dit rien n'est pas un contrôle : zéro ligne « OK »
	# compte pour un échec (un check.sh vide passe toujours — vu le 2026-12-12).
	n=0
	while [ "$n" -lt 60 ] && ! joignable "$ip"; do n=$((n + 1)); sleep 5; done
	if [ "$n" -ge 60 ]; then
		extrait=$(s4_console "$socket" 8 6 | sans_phrase "$phrase" | tr '\n' ';' | cut -c1-700)
		echec S4 "la VM ne revient pas en SSH dans les 5 min après la phrase ; console : $extrait"
		return
	fi
	controle=$(dans_vm_args "$ip" "$(fidfh_stack "$role")" "$role" 2>/dev/null <<'CONTROLE' || true
cd "/opt/fidfh/$1" || exit 3
sortie=$(FIDFH_ROLE=$2 bash check.sh </dev/null 2>&1)
echecs=$(printf '%s\n' "$sortie" | /usr/bin/grep -c -E 'ECHEC|ARRÊT' || true)
[ "$(printf '%s\n' "$sortie" | /usr/bin/grep -c '  OK  ')" -ge 1 ] || echecs=$((echecs + 1))
echo "$echecs"
CONTROLE
	)
	[ "${controle:-1}" = 0 ] || { echec S4 "la pile sfu ne passe pas ses contrôles après le déverrouillage ($controle)"; return; }
	# Tang relancé (la remise s4_tang ne reste en attente que si ceci échoue).
	systemctl start tangd.socket
	systemctl is-active tangd.socket >/dev/null 2>&1 || { echec S4 "Tang relancé mais inactif"; return; }
	remise_faite s4_tang
	# Le déverrouillage automatique a-t-il survécu ? La liaison Clevis est
	# encore là, et un second redémarrage ramène la VM toute seule.
	etat=$(dans_vm "$ip" 2>/dev/null <<'VM' || echo injoignable
periph=$(lsblk -nro PATH,FSTYPE | awk '$2 == "crypto_LUKS" { print $1; exit }')
echo "$(cryptsetup luksDump "$periph" 2>/dev/null | grep -c ': clevis') $(findmnt -nro SOURCE /)"
VM
)
	case "$etat" in
	[1-9]*' /dev/mapper/'*) ;;
	*) echec S4 "après le déverrouillage manuel : liaison Clevis ou racine non conforme [$etat]"; return ;;
	esac
	duree=$(arret_vm "$role" 420)
	case "$duree" in
	refuse | muette) echec S4 "second redémarrage (Tang relancé) : $duree"; return ;;
	esac
	remise_faite s4_vm "$role"
	ok_test S4 "Tang coupé : la VM sfu n'est pas revenue seule en 90 s, la phrase de secours a été acceptée sur sa console série, sa pile passe ses contrôles ; Tang relancé : elle revient seule en ${duree} s"
}

t_S5() {
	local role ip mauvais=""
	for role in "${ROLES[@]}"; do
		ip=$(fidfh_ip "$role")
		joignable "$ip" || { mauvais="$mauvais $role(clé refusée)"; continue; }
		[[ $("${SSH_VM[@]}" -o PubkeyAuthentication=no -o PreferredAuthentications=password,keyboard-interactive "bastien@$ip" true </dev/null 2>&1) == *"Permission denied (publickey"* ]] ||
			mauvais="$mauvais $role(mot de passe proposé)"
		[[ $("${SSH_VM[@]}" "root@$ip" true </dev/null 2>&1) == *"Permission denied (publickey"* ]] ||
			mauvais="$mauvais $role(root accepté)"
	done
	if [ -z "$mauvais" ]; then ok_test S5 "9 VM : clé acceptée, mot de passe et root refusés"; else echec S5 "$mauvais"; fi
}

t_S6() {
	local role res mauvais=""
	for role in "${ROLES[@]}"; do
		res=$(dans_vm "$(fidfh_ip "$role")" 2>/dev/null <<'VM' || echo "injoignable"
mauvais=""
sshd -T 2>/dev/null | awk '/^(passwordauthentication|permitrootlogin|kbdinteractiveauthentication) / { if ($2 != "no") mauvais = mauvais " sshd:" $1 "=" $2 }'
for u in unattended-upgrades auditd fail2ban crowdsec crowdsec-firewall-bouncer nftables prometheus-node-exporter; do
	etat=$(systemctl is-active "$u" 2>/dev/null)
	[ "$etat" = active ] || mauvais="$mauvais $u:$etat"
done
[ "$(systemctl is-enabled unattended-upgrades 2>/dev/null)" = enabled ] || mauvais="$mauvais unattended:desactive"
[ -s /etc/apt/apt.conf.d/52-fidfh-unattended ] || mauvais="$mauvais unattended-conf:absent"
auditctl -l 2>/dev/null | grep -q identite || mauvais="$mauvais audit:regles-absentes"
command -v lynis >/dev/null || mauvais="$mauvais lynis:absent"
while read -r clef valeur; do
	[ "$(sysctl -n "$clef" 2>/dev/null)" = "$valeur" ] || mauvais="$mauvais $clef=$(sysctl -n "$clef" 2>/dev/null)($valeur)"
done < <(awk -F ' *= *' '/^[a-z]/ { print $1, $2 }' /etc/sysctl.d/60-fidfh.conf)
echo "$mauvais"
VM
)
		case "$res" in
		"") ;;
		*) mauvais="$mauvais ${role}[$res]" ;;
		esac
	done
	# lynis : un passage par VM, en parallèle ; ses avertissements comptent.
	# Le rapport d'un passage « --quiet » est dans /var/log (certains systèmes
	# le mettent dans /var/lib/lynis).
	local dossier_lynis avertissements
	dossier_lynis=$(mktemp -d /dev/shm/fidfh-lynis.XXXXXX)
	for role in "${ROLES[@]}"; do
		(texte_vm "$(fidfh_ip "$role")" 'lynis audit system --quick --quiet >/dev/null 2>&1; f=/var/log/lynis-report.dat; [ -f "$f" ] || f=/var/lib/lynis/report.dat; [ -f "$f" ] || { echo "?"; exit; }; grep -c "^warning\[\]=" "$f" || true' >"$dossier_lynis/$role") &
	done
	wait
	for role in "${ROLES[@]}"; do
		avertissements=$(<"$dossier_lynis/$role")
		[ "$avertissements" = 0 ] || mauvais="$mauvais $role(lynis : $avertissements avertissement(s))"
	done
	find "$dossier_lynis" -type f -delete
	rmdir "$dossier_lynis"
	if [ -z "$mauvais" ]; then ok_test S6 "9 VM : sshd clés seules, mises à jour et audit actifs, sysctl conformes, lynis sans avertissement"
	else echec S6 "$mauvais"; fi
}

# Conteneurs : ni privilège ni capacité d'administration, et jamais de
# privilège nouveau (no-new-privileges). Exception nommée : un routeur NetBird
# (pair de routage du VPN), qui gère une interface réseau.
t_S7() {
	local role ligne nom reste mauvais=""
	for role in "${ROLES[@]}"; do
		while IFS= read -r ligne; do
			[ -n "$ligne" ] || continue
			nom=$role:${ligne%% *}
			reste=${ligne#* }
			case "$reste" in *"priv=vrai"*) mauvais="$mauvais $nom(privilégié)" ;; esac
			if [[ "$reste" == *caps=?(*,)"NET_ADMIN"* || "$reste" == *caps=?(*,)"SYS_ADMIN"* || "$reste" == *caps=?(*,)"SYS_PTRACE"* || "$reste" == *caps=?(*,)"DAC_READ_SEARCH"* ]]; then
				case "$nom" in *:routeur-*) ;; *) mauvais="$mauvais $nom(capacités)" ;; esac
			fi
			[[ "$reste" == *"sec=no-new-privileges:true"* ]] || mauvais="$mauvais $nom(sans no-new-privileges)"
		done < <(texte_vm "$(fidfh_ip "$role")" "docker ps -q | xargs -r docker inspect --format '{{.Name}} priv={{if .HostConfig.Privileged}}vrai{{else}}non{{end}} caps={{join .HostConfig.CapAdd \",\"}} sec={{join .HostConfig.SecurityOpt \",\"}}'" | sed 's|^/fidfh-[a-z]*-||' | sort)
	done
	if [ -z "$mauvais" ]; then ok_test S7 "tous les conteneurs : non privilégiés, sans capacité d'administration, no-new-privileges"
	else echec S7 "$mauvais"; fi
}

t_S8() {
	local res
	res=$(texte_vm "$(fidfh_ip sfu)" '
systemctl is-active fail2ban >/dev/null || { echo "fail2ban inactif"; exit; }
fail2ban-client status sshd >/dev/null 2>&1 || { echo "jail sshd inactive"; exit; }
fail2ban-client set sshd banip 203.0.113.10 >/dev/null || { echo "bannissement refuse"; exit; }
avant=$(nft list ruleset 2>/dev/null | grep -c 203.0.113.10)
fail2ban-client set sshd unbanip 203.0.113.10 >/dev/null
apres=$(nft list ruleset 2>/dev/null | grep -c 203.0.113.10)
echo "banni=$avant reste=$apres"; true')
	case "$res" in
	"banni="[1-9]*" reste=0")
		if [ "$ARRETS" = 1 ] && [ "${RESULTAT[S2]:-}" != OK ]; then
			echec S8 "bannissement et débannissement corrects, mais S2 n a pas été passé : le redémarrage n est pas prouvé"
		else
			ok_test S8 "fail2ban actif après le redémarrage de S2 ; bannissement posé dans nftables, puis levé"
		fi ;;
	*) echec S8 "fail2ban : $res" ;;
	esac
}

t_S9() {
	local role res mauvais="" valide avant parefeu apres
	for role in "${ROLES[@]}"; do
		res=$(texte_vm "$(fidfh_ip "$role")" '
valide=$(cscli bouncers list -o raw 2>/dev/null | grep -c -E ",validated,|[0-9]{4}-[0-9]{2}-[0-9]{2}T" || true)
cscli decisions add --ip 203.0.113.10 --duration 4h >/dev/null 2>&1 || { echo "$valide decision-refusee"; exit; }
avant=$(cscli decisions list -o raw 2>/dev/null | grep -c 203.0.113.10 || true)
# Le bouncer relaie les décisions à son rythme (toutes les dix secondes).
parefeu=0
n=0
while [ "$parefeu" = 0 ] && [ "$n" -lt 9 ]; do
	parefeu=$(nft list ruleset 2>/dev/null | grep -c 203.0.113.10 || true)
	n=$((n + 1))
	[ "$parefeu" -ge 1 ] || sleep 5
done
cscli decisions delete --ip 203.0.113.10 >/dev/null 2>&1
apres=$(cscli decisions list -o raw 2>/dev/null | grep -c 203.0.113.10 || true)
echo "$valide $avant $parefeu $apres"; true')
		read -r valide avant parefeu apres <<<"$res"
		[ "${valide:-0}" -ge 1 ] && [ "$avant" = 1 ] && [ "${parefeu:-0}" -ge 1 ] && [ "$apres" = 0 ] ||
			mauvais="$mauvais $role(bouncers valides $valide, décision $avant, pare-feu $parefeu, reste $apres)"
	done
	# Un scan venu d'Internet doit être détecté, puis refusé. L'essai part de
	# l'hôte, par Cloudflare, sur un nom proxifié (Keycloak Public : les chemins
	# inconnus y répondent 404) — CrowdSec ne soupçonne jamais une adresse privée,
	# un scan lancé d'une VM ne déclencherait rien. Le bouncer nftables ne voit
	# que les adresses de Cloudflare : la décision est appliquée par le Caddy du
	# proxy, à l'adresse réelle du visiteur (403), par son minuteur (≤ 1 min).
	# La décision est levée à la fin : l'hôte ne reste pas interdit à lui-même.
	[ -z "$mauvais" ] || { echec S9 "$mauvais"; return; }
	local ma_ip alertes_avant alertes_apres decision refuse sert n
	ma_ip=$(curl -s -m 10 https://api.ipify.org || true)
	[[ ${ma_ip:-} =~ ^[0-9]+(\.[0-9]+){3}$ ]] || { echec S9 "bouncers et décisions corrects sur les 9 VM ; adresse publique de l hôte inconnue : le scan venu d Internet n est pas éprouvé"; return; }
	alertes_avant=$(dans_vm_args "$(fidfh_ip proxy)" "$ma_ip" 2>/dev/null <<'COMTE'
cscli alerts list -o json 2>/dev/null | python3 -c 'import json, sys; print(sum(1 for a in json.load(sys.stdin) if (a.get("source") or {}).get("value") == sys.argv[1] and not a.get("simulated")))' "$1"
COMTE
)
	# Des chemins neufs à chaque passage : un seau de CrowdSec compte des chemins
	# distincts — les mêmes, rejoués, ne le font déborder une seconde fois (vu
	# au rodage : deuxième scan identique, aucune alerte). Ils passent par
	# « /admin » : deux scénarios au moins les reconnaissent (sonde de pages
	# absentes, recherche d'interface d'administration).
	alea=$(head -c 12 /dev/urandom | od -An -tx1 | tr -d ' \n')
	for i in 1 2 3 4 5 6 7 8 9 10 11 12; do
		curl -s -o /dev/null -m 15 "https://$(fidfh_fqdn id)/admin/fidfh-essai-$alea-$i" || true
	done
	refuse=000
	n=0
	until [ "$refuse" = 403 ]; do
		refuse=$(code_chemin "https://$(fidfh_fqdn id)/")
		n=$((n + 1))
		[ "$n" -lt 11 ] || break
		sleep 10
	done
	decision=$(dans_vm_args "$(fidfh_ip proxy)" "$ma_ip" 2>/dev/null <<'COMTE'
cscli decisions list -o json 2>/dev/null | python3 -c 'import json, sys; d = [x for x in json.load(sys.stdin) if (x.get("source") or {}).get("value") == sys.argv[1] and not x.get("simulated")]; print(len(d))' "$1"
COMTE
)
	alertes_apres=$(dans_vm_args "$(fidfh_ip proxy)" "$ma_ip" 2>/dev/null <<'COMTE'
cscli alerts list -o json 2>/dev/null | python3 -c 'import json, sys; print(sum(1 for a in json.load(sys.stdin) if (a.get("source") or {}).get("value") == sys.argv[1] and not a.get("simulated")))' "$1"
COMTE
)
	dans_vm_args "$(fidfh_ip proxy)" "$ma_ip" >/dev/null 2>&1 <<'LEVEE'
cscli decisions delete --ip "$1" >/dev/null 2>&1 || true
LEVEE
	# La levée passe par le même minuteur : la page doit de nouveau être servie.
	sert=non
	n=0
	until [ "$(code_chemin "https://$(fidfh_fqdn id)/")" != 403 ]; do
		n=$((n + 1))
		[ "$n" -lt 11 ] || break
		sleep 10
	done
	[ "$n" -lt 11 ] && sert=oui
	[[ "$alertes_apres" =~ ^[0-9]+$ ]] && [ "$alertes_apres" -gt "${alertes_avant:-0}" ] && [ "${decision:-0}" -ge 1 ] && [ "$refuse" = 403 ] && [ "$sert" = oui ] &&
		ok_test S9 "CrowdSec : bouncer valide et décision de test appliquée puis levée sur les 9 VM ; un scan venu d Internet par Cloudflare est détecté ($alertes_apres alerte(s)), refusé (403), puis de nouveau servi après levée" ||
		echec S9 "scan depuis l hôte par Cloudflare : alertes ${alertes_avant:-?} → ${alertes_apres:-?}, décisions ${decision:-?}, code après $refuse (403 attendu), servi après levée : $sert${mauvais:+ ; $mauvais}"
}

# === Réseau et pare-feu ===========================================================
t_R1() {
	local traductions autres
	traductions=$(iptables -t nat -S FIDFH_DNAT | grep -c -- '--to-destination')
	autres=$(iptables -t nat -S PREROUTING | grep -- '--to-destination' | grep -v -c -E -- "--to-destination ($(fidfh_ip proxy)|$(fidfh_ip sfu)):" || true)
	if [ "$traductions" != 4 ] || [ "$autres" != 0 ]; then
		echec R1 "traductions publiées : $traductions (4 attendues), $autres vers une autre machine"
	else
		manuel R1 "traductions de l'hôte conformes (80, 443, UDP 40000-40003 vers proxy et SFU ; aucune autre) ; le scan depuis Internet se joue du poste : bash tests/batterie/depuis-le-poste.sh"
	fi
}

t_R2() {
	# Depuis l'hôte, l'adresse publique est celle de l'hôte lui-même : la
	# traduction vers la DMZ ne s'applique qu'au trafic arrivant de l'extérieur.
	manuel R2 "le nom falsifié sur l'adresse IP se joue du poste, hors de l'hôte : bash tests/batterie/depuis-le-poste.sh"
}

# cibles_interdites : ce qu'une VM de la DMZ ne doit pas atteindre (interne,
# supervision, SSH et console de l'hôte).
cibles_interdites() {
	local role
	for role in vpn frappe-int drupal-int monitoring; do
		printf '%s:22 %s:8080 ' "$(fidfh_ip "$role")" "$(fidfh_ip "$role")"
	done
	printf '%s:443 %s:3000 %s:9090 %s:9093 %s:9100 ' "$(fidfh_ip vpn)" "$(fidfh_ip monitoring)" "$(fidfh_ip monitoring)" "$(fidfh_ip monitoring)" "$(fidfh_ip monitoring)"
	printf '%s:22 %s:8006' "$(fidfh_ip vpn | cut -d. -f1-3).1" "$(fidfh_ip vpn | cut -d. -f1-3).1"
}

t_R3() {
	local source ouverts mauvais=""
	for source in "${DMZ[@]}"; do
		ouverts=$(sonde "$(fidfh_ip "$source")" "$(cibles_interdites)")
		case "$ouverts" in
		aucun) ;;
		*) mauvais="$mauvais $source →$ouverts" ;;
		esac
		# Par le voisin qui a une carte dans chaque zone (la VM du VPN) : ce
		# trajet ne passe pas par le pare-feu de l'hôte.
		ouverts=$(sonde_detour "$(fidfh_ip "$source")" "$(fidfh_ip vpn-dmz)" "$(cibles_interdites)")
		case "$ouverts" in
		aucun) ;;
		*) mauvais="$mauvais $source ⤳$ouverts" ;;
		esac
	done
	if [ -z "$mauvais" ]; then ok_test R3 "depuis les 5 VM de la DMZ : aucun port de l'interne, de la supervision, ni SSH ou console de l'hôte n'est atteignable, en direct comme par la VM du VPN"
	else echec R3 "atteignables :$mauvais"; fi
}

t_R4() {
	# « source cible attendu » : un port publié ne s'ouvre qu'à sa source.
	local cas source cible attendu ligne ouverts mauvais=""
	cas=$(
		for role in "${ROLES[@]}"; do printf 'monitoring %s:9100 ouvert\n' "$(fidfh_ip "$role")"; done
		printf '%s\n' \
			"drupal $(fidfh_ip keycloak):8080 ferme" "drupal $(fidfh_ip frappe):8080 ferme" "drupal $(fidfh_ip keycloak):8081 ferme" "drupal $(fidfh_ip keycloak):9100 ferme" \
			"proxy $(fidfh_ip keycloak):8080 ouvert" "proxy $(fidfh_ip frappe):8080 ouvert" "proxy $(fidfh_ip drupal):8080 ouvert" "proxy $(fidfh_ip keycloak):9100 ferme" "proxy $(fidfh_ip keycloak):8081 ferme" \
			"frappe-int $(fidfh_ip drupal-int):8080 ferme" "frappe-int $(fidfh_ip monitoring):3000 ferme" "frappe-int $(fidfh_ip vpn):443 ouvert" \
			"vpn $(fidfh_ip frappe-int):8080 ouvert" "vpn $(fidfh_ip drupal-int):8080 ouvert" "vpn $(fidfh_ip monitoring):3000 ouvert" \
			"drupal-int $(fidfh_ip frappe-int):8080 ferme" "drupal-int $(fidfh_ip monitoring):9090 ferme" "drupal-int $(fidfh_ip vpn):443 ouvert" \
			"monitoring $(fidfh_ip vpn):443 ouvert" \
			"proxy $(fidfh_ip vpn-dmz):8080 ouvert" "drupal $(fidfh_ip vpn-dmz):8080 ferme"
	)
	declare -A vu=()
	while read -r source cible attendu; do
		[ -n "$source" ] || continue
		if [ -z "${vu[$source]+x}" ]; then
			vu[$source]=$(sonde "$(fidfh_ip "$source")" "$(awk -v s="$source" '$1 == s { print $2 }' <<<"$cas" | tr '\n' ' ')")
		fi
		case " ${vu[$source]} " in
		*" $cible "*) ligne=ouvert ;;
		*) ligne=ferme ;;
		esac
		[ "$ligne" = "$attendu" ] || mauvais="$mauvais $source→$cible($ligne, attendu $attendu)"
	done <<<"$cas"
	if [ -z "$mauvais" ]; then ok_test R4 "$(wc -l <<<"$cas") cas : chaque port publié n'est joignable que de sa source ; les exporteurs des 9 VM, de la supervision"
	else echec R4 "$mauvais"; fi
}

# t_R5 : la zone publique vaut le fichier des noms de l'environnement, sans
# coquille ni nom interne. Le jeton Cloudflare, posé sur l'hôte, est lu dans un
# sous-shell (ses fins de ligne Windows sont retirées) : il ne s'affiche pas et
# ne passe par aucun argument. Une erreur est dite par son seul type — jamais
# par un message qui le recopierait.
t_R5() {
	local rapport resolus fichier_env="$SECRETS_DIR/cloudflare.env"
	if [ ! -f "$fichier_env" ]; then
		echec R5 "jeton Cloudflare absent de l'hôte ($fichier_env) : zone non contrôlée"
		return
	fi
	rapport=$(
		CF_API_TOKEN=$(tr -d '\r' <"$fichier_env" | sed -n 's/^CF_API_TOKEN=//p' | tail -n 1)
		export CF_API_TOKEN
		python3 - "$FIDFH_ENV" <<'PY' 2>/dev/null
import os, sys
sys.path.insert(0, "dns")
try:
	import cloudflare_dns as c

	env = sys.argv[1]
	api = c.Cloudflare(os.environ.get("CF_API_TOKEN", ""), os.environ.get("CF_ZONE_ID", c.DEFAULT_ZONE))
	zone = api.records()
	plan = c.compare(zone, c.load_records(f"dns/records.{env}.json"))
	noms = {r["name"].lower().rstrip(".") for r in zone}
	sans_objet = sorted(n for n in noms if n.endswith(".sidfh.org") or n == "formation.fidfh.org")
	prefixe = "test-" if env == "test" else ""
	internes = [n for n in ("intranet", "suite", "monitoring") if f"{prefixe}{n}.fidfh.org" in noms]
	# Les noms de l'ancienne infrastructure partent au basculement en production.
	if env == "prod":
		sans_objet += sorted(n for n in noms if n in ("lms.fidfh.org", "drupal.fidfh.org"))
	if plan["create"] or plan["update"] or plan["duplicate"] or sans_objet or internes:
		print("zone différente du fichier : "
			f"{len(plan['create'])} à créer, {len(plan['update'])} à mettre à jour, {len(plan['duplicate'])} doublons ; "
			f"noms sans objet {sans_objet} ; noms internes publiés {internes}")
	else:
		print("conforme")
except Exception as erreur:
	print(f"API Cloudflare : {type(erreur).__name__}")
PY
	)
	[ -n "$rapport" ] || rapport="API Cloudflare : aucune réponse"
	resolus=$(for role in intranet suite monitoring; do getent hosts "$(fidfh_fqdn "$role")" | wc -l; done | awk '{s += $1} END {print s + 0}')
	if [ "$rapport" = conforme ] && [ "$resolus" = 0 ]; then
		ok_test R5 "zone Cloudflare conforme au fichier des noms $FIDFH_ENV (formations seul, aucune coquille), aucun nom interne résolu publiquement"
	else
		echec R5 "$rapport ; noms internes résolus publiquement : $resolus"
	fi
}

t_R6() {
	local app code mauvais="" proxy
	proxy=$(fidfh_ip proxy)
	# Noms servis par Cloudflare : la redirection vient de son bord.
	for app in id extranet formations chat; do
		code=$(code_chemin "http://$(fidfh_fqdn "$app")/")
		[ "$code" = 301 ] || mauvais="$mauvais $app(http→$code)"
	done
	# Noms à enregistrement direct : servis par l'inverseur de la DMZ, joint ici
	# par son adresse (depuis l'hôte, le nom public désigne l'hôte lui-même).
	for app in sfu vpn; do
		code=$(code_chemin "http://$(fidfh_fqdn "$app")/" --resolve "$(fidfh_fqdn "$app"):80:$proxy")
		case "$code" in 301 | 302 | 307 | 308) ;; *) mauvais="$mauvais $app(http→$code)" ;; esac
	done
	# TLS 1.1 refusé et 1.2 accepté : au bord de Cloudflare (id) et à
	# l'inverseur de la DMZ (vpn).
	curl -s -o /dev/null -m 10 --tls-max 1.1 "https://$(fidfh_fqdn id)/" && mauvais="$mauvais id(TLS 1.1 accepté)"
	code=$(code_chemin "https://$(fidfh_fqdn id)/" --tlsv1.2 --tls-max 1.2)
	case "$code" in 2?? | 3?? | 4??) ;; *) mauvais="$mauvais id(TLS 1.2 → $code)" ;; esac
	curl -s -o /dev/null -m 10 --tls-max 1.1 --resolve "$(fidfh_fqdn vpn):443:$proxy" "https://$(fidfh_fqdn vpn)/" && mauvais="$mauvais vpn(TLS 1.1 accepté)"
	code=$(code_chemin "https://$(fidfh_fqdn vpn)/" --tlsv1.2 --tls-max 1.2 --resolve "$(fidfh_fqdn vpn):443:$proxy")
	case "$code" in 2?? | 3?? | 4??) ;; *) mauvais="$mauvais vpn(TLS 1.2 → $code)" ;; esac
	# Les consoles d'administration, hors VPN : par Cloudflare, et depuis la DMZ.
	code=$(code_chemin "https://$(fidfh_fqdn id)/admin/realms/fidfh-public/")
	if [ "$code" != 403 ]; then mauvais="$mauvais console Publique(hors VPN→$code)"; fi
	code=$(code_chemin "https://$(fidfh_fqdn id)/admin/" --resolve "$(fidfh_fqdn id):443:$proxy")
	if [ "$code" != 403 ]; then mauvais="$mauvais console Publique(depuis la DMZ→$code)"; fi
	code=$(code_chemin "https://$(fidfh_fqdn vpn)/auth/admin/" --resolve "$(fidfh_fqdn vpn):443:$proxy")
	if [ "$code" != 403 ]; then mauvais="$mauvais console Interne(depuis la DMZ→$code)"; fi
	if [ -z "$mauvais" ]; then ok_test R6 "HTTP renvoyé vers HTTPS sur les 7 noms, TLS 1.1 refusé et 1.2 accepté (Cloudflare et Caddy), consoles Keycloak refusées hors VPN"
	else echec R6 "$mauvais"; fi
}

# === SSO, applications, visio, interne, supervision ===============================
. "$ICI/applications.sh"
. "$ICI/visio.sh"
. "$ICI/interne.sh"

# === Déroulé ----------------------------------------------------------------------
if [ "$MODE" = armer ]; then
	t_S3
	[ "${RESULTAT[S3]:-}" != ECHEC ]
	exit
fi

echo "== Batterie $FIDFH_ENV — $(date '+%Y-%m-%d %H:%M:%S') — $(grep -c '' "$FICHIER" 2>/dev/null || echo 0) ligne(s) déjà notée(s) dans $(basename "$FICHIER")"
for jeu in "${JEUX[@]}"; do
	if [ "${RESULTAT[$jeu]:-}" = OK ]; then continue; fi
	if ! "t_$jeu" 2>/dev/null; then
		echec "$jeu" "test interrompu par une erreur interne"
	fi
done
effacer_pots

declare -A NOMBRE=([OK]=0 [ECHEC]=0 [MANUEL]=0 [ABSENT]=0)
non_joues=0
for jeu in "${TOUS[@]}"; do
	etat=${RESULTAT[$jeu]:-NONJOUE}
	case "$etat" in
	OK | ECHEC | MANUEL | ABSENT) NOMBRE[$etat]=$((NOMBRE[$etat] + 1)) ;;
	*) non_joues=$((non_joues + 1)) ;;
	esac
done
lignes=$(grep -c '' "$FICHIER" 2>/dev/null || echo 0)
echo "== Bilan : ${NOMBRE[OK]}/39 OK — ${NOMBRE[ECHEC]} en échec, ${NOMBRE[MANUEL]} manuels, ${NOMBRE[ABSENT]} absents, $non_joues non joués ($lignes ligne(s) dans $(basename "$FICHIER"))"
for jeu in "${TOUS[@]}"; do
	etat=${RESULTAT[$jeu]:-NONJOUE}
	if [ "$etat" != OK ]; then printf '   %-4s %s\n' "$jeu" "$etat"; fi
done
if [ "${NOMBRE[OK]}" != 39 ]; then exit 1; fi
if [ "$lignes" != 39 ]; then
	echo "   39 OK, mais sur $lignes lignes : pas une passe complète. Rejouer toute la batterie dans un nouveau fichier."
	exit 1
fi
echo "   PASSE COMPLÈTE : 39 tests OK — $FICHIER"
