#!/usr/bin/env bash
#
# Agrandit sur place le disque d'une VM FIDFH (LVM sur LUKS2), pendant qu'elle
# tourne, après le « qm resize » de son disque virtuel. Lancé en root DANS la
# VM par scripts/role.sh, quand la table des machines (stacks/common/lib.sh)
# dit un disque plus grand que celui de la VM.
#
#   1. la partition du volume chiffré, sur le disque : la partition étendue
#      qui la porte (disque « dos » de l'installateur), puis elle-même
#      (sfdisk, sans relecture) ; puis dans le noyau (resizepart) ;
#   2. le volume chiffré : « cryptsetup resize », avec pour clé la phrase du
#      logement lié à Tang, que « clevis luks pass » retrouve auprès de lui
#      (elle passe par un tuyau, jamais par une sortie) ;
#   3. le volume physique LVM, puis le volume logique racine et son système
#      de fichiers (ext4 se grandit monté).
#
# La partition étendue n'est pas agrandie dans le noyau : il le refuse tant
# que la partition logique est utilisée (vu à l'essai). Elle n'a aucun usage en
# marche ; la table du disque est juste, et vaut au prochain démarrage.
#
# Rien à réduire : un disque plus petit dans la table ne change pas la VM.
# Idempotent : sans place à gagner, chaque étape ne fait rien. La table avant
# modification est gardée quand la place y suffit
# (/var/log/fidfh/table-disque-avant.txt). Elle manque souvent : un disque plein
# est la raison la plus fréquente d'un agrandissement, et rien ne doit alors
# manquer de place (vu au rodage : « mkdir » refusé, agrandissement arrêté).

set -euo pipefail

die() { echo "ERREUR : $*" >&2; exit 1; }

[ "$(id -u)" = 0 ] || die "à lancer en root, dans la VM"

gio() { awk -v o="$1" 'BEGIN { printf "%.1f", o / 1073741824 }'; }
secteurs() { blockdev --getsz "$1"; }

# --- Ce qui est en place -------------------------------------------------------
# Noms trouvés, jamais supposés : /dev/mapper/debian--vg-root, son groupe
# debian-vg, son volume physique /dev/mapper/sda5_crypt, la partition /dev/sda5,
# le disque /dev/sda.
lv=$(findmnt -nro SOURCE /)
[[ $lv == /dev/mapper/* ]] || die "la racine n'est pas un volume logique ($lv)"
# « dmsetup splitname -c » décompose le nom du mappeur (debian--vg-root) en
# groupe et volume : « lvs », lui, ne connaît pas ce chemin (vu à l'essai).
vg_lv=$(dmsetup splitname -c --noheadings -o vg_name,lv_name "${lv#/dev/mapper/}")
vg=${vg_lv%%:*}; vg=${vg//[[:space:]]/}
lvnom=${vg_lv#*:}; lvnom=${lvnom//[[:space:]]/}
[ -n "$vg" ] && [ -n "$lvnom" ] || die "groupe ou volume logique introuvable pour $lv"
lv="/dev/$vg/$lvnom"
# Les volumes physiques du groupe : « pvs » filtre par sélection, son argument
# est un périphérique, pas un nom de groupe (vu à l'essai).
nb_pv=$(pvs --noheadings -o pv_name --select "vg_name = $vg" | grep -c .) || true
[ "$nb_pv" = 1 ] || die "$vg compte $nb_pv volumes physiques : agrandissement laissé à la main"
map=$(pvs --noheadings -o pv_name --select "vg_name = $vg" | tr -d ' \t')
[[ $map == /dev/mapper/* ]] || die "le volume physique de $vg n'est pas un volume chiffré ($map)"
nom=${map#/dev/mapper/}
part=$(cryptsetup status "$nom" | awk '$1 == "device:" { print $2 }')
[ -b "$part" ] || die "partition du volume chiffré introuvable ($nom)"
# Le disque qui porte la partition : le premier parent listé (lsblk rend aussi
# les parents des volumes qui en dépendent, vu à l'essai).
disque=/dev/$(lsblk -nro PKNAME "$part" | head -n 1)
[ -b "$disque" ] || die "disque de $part introuvable"
numero=${part##*[a-z]}
for outil in sfdisk resizepart clevis; do
	command -v "$outil" >/dev/null || die "$outil absent de la VM"
done

total=$(secteurs "$disque")
avant_racine=$(blockdev --getsize64 "$lv")
echo "  racine $lv, volume chiffré $nom ($part, partition $numero de $disque — $(gio $((total * 512))) Gio)"

# Une ligne de la table (« sfdisk -d », en secteurs) : début taille type.
entree() {
	sfdisk -d "$disque" | awk -F'[ =,]+' -v p="$1" '$1 == p {
		for (i = 1; i < NF; i++) {
			if ($i == "start") st = $(i + 1)
			if ($i == "size") sz = $(i + 1)
			if ($i == "type") ty = $(i + 1)
		}
		print st, sz, ty
	}'
}
read -r debut taille genre <<< "$(entree "$part")"
[ -n "${debut:-}" ] && [ -n "${taille:-}" ] || die "$part absente de la table de $disque"
# La partition étendue (type f, 5 ou 85) qui contient la partition, s'il y en a une.
read -r etendue etendue_debut etendue_taille <<< "$(sfdisk -d "$disque" | awk -F'[ =,]+' -v d="$debut" -v f=$((debut + taille)) '$1 ~ /^\/dev\// {
		st = 0; sz = 0; ty = ""
		for (i = 1; i < NF; i++) {
			if ($i == "start") st = $(i + 1)
			if ($i == "size") sz = $(i + 1)
			if ($i == "type") ty = $(i + 1)
		}
		if ((ty == "f" || ty == "5" || ty == "85") && st <= d && st + sz >= f) print $1, st, sz
	}')"

if mkdir -p /var/log/fidfh 2>/dev/null; then
	sfdisk -d "$disque" > /var/log/fidfh/table-disque-avant.txt 2>/dev/null || true
fi

# assez AVANT CIBLE : y a-t-il vraiment à gagner ? L'installateur laisse en fin
# de disque un mébioctet de marge (secteurs d'alignement) : un disque de la
# bonne taille en « gagne » autant, et n'a pas à être réécrit — le noyau
# refusait du reste l'agrandissement (vu au rodage). Seuil : environ 1 Gio.
assez() { [ $((($2 - $1) / 2048)) -ge 1020 ]; }

# --- 1. La partition -----------------------------------------------------------
# Sur le disque : la partition étendue d'abord (la logique doit tenir dedans),
# puis la partition. « --no-reread » : le disque est en service.
ecrire() {
	local sortie
	sortie=$(printf '%s\n' "$2" | sfdisk --no-reread -N"$3" "$disque" 2>&1) ||
		die "écriture de la partition $1 refusée : ${sortie}"
}
if [ -n "${etendue:-}" ]; then
	cible=$((total - etendue_debut))
	if assez "$etendue_taille" "$cible"; then
		ecrire "étendue $etendue" "size=$cible, type=f" "${etendue##*[a-z]}"
		echo "  OK  partition étendue $etendue : $(gio $((etendue_taille * 512))) → $(gio $((cible * 512))) Gio (sur le disque)"
	fi
fi
cible=$((total - debut))
if assez "$taille" "$cible"; then
	ecrire "$part" "size=$cible, type=$genre" "$numero"
fi
# Dans le noyau : seul le nouvel agrandissement est à annoncer.
avant=$(secteurs "$part")
if assez "$avant" "$cible"; then
	sortie=$(resizepart "$disque" "$numero" "$cible" 2>&1) ||
		die "le noyau refuse l'agrandissement de $part (il faut un redémarrage de la VM) : $sortie"
fi
apres=$(secteurs "$part")
if [ "$apres" -gt "$avant" ]; then
	agrandie=1
	echo "  OK  partition $part : $(gio $((avant * 512))) → $(gio $((apres * 512))) Gio"
else
	agrandie=0
	echo "  partition $part : $(gio $((apres * 512))) Gio, rien à gagner"
fi

# --- 2. Le volume chiffré ------------------------------------------------------
# Uniquement quand la partition vient de grandir. Le greffon de jeton Clevis de
# cryptsetup n'est pas livré par Debian : la clé passe donc par la phrase du
# logement lié à Tang, que Clevis retrouve auprès de lui. Elle va de Clevis à
# cryptsetup par un tuyau, sans être lue, écrite ni affichée.
avant=$(blockdev --getsize64 "$map")
if [ "$agrandie" = 1 ]; then
	logement=$(cryptsetup luksDump "$part" | awk '/^Tokens:/ { t = 1 } t && /clevis/ { c = 1 } t && c && /Keyslot:/ { print $2; exit }')
	[ -n "$logement" ] || die "aucun logement lié à Tang sur $part : « cryptsetup resize $nom --key-file » reste à faire à la main"
	clevis luks pass -d "$part" -s "$logement" 2>/dev/null | tr -d '\n' |
		cryptsetup resize --key-file=- "$nom" >/dev/null 2>&1 ||
		die "cryptsetup resize a échoué sur $nom (le Tang de l'hôte est-il joignable ?)"
fi
apres=$(blockdev --getsize64 "$map")
[ "$apres" -gt 0 ] || die "le volume chiffré $nom n'a plus de taille"
if [ "$apres" -gt "$avant" ]; then
	echo "  OK  volume chiffré $nom : $(gio "$avant") → $(gio "$apres") Gio"
else
	echo "  volume chiffré $nom : $(gio "$apres") Gio, rien à gagner"
fi

# --- 3. LVM et le système de fichiers ------------------------------------------
# LVM archive ses métadonnées dans /etc/lvm, sur le système de fichiers même
# qu'il s'agit d'agrandir : sur un disque plein, il lui faut d'abord quelques
# centaines de kilo-octets, sans quoi il renonce (vu au rodage). Deux caches
# se vident sans risque : les paquets téléchargés par APT et les vieux journaux
# (il en reste 16 Mio).
libre=$(df --output=avail -B1 / | tail -n 1 | tr -d ' ')
if [ "${libre:-0}" -lt 65536 ]; then
	apt-get clean >/dev/null 2>&1 || true
	journalctl --vacuum-size=16M >/dev/null 2>&1 || true
fi
pvresize "$map" >/dev/null ||
	die "pvresize a échoué sur $map : libérer un peu de place sur la racine (journaux, images), puis relancer"
libre=$(vgs --noheadings -o vg_free --units b --nosuffix "$vg" | tr -d ' \t')
if [ "${libre:-0}" -gt 0 ]; then
	lvextend -r -l +100%FREE "$lv" >/dev/null
	echo "  OK  volume $lv : $(gio "$avant_racine") → $(gio "$(blockdev --getsize64 "$lv")") Gio, système de fichiers agrandi"
else
	echo "  volume $lv : $(gio "$(blockdev --getsize64 "$lv")") Gio, rien à gagner"
fi
