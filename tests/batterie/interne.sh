# shellcheck shell=bash
#
# tests/batterie/interne.sh — tests I1 à I5 (interne et VPN) et M1 à M5
# (supervision) de la batterie. Chargé par batterie.sh, qui fournit les
# fonctions d'accès et les quatre façons de noter un test.

# === Interne et VPN ===============================================================
# Les tests I se jouent depuis la VM « poste » de test (rôle « poste », en test
# seulement) : un appareil inscrit au VPN de test, posé dans la DMZ, hors de la
# zone interne. Le client NetBird y tourne en réseau de l'hôte : le tunnel (wt0)
# est celui de la VM, et les essais partent de la VM elle-même. En production,
# ce sont les appareils de l'utilisateur qui sont inscrits : ces tests y sont
# « absents ».

# poste_ip : adresse de la VM « poste ». Le rôle n'existe qu'en test, et
# « fidfh_params » s'arrête sur un rôle inconnu : d'où le sous-shell.
poste_ip() { (fidfh_params poste | awk '{print $4}') 2>/dev/null; }
# poste_present : la VM « poste » de test répond-elle par SSH ?
poste_present() { [ "$FIDFH_ENV" = test ] && [ -n "$(poste_ip)" ] && joignable "$(poste_ip)"; }

# poste_etat : ce que dit le client NetBird de la VM « poste » — son conteneur,
# ses services de gestion et de signal (connecte ou coupe), l'adresse du tunnel.
poste_etat() {
	dans_vm "$(poste_ip)" 2>/dev/null <<'ETAT' || echo "injoignable"
cd /opt/fidfh/poste || exit 1
conteneur=$(docker inspect -f '{{.State.Status}}' fidfh-poste-client-1 2>/dev/null || echo absent)
services=$(docker compose exec -T client netbird status --json </dev/null 2>/dev/null | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except ValueError:
    print("illisible illisible"); sys.exit()
print(" ".join([
    "connecte" if d.get("management", {}).get("connected") is True else "coupe",
    "connecte" if d.get("signal", {}).get("connected") is True else "coupe",
]))
' 2>/dev/null || echo "sans-reponse sans-reponse")
tunnel=$(ip -4 -o addr show dev wt0 2>/dev/null | awk '{print $4}' | head -n 1)
echo "conteneur=${conteneur} gestion=${services% *} signal=${services#* } tunnel=${tunnel:-aucun}"
ETAT
}
# poste_passe_flux : le tunnel laisse-t-il passer un flux ? La porte de la VM
# du VPN (HTTPS, ouverte à tout appareil inscrit) répond depuis l'appareil.
poste_passe_flux() { [ "$(sonde "$(poste_ip)" "$(fidfh_ip vpn):443")" != aucun ]; }
# poste_connecte : l'appareil est-il inscrit, son tunnel monté — et qui passe un
# flux ? NetBird dit « connecte » à ses services et pose l'adresse du tunnel
# avant que le premier paquet passe : quelques secondes encore. I2 a sondé ses
# dix-huit ports à cet instant, n'en a trouvé aucun, puis les noms internes ont
# été servis par ce même tunnel (2026-12-12). Attendre un flux, pas une étiquette.
poste_connecte() {
	[[ "$(poste_etat)" == "conteneur=running gestion=connecte signal=connecte tunnel=100."* ]] &&
		poste_passe_flux
}
# poste_coupe : le tunnel est-il absent (client arrêté ou appareil révoqué) ?
poste_coupe() { ! poste_etat | grep -q 'tunnel=100\.'; }
# poste_client stop|start : arrête ou remet en service le client NetBird de la VM
# « poste » — pour les essais, un appareil qui coupe puis rouvre son VPN.
poste_client() { texte_vm "$(poste_ip)" "cd /opt/fidfh/poste && docker compose $1 client >/dev/null 2>&1" >/dev/null; }
# attendre_que CONDITION DÉLAI : CONDITION (une fonction, sans argument) devient-elle
# vraie dans le délai (secondes) ?
attendre_que() {
	local n=0
	until "$1"; do
		n=$((n + 1))
		[ "$n" -lt $(($2 / 5)) ] || return 1
		sleep 5
	done
}

# meme_cibles LISTE LISTE : deux listes de cibles (« hôte:port ») sont-elles les
# mêmes ? (sonde rend ses trouvailles dans l'ordre où elles arrivent, et « aucun »
# pour une liste vide.)
meme_cibles() {
	local a=${1#aucun} b=${2#aucun}
	[ "$(tr ' ' '\n' <<<"$a" | sed '/^$/d' | sort)" = "$(tr ' ' '\n' <<<"$b" | sed '/^$/d' | sort)" ]
}

# cibles_interne : tout ce qu'un appareil peut tenter dans la zone interne et sur
# l'hôte — SSH, ports applicatifs, exporteurs, supervision, la porte de la VM du
# VPN sur ses deux adresses, SSH, console et proxy SPICE de l'hôte. N'y figure
# pas Tang (TCP 80 de l'hôte) : le pare-feu de l'hôte le sert à toutes les VM
# des deux réseaux, par conception — ce sont elles qui débloquent leur disque au
# démarrage (tests S2 et S4), et Tang ne rend une clé qu'à qui apporte le secret
# correspondant (vu au rodage : la VM « poste », posée dans la DMZ, l'atteint
# sans VPN, comme toute VM de la DMZ).
cibles_interne() {
	local v f d m h
	v=$(fidfh_ip vpn) f=$(fidfh_ip frappe-int) d=$(fidfh_ip drupal-int) m=$(fidfh_ip monitoring)
	h=$(fidfh_ip vpn | sed 's/\.[0-9]*$//').1
	printf '%s:22 %s:443 %s:53 %s:8080 %s:9100 %s:8080 ' "$v" "$v" "$v" "$v" "$v" "$(fidfh_ip vpn-dmz)"
	printf '%s:22 %s:8080 %s:8090 %s:3000 %s:9100 ' "$f" "$f" "$f" "$f" "$f"
	printf '%s:22 %s:8080 %s:9100 ' "$d" "$d" "$d"
	printf '%s:22 %s:3000 %s:9090 %s:9093 %s:9100 ' "$m" "$m" "$m" "$m" "$m"
	printf '%s:22 %s:8006 %s:3128' "$h" "$h" "$h"
}
# cibles_ouvertes_par_vpn : ce qu'un appareil inscrit atteint, et rien d'autre
# (politiques de setup-key.sh, pile « vpn »).
cibles_ouvertes_par_vpn() {
	local v h
	v=$(fidfh_ip vpn) h=$(fidfh_ip vpn | sed 's/\.[0-9]*$//').1
	printf '%s:443 %s:53 %s:22 %s:8006 %s:3128' "$v" "$v" "$h" "$h" "$h"
}

# coupures_flux DURÉE : lignes de coupure des flux de contrôle NetBird comptées
# dans les DURÉE dernières secondes des journaux — dans la pile « vpn » (pair de
# routage, écouteur, services), dans le proxy de la DMZ, chez l'appareil de test.
coupures_flux() {
	local motif='job stream disconnected|Stream receive error|disconnected from the Signal|disconnected from the Management|i/o timeout|recv job response error|aborting with incomplete response'
	printf '%s %s %s' \
		"$(texte_vm "$(fidfh_ip vpn)" "cd /opt/fidfh/vpn && docker compose logs --since ${1}s routeur caddy management signal 2>&1 | grep -c -E '$motif' || true")" \
		"$(texte_vm "$(fidfh_ip proxy)" "cd /opt/fidfh/proxy && docker compose logs --since ${1}s caddy 2>&1 | grep -c -E '$motif' || true")" \
		"$(texte_vm "$(poste_ip)" "cd /opt/fidfh/poste && docker compose logs --since ${1}s client 2>&1 | grep -c -E '$motif' || true")"
}

# I1. L'appareil est inscrit : ses services sont rendus, le tunnel est monté, et
# les flux de contrôle tiennent — plus de deux minutes sans coupure, chez
# l'appareil, chez le pair de routage et dans les journaux des deux inverseurs.
# (Avant la pose du délai de lecture de Caddy, chaque flux tombait à 60,0 s.)
t_I1() {
	poste_present || { absent I1 "aucune VM « poste » inscrite au VPN de test (rôle « poste », test seulement)"; return; }
	local etat coupees
	etat=$(poste_etat)
	poste_connecte || { echec I1 "appareil de test : $etat"; return; }
	sleep 130
	poste_connecte || { echec I1 "appareil de test après deux minutes : $(poste_etat)"; return; }
	coupees=$(coupures_flux 140)
	[ "$coupees" = "0 0 0" ] && ok_test I1 "appareil inscrit : gestion, signal et relais rendus, tunnel monté (${etat#*tunnel=}) ; aucune coupure de flux de contrôle en 130 s, chez l'appareil, chez le pair de routage et aux deux étages" ||
		echec I1 "coupures de flux de contrôle pendant deux minutes (VPN, proxy de la DMZ, appareil : $coupees ligne(s))"
}

# noms_internes : les noms internes de l'environnement, un par ligne (« fidfh_fqdn »
# ne termine pas par un retour à la ligne : sans le « echo », les cinq noms
# n'en formaient qu'un — vu au rodage).
noms_internes() { local app; for app in intranet suite messagerie sfu-interne monitoring; do fidfh_fqdn "$app"; echo; done; }

# noms_internes_servis : depuis l'appareil, par la porte (TLS reconnu), chaque
# nom interne répond-il par sa propre application ? Rend « conformes », ou ce
# qui ne répond pas comme attendu.
noms_internes_servis() {
	local -a noms
	mapfile -t noms < <(noms_internes)
	dans_vm_args "$(poste_ip)" "$(fidfh_ip vpn)" "${noms[@]}" 2>/dev/null <<'NOMS' | tail -n 1 || echo injoignable
porte=$1
shift
mauvais=""
for nom in "$@"; do
	case "$nom" in *sfu-interne*) chemin=/health ;; *) chemin=/ ;; esac
	code=$(curl -s -o /dev/null -m 15 --cacert /opt/fidfh/common/ca-root.crt --resolve "$nom:443:$porte" -w '%{http_code}' "https://$nom$chemin" || true)
	case "$code" in 200 | 301 | 302 | 303 | 307 | 308) ;; *) mauvais="$mauvais $nom→${code:-000}" ;; esac
done
echo "${mauvais:-conformes}"
NOMS
}

# I2. Rien de l'interne sans le VPN, l'essentiel avec. Le client arrêté, aucun
# port TCP de la zone interne ni de l'hôte ne répond depuis l'appareil. Le client
# relancé : la porte de la VM du VPN (HTTPS et DNS) et SSH, console et proxy
# SPICE de l'hôte répondent, rien d'autre, et les noms internes sont servis.
t_I2() {
	poste_present || { absent I2 "aucune VM « poste » inscrite au VPN de test (rôle « poste », test seulement)"; return; }
	poste_connecte || { echec I2 "appareil de test avant l'essai : $(poste_etat)"; return; }
	local tous attendues ouverts fermees="" mauvais="" noms
	tous=$(cibles_interne)
	poste_client stop
	if ! attendre_que poste_coupe 60; then
		poste_client start
		echec I2 "le client arrêté, le tunnel reste monté : $(poste_etat)"
		return
	fi
	ouverts=$(sonde "$(poste_ip)" "$tous")
	[ "$ouverts" = aucun ] || fermees=" sans VPN →$ouverts"
	poste_client start
	if ! attendre_que poste_connecte 180; then
		echec I2 "le client relancé, l'appareil ne se reconnecte pas : $(poste_etat)${fermees:+ ;$fermees}"
		return
	fi
	attendues=$(cibles_ouvertes_par_vpn)
	ouverts=$(sonde "$(poste_ip)" "$tous")
	meme_cibles "$ouverts" "$attendues" || mauvais=" avec VPN →$ouverts (attendu :$attendues)"
	noms=$(noms_internes_servis)
	[ "$noms" = conformes ] || mauvais="$mauvais noms internes :$noms"
	if [ -z "$fermees" ] && [ -z "$mauvais" ]; then
		ok_test I2 "sans VPN : aucun des $(wc -w <<<"$tous") ports de l'interne et de l'hôte ne répond ; avec VPN : la porte (HTTPS, DNS), SSH, console et proxy SPICE de l'hôte répondent, rien d'autre ; les 5 noms internes sont servis"
	else
		echec I2 "à corriger :$fermees$mauvais"
	fi
}

# I3. SSH et console de l'hôte par le VPN, refusés sans lui. Avec le tunnel, les
# trois ports répondent depuis l'appareil, et ce sont bien ceux de l'hôte : la
# bannière SSH, la page de connexion de la console. Sans le tunnel : ni par
# l'adresse interne ni par l'adresse publique de l'hôte. (Le scan venu
# d'Internet est le test R1, depuis le poste de l'utilisateur.)
t_I3() {
	poste_present || { absent I3 "aucune VM « poste » inscrite au VPN de test (rôle « poste », test seulement)"; return; }
	poste_connecte || { echec I3 "appareil de test avant l'essai : $(poste_etat)"; return; }
	local hote publique ports ouverts banniere console fermees="" mauvais=""
	hote=$(fidfh_ip vpn | sed 's/\.[0-9]*$//').1
	publique=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for (i = 1; i < NF; i++) if ($i == "src") print $(i + 1)}')
	ports="$hote:22 $hote:8006 $hote:3128"
	ouverts=$(sonde "$(poste_ip)" "$ports")
	meme_cibles "$ouverts" "$ports" || mauvais="$mauvais par le VPN →$ouverts (attendu :$ports)"
	banniere=$(texte_vm "$(poste_ip)" "exec 3<>/dev/tcp/$hote/22 && timeout 10 head -n 1 <&3" | tr -d '\r')
	[[ ${banniere:-} == SSH-2.0-* ]] || mauvais="$mauvais bannière SSH par le VPN : « ${banniere:-aucune} »"
	console=$(texte_vm "$(poste_ip)" "curl -sk -o /dev/null -m 15 -w '%{http_code}' https://$hote:8006/")
	[ "$console" = 200 ] || mauvais="$mauvais console par le VPN : code ${console:-aucun}"
	# Sans le tunnel : ni l'adresse interne ni l'adresse publique de l'hôte.
	poste_client stop
	if ! attendre_que poste_coupe 60; then
		poste_client start
		echec I3 "le client arrêté, le tunnel reste monté : $(poste_etat)"
		return
	fi
	ouverts=$(sonde "$(poste_ip)" "$ports $publique:22 $publique:8006 $publique:3128")
	[ "$ouverts" = aucun ] || fermees=" sans VPN →$ouverts"
	poste_client start
	if ! attendre_que poste_connecte 180; then
		echec I3 "le client relancé, l'appareil ne se reconnecte pas : $(poste_etat)${fermees:+ ;$fermees}$mauvais"
		return
	fi
	if [ -z "$fermees" ] && [ -z "$mauvais" ]; then
		ok_test I3 "par le VPN : SSH (bannière « ${banniere%% *} »), console (200) et proxy SPICE de l'hôte répondent ; sans VPN : aucun ne répond, ni par l'adresse interne ni par l'adresse publique"
	else
		echec I3 "à corriger :$fermees$mauvais"
	fi
}

# I4. Un appareil révoqué est coupé, et pour de bon. L'appareil de test
# s'inscrit d'abord par une clé de mise en route à usage unique, créée pour
# l'essai ; il est retiré du service de gestion par l'API (pile « vpn », jeton
# personnel du compte de test, jamais affiché) ; il perd son tunnel, la porte ne
# répond plus — et son client relancé ne le fait pas revenir. Il reprend ensuite
# son inscription d'origine.
# Pourquoi la clé à usage unique (vu au rodage) : retiré, un appareil reste
# coupé tant que son client tourne (client/internal/connect.go, v0.85.0 : un pair
# inconnu du service de gestion le laisse « en attente d une connexion ») ; mais
# son client relancé le réinscrit de lui-même s'il détient encore une clé de
# mise en route réutilisable — avec une nouvelle adresse. Révoquer un appareil
# pour de bon, c'est donc le retirer ET que son inscription ne soit pas
# rejouable : clé à usage unique, clé révoquée depuis, ou inscription par SSO.
# Et le retrait vise le pair de son adresse : réinscrit, un appareil reçoit un
# nouveau pair, l'ancien reste au registre, et le filtre « ?name= » de l'API
# ne demande qu'une sous-chaîne (vu au rodage : id_par_ip, pile « vpn »).
I4_PRELUDE=$(cat <<'PRELUDE'
cd /opt/fidfh/vpn || exit 1
. /opt/fidfh/common/lib.sh
# Le jeton personnel du compte de test, comme à l'installation (install.sh) :
# il reste dans l'environnement de ce script et ne s'affiche pas.
NETBIRD_PAT=$(env NETBIRD_DOMAIN="$(env_get NETBIRD_DOMAIN)" KC_ISSUER="$(env_get KC_ISSUER)" DMZ_PROXY_IP="$(env_get DMZ_PROXY_IP)" \
	FIDFH_IP_DMZ="$(env_get FIDFH_IP_DMZ)" FIDFH_PILE="$PWD" ${FIDFH_CACERT:+FIDFH_CACERT="$FIDFH_CACERT"} python3 jeton-admin.py 2>/dev/null) ||
	{ echo "jeton refuse"; exit 0; }
export NETBIRD_PAT
. ./api.sh
PRELUDE
)
# i4_dans_vpn SCRIPT : SCRIPT est joué en root dans la VM du VPN, où le jeton
# personnel du compte de test est dans l'environnement et api.sh est chargé. En
# rend la dernière ligne.
i4_dans_vpn() { dans_vm "$(fidfh_ip vpn)" <<<"${I4_PRELUDE}
$1" 2>/dev/null | tail -n 1; }
# Les trois fonctions ci-dessous font repartir le client de l'appareil comme
# neuf : son conteneur est supprimé, puis le volume de son état (Docker refuse
# d'effacer le volume d'un conteneur existant, même arrêté), et il revient.
# Chaque appel à docker compose ferme son entrée : le script arrive par elle,
# et « stop » en lisait la suite — l'appareil restait arrêté, et l'essai
# s'arrêtait là (vu au rodage).
# i4_poste_inscription CLÉ : sur l'appareil, la clé de mise en route CLÉ remplace
# la sienne dans le .env (l'ancienne est gardée, à la racine de la VM, pour la
# fin de l'essai). La clé voyage dans le texte du script : ni affichée, ni dans
# les arguments d'un processus.
i4_poste_inscription() {
	dans_vm "$(poste_ip)" >/dev/null 2>&1 <<INSCRIPTION
cd /opt/fidfh/poste || exit 1
. /opt/fidfh/common/lib.sh
umask 077
[ -s /root/.fidfh-poste-cle-origine ] || sed -n 's/^NETBIRD_SETUP_KEY=//p' .env | tail -n 1 > /root/.fidfh-poste-cle-origine
[ -s /root/.fidfh-poste-cle-origine ] || exit 1
docker compose rm -sf client >/dev/null 2>&1 </dev/null
docker volume rm fidfh-poste_client-netbird >/dev/null 2>&1 </dev/null
env_set NETBIRD_SETUP_KEY "$1"
docker compose up -d client >/dev/null 2>&1 </dev/null
INSCRIPTION
}
# i4_poste_retablir : la clé de mise en route d'origine revient dans le .env de
# l'appareil ; l'appareil est attendu connecté.
i4_poste_retablir() {
	texte_vm "$(poste_ip)" 'cd /opt/fidfh/poste || exit 1; . /opt/fidfh/common/lib.sh; [ -s /root/.fidfh-poste-cle-origine ] || exit 1; cle=$(head -n 1 /root/.fidfh-poste-cle-origine); rm -f /root/.fidfh-poste-cle-origine; env_set NETBIRD_SETUP_KEY "$cle"; docker compose rm -sf client >/dev/null 2>&1; docker volume rm fidfh-poste_client-netbird >/dev/null 2>&1; docker compose up -d client >/dev/null 2>&1' >/dev/null
	attendre_que poste_connecte 180
}
t_I4() {
	poste_present || { absent I4 "aucune VM « poste » inscrite au VPN de test (rôle « poste », test seulement)"; return; }
	# Un essai interrompu (batterie arrêtée en cours de route) a pu laisser
	# l'appareil avec la clé de l'essai : il reprend d'abord son inscription.
	if texte_vm "$(poste_ip)" '[ -s /root/.fidfh-poste-cle-origine ] && echo a-reprendre' | grep -q a-reprendre; then i4_poste_retablir; fi
	poste_connecte || { echec I4 "appareil de test avant l'essai : $(poste_etat)"; return; }
	local porte cle id_cle retire etat="" ouverts revient="" ouverts_apres n=0 tunnel tunnel2
	porte=$(fidfh_ip vpn):443
	# L'adresse NetBird de l'appareil, avant son inscription d'essai.
	tunnel=$(texte_vm "$(poste_ip)" "ip -4 -o addr show dev wt0 | awk '{print \$4}' | cut -d/ -f1")
	[ -n "$tunnel" ] || { echec I4 "adresse NetBird de l appareil illisible : $(poste_etat)"; return; }
	# D'un essai précédent, restent au registre l'ancien pair de l'appareil
	# (il en reçoit un autre à chaque inscription) et la clé à usage unique,
	# si l'essai s'est interrompu : tous deux supprimés. Le pair vivant —
	# celui de l'adresse de l'appareil — n'est pas touché.
	i4_dans_vpn 'appeler GET "/peers?name='"${FIDFH_PREFIX}poste-batterie"'"
[ "$API_CODE" = 200 ] || { echo "lecture des pairs : code $API_CODE"; exit 0; }
for id in $(ids_orphelins "'"${FIDFH_PREFIX}poste-batterie"'" "'"$tunnel"'" <<< "$RETOUR"); do appeler DELETE "/peers/$id"; done
appeler GET /setup-keys
[ "$API_CODE" = 200 ] || { echo "lecture des clés : code $API_CODE"; exit 0; }
for id in $(ids_par_nom "'"${FIDFH_PREFIX}poste-i4"'" <<< "$RETOUR"); do appeler DELETE "/setup-keys/$id"; done' >/dev/null
	# Une clé de mise en route à usage unique pour l'essai : une heure, un seul
	# usage, aucun groupe automatique (l'appareil rejoint « All », comme toujours).
	cle=$(i4_dans_vpn 'appeler POST /setup-keys "{\"name\":\"'"${FIDFH_PREFIX}"'poste-i4\",\"type\":\"one-off\",\"expires_in\":3600,\"usage_limit\":1,\"auto_groups\":[],\"revoked\":false}"
[ "$API_CODE" = 200 ] || { echo "creation-refusee:$API_CODE"; exit 0; }
cle=$(champ key <<< "$RETOUR")
[ -n "$cle" ] && [ "$cle" != null ] || { echo "valeur-absente"; exit 0; }
printf "%s %s\n" "$(champ id <<< "$RETOUR")" "$cle"')
	case "$cle" in
		creation-* | valeur-*) echec I4 "clé de mise en route à usage unique (API NetBird) : $cle"; return ;;
	esac
	id_cle=${cle%% *} cle=${cle#* }
	i4_poste_inscription "$cle"
	unset cle
	if ! attendre_que poste_connecte 180; then
		i4_poste_retablir
		echec I4 "l appareil ne s inscrit pas avec une clé de mise en route à usage unique : $(poste_etat)"
		return
	fi
	# L'appareil inscrit a un nouveau pair, à une nouvelle adresse : c'est lui
	# que l'essai retire — par son adresse (id_par_ip, pile « vpn »).
	tunnel2=$(texte_vm "$(poste_ip)" "ip -4 -o addr show dev wt0 | awk '{print \$4}' | cut -d/ -f1")
	[ -n "$tunnel2" ] && [ "$tunnel2" != "$tunnel" ] || { i4_poste_retablir; echec I4 "inscrit avec la clé à usage unique, l appareil garde son pair d origine : $(poste_etat)"; return; }
	retire=$(i4_dans_vpn 'appeler GET "/peers?name='"${FIDFH_PREFIX}poste-batterie"'"
[ "$API_CODE" = 200 ] || { echo "lecture des pairs : code $API_CODE"; exit 0; }
id=$(id_par_ip "'"${FIDFH_PREFIX}poste-batterie"'" "'"$tunnel2"'" <<< "$RETOUR")
[ -n "$id" ] || { echo "l appareil n est pas au registre à l adresse de son tunnel"; exit 0; }
appeler DELETE "/peers/$id"
echo "suppression : code $API_CODE"')
	[[ "$retire" == "suppression : code 200" ]] || { i4_poste_retablir; echec I4 "révocation par l API NetBird : $retire"; return; }
	attendre_que poste_coupe 180 || etat=" ; retiré, l appareil garde son tunnel : $(poste_etat)"
	ouverts=$(sonde "$(poste_ip)" "$porte")
	# Le client est relancé, état conservé : l'appareil inscrit à usage unique ne
	# doit pas revenir. Une minute d'observation (vu au rodage : avec une clé
	# réutilisable, il revenait en moins de cinq secondes).
	texte_vm "$(poste_ip)" 'cd /opt/fidfh/poste && docker compose restart client >/dev/null 2>&1' >/dev/null
	while [ "$n" -lt 12 ]; do
		sleep 5
		n=$((n + 1))
		poste_connecte && break
	done
	poste_connecte && revient=" ; client relancé, l appareil revient : $(poste_etat)"
	ouverts_apres=$(sonde "$(poste_ip)" "$porte")
	# La clé à usage unique a servi : elle est supprimée.
	i4_dans_vpn "appeler DELETE \"/setup-keys/${id_cle}\"" >/dev/null
	if ! i4_poste_retablir; then
		echec I4 "l essai est joué ($etat$revient ; porte →$ouverts, puis →$ouverts_apres) mais l appareil ne reprend pas son inscription d origine : $(poste_etat)"
		return
	fi
	if [ -z "$etat" ] && [ -z "$revient" ] && [ "$ouverts" = aucun ] && [ "$ouverts_apres" = aucun ]; then
		ok_test I4 "retiré du service de gestion, l appareil perd son tunnel et n atteint plus la porte ; son client relancé ne le fait pas revenir (inscription à usage unique) ; il reprend ensuite son inscription d origine"
	else
		echec I4 "à corriger :$etat$revient ; porte après le retrait →$ouverts, après le redémarrage du client →$ouverts_apres"
	fi
}

# I5. Les noms internes ne sont résolus que par le DNS de NetBird. Sur l'appareil,
# le résolveur local de NetBird rend l'adresse de la porte pour chaque nom
# interne ; un résolveur public et celui de la VM n'en rendent pas — et rendent
# bien un nom public (ils répondent). Ce résolveur écoute sur l'adresse du
# tunnel, pas sur 127.0.0.1 (vu sur l'appareil de test) : c'est là qu'il est
# interrogé.
t_I5() {
	poste_present || { absent I5 "aucune VM « poste » inscrite au VPN de test (rôle « poste », test seulement)"; return; }
	poste_connecte || { echec I5 "appareil de test avant l'essai : $(poste_etat)"; return; }
	local porte lu nom netbird public systeme mauvais=""
	local -a noms
	porte=$(fidfh_ip vpn)
	mapfile -t noms < <(noms_internes; echo "$FIDFH_DOMAIN")
	lu=$(dans_vm_args "$(poste_ip)" "$porte" "${noms[@]}" 2>/dev/null <<'DNS' || echo "injoignable - - -"
porte=$1
shift
tunnel=$(ip -4 -o addr show dev wt0 | awk '{print $4}' | cut -d/ -f1 | head -n 1)
[ -n "$tunnel" ] || { echo "sans-tunnel - -"; exit 0; }
python3 - "$porte" "$tunnel" "$@" <<'PY'
import socket, struct, sys

porte, tunnel = sys.argv[1], sys.argv[2]
systeme = ""
for ligne in open("/etc/resolv.conf"):
    if ligne.startswith("nameserver "):
        systeme = ligne.split()[1]
        break

# adresse SERVEUR NOM : la première adresse du nom, ou « - » (aucune réponse, ou
# port fermé).
def adresse(serveur, nom):
    if not serveur:
        return "-"
    question = b"".join(bytes([len(m)]) + m.encode() for m in nom.split(".")) + b"\x00"
    requete = b"\xab\xcd" + struct.pack("!HHHHH", 0x0100, 1, 0, 0, 0) + question + struct.pack("!HH", 1, 1)
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.settimeout(5)
    try:
        sock.sendto(requete, (serveur, 53))
        reponse, _ = sock.recvfrom(4096)
    except OSError:
        return "-"
    pos = 12
    while reponse[pos] != 0:
        pos += 1 + reponse[pos]
    pos += 5
    for _ in range(struct.unpack("!H", reponse[6:8])[0]):
        if reponse[pos] & 0xC0 == 0xC0:
            pos += 2
        else:
            while reponse[pos] != 0:
                pos += 1 + reponse[pos]
            pos += 1
        type_, _classe, _ttl, longueur = struct.unpack("!HHIH", reponse[pos:pos + 10])
        pos += 10
        if type_ == 1 and longueur == 4:
            return socket.inet_ntoa(reponse[pos:pos + 4])
        pos += longueur
    return "-"

for nom in sys.argv[3:]:
    print(nom, adresse(tunnel, nom), adresse("1.1.1.1", nom), adresse(systeme, nom))
PY
DNS
)
	while read -r nom netbird public systeme; do
		[ -n "$nom" ] || continue
		if [ "$nom" = "$FIDFH_DOMAIN" ]; then
			[ "$netbird" != - ] && [ "$public" != - ] && [ "$systeme" != - ] || mauvais="$mauvais contrôle : $nom résolu par NetBird « $netbird », public « $public », VM « $systeme »"
		else
			[ "$netbird" = "$porte" ] && [ "$public" = - ] && [ "$systeme" = - ] || mauvais="$mauvais $nom (NetBird « $netbird », public « $public », VM « $systeme »)"
		fi
	done <<<"$lu"
	[ -z "$mauvais" ] && ok_test I5 "les 5 noms internes : résolus par le seul DNS de NetBird, vers la porte ; ni un résolveur public ni celui de la VM ne les connaissent — et répondent aux noms publics" ||
		echec I5 "résolution des noms :$mauvais"
}

# === Monitoring ===================================================================
# Les ports de la supervision sont publiés sur l'adresse de sa VM, et non sur
# sa boucle locale : chaque script dans la VM la relit lui-même.

# prometheus_requete REQUÊTE : valeur de la série unique d'un scalaire
# instantané (« count(up) » rend un vecteur à un élément), telle que l'API de
# Prometheus la donne depuis sa VM ; « ? » si elle n'en rend aucune.
prometheus_requete() {
	dans_vm_args "$(fidfh_ip monitoring)" "$1" 2>/dev/null <<'PROM' || echo "?"
monip=$(ip -4 -o addr show scope global | awk '{print $4}' | cut -d/ -f1 | head -n 1)
curl -s -m 10 --get --data-urlencode "query=$1" "http://$monip:9090/api/v1/query" | python3 -c '
import json, sys
try:
	d = json.load(sys.stdin)["data"]
	r = d["result"]
	print(r[0]["value"][1] if r else "?")
except Exception:
	print("?")'
PROM
}

# alertes_recues : les alertes qu'Alertmanager a reçues (nom et VM, une par ligne).
alertes_recues() {
	dans_vm "$(fidfh_ip monitoring)" 2>/dev/null <<'ALERTES' || echo "? ?"
monip=$(ip -4 -o addr show scope global | awk '{print $4}' | cut -d/ -f1 | head -n 1)
curl -s -m 10 "http://$monip:9093/api/v2/alerts" | python3 -c '
import json, sys
try:
	for a in json.load(sys.stdin):
		print(a["labels"].get("alertname"), a["labels"].get("vm"))
except Exception:
	print("? ?")'
ALERTES
}

# attendre_alerte NOM VM DÉLAI : l'alerte NOM de la VM est arrivée à Alertmanager
# dans le délai (secondes).
attendre_alerte() {
	local n=0
	until alertes_recues | grep -qx "$1 $2"; do
		n=$((n + 1))
		[ "$n" -lt $(($3 / 20)) ] || return 1
		sleep 20
	done
}

# attendre_reprise NOM VM DÉLAI : l'alerte NOM de la VM a disparu d'Alertmanager
# dans le délai (l'incident est terminé).
attendre_reprise() {
	local n=0
	while alertes_recues | grep -qx "$1 $2"; do
		n=$((n + 1))
		[ "$n" -lt $(($3 / 20)) ] || return 1
		sleep 20
	done
}

# livraisons NOM : notifications qui portent cette alerte et que les puits de
# réception de l'environnement de test ont reçues (« mail discord »), « ? ? »
# s'ils sont absents ou muets. Les puits remplacent, en test, la boîte d'envoi
# et le webhook Discord de la production.
livraisons() {
	dans_vm_args "$(fidfh_ip monitoring)" "$1" 2>/dev/null <<'PUITS' | tail -n 1 || echo "? ?"
curl -s -m 10 --get --data-urlencode "alerte=$1" http://127.0.0.1:8088/recus | python3 -c '
import json, sys
try:
	d = json.load(sys.stdin)
	print(d["mail"], d["discord"])
except Exception:
	print("? ?")'
PUITS
}

# livraisons_augmentees AVANT APRÈS : chaque puits a reçu une notification de plus.
livraisons_augmentees() {
	local -a avant apres
	read -r -a avant <<<"$1"
	read -r -a apres <<<"$2"
	[ "${avant[0]:-?}" != "?" ] && [ "${apres[0]:-?}" -gt "${avant[0]}" ] && [ "${apres[1]:-?}" -gt "${avant[1]}" ]
}

# attendre_livraisons AVANT NOM DÉLAI : les deux puits ont-ils reçu la
# notification dans le délai (secondes) ?
attendre_livraisons() {
	local n=0
	until livraisons_augmentees "$1" "$(livraisons "$2")"; do
		n=$((n + 1))
		[ "$n" -lt $(($3 / 15)) ] || return 1
		sleep 15
	done
}

t_M1() {
	local haut total
	haut=$(prometheus_requete 'count(up==1)')
	total=$(prometheus_requete 'count(up)')
	[ "${total:-0}" != "?" ] && [ "$total" -ge 18 ] && [ "$haut" = "$total" ] && ok_test M1 "Prometheus collecte ses $total exporteurs (machines et conteneurs), tous répondent" || echec M1 "exporteurs qui répondent : ${haut:-?} sur ${total:-?} (18 attendus au moins)"
}

t_M2() {
	local n
	n=$(prometheus_requete 'count(count by (vm) (container_last_seen))')
	[ "$n" = 9 ] && ok_test M2 "les conteneurs des 9 VM sont remontés (cAdvisor)" || echec M2 "VM dont les conteneurs sont collectés : ${n:-?} sur 9"
}

t_M3() {
	local tableaux code
	tableaux=$(dans_vm "$(fidfh_ip monitoring)" 2>/dev/null <<'GRAFANA' | tail -n 1 || echo injoignable
cd /opt/fidfh/monitoring || exit 1
compte=$(sed -n 's/^GRAFANA_ADMIN_USER=//p' .env | tail -n 1)
mdp=$(sed -n 's/^GRAFANA_ADMIN_PASSWORD=//p' .env | tail -n 1)
monip=$(ip -4 -o addr show scope global | awk '{print $4}' | cut -d/ -f1 | head -n 1)
curl -s -m 10 -u "$compte:$mdp" "http://$monip:3000/api/search?type=dash-db" | python3 -c 'import json,sys; print(len(json.load(sys.stdin)))'
GRAFANA
)
	code=$(code_chemin "https://$(fidfh_fqdn monitoring)/login" --resolve "$(fidfh_fqdn monitoring):443:$(fidfh_ip vpn)")
	case "$code" in 301 | 302 | 307 | 308) code=renvoi ;; esac
	[ "${tableaux:-0}" -ge 2 ] && [ "$code" = renvoi ] && ok_test M3 "Grafana : $tableaux tableaux de bord provisionnés, connexion renvoyée vers Keycloak Interne" || echec M3 "tableaux de bord : ${tableaux:-?} (2 attendus au moins), /login → $code"
}

# Machine arrêtée : l'alerte part d'Alertmanager vers le courriel et Discord.
# La VM reste arrêtée jusqu'à l'envoi : une alerte levée avant le premier envoi
# (30 s) n'est pas envoyée.
t_M4() {
	[ "$ARRETS" = 1 ] || { manuel M4 "non joué (--sans-arret) : il arrête la VM sfu"; return; }
	local vmid ip n=0 avant apres recue="" levee=""
	vmid=$(fidfh_params sfu | awk '{print $1}')
	ip=$(fidfh_ip sfu)
	avant=$(livraisons VmInjoignable)
	qm stop "$vmid" >/dev/null 2>&1
	attendre_alerte VmInjoignable sfu 480 && recue=1
	if [ -n "$recue" ]; then attendre_livraisons "$avant" VmInjoignable 180; fi
	apres=$(livraisons VmInjoignable)
	qm start "$vmid" >/dev/null 2>&1
	until joignable "$ip"; do
		n=$((n + 1))
		[ "$n" -lt 60 ] || break
		sleep 5
	done
	[ -n "$recue" ] || { echec M4 "VM sfu arrêtée : l'alerte « VmInjoignable » n'est pas arrivée à Alertmanager en 8 min"; return; }
	[ "$n" -lt 60 ] || { echec M4 "alerte reçue, mais la VM sfu n'est pas revenue"; return; }
	attendre_reprise VmInjoignable sfu 360 && levee=1
	[ -n "$levee" ] || { echec M4 "alerte reçue et envoyée, mais elle n'est pas levée dans les 6 min suivant le retour de la VM"; return; }
	if livraisons_augmentees "$avant" "$apres"; then
		ok_test M4 "VM arrêtée : alerte reçue par Alertmanager, envoyée au courriel et à Discord, levée au retour de la machine"
	else
		echec M4 "alerte reçue par Alertmanager, mais son envoi n'est pas prouvé (courriel et Discord : « $avant » → « $apres »)"
	fi
}

# Conteneur arrêté et disque presque plein : deux alertes en même temps. La
# règle du conteneur arrêté ne parle qu'après 10 minutes sans nouvelles (et
# 2 minutes de persistance), celle du disque après 10 minutes au-dessus de 85 %.
t_M5() {
	local n=0 avant_c avant_d apres_c apres_d conteneur="" disque="" levee_c="" levee_d="" arret=""
	read -r -a avant_c <<<"$(livraisons ConteneurArrete)"
	read -r -a avant_d <<<"$(livraisons DisqueSature)"
	# L'arrêt demandé doit avoir pris. Un conteneur qui tourne encore ne
	# déclenchera rien, et l'essai attendrait vingt minutes pour rien (vu le
	# 2026-12-12 : « docker compose stop » avait refusé — compose.yaml revenu
	# vide d'un arrêt franc six secondes après la copie de la pile —, et l'essai
	# n'en a rien dit). La dernière ligne dit « arrêté », ou pourquoi non.
	arret=$(dans_vm "$(fidfh_ip sfu)" 2>&1 <<'SOUCCI'
cd /opt/fidfh/sfu || { echo "le dossier de la pile est absent"; exit 1; }
docker compose stop >/dev/null 2>&1 || { echo "docker compose stop refusé : $(docker compose stop 2>&1 | tail -n 1 | cut -c1-140)"; exit 1; }
[ -z "$(docker compose ps --status running -q 2>/dev/null)" ] || { echo "un conteneur tourne encore après l'arrêt demandé"; exit 1; }
lecture=$(df -B1 --output=size,avail / | tail -n 1)
fallocate -l $(((${lecture#* } - ${lecture% *} / 10))) /var/tmp/fidfh-disque-plein 2>/dev/null || { echo "le disque n'a pas pu être rempli (fallocate refusé)"; exit 1; }
echo "arrêté"
SOUCCI
	)
	if [ "${arret##*$'\n'}" != "arrêté" ]; then
		dans_vm "$(fidfh_ip sfu)" <<'SOUCCI' >/dev/null 2>&1
rm -f /var/tmp/fidfh-disque-plein
cd /opt/fidfh/sfu || exit 1
docker compose start >/dev/null 2>&1
SOUCCI
		echec M5 "conteneur arrêté : l'arrêt demandé n'a pas pris — ${arret//$'\n'/ ; }"
		return
	fi
	while [ -z "$conteneur" ] || [ -z "$disque" ]; do
		[ -z "$conteneur" ] && alertes_recues | grep -qx "ConteneurArrete sfu" && conteneur=1
		[ -z "$disque" ] && alertes_recues | grep -qx "DisqueSature sfu" && disque=1
		n=$((n + 1))
		[ "$n" -lt 60 ] || break
		sleep 20
	done
	if [ -n "$conteneur" ]; then attendre_livraisons "${avant_c[*]}" ConteneurArrete 180; fi
	if [ -n "$disque" ]; then attendre_livraisons "${avant_d[*]}" DisqueSature 180; fi
	apres_c=$(livraisons ConteneurArrete)
	apres_d=$(livraisons DisqueSature)
	dans_vm "$(fidfh_ip sfu)" <<'SOUCCI' >/dev/null 2>&1
rm -f /var/tmp/fidfh-disque-plein
cd /opt/fidfh/sfu || exit 1
docker compose start >/dev/null 2>&1
SOUCCI
	[ -n "$conteneur" ] || { echec M5 "conteneur arrêté : l'alerte « ConteneurArrete » n'est pas arrivée à Alertmanager en 20 min"; return; }
	[ -n "$disque" ] || { echec M5 "disque au-delà de 85 % : l'alerte « DisqueSature » n'est pas arrivée à Alertmanager en 20 min"; return; }
	attendre_reprise ConteneurArrete sfu 360 && levee_c=1
	attendre_reprise DisqueSature sfu 360 && levee_d=1
	if livraisons_augmentees "${avant_c[*]}" "$apres_c" && livraisons_augmentees "${avant_d[*]}" "$apres_d" && [ -n "$levee_c" ] && [ -n "$levee_d" ]; then
		ok_test M5 "conteneur arrêté et disque plein : les deux alertes reçues, envoyées au courriel et à Discord, levées après réparation"
	else
		echec M5 "alertes reçues par Alertmanager (conteneur : « ${avant_c[*]} » → « $apres_c » ; disque : « ${avant_d[*]} » → « $apres_d » ; levées : conteneur ${levee_c:-non}, disque ${levee_d:-non})"
	fi
}
