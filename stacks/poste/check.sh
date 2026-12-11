#!/usr/bin/env bash
#
# Pile « poste » — contrôles de l'appareil de test du VPN, exécutés en root
# DANS la VM par scripts/role.sh, après install.sh. Rien n'est modifié.
#
# Un ok ou un ko par contrôle, puis fidfh_resume (sort en erreur si un
# contrôle a échoué) :
#   conteneur actif, en réseau de l'hôte, image épinglée ;
#   appareil connecté à ses trois services (gestion, signal, relais) ;
#   tunnel monté dans la VM (adresse NetBird sur wt0) ;
#   les ressources du VPN sont routées par le tunnel : la porte (la VM du
#   VPN), le SFU de la visio interne, l'hôte ;
#   navigateurs de la batterie : image présente, paquet Python à la version de
#   l'image, Chromium se lance puis se ferme ; la table fidfh_nat conduit le
#   média des navigateurs au SFU de la visio ; sous-réseau du réseau des
#   navigateurs ;
#   pare-feu de la VM chargé (table inet fidfh) ; .env en 0600.
#
# Ce qu'aucun contrôle d'ici ne prouve : ce que l'appareil atteint réellement,
# et ce que deux navigateurs y jouent. Les tests I (réseau interne) et V
# (visio) de la batterie l'éprouvent depuis cette VM.
#
# Aucun secret ne s'affiche.

set -euo pipefail

# role.sh lance ce script par son chemin, sans changer de répertoire : on se
# place dans le dossier de la pile, celui du .env et du compose.yaml.
cd "$(dirname "${BASH_SOURCE[0]}")" || exit 1
. /opt/fidfh/common/lib.sh

etape "Contrôles de l appareil de test du VPN"
[ -f .env ] || die ".env absent : lancer d abord install.sh"
command -v curl >/dev/null || die "curl est requis"
command -v python3 >/dev/null || die "python3 est requis"

# controle LIBELLÉ ATTENDU OBTENU
controle() {
	if [ "$2" = "$3" ]; then ok "$1 : $3"; else ko "$1 : attendu « $2 », obtenu « $3 »"; fi
}

# --- Conteneur ------------------------------------------------------------------
etat=$(compose_ps | python3 -c '
import json, sys
bruts = sys.stdin.read().strip()
try:
	donnees = json.loads(bruts)
	if isinstance(donnees, dict):
		donnees = [donnees]
except json.JSONDecodeError:
	donnees = [json.loads(ligne) for ligne in bruts.splitlines() if ligne.strip()]
trouves = [c for c in donnees if c.get("Service") == "client"]
print("absent" if not trouves else "%s/%s" % (trouves[0].get("State"), trouves[0].get("Health") or "-"))
' 2>/dev/null || echo "lecture-impossible")
if [ "$etat" = running/- ]; then
	ok "conteneur « client » actif (running, sans point de contrôle interne)"
else
	ko "conteneur « client » : « running/- » attendu, « ${etat} » lu (docker compose ps --all, docker compose logs)"
fi

conteneur=$(docker compose ps --all --quiet client 2>/dev/null | head -n 1 || true)
if [ -n "$conteneur" ]; then
	reseau=$(docker inspect --format '{{.HostConfig.NetworkMode}}' "$conteneur" 2>/dev/null || true)
	redemarrage=$(docker inspect --format '{{.HostConfig.RestartPolicy.Name}}' "$conteneur" 2>/dev/null || true)
	image=$(docker inspect --format '{{.Config.Image}}' "$conteneur" 2>/dev/null || true)
else
	reseau=""
	redemarrage=""
	image=""
fi
controle "conteneur en réseau de l'hôte (aucun port publié)" "host" "${reseau:-absent}"
controle "redémarrage du conteneur" "unless-stopped" "${redemarrage:-absent}"
controle "image du client NetBird" "netbirdio/netbird:0.85.0" "${image:-absent}"

# --- Connexion et tunnel ---------------------------------------------------------
# « netbird status », en JSON : ses trois services sont-ils rendus — gestion et
# signal connectés, au moins un relais disponible ? (champs en minuscules)
services=$(docker compose exec -T client netbird status --json 2>/dev/null </dev/null | python3 -c '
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
controle "appareil : gestion, signal, relais rendus" "oui oui oui" "$services"

tunnel=$(ip -4 -o addr show dev wt0 2>/dev/null | awk '{print $4}' | head -n 1)
if [[ $tunnel =~ ^100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\. ]]; then
	ok "tunnel monté dans la VM : ${tunnel} sur wt0"
else
	ko "tunnel wt0 sans adresse NetBird (lu : ${tunnel:-aucune})"
fi

# Les ressources des réseaux NetBird (setup-key.sh, pile « vpn ») sont routées
# par le tunnel : l'appareil a reçu les réseaux et son pair de routage est en
# ligne. La route prise pour chaque adresse est lue dans le noyau (« ip route
# get » suit les règles de routage de NetBird).
route_vers() {
	ip -4 route get "$1" 2>/dev/null | head -n 1 | /usr/bin/grep -q 'dev wt0'
}
for cible in "$(fidfh_ip vpn) : la porte (HTTPS et DNS des noms internes)" \
	"$(fidfh_ip frappe-int) : le SFU de la visio interne" \
	"$(fidfh_ip vpn | sed 's/\.[0-9]*$//').1 : l hôte Proxmox"; do
	adresse=${cible%% *}
	if route_vers "$adresse"; then
		ok "ressource du VPN routée par le tunnel : ${cible#* : }"
	else
		ko "ressource du VPN non routée par le tunnel : ${cible#* : } (${adresse} ; réseaux et pair de routage : setup-key.sh de la pile « vpn »)"
	fi
done

# --- Navigateurs de la batterie (profil « navigateur ») -----------------------------
# L'image est là, le paquet Python s'y importe à la version de l'image, un
# Chromium se lance puis se ferme ; la table fidfh_nat porte la règle qui
# conduit le média des navigateurs au SFU de la visio, et le réseau des
# navigateurs a son sous-réseau fixe — celui que vise la traduction.
version=$(sed -n 's|^[[:space:]]*image: mcr.microsoft.com/playwright/python:v\([0-9.]*\)-.*|\1|p' compose.yaml | head -n 1)
if [ -n "$version" ] && [ -n "$(docker image inspect --format '{{.Id}}' "mcr.microsoft.com/playwright/python:v${version}-noble" 2>/dev/null)" ]; then
	ok "image des navigateurs présente : Playwright ${version}"
else
	ko "image des navigateurs absente (ou version illisible dans compose.yaml) : install.sh, étape 4, la tire"
fi
paquet=$(docker compose --profile navigateur run --rm -T navigateur python3 -c 'import importlib.metadata as m, playwright; print(m.version("playwright"))' </dev/null 2>/dev/null | tail -n 1 || true)
controle "paquet Python de Playwright, à la version de l image" "$version" "$paquet"
chromium=$(docker compose --profile navigateur run --rm -T navigateur python3 -c '
from playwright.sync_api import sync_playwright
with sync_playwright() as p:
	try:
		n = p.chromium.launch(channel="chromium", headless=True)
	except Exception:
		n = p.chromium.launch(headless=True)
	print("chromium " + n.version)
	n.close()
' </dev/null 2>/dev/null | tail -n 1 || true)
case "$chromium" in
chromium\ *) ok "Chromium se lance puis se ferme : ${chromium#chromium }" ;;
*) ko "Chromium ne se lance pas dans le conteneur « navigateur » (lu : ${chromium:-rien})" ;;
esac
nat=$(nft list table inet fidfh_nat 2>/dev/null || true)
if [ -n "$nat" ] \
	&& grep -q "ip saddr 10.253.253.0/24" <<<"$nat" \
	&& grep -q "ip daddr $(fidfh_ip_publique)" <<<"$nat" \
	&& grep -q "udp dport 40000-40003" <<<"$nat" \
	&& grep -q "dnat.*to $(fidfh_ip sfu):40000-40003" <<<"$nat"; then
	ok "traduction du média des navigateurs : 10.253.253.0/24 → $(fidfh_ip sfu), à l adresse publique (UDP 40000-40003, table fidfh_nat)"
else
	ko "table fidfh_nat absente ou règle de traduction incomplète (vm-hardening.sh, FIDFH_NAT du rôle poste)"
fi
controle "sous-réseau du réseau des navigateurs" "10.253.253.0/24" \
	"$(docker network inspect --format '{{(index .IPAM.Config 0).Subnet}}' fidfh-poste_navigateurs 2>/dev/null || echo absent)"

# --- Pare-feu de la VM et fichiers ---------------------------------------------------
regles=$(nft list table inet fidfh 2>/dev/null || true)
if [ -n "$regles" ]; then
	ok "pare-feu de la VM chargé (table inet fidfh)"
else
	ko "table inet fidfh absente du pare-feu de la VM : le durcissement n a pas été appliqué (role.sh, étape 2)"
fi
controle ".env : droits" "600" "$(stat -c '%a' .env 2>/dev/null || echo absent)"

echo "  hors de portée d'ici : ce que l appareil atteint dans la zone interne, et ce qu il n atteint pas — les tests I de la batterie, joués depuis cette VM"
fidfh_resume
