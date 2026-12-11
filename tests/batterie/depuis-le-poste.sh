#!/usr/bin/env bash
# shellcheck shell=bash
#
# Tests R1 (scan externe) et R2 (nom falsifié) de la batterie — DEPUIS LE
# POSTE, hors de l'hôte Proxmox. La batterie (tests/batterie/batterie.sh) les
# marque « MANUEL » : un scan externe et un nom falsifié n'ont de sens que
# joués d'Internet, avec l'adresse réelle du poste. Python (bibliothèque
# standard), curl et openssl suffisent ; rien n'est installé.
#
#   bash tests/batterie/depuis-le-poste.sh
#   bash tests/batterie/depuis-le-poste.sh <fichier de résultats sur l'hôte>
#
# Sans argument : deux lignes « R1 OK|ECHEC <détail> » et « R2 OK|ECHEC
# <détail> » sur la sortie standard ; la progression va sur la sortie d'erreur.
# Avec un argument : le chemin, SUR L'HÔTE, du fichier de résultats de la
# batterie (ce que passe FIDFH_PASSE, par exemple
# /root/fidfh/logs/batterie/test/passe-<date>.txt) : les deux lignes y sont
# ajoutées au format de « noter » de la batterie, en root par SSH, sans rien
# y montrer de secret. Un test déjà noté OK dans ce fichier, ou un fichier
# complet (39 lignes), n'est pas réécrit : une passe complète compte ses 39
# lignes — R1 et R2 depuis le poste d'abord, puis la batterie sur l'hôte avec
# FIDFH_PASSE=<même fichier>. FIDFH_ENV (test par défaut) choisit le préfixe
# des noms publics. Sort en erreur si R1 ou R2 est en échec.
#
# Ce que le script prouve, et pas plus :
#   TCP — un port est ouvert si une connexion s'établit ; refusé (RST) ou
#         silencieux sinon. Le silence couvre le service muet comme le
#         pare-feu qui jette : seul le port ouvert est affirmé ;
#   UDP — un refus ICMP « port inaccessible » prouve le port fermé ; sans
#         réponse, service muet et pare-feu silencieux se confondent :
#         rien n'est affirmé (l'entrée de l'hôte est en DROP muet) ;
#   TLS — le certificat servi pour chaque nom falsifié est comparé au joker
#         attendu (*.fidfh.org) : aucun nom interne n'y doit paraître en
#         propre.

set -u
set -o pipefail

IP_PUBLIQUE=213.246.57.151
DOMAINE=fidfh.org

# Ports attendus ouverts vus d'Internet :
#   scripts/host-nat.sh : 80 et 443 en TCP (l'inverseur de la DMZ, à tous),
#   443 en UDP (HTTP/3) et 40000-40003 en UDP (flux média de la visio) ;
#   scripts/pve.sh : 22 (SSH), 3128 (proxy des consoles SPICE) et 8006
#   (console Proxmox) en TCP, à l'adresse d'administration seule. Ce poste
#   la porte : ils peuvent répondre d'ici, pas du reste d'Internet.
TCP_TOUS=(80 443)
TCP_ADMIN=(22 3128 8006)
UDP_PUBLIES=(443 40000 40001 40002 40003)
UDP_INTERDITES=(3478 51820)

FIDFH_ENV=${FIDFH_ENV:-test}
case "$FIDFH_ENV" in
test) PREFIXE=test- ;;
prod) PREFIXE="" ;;
*) echo "ERREUR : FIDFH_ENV vaut « test » ou « prod » (lu : $FIDFH_ENV)" >&2; exit 1 ;;
esac
# Noms de R2 : un inventé sous le domaine et un hors du domaine (à refuser),
# les noms internes, sans enregistrement public (à refuser), le nom public du
# VPN, à enregistrement direct (contrôle : servi, mais rien d'autre que son
# service), et un nom public légitime (contrôle : le site répond toujours).
ALEA=$(head -c 6 /dev/urandom | od -An -tx1 | tr -d ' \n')
NOM_INVENTE="essai-$ALEA.$DOMAINE"
NOM_HORS_DOMAINE="essai-$ALEA.exemple.invalid"
NOMS_INTERNES=("${PREFIXE}suite.$DOMAINE" "${PREFIXE}intranet.$DOMAINE" "${PREFIXE}monitoring.$DOMAINE")
NOM_VPN="${PREFIXE}vpn.$DOMAINE"
NOM_LEGITIME="${PREFIXE}formations.$DOMAINE"

dire() { printf '%s\n' "$*" >&2; }

# --- R1 : scan TCP complet, puis UDP ---------------------------------------------
dire "== R1 : TCP 1-65535 depuis le poste (quelques minutes), puis UDP"
PYBIN=$(command -v python || command -v python3)
[ -n "$PYBIN" ] || { dire "ERREUR : python introuvable sur le poste"; exit 1; }
scan=$("$PYBIN" - "$IP_PUBLIQUE" <<'SCAN'
import asyncio
import socket
import sys

IP = sys.argv[1]
DELAI = 2.5
CONCURRENCE = 1000
PAQUET = 5000
UDP_PORTS = [443, 3478, 40000, 40001, 40002, 40003, 51820]

ouverts = []
refuses = 0
silencieux = 0
erreurs = 0

async def essai(port, sem):
    global refuses, silencieux, erreurs
    async with sem:
        try:
            _, ecrivain = await asyncio.wait_for(asyncio.open_connection(IP, port), DELAI)
            ouverts.append(port)
            ecrivain.close()
        except asyncio.TimeoutError:
            silencieux += 1
        except (ConnectionRefusedError, ConnectionResetError):
            refuses += 1
        except Exception:
            erreurs += 1

async def principal():
    sem = asyncio.Semaphore(CONCURRENCE)
    for debut in range(1, 65536, PAQUET):
        fin = min(debut + PAQUET, 65536)
        await asyncio.gather(*[essai(p, sem) for p in range(debut, fin)])
        print("  %d/65535 ports essayés" % fin, file=sys.stderr)

asyncio.run(principal())
print("OUVERTS " + ",".join(str(p) for p in sorted(ouverts)))
print("COMPTE refuses=%d silencieux=%d erreurs=%d" % (refuses, silencieux, erreurs))
# UDP : le refus ICMP « port inaccessible » arrive en WSAECONNRESET (Windows).
for port in UDP_PORTS:
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.settimeout(3.0)
    try:
        s.sendto(b"fidfh-sonde", (IP, port))
        try:
            s.recvfrom(2048)
            print("UDP %d REPONSE" % port)
        except ConnectionResetError:
            print("UDP %d REFUS" % port)
        except socket.timeout:
            print("UDP %d SILENCE" % port)
    finally:
        s.close()
SCAN
)
[ -n "$scan" ] || { dire "ERREUR : scan interrompu"; exit 1; }

ouverts=$(awk '$1 == "OUVERTS" { print $2 }' <<<"$scan")
refuses=$(awk '$1 == "COMPTE" { for (i = 2; i <= NF; i++) if (sub(/^refuses=/, "", $i)) print $i }' <<<"$scan")
silencieux=$(awk '$1 == "COMPTE" { for (i = 2; i <= NF; i++) if (sub(/^silencieux=/, "", $i)) print $i }' <<<"$scan")
erreurs=$(awk '$1 == "COMPTE" { for (i = 2; i <= NF; i++) if (sub(/^erreurs=/, "", $i)) print $i }' <<<"$scan")
tcp_tous=" ${TCP_TOUS[*]} "
udp_publies=" ${UDP_PUBLIES[*]} "

mauvais="" liste_ouverts="" admin_vus="" tous_vus=""
for port in ${ouverts//,/ }; do
	liste_ouverts="$liste_ouverts $port"
	case " $tcp_tous " in
	*" $port "*) tous_vus="$tous_vus $port" ;;
	*) case " ${TCP_ADMIN[*]} " in
		*" $port "*) admin_vus="$admin_vus $port" ;;
		*) mauvais="$mauvais tcp/$port-ouvert-hors-attente" ;;
		esac ;;
	esac
done
for port in "${TCP_TOUS[@]}"; do
	case " $tous_vus " in
	*" $port "*) ;;
	*) mauvais="$mauvais tcp/$port-absent" ;;
	esac
done

udp_reponse="" udp_refus="" udp_silence=""
for port in "${UDP_PUBLIES[@]}" "${UDP_INTERDITES[@]}"; do
	etat_udp=$(awk -v p="$port" '$1 == "UDP" && $2 == p { print $3 }' <<<"$scan")
	case "$etat_udp" in
	REPONSE)
		udp_reponse="$udp_reponse $port"
		case " $udp_publies " in *" $port "*) ;; *) mauvais="$mauvais udp/$port-repond" ;; esac
		;;
	REFUS)
		udp_refus="$udp_refus $port"
		case " $udp_publies " in *" $port "*) mauvais="$mauvais udp/$port-refuse" ;; esac
		;;
	*) udp_silence="$udp_silence $port" ;;
	esac
done
[ "${erreurs:-0}" = 0 ] || mauvais="$mauvais $erreurs-sondes-en-erreur"

partie_admin=""
if [ -n "$admin_vus" ]; then
	liste_admin="${admin_vus// /,}"
	partie_admin=" ; ${liste_admin#,} à l'adresse d'administration du poste"
fi
partie_udp="réponses :${udp_reponse:-aucune}, refus ICMP :${udp_refus:-aucun} — le silence n'accrédite rien (pare-feu muet)"
if [ -n "$mauvais" ]; then
	etat_R1=ECHEC
	detail_R1="hors attente :$mauvais — TCP ouverts :$liste_ouverts ($(IFS=,; echo "${TCP_TOUS[*]}") à tous) ; $refuses refusés, $silencieux silencieux ; UDP ($(IFS=,; echo "${UDP_PUBLIES[*]}"), $(IFS=,; echo "${UDP_INTERDITES[*]}")) : $partie_udp"
else
	etat_R1=OK
	detail_R1="TCP 1-65535 : ouverts :$liste_ouverts — $(IFS=,; echo "${TCP_TOUS[*]}") à tous$partie_admin ; $refuses refusés, $silencieux silencieux ; UDP ($(IFS=,; echo "${UDP_PUBLIES[*]}"), $(IFS=,; echo "${UDP_INTERDITES[*]}")) : $partie_udp"
fi

# --- R2 : nom falsifié -------------------------------------------------------------
dire "== R2 : l'IP seule, noms falsifiés, nom légitime"

# cert_conforme NOM : le certificat servi pour ce SNI. « oui » : joker
# *.fidfh.org sans nom interne en propre ; « absent » : poignée de main
# refusée, rien n'est servi ; « non » : autre chose — nom interne ou inconnu.
cert_conforme() {
	local cert interne
	cert=$(echo | openssl s_client -connect "$IP_PUBLIQUE:443" -servername "$1" 2>/dev/null |
		openssl x509 -noout -subject -ext subjectAltName 2>/dev/null | tr '\n' ' ')
	case "$cert" in
	"") echo absent ;;
	*.fidfh.org*)
		for interne in "${NOMS_INTERNES[@]}"; do
			case "$cert" in *"DNS:$interne"* | *"CN=$interne"*) echo non; return ;; esac
		done
		echo oui
		;;
	*) echo non ;;
	esac
}

# refus_nom NOM : le nom falsifié est-il refusé ? Oui si la réponse est une
# poignée de main refusée (000) ou un refus sans page (403, 404 vide), avec un
# certificat conforme. Rend « refuse-<code>-cert-<état> » ou « non-<raison> ».
refus_nom() {
	local nom=$1 code corps cert
	code=$(curl -sk -o /dev/null -m 15 -w '%{http_code}' --resolve "$nom:443:$IP_PUBLIQUE" "https://$nom/")
	case "$code" in
	000 | 403 | 404) ;;
	*) echo "non-code-$code"; return ;;
	esac
	corps=$(curl -sk -m 15 --resolve "$nom:443:$IP_PUBLIQUE" "https://$nom/" | head -c 300)
	case "$corps" in
	*"<html"* | *"<!DOCTYPE"*) echo "non-page-$code"; return ;;
	esac
	cert=$(cert_conforme "$nom")
	case "$cert" in
	oui | absent) echo "refuse-$code-cert-$cert" ;;
	*) echo "non-cert-$code" ;;
	esac
}

r2_mauvais="" refuses_R2=""
for nom in "${NOMS_INTERNES[@]}" "$NOM_INVENTE" "$NOM_HORS_DOMAINE"; do
	resultat=$(refus_nom "$nom")
	case "$resultat" in
	refuse-*) refuses_R2="$refuses_R2 $nom" ;;
	*) r2_mauvais="$r2_mauvais $nom:$resultat" ;;
	esac
done

# L'IP seule, sans nom : rien à servir (poignée de main refusée, ou refus vide).
code_ip=$(curl -sk -o /dev/null -m 15 -w '%{http_code}' "https://$IP_PUBLIQUE/")
case "$code_ip" in
[23]??) r2_mauvais="$r2_mauvais ip-seule:$code_ip" ;;
esac

# Le nom public du VPN : servi de partout (à enregistrement direct), mais
# jamais autre chose que son service, et jamais un certificat d'un nom interne.
code_vpn=$(curl -sk -o /dev/null -m 15 -w '%{http_code}' --resolve "$NOM_VPN:443:$IP_PUBLIQUE" "https://$NOM_VPN/")
cert_vpn=$(cert_conforme "$NOM_VPN")
case "$cert_vpn" in
oui | absent) ;;
*) r2_mauvais="$r2_mauvais $NOM_VPN-cert:$cert_vpn" ;;
esac
case "$code_vpn" in
000) r2_mauvais="$r2_mauvais $NOM_VPN-sans-reponse" ;;
esac

# Le nom légitime : en direct, l'hôte répond (403 hors de Cloudflare, conforme
# au Caddyfile) ; par son chemin normal, via Cloudflare, le site sert.
code_direct=$(curl -sk -o /dev/null -m 15 -w '%{http_code}' --resolve "$NOM_LEGITIME:443:$IP_PUBLIQUE" "https://$NOM_LEGITIME/")
code_dns=$(curl -sk -o /dev/null -m 15 -w '%{http_code}' "https://$NOM_LEGITIME/")
case "$code_dns" in
[23]??) ;;
*) r2_mauvais="$r2_mauvais $NOM_LEGITIME-via-Cloudflare:$code_dns" ;;
esac
case "$code_direct" in
000 | 5??) r2_mauvais="$r2_mauvais $NOM_LEGITIME-direct:$code_direct" ;;
esac
case "$code_direct" in
403) texte_direct="403 (refus hors de Cloudflare, conforme au Caddyfile)" ;;
*) texte_direct="code $code_direct" ;;
esac

partie_R2="IP seule : $code_ip ; refusés :${refuses_R2:- aucun} (joker *.fidfh.org seul en certificat) ; $NOM_VPN : $code_vpn (nom public du VPN, servi de partout) ; $NOM_LEGITIME : $texte_direct en direct, $code_dns via Cloudflare"
if [ -n "$r2_mauvais" ]; then
	etat_R2=ECHEC
	detail_R2="hors attente :$r2_mauvais — $partie_R2"
else
	etat_R2=OK
	detail_R2="$partie_R2"
fi

# --- Résultats --------------------------------------------------------------------
printf '%-4s %-7s %s\n' "R1" "$etat_R1" "$detail_R1"
printf '%-4s %-7s %s\n' "R2" "$etat_R2" "$detail_R2"

if [ $# -ge 1 ]; then
	fichier=$1
	hote=${FIDFH_HOTE:-bastien@$IP_PUBLIQUE}
	# La clé du poste : même variable et même défaut que
	# scripts/prod-depuis-le-poste.sh (FIDFH_CLE_SSH).
	ssh_base=(-i "${FIDFH_CLE_SSH:-$HOME/.ssh/fidfh_ed25519}" -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=15 -o ServerAliveInterval=30)
	chemin_q=$(printf '%q' "$fichier")
	if ! ssh "${ssh_base[@]}" "$hote" "sudo -n test -f $chemin_q"; then
		dire "ERREUR : fichier absent sur l'hôte : $fichier (créé par la batterie, FIDFH_PASSE)"
		exit 1
	fi
	lignes=$(ssh "${ssh_base[@]}" "$hote" "sudo -n grep -c '' $chemin_q" 2>/dev/null) || lignes=0
	r1_deja=$(ssh "${ssh_base[@]}" "$hote" "sudo -n grep -h -c -E '^R1 +OK' $chemin_q" 2>/dev/null) || r1_deja=0
	r2_deja=$(ssh "${ssh_base[@]}" "$hote" "sudo -n grep -h -c -E '^R2 +OK' $chemin_q" 2>/dev/null) || r2_deja=0
	if [ "${r1_deja:-0}" -ge 1 ] || [ "${r2_deja:-0}" -ge 1 ]; then
		dire "R1 ou R2 déjà noté OK dans $fichier : rien n'est ajouté (une passe compte ses 39 lignes)"
	elif [ "${lignes:-0}" -ge 39 ]; then
		dire "$fichier compte déjà $lignes lignes (passe complète) : rien n'est ajouté"
	elif printf '%-4s %-7s %s\n' "R1" "$etat_R1" "$detail_R1" "R2" "$etat_R2" "$detail_R2" |
		ssh "${ssh_base[@]}" "$hote" "sudo -n tee -a $chemin_q >/dev/null"; then
		dire "R1 et R2 ajoutés à $fichier sur l'hôte"
	else
		dire "ERREUR : ajout impossible dans $fichier sur l'hôte"
		exit 1
	fi
fi

[ "$etat_R1" = OK ] && [ "$etat_R2" = OK ]
