#!/usr/bin/env bash
#
# SFU de la visio Frappe Suite Meet — contrôles de la pile, exécutés en root
# DANS la VM par scripts/role.sh, après install.sh. Rien n'est modifié.
#
# Un ok ou un ko par contrôle, puis fidfh_resume (sort en erreur si un
# contrôle a échoué) :
#   conteneur actif et sain, en réseau de l'hôte, image épinglée ;
#   écoutes sur l'adresse de la VM : TCP 3000 (signalisation), UDP 40000 à
#   40003 (média, un port par worker) ;
#   HTTP : /health répond 200, /metrics est fermé ;
#   pare-feu de la VM : TCP 3000 ouvert à l'inverseur de proxy de la zone (DMZ
#   ou VPN), UDP 40000-40003 ouvert — à tous en zone DMZ, aux pairs du VPN en
#   zone interne ;
#   tampon de réception UDP du noyau (net.core.rmem_max) ;
#   .env et fichier des secrets partagés : 0600, secret exporté identique.
#
# Deux emplacements (rôle « sfu » en DMZ, rôle « frappe-int » en zone interne),
# lus dans FIDFH_ROLE : seules diffèrent l'adresse annoncée aux navigateurs et
# les sources attendues au pare-feu.
#
# Ce qu'aucun contrôle d'ici ne prouve : la joignabilité du port 3000 depuis
# l'inverseur, celle de l'UDP depuis Internet (traduction de l'hôte Proxmox) ou
# depuis les pairs du VPN, et la visio elle-même. Ils s'éprouvent depuis
# l'inverseur et un navigateur.
#
# Aucun secret ne s'affiche.

set -euo pipefail

# role.sh lance ce script par son chemin, sans changer de répertoire : on se
# place dans le dossier de la pile, celui du .env et du compose.yaml.
cd "$(dirname "${BASH_SOURCE[0]}")" || exit 1
. /opt/fidfh/common/lib.sh

etape "Contrôles du SFU de la visio (rôle ${FIDFH_ROLE:-?})"

if [ "$FIDFH_ROLE" = frappe-int ]; then
	INTERNE=1
	inverseur=$(fidfh_ip vpn)
else
	INTERNE=0
	inverseur=$(fidfh_ip proxy)
fi
adresse_vm=$(env_get FIDFH_IP)
[ -n "$adresse_vm" ] || die ".env n'a pas de FIDFH_IP : lancer install.sh d'abord"
[ "$adresse_vm" = "$(fidfh_ip "$FIDFH_ROLE")" ] ||
	die "FIDFH_IP vaut ${adresse_vm}, l'adresse du rôle ${FIDFH_ROLE} est $(fidfh_ip "$FIDFH_ROLE") : relancer install.sh"
annonce=$(env_get WEBRTC_ANNOUNCED_IP)
secret=$(env_get SFU_SECRET)

# ecoute tcp|udp PORT : réussit si la VM écoute sur adresse_vm:PORT. Vrai en
# réseau de l'hôte : les sockets du conteneur sont ceux de la VM.
ecoute() {
	local sortie
	case "$1" in
	tcp) sortie=$(ss -H -ltn) ;;
	udp) sortie=$(ss -H -lun) ;;
	*) return 2 ;;
	esac
	awk '{print $4}' <<< "$sortie" | /usr/bin/grep -qx "${adresse_vm}:$2"
}

# --- Conteneur ------------------------------------------------------------------
# Même lecture que wait_healthy (lib.sh) : champs State et Health de Compose.
etat=$(compose_ps | python3 -c '
import json, sys
bruts = sys.stdin.read().strip()
try:
	donnees = json.loads(bruts)
	if isinstance(donnees, dict):
		donnees = [donnees]
except json.JSONDecodeError:
	donnees = [json.loads(ligne) for ligne in bruts.splitlines() if ligne.strip()]
trouves = [c for c in donnees if c.get("Service") == "sfu"]
print("absent" if not trouves else "%s/%s" % (trouves[0].get("State"), trouves[0].get("Health") or "-"))
' 2>/dev/null || echo "lecture-impossible")
if [ "$etat" = "running/healthy" ]; then
	ok "conteneur « sfu » actif et sain (running/healthy)"
else
	ko "conteneur « sfu » : « running/healthy » attendu, « ${etat} » lu (docker compose ps --all, docker compose logs)"
fi

conteneur=$(docker compose ps --all --quiet sfu 2>/dev/null | head -n 1 || true)
if [ -n "$conteneur" ]; then
	reseau=$(docker inspect --format '{{.HostConfig.NetworkMode}}' "$conteneur" 2>/dev/null || true)
	redemarrage=$(docker inspect --format '{{.HostConfig.RestartPolicy.Name}}' "$conteneur" 2>/dev/null || true)
	image=$(docker inspect --format '{{.Config.Image}}' "$conteneur" 2>/dev/null || true)
else
	reseau=""
	redemarrage=""
	image=""
fi
if [ "$reseau" = "host" ]; then
	ok "conteneur en réseau de l'hôte : aucun port publié par Docker, sockets visibles dans la VM"
else
	ko "conteneur hors réseau de l'hôte (lu : « ${reseau} ») : le média n'arrive pas (compose.yaml, network_mode)"
fi
if [ "$redemarrage" = "unless-stopped" ]; then
	ok "redémarrage du conteneur : unless-stopped"
else
	ko "politique de redémarrage « ${redemarrage} », unless-stopped attendu (compose.yaml, restart)"
fi
# Un tag court du workflow du dépôt, et l'empreinte : un tag seul est
# réécrivible (compose.yaml).
if [[ $image =~ ^ghcr\.io/frappe/suite/meet-sfu-server(:[0-9a-f]{7})?@sha256:[0-9a-f]{64}$ ]]; then
	ok "image épinglée par tag et empreinte (${image#ghcr.io/frappe/suite/meet-sfu-server})"
else
	ko "image non épinglée par empreinte, lue : « ${image} » (attendu …:[0-9a-f]{7}@sha256:…)"
fi

# --- Écoutes sur l'adresse de la VM ----------------------------------------------
if ecoute tcp 3000; then
	ok "TCP ${adresse_vm}:3000 en écoute (signalisation)"
else
	ko "rien n'écoute en TCP sur ${adresse_vm}:3000 (compose.yaml : HOST et FIDFH_IP)"
fi
manquants=""
for port in 40000 40001 40002 40003; do
	ecoute udp "$port" || manquants="${manquants} ${port}"
done
if [ -z "$manquants" ]; then
	ok "UDP ${adresse_vm}:40000 à 40003 en écoute (un port par worker mediasoup)"
else
	ko "pas d'écoute UDP sur ${adresse_vm} pour :${manquants} (compose.yaml : WEBRTC_LISTEN_IP, MEDIASOUP_NUM_WORKERS)"
fi

# --- HTTP -----------------------------------------------------------------------
code=$(code_http "http://${adresse_vm}:3000/health")
if [ "$code" = 200 ]; then
	ok "GET /health répond 200"
else
	ko "GET /health répond « ${code} » au lieu de 200"
fi
code=$(code_http "http://${adresse_vm}:3000/metrics")
if [ "$code" = 404 ]; then
	ok "GET /metrics est fermé (404 : aucun jeton de métriques)"
else
	ko "GET /metrics répond « ${code} » au lieu de 404 : les métriques sont exposées"
fi

# --- Réglages de la VM, faits par le durcissement (scripts/vm-hardening.sh) -------
# En réseau de l'hôte, le trafic du SFU arrive dans la chaîne « input » du
# pare-feu de la VM. Les règles ont la forme « ip saddr <source> <règle> accept ».
regles=$(nft list table inet fidfh 2>/dev/null || true)
if [ -n "$regles" ]; then
	ok "pare-feu de la VM chargé (table inet fidfh)"
else
	ko "table inet fidfh absente du pare-feu de la VM : le durcissement n'a pas été appliqué (role.sh, étape 2)"
fi
if /usr/bin/grep -Eq 'tcp dport 3000 accept' <<< "$regles"; then
	ok "pare-feu : TCP 3000 ouvert en entrée (signalisation, depuis l'inverseur ${inverseur})"
else
	ko "pare-feu : TCP 3000 fermé en entrée, l'inverseur ne joint pas le SFU. Ouvrir « 3000@${inverseur}/32 » dans fidfh_input_tcp (rôle $FIDFH_ROLE, stacks/common/lib.sh), puis relancer role.sh $FIDFH_ROLE"
fi
if /usr/bin/grep -Eq 'udp dport 40000-40003 accept' <<< "$regles"; then
	if [ "$INTERNE" = 1 ]; then
		ok "pare-feu : UDP 40000-40003 ouvert en entrée (média, depuis les pairs du VPN et la VM du VPN)"
	else
		ok "pare-feu : UDP 40000-40003 ouvert en entrée (média, depuis tous)"
	fi
else
	if [ "$INTERNE" = 1 ]; then
		ko "pare-feu : UDP 40000-40003 fermé en entrée, aucun média n'entrera. Ouvrir « 40000-40003@100.64.0.0/10 40000-40003@$(fidfh_ip vpn)/32 » dans fidfh_input_udp (rôle frappe-int, stacks/common/lib.sh), puis relancer role.sh $FIDFH_ROLE"
	else
		ko "pare-feu : UDP 40000-40003 fermé en entrée, aucun média n'entrera. Ouvrir « 40000-40003@0.0.0.0/0 » dans fidfh_input_udp (rôle sfu, stacks/common/lib.sh), puis relancer role.sh $FIDFH_ROLE"
	fi
fi
# Chaque écoute UDP du SFU demande un tampon de réception de 8 Mio ; le noyau
# le plafonne à net.core.rmem_max (README du SFU, « UDP receive buffers »).
rmem=$(sysctl -n net.core.rmem_max 2>/dev/null || echo 0)
if [[ $rmem =~ ^[0-9]+$ ]] && [ "$rmem" -ge 8388608 ]; then
	ok "net.core.rmem_max = ${rmem} (8 Mio demandés par les écoutes UDP du SFU)"
else
	ko "net.core.rmem_max = ${rmem}, 8388608 attendus : à poser par le durcissement (scripts/vm-hardening.sh, /etc/sysctl.d/60-fidfh.conf), puis relancer role.sh sfu"
fi

# --- Adresse annoncée et secrets ---------------------------------------------------
if [ "$INTERNE" = 1 ]; then
	# Zone interne : le SFU annonce l'adresse de la VM ; les pairs du VPN
	# l'atteignent à travers la VM du VPN. L'adresse publique n'y servirait à
	# rien, et un navigateur qui la recevrait enverrait son flux à l'hôte.
	if [ "$annonce" = "$adresse_vm" ]; then
		ok "adresse annoncée aux navigateurs : ${annonce} (l'adresse interne de la VM, atteignable des pairs du VPN)"
	else
		ko "WEBRTC_ANNOUNCED_IP vaut « ${annonce} », l'adresse interne de la VM attendue (${adresse_vm}) : relancer install.sh"
	fi
else
	if [ -n "$annonce" ] && [ "$annonce" != "$adresse_vm" ]; then
		ok "adresse annoncée aux navigateurs : ${annonce} (UDP 40000 à 40003 traduits par l'hôte)"
	else
		ko "WEBRTC_ANNOUNCED_IP vide ou égale à l'adresse DMZ (lue : « ${annonce} ») : à corriger dans .env, puis relancer install.sh"
	fi
fi
droits=$(stat -c %a .env 2>/dev/null || echo "absent")
if [ "$droits" = 600 ]; then
	ok ".env en 0600"
else
	ko ".env : droits « ${droits} », 600 attendus"
fi
exporte=/opt/fidfh/.secrets-export.env
# Ce fichier n'existe que le temps d'une commande de machine : role.sh le
# rapporte sur l'hôte (ou la pile Suite le lit sur la même VM), puis le
# détruit (écrasé). Entre deux commandes, son absence est la règle.
if [ -e "$exporte" ]; then
	ligne=$(sed -n 's/^SFU_SECRET=//p' "$exporte" 2>/dev/null | tail -n 1 || true)
	if [ -n "$secret" ] && [ "$ligne" = "$secret" ]; then
		ok "SFU_SECRET exporté vers ${exporte}, identique à celui du .env (non affiché)"
	else
		ko "SFU_SECRET absent de ${exporte} ou différent de celui du .env : relancer install.sh"
	fi
	droits=$(stat -c %a "$exporte" 2>/dev/null || echo "absent")
	if [ "$droits" = 600 ]; then
		ok "${exporte} en 0600"
	else
		ko "${exporte} : droits « ${droits} », 600 attendus"
	fi
else
	ok "aucun fichier de relais de secrets entre deux commandes (${exporte})"
fi

if [ "$INTERNE" = 1 ]; then
	echo "  hors de portée d'ici : joignabilité de TCP ${adresse_vm}:3000 depuis l'inverseur du VPN (${inverseur}) et de l'UDP depuis un pair du VPN ; à éprouver depuis un navigateur"
else
	echo "  hors de portée d'ici : joignabilité de TCP ${adresse_vm}:3000 depuis le proxy (${inverseur}) et de l'UDP depuis Internet ; à éprouver depuis un navigateur"
fi
fidfh_resume
