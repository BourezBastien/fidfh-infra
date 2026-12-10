# shellcheck shell=bash
#
# tests/batterie/interne.sh — tests I1 à I5 (interne et VPN) et M1 à M5
# (supervision) de la batterie. Chargé par batterie.sh, qui fournit les
# fonctions d'accès et les quatre façons de noter un test.

# === Interne et VPN ===============================================================
# POSTE : adresse de la VM « poste », inscrite au VPN de test. Absente en
# production, où ce sont les appareils de l'utilisateur qui sont inscrits.
POSTE=10.30.0.199

# poste_present : la VM « poste » de test répond-elle par le VPN ?
poste_present() { [ "$FIDFH_ENV" = test ] && joignable "$POSTE"; }

t_I1() { poste_present && echec I1 "poste de test présent : tunnel monté à écrire" || absent I1 "aucun appareil inscrit au VPN de test (route NetBird et poste de test à déployer)"; }
t_I2() { poste_present && echec I2 "poste de test présent : interne sous VPN seul à écrire" || absent I2 "aucun appareil inscrit au VPN de test (route NetBird et poste de test à déployer)"; }
t_I3() { poste_present && echec I3 "poste de test présent : administration par le VPN à écrire" || absent I3 "aucun appareil inscrit au VPN de test (route NetBird et poste de test à déployer)"; }
t_I4() { poste_present && echec I4 "poste de test présent : révocation à écrire" || absent I4 "aucun appareil inscrit au VPN de test (route NetBird et poste de test à déployer)"; }
t_I5() { poste_present && echec I5 "poste de test présent : noms internes résolus par le seul DNS NetBird à écrire" || absent I5 "aucun appareil inscrit au VPN de test (route NetBird et poste de test à déployer)"; }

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
	local n=0 avant_c avant_d apres_c apres_d conteneur="" disque="" levee_c="" levee_d=""
	read -r -a avant_c <<<"$(livraisons ConteneurArrete)"
	read -r -a avant_d <<<"$(livraisons DisqueSature)"
	dans_vm "$(fidfh_ip sfu)" <<'SOUCCI' >/dev/null 2>&1
cd /opt/fidfh/sfu || exit 1
docker compose stop >/dev/null 2>&1
lecture=$(df -B1 --output=size,avail / | tail -n 1)
fallocate -l $(((${lecture#* } - ${lecture% *} / 10))) /var/tmp/fidfh-disque-plein 2>/dev/null
SOUCCI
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
