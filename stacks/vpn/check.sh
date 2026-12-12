#!/usr/bin/env bash
#
# Pile « vpn » — contrôles, exécuté en root DANS la VM après install.sh (même
# répertoire). Ne modifie rien. Un « OK » ou un « ECHEC » par contrôle, puis
# sort en erreur si un contrôle a échoué. La vérification TLS reste active.
# Aucun secret affiché : seules des valeurs non secrètes du .env sont lues.
#
# Chemins éprouvés, du plus proche au plus lointain :
#   1. les conteneurs (état, point de contrôle, code de sortie du réglage) ;
#   2. l'écouteur du nom public, en direct : Keycloak, NetBird, gRPC en h2c ;
#   3. le nom public de bout en bout, par le proxy de la DMZ (TLS vérifié) :
#      le trajet que suivent un navigateur et le service de gestion NetBird ;
#   4. les noms internes : joker *.fidfh.org servi sur l'adresse interne seule,
#      journal de Caddy, et résolution par le résolveur de la pile ;
#   5. le pair de routage du VPN (conteneur « routeur ») : connecté à ses trois
#      services, tunnel monté, admis par le pare-feu de la VM, transfert IP ;
#   6. ce qui ne doit PAS répondre, et les fichiers de secrets.
#
# Ce qu'une autre machine décide n'est pas contrôlé ici : ce que le pare-feu de
# l'hôte laisse entrer, et ce que les politiques NetBird laissent passer aux
# pairs. La batterie l'éprouve depuis un appareil inscrit (tests I,
# tests/batterie/interne.sh).

set -euo pipefail
. /opt/fidfh/common/lib.sh

[ -f .env ] || die ".env absent : lancer d'abord install.sh"
command -v curl >/dev/null || die "curl est requis"
command -v python3 >/dev/null || die "python3 est requis"

NETBIRD_DOMAIN=$(env_get NETBIRD_DOMAIN)
FIDFH_IP=$(env_get FIDFH_IP)
FIDFH_IP_DMZ=$(env_get FIDFH_IP_DMZ)
DMZ_PROXY_IP=$(env_get DMZ_PROXY_IP)
REALM=$(env_get KEYCLOAK_REALM)
# Les noms internes, tous résolus par le résolveur de la pile vers l'adresse
# interne de cette VM (Corefile) et servis par son Caddy (Caddyfile).
NOMS=()
for variable in FIDFH_FQDN_INTRANET FIDFH_FQDN_SUITE FIDFH_FQDN_MESSAGERIE FIDFH_FQDN_SFU_INTERNE FIDFH_FQDN_MONITORING; do
	nom=$(env_get "$variable")
	[ -n "$nom" ] || die "$variable absent du .env : relancer install.sh"
	NOMS+=("$nom")
done
ECOUTEUR="http://${FIDFH_IP_DMZ}:8080"

# --- outils ------------------------------------------------------------------
# controle LIBELLÉ ATTENDU OBTENU ; contient LIBELLÉ MOTIF TEXTE.
controle() {
	if [ "$2" = "$3" ]; then ok "$1 : $3"; else ko "$1 : attendu « $2 », obtenu « $3 »"; fi
}
contient() {
	if [[ "$3" == *"$2"* ]]; then ok "$1"; else ko "$1 : « $2 » absent de la réponse"; fi
}
# avertissement LIBELLÉ : ni validé ni compté. role.sh s'arrête au premier
# contrôle en échec, avant de rapporter les secrets de la pile : ce qui dépend
# d'une autre machine (le proxy de la DMZ) est signalé, sans faire échouer.
avertissement() { echo "  ATTENTION  $*" >&2; }

# requete_ecouteur CHEMIN [options curl] : corps de la réponse de l'écouteur du
# nom public, l'en-tête Host intact comme le fait le proxy de la DMZ.
requete_ecouteur() {
	local chemin=$1
	shift
	curl -s -m 15 -H "Host: ${NETBIRD_DOMAIN}" "$@" "${ECOUTEUR}${chemin}" || true
}
code_ecouteur() {
	local chemin=$1
	shift
	curl -s -o /dev/null -m 15 -w '%{http_code}' \
		-H "Host: ${NETBIRD_DOMAIN}" "$@" "${ECOUTEUR}${chemin}" || true
}
# requete_nom_public CHEMIN : par le proxy de la DMZ, en TLS, le nom résolu vers
# son adresse dans la DMZ (pas de DNS public nécessaire). Certificat vérifié.
requete_nom_public() {
	curl -s -m 15 --resolve "${NETBIRD_DOMAIN}:443:${DMZ_PROXY_IP}" \
		"https://${NETBIRD_DOMAIN}$1" || true
}
code_nom_public() {
	curl -s -o /dev/null -m 15 -w '%{http_code}' \
		--resolve "${NETBIRD_DOMAIN}:443:${DMZ_PROXY_IP}" "https://${NETBIRD_DOMAIN}$1" || true
}

# code_nom_interne NOM : requête TLS à un nom interne, résolu vers l'adresse
# interne de la VM. « 000 » si le port est fermé ou le certificat refusé ; la
# valeur dépend sinon du service en amont (502 s'il ne répond pas).
code_nom_interne() {
	curl -s -o /dev/null -m 15 -w '%{http_code}' \
		--resolve "$1:443:${FIDFH_IP}" "https://$1/" || true
}
# code_chemin_interne NOM CHEMIN : comme code_nom_interne, chemin au choix.
code_chemin_interne() {
	curl -s -o /dev/null -m 15 -w '%{http_code}' \
		--resolve "$1:443:${FIDFH_IP}" "https://$1$2" || true
}

echo "== 1. Conteneurs"
conteneur() {	# conteneur SERVICE ATTENDU (« running healthy », « running sans », « exited 0 »)
	local obtenu
	case $2 in
	exited*)
		obtenu=$(docker inspect -f '{{.State.Status}} {{.State.ExitCode}}' "fidfh-vpn-$1-1" 2>/dev/null || echo absent)
		;;
	*)
		obtenu=$(docker inspect -f '{{.State.Status}} {{if .State.Health}}{{.State.Health.Status}}{{else}}sans{{end}}' \
			"fidfh-vpn-$1-1" 2>/dev/null || echo absent)
		;;
	esac
	controle "$1" "$2" "$obtenu"
}
# Les images NetBird « signal » et « relay », le tableau de bord et CoreDNS
# n'ont pas d'outil dans leur image : pas de point de contrôle interne. Ils
# sont éprouvés plus loin, par leur service.
conteneur db "running healthy"
conteneur keycloak "running healthy"
conteneur keycloak-config "exited 0"
conteneur management "running healthy"
conteneur caddy "running healthy"
conteneur signal "running sans"
conteneur relay "running sans"
conteneur dashboard "running sans"
conteneur dns "running sans"
# Le pair de routage : sans clé de mise en route (l'amorçage de NetBird n'a pas
# abouti : le journal d'install.sh dit pourquoi), il est signalé sans être
# compté — le reste de la pile est alors contrôlé, et role.sh rapporte ses
# secrets ; avec sa clé, il doit tourner et être connecté (section 5).
CLE_ROUTEUR=$(env_get NETBIRD_ROUTEUR_KEY)
if [ -z "$CLE_ROUTEUR" ]; then
	avertissement "pair de routage sans clé de mise en route (NETBIRD_ROUTEUR_KEY) : l'amorçage de NetBird n'a pas abouti, relancer la commande de la machine ; le VPN ne route rien."
else
	conteneur routeur "running sans"
fi

echo "== 2. Écouteur du nom public, en direct (${FIDFH_IP_DMZ}:8080)"
# La racine du serveur n'est pas une page : depuis la version 24, la page
# d'accueil renvoie d'elle-même à la console d'administration, en 302
# (documentation « Upgrading » de Keycloak, « Changes to the Welcome themes »).
controle "Keycloak Interne : /auth/ renvoie à sa console d'administration (302)" "302" "$(code_ecouteur /auth/)"
controle "Keycloak : redirection de /auth vers /auth/ (308)" "308" "$(code_ecouteur /auth)"
corps=$(requete_ecouteur "/auth/realms/${REALM}/.well-known/openid-configuration")
contient "Keycloak : émetteur du realm ${REALM}" \
	"\"issuer\":\"https://${NETBIRD_DOMAIN}/auth/realms/${REALM}\"" "$corps"
code=$(code_ecouteur /api/)
case "$code" in 2?? | 3?? | 4??) ok "API de gestion NetBird sur /api/ : $code" ;; *) ko "API de gestion NetBird sur /api/ : code $code" ;; esac
code=$(code_ecouteur /)
case "$code" in 2?? | 3??) ok "tableau de bord NetBird sur / : $code" ;; *) ko "tableau de bord NetBird sur / : code $code" ;; esac

# h2c : HTTP/2 en clair jusqu'à l'écouteur, comme le proxy de la DMZ peut le
# faire pour le gRPC. « /api/ » n'est pas une route de NetBird : le service de
# gestion rend lui-même « 404 page not found » (Go, sans jeton requis), et
# c'est sa présence en HTTP/2 qui est éprouvée ici. curl imprime le code puis
# la version HTTP négociée.
lu=$(curl -s -o /dev/null -m 15 --http2-prior-knowledge -w '%{http_code} %{http_version}' \
	-H "Host: ${NETBIRD_DOMAIN}" "${ECOUTEUR}/api/" || true)
controle "écouteur public en h2c (404 du service de gestion, version HTTP)" "404 2" "$lu"

# Le gRPC de gestion, en h2c derrière l'écouteur : une requête gRPC sans jeton
# est refusée par le service lui-même, en HTTP 200 (le refus est dans les
# trailers gRPC). Un autre code viendrait du proxy, pas du service.
code=$(curl -s -o /dev/null -m 15 --http2-prior-knowledge -w '%{http_code}' \
	-H "Host: ${NETBIRD_DOMAIN}" -H 'content-type: application/grpc' -H 'te: trailers' \
	-X POST "${ECOUTEUR}/management.ManagementService/Sync" || true)
controle "API gRPC de gestion atteinte en h2c (refus sans jeton = 200)" "200" "$code"
code=$(curl -s -o /dev/null -m 15 --http2-prior-knowledge -w '%{http_code}' \
	-H "Host: ${NETBIRD_DOMAIN}" -H 'content-type: application/grpc' -H 'te: trailers' \
	-X POST "${ECOUTEUR}/signalexchange.SignalExchange/Send" || true)
controle "API gRPC de signal atteinte en h2c (refus sans jeton = 200)" "200" "$code"

echo "== 3. Nom public de bout en bout, par le proxy de la DMZ (TLS vérifié)"
# C'est le trajet que suit le service de gestion NetBird vers Keycloak. Il
# dépend de la pile « proxy » : si elle n'est pas encore en service, rien n'est
# compté — mais NetBird ne reconnaîtra aucun utilisateur tant que ce n'est pas
# en place. Un « 000 » vient aussi d'un certificat que la VM ne reconnaît pas
# (autorité locale du proxy, tant que le jeton Cloudflare n'est pas le sien).
if [ "$(code_nom_public "/auth/")" = "000" ]; then
	avertissement "proxy de la DMZ sans réponse TLS reconnue sur ${DMZ_PROXY_IP}:443 (ou certificat non reconnu)."
	avertissement "Le trajet par https://${NETBIRD_DOMAIN} n'est pas contrôlé ; NetBird en dépend (OIDC). Relancer après la pile « proxy »."
else
	code=$(code_nom_public "/auth/realms/${REALM}/.well-known/openid-configuration")
	controle "Keycloak Interne joignable par https://${NETBIRD_DOMAIN}/auth/ (code)" "200" "$code"
	corps=$(requete_nom_public "/auth/realms/${REALM}/.well-known/openid-configuration")
	contient "l'émetteur annoncé est bien celui du realm" \
		"\"issuer\":\"https://${NETBIRD_DOMAIN}/auth/realms/${REALM}\"" "$corps"
	code=$(code_nom_public /api/)
	case "$code" in 2?? | 3?? | 4??) ok "API de gestion NetBird par le proxy de la DMZ : $code" ;; *) ko "API de gestion NetBird par le proxy de la DMZ : code $code" ;; esac
fi
# La console d'administration n'est pas servie à tout le monde : la VM est dans
# les adresses autorisées (elle est le demandeur ici) et Keycloak répond lui-même
# « 401 » sans jeton. « 403 » vient du Caddy : l'adresse du demandeur n'y est pas.
controle "console d'administration de Keycloak : servie à la VM (401 de Keycloak ; 403 = refusée)" "401" \
	"$(code_ecouteur "/auth/admin/realms/${REALM}/users/")"

# Les sources d'administration en .env portent l'adresse que le pare-feu de
# l'hôte admet vers SSH et sa console — role.sh la transmet (FIDFH_ADMIN_IP,
# par l'environnement). Un premier passage l'a écrite sans elle, lue dans le
# .env au lieu de l'environnement. Hors d'une commande de machine, rien à
# comparer.
if [ -n "${FIDFH_ADMIN_IP:-}" ]; then
	for variable in KEYCLOAK_ADMIN_CIDRS NETBIRD_ADMIN_CIDRS; do
		case " $(env_get "$variable") " in
		*" ${FIDFH_ADMIN_IP}/32 "*)
			ok "sources d'administration ($variable) : l'adresse de l'hôte (${FIDFH_ADMIN_IP}) y figure" ;;
		*)
			ko "sources d'administration ($variable) : l'adresse de l'hôte (${FIDFH_ADMIN_IP}) manque : relancer la commande de la machine" ;;
		esac
	done
fi

echo "== 4. Noms internes"
# Keycloak Interne, depuis l'interne : les applications internes l'appellent
# par le nom public du VPN, résolu vers l'adresse interne de la VM. C'est par
# là que l'échange du code d'autorisation se fait — un « 404 » sur /auth/* a
# été vu au rodage (bloc fourre-tout passé avant la règle de proxy).
controle "Keycloak Interne depuis l'interne : découverte OpenID du realm" "200" \
	"$(code_chemin_interne "$NETBIRD_DOMAIN" "/auth/realms/${REALM}/.well-known/openid-configuration")"
controle "Keycloak Interne depuis l'interne : /auth renvoie à /auth/ (308)" "308" \
	"$(code_chemin_interne "$NETBIRD_DOMAIN" /auth)"
controle "Keycloak Interne depuis l'interne : rien hors de /auth (404)" "404" \
	"$(code_chemin_interne "$NETBIRD_DOMAIN" /)"
controle "console d'administration depuis l'interne : servie à la VM (401 de Keycloak ; 403 = refusée)" "401" \
	"$(code_chemin_interne "$NETBIRD_DOMAIN" "/auth/admin/realms/${REALM}/users/")"
# Le joker : négociation TLS validée par le magasin du système, sur l'adresse
# interne. « 000 » si le port est fermé ou si le certificat ne convient pas. Son
# émission suit le démarrage de Caddy (défi DNS-01) : on la laisse arriver.
delai=0
until [ "$(code_nom_interne "${NOMS[0]}")" != "000" ] || [ "$delai" -ge 180 ]; do
	delai=$((delai + 10))
	sleep 10
done
for nom in "${NOMS[@]}"; do
	code=$(code_nom_interne "$nom")
	if [ "$code" = "000" ]; then
		ko "joker ${FIDFH_DOMAIN} servi pour ${nom} : pas de réponse TLS valide"
	else
		ok "joker ${FIDFH_DOMAIN} servi pour ${nom} (TLS validé, code ${code})"
	fi
done
# La signalisation du SFU de la visio interne : une requête WebSocket complète
# se joue depuis un navigateur ; d'ici, le service en amont répond sur
# /health (200). Il est sur une autre machine (pile « sfu » de la VM Frappe
# interne) : sans réponse, c'est signalé, sans faire échouer (voir
# avertissement). « 502 » : le SFU n'est pas levé ; « 404 » : la route manque
# au Caddyfile.
code=$(curl -s -o /dev/null -m 15 -w '%{http_code}' \
	--resolve "$(env_get FIDFH_FQDN_SFU_INTERNE):443:${FIDFH_IP}" \
	"https://$(env_get FIDFH_FQDN_SFU_INTERNE)/health" || true)
if [ "$code" = 200 ]; then
	ok "SFU de la visio interne : /health par l'inverseur du VPN (200)"
else
	avertissement "SFU de la visio interne : /health répond « $code » par l'inverseur du VPN (502 : pile « sfu » de la VM Frappe interne pas encore levée ; 404 : route absente du Caddyfile)."
fi
# Le journal de Caddy : le joker est bien sous sa gestion. « certificate
# obtained successfully » n'apparaît qu'après un défi public (DNS-01) ; avec
# l'autorité locale, Caddy dit seulement qu'il gère le domaine (vu au rodage).
journal=$(docker compose logs --no-log-prefix caddy 2>&1 |
	/usr/bin/grep -F "*.${FIDFH_DOMAIN}" |
	/usr/bin/grep -E 'enabling automatic TLS certificate management|certificate obtained successfully|renew' |
	tail -n 1 || true)
if [ -n "$journal" ]; then
	ok "journal Caddy : joker *.${FIDFH_DOMAIN} sous sa gestion (émis ou renouvelé)"
else
	ko "journal Caddy : le joker *.${FIDFH_DOMAIN} n'apparaît pas comme géré (docker compose logs caddy)"
fi

# Résolveur de la pile : une requête DNS réelle (RFC 1035, udp/53), en Python
# seul, sans dépendre de dig. adresse_dns SERVEUR NOM rend l'adresse du nom, ou
# rien (pas de réponse, ou port fermé). Une erreur du contrôle lui-même se
# voit à son code de sortie : elle n'est jamais lue comme « aucune réponse ».
adresse_dns() {
	python3 - "$1" "$2" <<'PY'
import socket, struct, sys

serveur, nom = sys.argv[1], sys.argv[2]
question = b"".join(bytes([len(morceau)]) + morceau.encode() for morceau in nom.split(".")) + b"\x00"
# En-tête de 12 octets : identifiant, puis cinq champs de 16 bits (drapeaux,
# et les quatre comptes : question, réponse, autorité, additionnel).
requete = b"\xab\xcd" + struct.pack("!HHHHH", 0x0100, 1, 0, 0, 0) + question + struct.pack("!HH", 1, 1)
sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
sock.settimeout(5)
try:
    sock.sendto(requete, (serveur, 53))
    reponse, _ = sock.recvfrom(4096)
except OSError:
    sys.exit(0)
# Saut de la question, puis lecture de chaque enregistrement de la réponse.
pos = 12
while reponse[pos] != 0:
    pos += 1 + reponse[pos]
pos += 5
nb_reponses = struct.unpack("!H", reponse[6:8])[0]
for _ in range(nb_reponses):
    if reponse[pos] & 0xC0 == 0xC0:
        pos += 2
    else:
        while reponse[pos] != 0:
            pos += 1 + reponse[pos]
        pos += 1
    type_, _classe, _ttl, longueur = struct.unpack("!HHIH", reponse[pos:pos + 10])
    pos += 10
    if type_ == 1 and longueur == 4:
        print(socket.inet_ntoa(reponse[pos:pos + 4]))
        break
    pos += longueur
PY
}
# controle_dns LIBELLÉ SERVEUR NOM ATTENDU : ATTENDU vide quand le résolveur ne
# doit pas répondre depuis SERVEUR.
controle_dns() {
	local obtenu
	if ! obtenu=$(adresse_dns "$2" "$3"); then
		ko "$1 : erreur interne du contrôle (requête DNS)"
	elif [ -z "$obtenu" ] && [ -n "$4" ]; then
		ko "$1 : aucune réponse du résolveur $2"
	elif [ "$obtenu" = "$4" ]; then
		ok "$1 : ${obtenu:-aucune réponse}"
	else
		ko "$1 : attendu « $4 », obtenu « $obtenu »"
	fi
}
for nom in "${NOMS[@]}"; do
	controle_dns "résolveur : ${nom}" "$FIDFH_IP" "$nom" "$FIDFH_IP"
done
# Le nom public du VPN n'est pas un nom interne : un poste doit le résoudre
# publiquement, avant même que son tunnel existe.
controle_dns "résolveur : ${NETBIRD_DOMAIN} n'y est pas (nom public)" "$FIDFH_IP" "$NETBIRD_DOMAIN" ""

if [ -n "$CLE_ROUTEUR" ]; then
	echo "== 5. Pair de routage (conteneur « routeur »)"
	# « netbird status », en JSON : ses trois services sont-ils rendus — gestion
	# et signal connectés, au moins un relais disponible ? (champs en minuscules)
	services=$(docker compose exec -T routeur netbird status --json 2>/dev/null </dev/null | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except ValueError:
    print("illisible"); sys.exit()
print(" ".join([
    "oui" if d.get("management", {}).get("connected") is True else "non",
    "oui" if d.get("signal", {}).get("connected") is True else "non",
    "oui" if (d.get("relays") or {}).get("available", 0) >= 1 else "non",
]))
' 2>/dev/null || echo "sans-réponse")
	controle "pair de routage : gestion, signal, relais rendus" "oui oui oui" "$services"
	# Ce que le service de gestion annonce au pair : le signal en https (le nom
	# public, servi en TLS par le proxy de la DMZ). En « http », le client
	# l'appelait en clair au port 443 du proxy (vu au rodage).
	controle "service de gestion : le signal annoncé en https (management.json)" "https" \
		"$(sed -n 's/^[[:space:]]*"Proto":[[:space:]]*"\(https\{0,1\}\)".*/\1/p' management.json | tail -n 1)"
	# L'adresse réelle d'un appareil arrive par X-Forwarded-For : le service de
	# gestion ne la croit que venant de son écouteur. Liste vide, il la croit
	# venant de tous (avertissement NetBird à chaque démarrage). Seule cette clé
	# du fichier est lue : le reste sont des secrets.
	caddy_ip=$(env_get FIDFH_CADDY_IP)
	controle "service de gestion : X-Forwarded-For cru de l'écouteur seul (management.json)" "\"${caddy_ip}/32\"" \
		"$(sed -n 's/^[[:space:]]*"TrustedPeers":[[:space:]]*\[\("[^"]*"\).*/\1/p' management.json | head -n 1)"
	# Caddy, configuration en service : la directive timeouts (lecture en pause
	# une journée) précède chaque inverseur en h2c — le gRPC de NetBird. Sans
	# elle, Caddy ≥ 2.11 coupe un corps de requête muet depuis une minute : chaque
	# flux tombait à 60,0 s (vu au rodage). Les routes se suivent dans l'ordre du
	# Caddyfile ; un délai lu dans une route, ou dans une route qui l'entoure,
	# vaut pour celles qui suivent.
	flux_gRPC=$(docker compose exec -T caddy cat /config/caddy/autosave.json </dev/null | python3 -c '
import json, sys

vus = []
def parcourir(routes, delai):
    for r in routes or []:
        for h in r.get("handle") or []:
            if h.get("handler") == "timeouts":
                delai = max(delai, h.get("read_timeout") or 0)
            if h.get("handler") == "reverse_proxy" and "h2c" in ((h.get("transport") or {}).get("versions") or []):
                vus.append(delai > 0)
            if h.get("handler") == "subroute":
                parcourir(h.get("routes"), delai)
try:
    d = json.load(sys.stdin)
    for s in d["apps"]["http"]["servers"].values():
        parcourir(s.get("routes"), 0)
except ValueError:
    print("illisible")
else:
    print("oui" if vus and all(vus) else "non")
' 2>/dev/null || echo "sans-réponse")
	controle "flux gRPC : délai de lecture posé avant chaque inverseur en h2c (Caddy en service)" "oui" "$flux_gRPC"
	# Le tunnel existe dans la VM (réseau de l'hôte) : le pair a son adresse.
	tunnel=$(ip -4 -o addr show dev wt0 2>/dev/null | awk '{print $4}' | head -n 1)
	if [[ $tunnel =~ ^100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\. ]]; then
		ok "tunnel monté dans la VM : ${tunnel} sur wt0"
	else
		ko "tunnel wt0 sans adresse NetBird (lu : ${tunnel:-aucune})"
	fi
	# Le pare-feu de la VM admet le tunnel, en entrée et en transit. NetBird
	# insère la même règle de son côté dans ces chaînes ; l'une au moins doit
	# être là, y compris après un rechargement de la table. Ce qui est admis
	# ensuite, ses politiques le décident (sa propre table, au même crochet).
	for chaine in entree publies; do
		lu=$(nft list chain inet fidfh "$chaine" 2>/dev/null | /usr/bin/grep -c 'iifname "wt0" accept' || true)
		controle "pare-feu : le tunnel admis dans la chaîne ${chaine}" "oui" "$([ "${lu:-0}" -ge 1 ] && echo oui || echo non)"
	done
	controle "la VM transfère les paquets (net.ipv4.ip_forward)" "1" "$(cat /proc/sys/net/ipv4/ip_forward)"
	# La porte est admise sur le pair de routage lui-même : c'est une politique de
	# pair à pair vers son groupe qui la sert (setup-key.sh), et non la seule
	# ressource. NetBird en pose des règles dans sa chaîne d'entrée, par port et
	# par appareil inscrit. Sans appareil inscrit (en production, avant le
	# premier), il n'y en a aucune : c'est alors signalé, sans faire échouer.
	regles_porte=$(nft list chain ip netbird netbird-acl-input-rules 2>/dev/null |
		/usr/bin/grep -c -E '(tcp|udp) dport (443|53) ' || true)
	if [ "${regles_porte:-0}" -ge 3 ]; then
		ok "porte admise sur le pair de routage (entrée de NetBird) : ${regles_porte} règle(s) posée(s)"
	else
		avertissement "porte : aucune règle d'entrée sur le pair de routage — normal avant le premier appareil inscrit ; sinon, setup-key.sh (politiques « porte-sur-routeur-* »)."
	fi
	unset CLE_ROUTEUR
fi

echo "== 6. Ce qui ne doit pas répondre, et fichiers de secrets"
controle "pas de TLS sur l'adresse DMZ (443 fermé : ${FIDFH_IP_DMZ})" "000" \
	"$(curl -s -o /dev/null -m 5 -w '%{http_code}' "https://${FIDFH_IP_DMZ}/" || true)"
controle "écouteur du nom public absent de l'adresse interne (${FIDFH_IP}:8080)" "000" \
	"$(curl -s -o /dev/null -m 5 -w '%{http_code}' "http://${FIDFH_IP}:8080/" || true)"
controle_dns "résolveur absent de l'adresse DMZ (${FIDFH_IP_DMZ}:53)" "$FIDFH_IP_DMZ" "${NOMS[0]}" ""
controle ".env : droits" "600" "$(stat -c '%a' .env 2>/dev/null || echo absent)"
# Les fichiers de relais (.secrets-export*.env) n'existent que le temps d'une
# commande de machine : role.sh les rapporte sur l'hôte, puis les détruit
# (écrasés). Entre deux commandes, leur absence est la règle.
if [ -f /opt/fidfh/.secrets-export.env ]; then
	controle "secrets exportés : droits" "600" "$(stat -c '%a' /opt/fidfh/.secrets-export.env)"
	controle "secrets exportés : nombre de lignes" "4" \
		"$(/usr/bin/grep -c '^SSO_INTERNE_[A-Z]*=' /opt/fidfh/.secrets-export.env || true)"
else
	ok "aucun fichier de relais de secrets entre deux commandes (/opt/fidfh/.secrets*.env)"
fi
# La clé de mise en route des appareils de test va à la seule VM « poste », par
# un fichier à part : jamais dans le fichier commun, que chaque VM reçoit.
pour_poste=/opt/fidfh/.secrets-export-pour-poste.env
if [ "$FIDFH_ENV" = test ]; then
	if [ -e "$pour_poste" ]; then
		controle "clé des appareils de test : exportée à part, pour la VM « poste » (droits, lignes)" "600 1" \
			"$(stat -c '%a' "$pour_poste" 2>/dev/null || echo absent) $(/usr/bin/grep -c '^NETBIRD_SETUP_KEY=.\+' "$pour_poste" 2>/dev/null || true)"
	else
		ok "clé des appareils de test : aucun fichier de relais entre deux commandes ($pour_poste)"
	fi
else
	if [ -e "$pour_poste" ]; then
		ko "clé d appareil de test exportée hors test ($pour_poste)"
	else
		ok "aucune clé d appareil de test exportée hors test"
	fi
fi

fidfh_resume
