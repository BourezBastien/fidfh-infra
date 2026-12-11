#!/usr/bin/env bash
#
# Pile « poste » — l'appareil de test du VPN, exécutée en root DANS la VM par
# scripts/role.sh. Idempotent : le relancer met à jour.
#
# Une machine de test seulement (stacks/common/lib.sh, fidfh_params) : un
# appareil inscrit au VPN, posé dans la DMZ — hors de la zone interne —, d'où
# la batterie joue les tests du réseau interne (tests I,
# tests/batterie/interne.sh) : ce qu'un appareil inscrit atteint, et ce qu'un
# appareil quelconque n'atteint pas.
#
#   1. .env : nom public du VPN, proxy de la DMZ, nom de l'appareil ; la clé de
#      mise en route vient de /opt/fidfh/.secrets.env, où role.sh l'a apportée
#      (le fichier « pour-poste » de la pile « vpn » : sa clé « fidfh », pour
#      les appareils de test) ;
#   2. le fichier hosts du conteneur : le nom public du VPN mène au proxy de
#      la DMZ, comme pour le pair de routage de la pile « vpn » ;
#   3. le conteneur du client NetBird, puis l'attente de sa connexion
#      (gestion, signal, relais) ;
#   4. les navigateurs automatisés de la batterie (profil « navigateur ») :
#      l'image officielle de Playwright, et le paquet Python qu'elle ne porte
#      pas, installé une fois dans un volume.
#
# Ce que cette pile ne fait pas : elle n'ouvre aucun port (durcissement de la
# VM, scripts/vm-hardening.sh) et ne règle rien dans NetBird — les réseaux et
# les politiques viennent de la pile « vpn » (setup-key.sh). check.sh contrôle
# ce qui est visible d'ici ; la batterie éprouve le reste depuis cette VM : les
# tests I (réseau interne) et V (visio : deux navigateurs, une réunion).
#
# Aucun secret ne s'affiche : la clé de mise en route reste dans le .env
# (0600), et le journal du conteneur, s'il est montré, la masque.

set -euo pipefail
# Les fichiers créés ensuite — le .env et ses copies temporaires — ne sont
# lisibles que de root.
umask 077

# role.sh lance ce script par son chemin, sans changer de répertoire : on se
# place dans le dossier de la pile, celui du .env et du compose.yaml.
cd "$(dirname "${BASH_SOURCE[0]}")" || exit 1
. /opt/fidfh/common/lib.sh

etape "Appareil de test du VPN ($(basename "$PWD"))"
[ "$(id -u)" = 0 ] || die "à lancer en root dans la VM"
command -v docker >/dev/null 2>&1 || die "Docker manque : role.sh installe les briques communes avant la pile"
[ "$FIDFH_ENV" = test ] || die "la pile « poste » n existe qu en test (stacks/common/lib.sh : rôle de test)"

# --- 1. .env -------------------------------------------------------------------
etape ".env : nom public du VPN, proxy de la DMZ, nom de l appareil"
env_init
NETBIRD_DOMAIN=$(fidfh_fqdn vpn)
env_set NETBIRD_DOMAIN "$NETBIRD_DOMAIN"
env_set DMZ_PROXY_IP "$(fidfh_ip proxy)"
env_set NETBIRD_HOSTNAME "${FIDFH_PREFIX}poste-batterie"
ok "nom public du VPN : ${NETBIRD_DOMAIN} ; appareil : ${FIDFH_PREFIX}poste-batterie"

# La clé de mise en route : apportée par role.sh (le fichier « pour-poste » de
# la pile « vpn »), rangée dans le .env de la pile, jamais affichée.
fidfh_secrets_partages
cle=${NETBIRD_SETUP_KEY:-}
[ -n "$cle" ] ||
	die "clé de mise en route absente de /opt/fidfh/.secrets.env : lancer d abord le rôle vpn (il l exporte pour cette machine), puis de nouveau celui-ci"
env_set NETBIRD_SETUP_KEY "$cle"
unset NETBIRD_SETUP_KEY
ok "clé de mise en route rangée dans .env (0600, non affichée)"

# --- 2. Fichiers du conteneur -----------------------------------------------------
# Son fichier hosts, monté par compose.yaml : le nom public du VPN mène au proxy
# de la DMZ, sans dépendre d'un DNS public ni d'un retour NAT. Le reste des
# noms (le STUN de NetBird) va aux résolveurs que le conteneur tient de la VM.
mkdir -p conf
printf '127.0.0.1 localhost\n::1 localhost\n%s %s\n' "$(env_get DMZ_PROXY_IP)" "$NETBIRD_DOMAIN" > conf/hosts
# Le client a besoin du périphérique tun et partage avec le démon Docker le
# verrou d'iptables. Ce verrou vit sur tmpfs : au démarrage de la VM, Docker
# relance le conteneur avant qu'il n'existe — et le crée en répertoire, ce qui
# casse son montage pour de bon (vu au rodage le 2026-12-11 : conteneur sorti
# en 127 après un redémarrage). Le fichier est donc exigé avant Docker
# (tmpfiles, joué par sysinit, dont Docker dépend), et réparé ici s'il a déjà
# été créé autrement qu'en fichier.
modprobe tun 2>/dev/null || true
echo tun > /etc/modules-load.d/fidfh-tun.conf
[ -f /run/xtables.lock ] || { rm -rf /run/xtables.lock; : > /run/xtables.lock; }
printf 'f /run/xtables.lock 0600 root root -\n' > /etc/tmpfiles.d/fidfh-xtables.conf
systemd-tmpfiles --create /etc/tmpfiles.d/fidfh-xtables.conf
ok "fichier hosts du conteneur écrit : ${NETBIRD_DOMAIN} → $(env_get DMZ_PROXY_IP) (le proxy de la DMZ)"

# --- 3. Conteneur -----------------------------------------------------------------
etape "Conteneur du client NetBird"
compose_up
# tunnel_pret : la sortie JSON de « netbird status », dans le conteneur, dit
# ses trois services rendus : gestion et signal connectés, au moins un relais
# disponible (champs en minuscules : management, signal, relais).
tunnel_pret() {
	docker compose exec -T client netbird status --json 2>/dev/null </dev/null | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except ValueError:
    sys.exit(1)
ok = d.get("management", {}).get("connected") is True and d.get("signal", {}).get("connected") is True \
    and (d.get("relays") or {}).get("available", 0) >= 1
sys.exit(0 if ok else 1)
'
}
n=0
until tunnel_pret; do
	n=$((n + 1))
	if [ "$n" -ge 24 ]; then
		# La clé ne passe pas dans un journal : le peu qu'un message en dirait
		# est masqué.
		docker compose logs --tail 30 client 2>&1 | sed "s|${cle}|<clé>|g" >&2 || true
		die "l appareil n est pas connecté après 120 s (docker compose logs client)"
	fi
	sleep 5
done
unset cle
ok "appareil inscrit et connecté (gestion, signal, relais) : $(env_get NETBIRD_HOSTNAME)"

# --- 4. Navigateurs automatisés ------------------------------------------------------
# Le profil « navigateur » de compose.yaml : l'image officielle de Playwright,
# qui porte Chromium mais pas le paquet Python. Celui-ci s'installe une fois,
# dans un volume, à la version de l'image (une autre ne trouverait pas ses
# navigateurs). Le conteneur ne tourne qu'à la demande de la batterie.
etape "Navigateurs automatisés de la batterie (profil « navigateur »)"
PLAYWRIGHT_VERSION=$(sed -n 's|^[[:space:]]*image: mcr.microsoft.com/playwright/python:v\([0-9.]*\)-.*|\1|p' compose.yaml | head -n 1)
[ -n "$PLAYWRIGHT_VERSION" ] || die "version de Playwright introuvable dans compose.yaml (image du service « navigateur »)"
docker compose --profile navigateur pull --quiet navigateur 2>/dev/null || docker compose --profile navigateur pull navigateur
# navigateur_pret : le paquet Python de Playwright s'y importe, à la version de
# l'image.
navigateur_pret() {
	docker compose --profile navigateur run --rm -T navigateur python3 -c 'import importlib.metadata as m, playwright; print(m.version("playwright"))' </dev/null 2>/dev/null | tail -n 1 | /usr/bin/grep -qx "$PLAYWRIGHT_VERSION"
}
if ! navigateur_pret; then
	docker compose --profile navigateur run --rm -T navigateur python3 -m pip install --user --no-cache-dir --disable-pip-version-check "playwright==$PLAYWRIGHT_VERSION" </dev/null
fi
navigateur_pret || die "paquet Python de Playwright ${PLAYWRIGHT_VERSION} non importable dans le conteneur « navigateur » (docker compose --profile navigateur run --rm navigateur python3 -m pip install …)"
ok "navigateurs prêts : Playwright ${PLAYWRIGHT_VERSION}, Chromium à caméra et microphone factices"
echo "  hors de portée d'ici : ce que deux navigateurs y échangent — les tests V de la batterie (tests/batterie), joués depuis cette VM"
echo "  hors de portée d'ici : ce que l appareil atteint dans la zone interne, et ce qu il n atteint pas — les tests I de la batterie (tests/batterie/interne.sh), joués depuis cette VM"
fidfh_resume
