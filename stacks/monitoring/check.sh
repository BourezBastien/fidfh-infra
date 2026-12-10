#!/usr/bin/env bash
#
# Pile « monitoring » — contrôles, DANS la VM, en root. Ne modifie rien : un
# « OK » ou un « ECHEC » par contrôle, puis sort en erreur si un contrôle a
# échoué (fidfh_resume).
#
#   bash /opt/fidfh/monitoring/check.sh     scripts/role.sh le lance après install.sh
#
# Contrôles :
#   1. les trois conteneurs sont en marche et « healthy » ;
#   2. Prometheus, Alertmanager et Grafana répondent, sur l'adresse publiée de la VM ;
#      la configuration d'Alertmanager est valide, ses deux secrets sont en place ;
#   3. les 6 règles d'alerte sont chargées, aucune en erreur ;
#   4. les VM sont des cibles « up » de Prometheus. Au premier passage seules
#      existent celles déjà installées : une VM absente ou éteinte est signalée
#      sans faire échouer le contrôle ; une VM joignable mais mal supervisée,
#      oui. La VM monitoring elle-même doit l'être, dès le premier passage ;
#   5. une requête anonyme à la page de connexion de Grafana part vers Keycloak Interne.
#
# Les valeurs sont recalculées d'après la table des machines (lib.sh) : le
# cadre lance ce script dans une session neuve, sans ce qu'a vu install.sh.
# Il le lance depuis le dossier de la pile ; le script s'y place lui-même.

# Dossier de la pile, même si l'on ne s'y trouve pas.
cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" || exit 1
. /opt/fidfh/common/lib.sh
# Le compteur d'échecs de lib.sh (ko, fidfh_resume) n'y est pas initialisé :
# sous « set -u », le premier « ko » arrêterait ce script avant la fin des
# contrôles. À corriger dans lib.sh ; d'ici là, on l'initialise ici.
FIDFH_ECHECS=${FIDFH_ECHECS:-0}

IP=$(fidfh_ip monitoring)
# Les 9 rôles de la table des machines (fidfh_params, lib.sh).
FIDFH_ROLES="proxy keycloak frappe drupal sfu vpn frappe-int drupal-int monitoring"

# controle_code CODE NOM URL : OK si l'URL répond avec ce code.
controle_code() {
	local code
	code=$(code_http "$3")
	if [ "$code" = "$1" ]; then
		ok "$2 ($3 → $code)"
	else
		ko "$2 ($3 → $code, attendu : $1)"
	fi
}

# --- 1. Conteneurs ----------------------------------------------------------------
etape "monitoring — conteneurs"
etats=$(compose_ps | python3 -c '
import json, sys
bruts = sys.stdin.read().strip()
try:
    donnees = json.loads(bruts)
except json.JSONDecodeError:
    donnees = [json.loads(ligne) for ligne in bruts.splitlines() if ligne.strip()]
if isinstance(donnees, dict):
    donnees = [donnees]
for conteneur in donnees:
    print(conteneur.get("Service", "?"), conteneur.get("State", "?"), conteneur.get("Health", "sans"))
' 2>/dev/null) || etats=""
for service in prometheus alertmanager grafana; do
	etat=$(printf '%s\n' "$etats" | awk -v s="$service" '$1 == s { print $2, $3; exit }')
	if [ "$etat" = "running healthy" ]; then
		ok "$service : en marche, en bonne santé"
	else
		ko "$service : « ${etat:-absent} » (attendu : running healthy)"
	fi
done
# Le puits de réception n'existe qu'en test (compose.test.yaml).
etat=$(printf '%s\n' "$etats" | awk '$1 == "puits" { print $2, $3; exit }')
if [ "$FIDFH_ENV" = test ]; then
	if [ "$etat" = "running healthy" ]; then
		ok "puits : en marche, en bonne santé (récepteurs de test)"
	else
		ko "puits : « ${etat:-absent} » (attendu : running healthy)"
	fi
elif [ -n "$etat" ]; then
	ko "puits de test présent hors environnement de test (COMPOSE_FILE)"
else
	ok "aucun puits de test : les alertes partent aux récepteurs du .env"
fi

# --- 2. Services ------------------------------------------------------------------
etape "monitoring — services (adresse publiée de la VM)"
controle_code 200 "Prometheus est prêt" "http://$IP:9090/-/ready"
controle_code 200 "Alertmanager est prêt" "http://$IP:9093/-/ready"
controle_code 200 "Grafana répond" "http://$IP:3000/api/health"

# La configuration rendue d'Alertmanager, par l'outil de son image ; et ses
# deux secrets, que rien ne lit avant l'envoi d'une alerte : absents ou
# illisibles par « nobody » (uid 65534), ils ne se verraient qu'à la première.
verdict=$(docker compose exec -T alertmanager amtool check-config /etc/alertmanager/alertmanager.yml </dev/null 2>&1 || true)
if /usr/bin/grep -qi 'success' <<< "$verdict" && ! /usr/bin/grep -qiE 'error|fail' <<< "$verdict"; then
	ok "configuration d'Alertmanager valide (amtool check-config)"
else
	ko "configuration d'Alertmanager refusée : $(tr '\n' ' ' <<< "$verdict" | cut -c1-200)"
fi
for secret in smtp_password discord_webhook; do
	droits=$(stat -c '%a %u' "secrets/alertmanager/$secret" 2>/dev/null || echo absent)
	if [ "$droits" = "400 65534" ]; then
		ok "secret Alertmanager ${secret} : présent, à nobody, en 0400"
	else
		ko "secret Alertmanager ${secret} : « ${droits} » (attendu : 400 65534)"
	fi
done

# --- 3. Règles d'alerte -----------------------------------------------------------
etape "monitoring — règles d'alerte"
# Une règle mal écrite ne met pas Prometheus en panne : il continue sans elle.
# L'API dit ce qui est réellement chargé : « nombre de groupes, nombre de règles,
# nombre en erreur » (la santé est celle de chaque règle ; le groupe n'en a pas).
# Après un démarrage, une règle n'est évaluée qu'à la première échéance (30 s) :
# sa santé vaut alors « unknown », qui n'est pas une erreur (vu au rodage).
regles_prometheus() {
	curl -s -m 15 "http://$IP:9090/api/v1/rules" | python3 -c '
import json, sys
try:
	groupes = json.load(sys.stdin)["data"]["groups"]
	regles = [r for g in groupes for r in g["rules"]]
except (ValueError, KeyError, TypeError):
	print("illisible")
	sys.exit()
if any(r.get("health") == "unknown" for r in regles):
	print("inconnu")
	sys.exit()
print(len(groupes), len(regles), sum(r.get("health") != "ok" for r in regles))
' 2>/dev/null
}
n=0
regles=$(regles_prometheus || true)
until [ -n "${regles:-}" ] && [ "$regles" != inconnu ]; do
	n=$((n + 1))
	[ "$n" -lt 12 ] || break
	sleep 10
	regles=$(regles_prometheus || true)
done
if [ "$regles" = "1 6 0" ]; then
	ok "les 6 règles d'alerte sont chargées, aucune en erreur"
else
	ko "règles d'alerte chargées : $regles (attendu : 1 groupe, 6 règles, 0 en erreur)"
fi

# --- 4. Cibles --------------------------------------------------------------------
etape "monitoring — cibles de Prometheus"
# État des cibles, une ligne par cible : « vm exporteur santé erreur ».
cibles_prometheus() {
	curl -s -m 15 "http://$IP:9090/api/v1/targets?state=active" | python3 -c '
import json, sys
try:
    cibles = json.load(sys.stdin)["data"]["activeTargets"]
except (ValueError, KeyError, TypeError):
    sys.exit()
for cible in cibles:
    etiquettes = cible.get("labels", {})
    print(etiquettes.get("vm", "-"), etiquettes.get("job", "-"), cible.get("health", "?"), cible.get("lastError") or "-")
' 2>/dev/null
}
# Les tout premiers prélèvements suivent le démarrage de près : on laisse
# chaque cible sortir de « unknown » (jusqu'à 150 s).
n=0
until printf '%s\n' "$(cibles_prometheus)" | awk '$3 == "unknown" { attendre = 1 } END { exit attendre }'; do
	n=$((n + 1))
	[ "$n" -lt 15 ] || break
	sleep 10
done
cibles=$(cibles_prometheus)
# La VM de supervision se collecte elle-même : rien ne l'en dispense.
for role in $FIDFH_ROLES; do
	node=$(printf '%s\n' "$cibles" | awk -v r="$role" '$1 == r && $2 == "node_exporter" { print $3; exit }')
	cadvisor=$(printf '%s\n' "$cibles" | awk -v r="$role" '$1 == r && $2 == "cadvisor" { print $3; exit }')
	if [ "$node" = up ] && [ "$cadvisor" = up ]; then
		ok "$role : supervisée (node_exporter et cAdvisor répondent)"
		continue
	fi
	# Joignable autrement (SSH, ouvert à la supervision) : la VM existe, mais
	# ses exporteurs ne répondent pas. Sinon : VM pas encore installée, ou éteinte.
	adresse=$(fidfh_ip "$role")
	if timeout 3 bash -c ": </dev/tcp/$adresse/22" 2>/dev/null; then
		ko "$role : VM joignable mais mal supervisée — node_exporter « ${node:-absent} », cAdvisor « ${cadvisor:-absent} »"
	else
		echo "  À VENIR  $role ($adresse) : VM absente ou éteinte, pas encore supervisée"
	fi
done

# --- 5. Connexion à Grafana -------------------------------------------------------
etape "monitoring — connexion à Grafana (SSO Keycloak Interne)"
AUTH_KEYCLOAK="https://$(fidfh_fqdn vpn)/auth/realms/fidfh-interne/protocol/openid-connect/auth"
CONNEXION="http://$IP:3000/login"

# La page de connexion mène à la connexion OAuth : par redirection, ou par la
# page elle-même quand la connexion automatique est faite côté navigateur.
code=$(code_http "$CONNEXION")
if [ "$code" = 200 ]; then
	page_connexion=$(curl -s -m 15 "$CONNEXION" || true)
	if /usr/bin/grep -q 'generic_oauth' <<< "$page_connexion"; then
		ok "la page de connexion mène à la connexion unique ($code, connexion automatique dans la page)"
	else
		ko "la page de connexion ne mène pas à la connexion unique ($code, sans renvoi vers generic_oauth)"
	fi
else
	destination=$(entete_http "$CONNEXION" Location)
	case "$destination" in
	*generic_oauth* | "$AUTH_KEYCLOAK"*)
		ok "la page de connexion redirige vers la connexion unique ($code)"
		;;
	*)
		ko "la page de connexion redirige ailleurs ($code vers « ${destination:-aucune destination} »)"
		;;
	esac
fi

# La connexion OAuth de Grafana renvoie vers l'adresse d'autorisation de Keycloak Interne.
destination=$(entete_http "http://$IP:3000/login/generic_oauth" Location)
if [ "${destination#"$AUTH_KEYCLOAK"}" != "$destination" ]; then
	ok "une requête anonyme part vers Keycloak Interne ($AUTH_KEYCLOAK)"
else
	ko "la connexion OAuth ne part pas vers Keycloak Interne (destination : « ${destination:-aucune} »)"
fi

# --- 6. Puits de réception (environnement de test) --------------------------------
if [ "$FIDFH_ENV" = test ]; then
	etape "monitoring — puits de réception des alertes (test)"
	# Compteurs joignables depuis la VM seulement : le port 8088 est publié sur
	# sa boucle locale, pas sur son adresse (aucune autre machine ne le joint).
	code=$(code_http "http://127.0.0.1:8088/recus?alerte=essai")
	[ "$code" = 200 ] && ok "compteurs du puits lus depuis la VM (127.0.0.1:8088)" || ko "puits injoignable depuis la VM (code $code)"
	code=$(curl -s -o /dev/null -m 5 -w '%{http_code}' "http://$IP:8088/recus?alerte=essai" || true)
	[ "$code" = 000 ] && ok "le puits n'est pas joint depuis l'adresse de la VM ($IP:8088)" || ko "le puits est joint depuis l'adresse de la VM ($IP:8088 → $code)"
fi

fidfh_resume
