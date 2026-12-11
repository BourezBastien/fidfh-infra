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
#   pare-feu de la VM chargé (table inet fidfh) ; .env en 0600.
#
# Ce qu'aucun contrôle d'ici ne prouve : ce que l'appareil atteint
# réellement, et ce qui lui est refusé. Les tests I de la batterie
# (tests/batterie/interne.sh) l'éprouvent depuis cette VM.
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
