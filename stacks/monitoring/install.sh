#!/usr/bin/env bash
#
# Pile « monitoring » — installation et mise à jour, DANS la VM, en root.
# Idempotent : le relancer met à jour.
#
#   scripts/role.sh monitoring test            depuis l'hôte Proxmox : copie la
#                                              pile, puis lance ce script et check.sh
#   bash /opt/fidfh/monitoring/install.sh      dans la VM, après avoir rempli
#                                              le .env (notifications)
#
# Étapes :
#   1. secret partagé du SSO (apporté par role.sh vpn) ;
#   2. .env : adresses et noms calculés d'après la table des machines, mot de
#      passe de l'administrateur Grafana tiré au hasard ;
#   3. cibles de Prometheus : un fichier par VM ;
#   4. rendu (render.py) : alertmanager.yml sans secret, grafana.env et les
#      fichiers de secrets d'Alertmanager ;
#   5. compose up, relecture des configurations, attente des points de
#      contrôle, contrôles.
#
# Le cadre (scripts/role.sh) lance ce script depuis le dossier de la pile ;
# le script s'y place lui-même, pour un lancement à la main depuis ailleurs.
# Aucun secret n'est affiché.

# Dossier de la pile, même si l'on ne s'y trouve pas.
cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" || exit 1
. /opt/fidfh/common/lib.sh
# Le compteur d'échecs de lib.sh (ko, fidfh_resume) n'y est pas initialisé :
# sous « set -u », le premier « ko » arrêterait ce script. À corriger dans
# lib.sh ; d'ici là, on l'initialise ici.
FIDFH_ECHECS=${FIDFH_ECHECS:-0}

# compose_up : apporté par stacks/common/lib.sh. Défini en secours si la
# bibliothèque copiée dans la VM est plus ancienne.
if ! declare -F compose_up >/dev/null; then
	compose_up() { docker compose up -d --remove-orphans; }
fi

# Les 9 rôles de la table des machines (fidfh_params, lib.sh).
FIDFH_ROLES="proxy keycloak frappe drupal sfu vpn frappe-int drupal-int monitoring"

command -v python3 >/dev/null || die "python3 est requis (rendu des modèles)"
command -v curl >/dev/null || die "curl est requis"

# --- 1. Secret partagé ----------------------------------------------------------
etape "monitoring — secret partagé du SSO"
fidfh_secrets_partages
[ -n "${SSO_INTERNE_GRAFANA:-}" ] ||
	die "SSO_INTERNE_GRAFANA absent des secrets partagés (/opt/fidfh/.secrets.env) : lancer d'abord role.sh vpn"

# --- 2. .env --------------------------------------------------------------------
etape "monitoring — .env (adresses et noms calculés, secret tiré au hasard)"
env_init
# Seule adresse sur laquelle les trois ports sont publiés.
env_set FIDFH_IP "$(fidfh_ip monitoring)"
# Grafana joint Keycloak Interne par le nom public du VPN, résolu vers son
# adresse interne (extra_hosts de compose.yaml).
env_set VPN_IP "$(fidfh_ip vpn)"
env_set KEYCLOAK_HOSTNAME "$(fidfh_fqdn vpn)"
env_set KEYCLOAK_URL "https://$(fidfh_fqdn vpn)"
env_set KEYCLOAK_REALM fidfh-interne
env_set KEYCLOAK_CLIENT_ID grafana
env_set GRAFANA_HOSTNAME "$(fidfh_fqdn monitoring)"
env_set GRAFANA_URL "https://$(fidfh_fqdn monitoring)"
env_set GRAFANA_ADMIN_USER admin
env_secret GRAFANA_ADMIN_PASSWORD
ok "adresses et noms écrits ; mot de passe de l'administrateur Grafana présent"
# Récepteurs des alertes. En test, un puits local reçoit tout (service « puits »
# de compose.test.yaml : courriel sans chiffrement sur 2525, webhook sur 8088) :
# la batterie lit ses compteurs (tests M4 et M5). En production, les vrais
# récepteurs — boîte d'envoi, webhook Discord — sont saisis à la main dans .env
# (.env.example), et la pile n'a pas ce service.
if [ "$FIDFH_ENV" = test ]; then
	env_set COMPOSE_FILE "compose.yaml:compose.test.yaml"
	env_set SMTP_HOST puits
	env_set SMTP_PORT 2525
	env_set SMTP_USERNAME ""
	env_set SMTP_PASSWORD ""
	env_set SMTP_FROM "alertes@$(fidfh_fqdn monitoring)"
	env_set SMTP_TO "equipe@$(fidfh_fqdn monitoring)"
	env_set SMTP_REQUIRE_TLS false
	env_set DISCORD_WEBHOOK_URL "http://puits:8088/discord"
	ok "récepteurs de test : le puits de la pile (courriel sur 2525, webhook sur 8088)"
else
	env_set COMPOSE_FILE compose.yaml
	# Récepteurs de production : apportés par l'hôte dans les secrets partagés
	# (/root/fidfh/secrets/prod/monitoring.env, 0600, posé du poste de
	# l'administrateur), ou déjà dans ce .env (saisie à la main sur la VM). Une
	# valeur partagée non vide l'emporte : la relance du rôle applique le
	# fichier de l'hôte. Sans aucun des deux, les alertes partent dans le vide
	# (avertissement plus bas).
	for variable in SMTP_HOST SMTP_PORT SMTP_USERNAME SMTP_PASSWORD \
		SMTP_FROM SMTP_TO SMTP_REQUIRE_TLS DISCORD_WEBHOOK_URL; do
		valeur=${!variable:-}
		[ -n "$valeur" ] || continue
		env_set "$variable" "$valeur"
	done
fi

# --- 3. Cibles de Prometheus ------------------------------------------------------
etape "monitoring — cibles de Prometheus (un fichier par VM)"
mkdir -p prometheus/cibles
# Un rôle retiré de la table ne doit pas rester comme cible.
rm -f prometheus/cibles/*.yml
for role in $FIDFH_ROLES; do
	ip=$(fidfh_ip "$role")
	# Les étiquettes « vm » (le rôle) et « job » (l'exporteur, qui remplace le
	# nom du travail de collecte) servent aux règles d'alerte et aux tableaux de bord.
	cat >"prometheus/cibles/$role.yml" <<CIBLES
# VM « $role » ($ip). Écrit par install.sh d'après stacks/common/lib.sh : ne pas éditer.
- targets:
    - "$ip:9100"
  labels:
    vm: $role
    job: node_exporter
- targets:
    - "$ip:8081"
  labels:
    vm: $role
    job: cadvisor
CIBLES
done
ok "$(echo "$FIDFH_ROLES" | wc -w) fichiers de cibles (node_exporter 9100, cAdvisor 8081)"

# --- 4. Rendu des modèles ---------------------------------------------------------
etape "monitoring — rendu des modèles"
# Grafana : grafana/grafana.env (secrets, 0600). Alertmanager : alertmanager.yml
# sans secret, et secrets/alertmanager/ (0400, à « nobody »).
python3 -I render.py
ok "grafana/grafana.env, alertmanager/alertmanager.yml et secrets/alertmanager/ écrits"

# Notifications, en production : sans e-mail ni webhook, Alertmanager tourne
# mais n'envoie rien.
if [ "$FIDFH_ENV" != test ]; then
	absents=""
	for variable in SMTP_HOST SMTP_PORT SMTP_FROM SMTP_TO; do
		[ -n "$(env_get "$variable")" ] || absents="$absents $variable"
	done
	if [ -n "$absents" ]; then
		echo "  AVERTISSEMENT : aucun e-mail d'alerte — paramètres SMTP vides dans .env :$absents" >&2
	fi
	if [ -z "$(env_get DISCORD_WEBHOOK_URL)" ]; then
		echo "  AVERTISSEMENT : aucune notification Discord — DISCORD_WEBHOOK_URL est vide dans .env" >&2
	fi
	if [ -n "$absents" ] && [ -z "$(env_get DISCORD_WEBHOOK_URL)" ]; then
		echo "  AVERTISSEMENT : les alertes partent dans le vide. La pile démarre quand même." >&2
		echo "    Pour les recevoir : renseigner ces valeurs dans $(pwd)/.env (SMTP_PASSWORD et" >&2
		echo "    DISCORD_WEBHOOK_URL sont secrets : les saisir sur la VM, jamais dans le dépôt)," >&2
		echo "    puis relancer : scripts/role.sh monitoring <environnement>" >&2
	fi
fi

# --- 5. Démarrage ----------------------------------------------------------------
etape "monitoring — démarrage"
compose_up
# Un « up » ne recrée pas un conteneur dont la pile n'a pas changé : les
# configurations montées sont donc relues au redémarrage du service, quand
# leur empreinte a changé depuis le passage précédent. Jamais par « docker
# compose kill -s HUP » : l'API « kill » de Docker marque le conteneur
# « arrêté à la main », quel que soit le signal envoyé, et un conteneur
# « unless-stopped » ainsi marqué ne redémarre plus au retour de l'hôte (vu
# au premier redémarrage de l'hôte, le 2026-12-12 : Prometheus et
# Alertmanager, seuls à avoir reçu ce signal, sont restés arrêtés ; Grafana,
# elle, est revenue). L'empreinte porte tout ce qui est monté : les deux
# dossiers de configuration et les secrets d'Alertmanager.
mapfile -t fichiers_montes < <(find prometheus alertmanager secrets/alertmanager -type f 2>/dev/null | sort)
relancer_si_change monitoring "$(empreinte_fichiers "${fichiers_montes[@]}")" prometheus alertmanager
wait_healthy 300 || { docker compose logs --tail 40 >&2; die "les conteneurs de la pile monitoring ne sont pas prêts"; }
ok "les trois conteneurs sont en marche et en bonne santé"

# --- Contrôles -------------------------------------------------------------------
# Par l'adresse publiée : c'est bien là que l'inverseur du VPN les trouvera.
etape "monitoring — contrôles"
IP=$(fidfh_ip monitoring)
for service in "Prometheus:9090:/-/ready" "Alertmanager:9093:/-/ready" "Grafana:3000:/api/health"; do
	nom=${service%%:*} reste=${service#*:} port=${reste%%:*} chemin=${reste#*:}
	code=$(code_http "http://$IP:$port$chemin")
	if [ "$code" = 200 ]; then
		ok "$nom répond sur $IP:$port"
	else
		ko "$nom ne répond pas sur $IP:$port (code $code)"
	fi
done
# En test, envoi réel : une alerte d'essai, remise à Alertmanager, doit arriver
# au puits par les deux voies (30 s d'attente de groupe, plus l'envoi). Son nom
# porte l'heure du passage. Alertmanager ne redit une alerte déjà notifiée
# qu'au bout de son « repeat_interval » (4 h) tant qu'il ne l'a pas vue
# résolue : à nom toujours égal, un passage dont la notification de fin s'est
# perdue (Alertmanager arrêté entre les deux) rendait le suivant muet — vu le
# 2026-12-12, près de quatre heures après le premier. Nom neuf, groupe neuf,
# première notification. Les comptes sont lus avant et après : une livraison
# d'un passage précédent ne suffit pas.
if [ "$FIDFH_ENV" = test ]; then
	essai="EssaiEnvoi-$(date +%H%M%S)"
	code=$(curl -s -o /dev/null -m 10 -w '%{http_code}' -X POST -H 'Content-Type: application/json' \
		--data "[{\"labels\":{\"alertname\":\"$essai\",\"vm\":\"monitoring\",\"essai\":\"puits\"},\"annotations\":{\"summary\":\"Contrôle d envoi de la pile monitoring\"},\"startsAt\":\"$(date -u +%Y-%m-%dT%H:%M:%SZ)\",\"endsAt\":\"$(date -u -d '+3 min' +%Y-%m-%dT%H:%M:%SZ)\"}]" \
		"http://$IP:9093/api/v2/alerts")
	[ "$code" = 200 ] && ok "alerte d'essai remise à Alertmanager" || ko "Alertmanager n'accepte pas l'alerte d'essai (code $code)"
	livres_puits() {
		curl -s -m 5 --get --data-urlencode "alerte=$essai" http://127.0.0.1:8088/recus 2>/dev/null |
			python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
    print(d["mail"], d["discord"])
except Exception:
    print("0 0")'
	}
	read -r avant_mail avant_discord <<<"$(livres_puits)"
	n=0
	until read -r mail discord <<<"$(livres_puits)" && [ "${mail:-0}" -gt "${avant_mail:-0}" ] &&
		[ "${discord:-0}" -gt "${avant_discord:-0}" ]; do
		n=$((n + 1))
		# Trois minutes : l'attente de groupe (30 s), l'envoi, et de la marge
		# pour une machine très chargée (cinq rôles en même temps, vu au rodage).
		if [ "$n" -ge 36 ]; then
			docker compose logs --tail 20 alertmanager >&2
			ko "l'alerte d'essai n'arrive pas au puits (courriel et Discord : $avant_mail/$avant_discord → ${mail:-?}/${discord:-?})"
			break
		fi
		sleep 5
	done
	[ "$n" -lt 36 ] && ok "l'alerte d'essai est arrivée au puits ($mail courriel(s), $discord notification(s) Discord)"
fi

fidfh_resume
ok "pile monitoring installée — Grafana : https://$(fidfh_fqdn monitoring) (par l'inverseur du VPN)"
