#!/usr/bin/env bash
#
# SFU de la visio Frappe Suite Meet — installation de la pile, exécutée en
# root DANS la VM par scripts/role.sh. Idempotent : le relancer met à jour.
#
#   1. .env : adresse de la VM (table de stacks/common/lib.sh) et secret
#      partagé, tiré au hasard s'il est vide ;
#   2. le secret part pour les autres piles : /opt/fidfh/.secrets-export.env,
#      que role.sh rapporte sur l'hôte puis apporte à la pile Frappe
#      (fidfh_secrets_partages) ;
#   3. le conteneur du SFU, puis l'attente de son point de contrôle.
#
# Ce que cette pile ne fait pas, et qui relève du durcissement de la VM
# (scripts/vm-hardening.sh, réglages de stacks/common/lib.sh) : elle n'ouvre
# aucun port du pare-feu et ne touche à aucun réglage noyau. check.sh contrôle
# les deux.
#
# Aucun secret ne s'affiche : le secret partagé s'écrit dans un fichier 0600.

set -euo pipefail
# Les fichiers créés ensuite — le .env, ses copies temporaires, le fichier des
# secrets partagés — ne sont lisibles que de root.
umask 077

# role.sh lance ce script par son chemin, sans changer de répertoire : on se
# place dans le dossier de la pile, celui du .env et du compose.yaml.
cd "$(dirname "${BASH_SOURCE[0]}")" || exit 1
. /opt/fidfh/common/lib.sh

etape "SFU de la visio ($(basename "$PWD"))"
[ "$(id -u)" = 0 ] || die "à lancer en root dans la VM"
command -v docker >/dev/null 2>&1 || die "Docker manque : role.sh installe les briques communes avant la pile"

# --- 1. .env -------------------------------------------------------------------
etape ".env : adresse de la VM et secret partagé"
env_init
adresse_vm=$(fidfh_ip sfu)
env_set FIDFH_IP "$adresse_vm"

# Le SFU lie ses sockets sur cette adresse (WEBRTC_LISTEN_IP et HOST, dans
# compose.yaml) : la VM doit la porter, sinon il refuse de démarrer.
interfaces=$(ip -4 -o addr show)
if ! /usr/bin/grep -qF " inet ${adresse_vm}/" <<< "$interfaces"; then
	die "la VM ne porte pas ${adresse_vm}, l'adresse du rôle sfu dans stacks/common/lib.sh (adresses vues : $(awk '{print $4}' <<< "$interfaces" | tr '\n' ' '))"
fi
ok "adresse de la VM dans la DMZ : ${adresse_vm}"

# L'adresse publique où les navigateurs envoient leur flux. Une adresse privée
# ne servirait qu'à la DMZ : c'est l'erreur la plus simple à commettre.
annonce=$(env_get WEBRTC_ANNOUNCED_IP)
if [[ ! $annonce =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
	die "WEBRTC_ANNOUNCED_IP doit être une adresse IPv4, lue : « ${annonce} ». C'est l'adresse publique vers laquelle l'hôte Proxmox traduit les ports UDP 40000 à 40003 (voir .env.example)."
fi
if [ "$annonce" = "$adresse_vm" ]; then
	die "WEBRTC_ANNOUNCED_IP vaut l'adresse DMZ de la VM (${adresse_vm}) : hors de la DMZ, personne ne l'atteint. Il faut l'adresse publique de traduction (voir .env.example)."
fi
ok "adresse annoncée aux navigateurs (média UDP 40000 à 40003) : ${annonce}"

env_secret SFU_SECRET
[ -n "$(env_get SFU_SECRET)" ] || die "SFU_SECRET est resté vide dans .env"
ok "secret partagé SFU_SECRET présent dans .env (0600, non affiché)"

# --- 2. Secret partagé ---------------------------------------------------------
etape "Secret partagé pour les autres piles"
# La pile Frappe signe avec la même valeur les jetons des participants
# (« sfu_secret » du site Suite). role.sh rapporte ce fichier sur l'hôte puis
# l'apporte aux autres piles dans /opt/fidfh/.secrets.env. La source de vérité
# reste le .env de cette pile : chaque passage exporte sa valeur.
fichier=/opt/fidfh/.secrets-export.env
touch "$fichier"
chmod 600 "$fichier"
# Les autres lignes sont gardées ; les nôtres et les lignes vides repartent.
awk '!/^SFU_SECRET=/ && NF' "$fichier" > "${fichier}.nouveau"
# Un retour à la ligne sépare notre ligne du fichier qui serait apporté avant
# le nôtre et ne terminerait pas par un : sinon, la concaténation des fichiers
# (role.sh, étape des secrets) collerait deux variables sur une seule ligne.
if [ -s "${fichier}.nouveau" ]; then printf '\n' >> "${fichier}.nouveau"; fi
printf 'SFU_SECRET=%s\n' "$(env_get SFU_SECRET)" >> "${fichier}.nouveau"
mv "${fichier}.nouveau" "$fichier"
chmod 600 "$fichier"
ok "SFU_SECRET exporté vers ${fichier} (0600) : la pile Frappe le reçoit à son prochain passage"

# --- 3. Conteneur --------------------------------------------------------------
etape "Conteneur du SFU"
# compose_up vient de lib.sh. Si la bibliothèque ne la fournit pas encore,
# même effet : Compose tire l'image à son empreinte et crée le conteneur.
if declare -F compose_up >/dev/null; then
	compose_up
else
	docker compose up -d
fi

wait_healthy 300 || { docker compose logs --tail 40 >&2; die "le SFU ne devient pas sain en 300 s (journal ci-dessus)"; }
code=$(code_http "http://${adresse_vm}:3000/health")
[ "$code" = 200 ] || { docker compose logs --tail 40 >&2; die "GET /health répond « ${code} » au lieu de 200 (journal ci-dessus)"; }
ok "SFU sain : http://${adresse_vm}:3000/health répond 200"

echo "  média : UDP 40000 à 40003, écoutés sur ${adresse_vm}, à traduire depuis ${annonce} (en-tête de compose.yaml)"
echo "  suite : role.sh frappe apporte SFU_SECRET à la pile Frappe (stacks/frappe/SUITE-MEET.md)"
fidfh_resume
