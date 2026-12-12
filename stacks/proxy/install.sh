#!/usr/bin/env bash
#
# Proxy de la DMZ — installation et mise à jour de la pile, en root DANS la VM
# (rôle « proxy », par scripts/role.sh ; répertoire /opt/fidfh/proxy).
#
#   1. .env : noms publics et adresses en amont calculés, plages ;
#   2. certificat du joker *.fidfh.org (conf/tls.caddy) : DNS-01 auprès de
#      Cloudflare si le jeton de la zone est présent (apporté par l'hôte), sinon
#      autorité locale de Caddy — reconnue des seuls clients qui ont sa racine ;
#   3. pile levée, certificat émis ;
#   4. contrôles.
#
# Aucun secret n'est affiché. Idempotent.

. /opt/fidfh/common/lib.sh

etape "Proxy de la DMZ : préparation du .env"
fidfh_secrets_partages
env_init
for paire in "FQDN_ID:id" "FQDN_EXTRANET:extranet" "FQDN_FORMATIONS:formations" \
	"FQDN_CHAT:chat" "FQDN_VISIO:visio" "FQDN_SFU:sfu" "FQDN_VPN:vpn"; do
	env_set "${paire%%:*}" "$(fidfh_fqdn "${paire#*:}")"
done
env_set KEYCLOAK_UPSTREAM "$(fidfh_ip keycloak):8080"
env_set DRUPAL_UPSTREAM "$(fidfh_ip drupal):8080"
env_set FRAPPE_UPSTREAM "$(fidfh_ip frappe):8080"
# La visio (Suite) est un second banc sur la même VM : port 8090 (stacks/suite).
env_set FRAPPE_SUITE_UPSTREAM "$(fidfh_ip frappe):8090"
env_set SFU_UPSTREAM "$(fidfh_ip sfu):3000"
env_set VPN_UPSTREAM "$(fidfh_ip vpn-dmz):8080"
env_set RESEAUX_INTERNES "$(fidfh_ip proxy | cut -d. -f1-3).0/24 $(fidfh_ip monitoring | cut -d. -f1-3).0/24"
# Console de Keycloak Public (/admin, realm master) : la plage des pairs du
# VPN, et l'adresse d'administration de l'hôte — celle que son pare-feu admet
# vers SSH et sa console (scripts/pve.sh), apportée par role.sh (FIDFH_ADMIN_IP).
# Refusée (403) ailleurs.
# FIDFH_ADMIN_IP vient de l'environnement (role.sh), non du .env.
admin_ip=${FIDFH_ADMIN_IP:-}
env_set KEYCLOAK_ADMIN_CIDRS "${admin_ip:+$admin_ip/32 }100.64.0.0/10"

# --- Certificat du joker ------------------------------------------------------
mkdir -p conf
# Fragment des décisions de CrowdSec, importé par le Caddyfile : il doit
# exister avant le premier chargement de Caddy (vide : aucune interdiction).
# crowdsec-interdits.sh le réécrit quand la liste change.
[ -f conf/interdits.caddy ] ||
	echo "# Écrit par crowdsec-interdits.sh (timer fidfh-interdits) : ne rien y écrire." > conf/interdits.caddy
if [ -n "${CF_API_TOKEN:-}" ]; then
	env_set CF_API_TOKEN "$CF_API_TOKEN"
	env_set TLS_MODE dns-01
	env_set ACCES_DIRECT_CIDRS ""
	{
		echo "# Certificat joker *.fidfh.org, demande DNS-01 auprès de Cloudflare."
		echo "tls {"
		echo "	dns cloudflare {env.CF_API_TOKEN}"
		echo "}"
	} > conf/tls.caddy
	echo "  certificat : DNS-01 Cloudflare (reconnu de tous)"
else
	# Sans jeton Cloudflare : autorité locale de Caddy, et rien n'arrive par
	# Cloudflare. En production, ce n'est pas une matière à servir : le jeton est
	# requis. En test seulement, les noms proxifiés sont alors joignables en
	# direct (le refus hors Cloudflare ferait un service injoignable).
	[ "$FIDFH_ENV" = test ] ||
		die "le jeton Cloudflare manque : requis en production (certificat reconnu, noms servis par Cloudflare)"
	env_set CF_API_TOKEN ""
	env_set TLS_MODE interne
	env_set ACCES_DIRECT_CIDRS "0.0.0.0/0 ::/0"
	{
		echo "# Sans jeton Cloudflare : autorité locale de Caddy. Ses certificats ne"
		echo "# sont reconnus que des clients qui ont sa racine (ca-root.crt)."
		echo "tls internal"
	} > conf/tls.caddy
	echo "  certificat : autorité locale (jeton Cloudflare absent)"
	echo "  environnement de test sans Cloudflare : accès direct ouvert aux noms proxifiés (ACCES_DIRECT_CIDRS)"
fi
unset CF_API_TOKEN
chmod 600 .env
echo "  .env prêt"

etape "Démarrage de Caddy et émission du certificat joker"
docker compose pull --quiet 2>/dev/null || docker compose pull
compose_up
# Caddy lit ses fichiers montés à son démarrage seul : il redémarre quand
# ils changent.
relancer_si_change proxy "$(empreinte_fichiers Caddyfile conf/tls.caddy)" caddy
wait_healthy 180 || { docker compose logs --tail 40 >&2; die "Caddy ne devient pas sain"; }
if [ "$(env_get TLS_MODE)" = dns-01 ]; then
	n=0
	# La poignée de main dit si le joker est servi (certificat_reconnu, lib.sh).
	# Une ligne de journal ne le disait pas : un conteneur recréé ne redemande
	# pas un certificat encore valable, et ne réécrit rien — trois minutes
	# d'attente pour rien (vu au rodage).
	until certificat_reconnu "$FIDFH_IP:443" "$(fidfh_fqdn id)"; do
		n=$((n + 1))
		if [ "$n" -ge 36 ]; then
			docker compose logs --no-color --tail 30 caddy >&2
			die "aucun certificat reconnu n est servi en 3 min (jeton Cloudflare, zone, ou DNS-01)"
		fi
		sleep 5
	done
	echo "  certificat joker servi (DNS-01) : $(certificat_emetteur "$FIDFH_IP:443" "$(fidfh_fqdn id)")"
	# Plus d'autorité locale : le fichier de confiance de la VM redevient le
	# magasin du système, écrit sur place — un conteneur qui le monte garde le
	# même fichier — et role.sh y apportera ensuite le faisceau. (Le retirer
	# laissait les outils de la VM sur un fichier absent : curl sortait en 77.)
	cat /etc/ssl/certs/ca-certificates.crt >/opt/fidfh/common/ca-root.crt
else
	# Racine de l'autorité locale : exportée pour les contrôles (et pour toute
	# machine qui doit s'en servir).
	n=0
	until docker compose cp caddy:/data/caddy/pki/authorities/local/root.crt conf/root.crt >/dev/null 2>&1; do
		n=$((n + 1))
		[ "$n" -lt 24 ] || die "racine de l'autorité locale de Caddy introuvable"
		sleep 5
	done
	cp conf/root.crt /opt/fidfh/common/ca-root.crt
	export FIDFH_CACERT=/opt/fidfh/common/ca-root.crt
	echo "  certificat joker émis par l'autorité locale ; racine exportée (/opt/fidfh/common/ca-root.crt)"
fi

# --- Journal d'accès lu par CrowdSec -------------------------------------------
etape "CrowdSec : lecture du journal d'accès de Caddy"
# Caddy journalise chaque requête sur sa sortie standard (Caddyfile : « log »,
# JSON) ; Docker la garde ; l'agent CrowdSec de la VM la lit par le démon Docker
# (documentation CrowdSec, « Docker » : source de données) et y applique les
# scénarios HTTP du hub (collection crowdsecurity/caddy : l'analyse du journal
# de Caddy, les scénarios HTTP courants — fichiers sensibles, sondes, parcours
# de répertoires… — et les vulnérabilités connues). L'adresse lue est celle du
# visiteur (request.client_ip : celle que Cloudflare annonce quand il est passé
# par lui) : c'est elle qu'une décision bloque.
#
# Trois particularités, vues au rodage (code de CrowdSec 1.8.3) :
#   - le nom d'un conteneur porte une barre oblique initiale, que la
#     comparaison par expression rationnelle ne retire pas : le motif commence
#     par « ^/? » — sans cela, aucun conteneur n'est lu, sans erreur ;
#   - l'analyseur de Caddy ne lit que les journaux de type commençant par
#     « caddy » (minuscules) ;
#   - l'agent ne lit que les lignes écrites après la découverte du conteneur :
#     il démarre après Caddy.
cat > /etc/crowdsec/acquis.d/caddy.yaml <<'CONF'
# Journal d'accès du Caddy de la pile proxy (stacks/proxy/install.sh).
source: docker
container_name_regexp:
  - ^/?fidfh-proxy-caddy-[0-9]+$
labels:
  type: caddy
CONF
cscli hub update >/dev/null 2>&1 || true
cscli collections install crowdsecurity/caddy >/dev/null 2>&1 ||
	die "installation des scénarios HTTP de CrowdSec refusée (hub injoignable ?)"
# Le scénario de parcours (« http-crawl-non_statics ») est en simulation. Il
# interdit quatre heures quiconque demande 40 pages dynamiques distinctes d'un
# même site en 20 s ; le bureau de Frappe (de nombreux appels d'API distincts
# au chargement d'une page) peut y ressembler. L'alerte reste — elle se lit,
# marquée « simulé » —, l'interdiction non, le temps de savoir sur les journaux
# réels s'il se déclenche pour de faux. Les autres scénarios HTTP (fichiers
# sensibles, sondes de pages absentes, interfaces d'administration, failles
# connues) interdisent pour de vrai.
if ! /usr/bin/grep -q 'crowdsecurity/http-crawl-non_statics' /etc/crowdsec/simulation.yaml 2>/dev/null; then
	cscli simulation enable crowdsecurity/http-crawl-non_statics >/dev/null ||
		die "mise en simulation du scénario de parcours refusée"
fi
# La configuration est contrôlée avant le redémarrage (le durcissement de la
# VM fait de même) : un fichier refusé arrête ici.
if ! crowdsec -c /etc/crowdsec/config.yaml -t -error >/dev/null 2>/tmp/fidfh-crowdsec-test.txt; then
	t=$(head -n 3 /tmp/fidfh-crowdsec-test.txt)
	rm -f /tmp/fidfh-crowdsec-test.txt
	die "configuration CrowdSec refusée : $t"
fi
rm -f /tmp/fidfh-crowdsec-test.txt
systemctl restart crowdsec
n=0
until systemctl is-active crowdsec >/dev/null 2>&1 && cscli lapi status >/dev/null 2>&1; do
	n=$((n + 1))
	if [ "$n" -ge 30 ]; then
		journalctl -u crowdsec --no-pager --lines 20 >&2
		die "l'agent CrowdSec ne redémarre pas avec la lecture du journal de Caddy"
	fi
	sleep 2
done
cscli collections list -o raw 2>/dev/null | /usr/bin/grep -q 'crowdsecurity/caddy' ||
	die "scénarios HTTP de CrowdSec absents"
# Contrôle réel : une requête faite après le démarrage de l'agent doit être lue
# et analysée. Le tableau des compteurs d'acquisition a une ligne par source ;
# les colonnes 3 et 4 sont les lignes lues et les lignes analysées (« - » : 0).
compteurs_crowdsec() {
	cscli metrics show acquisition 2>/dev/null |
		awk -F'|' '/docker:/ { l += $3; a += $4 } END { print l + 0, a + 0 }'
}
nom=$(fidfh_fqdn id)
requete "https://$nom/fidfh-essai-journal" -w '%{http_code}' --resolve "$nom:443:127.0.0.1" >/dev/null
n=0
until read -r lus analyses <<<"$(compteurs_crowdsec)" && [ "${lus:-0}" -ge 1 ] && [ "${analyses:-0}" -ge 1 ]; do
	n=$((n + 1))
	if [ "$n" -ge 12 ]; then
		compteurs_crowdsec >&2
		journalctl -u crowdsec --no-pager --lines 10 >&2
		die "l'agent CrowdSec ne lit pas (ou n'analyse pas) le journal d'accès de Caddy"
	fi
	sleep 2
done
echo "  l'agent lit le journal d'accès de Caddy (requête d'essai : $lus lue, $analyses analysée) ; scénarios HTTP du hub installés"

# --- Décisions appliquées par Caddy ---------------------------------------------
# Ce qui arrive par Cloudflare vient des adresses de Cloudflare : le bouncer
# nftables n'y peut rien. Caddy connaît l'adresse réelle du visiteur ; un
# passage chaque minute écrit les adresses interdites dans le fragment qu'il
# importe (crowdsec-interdits.sh). Un premier passage maintenant.
cat > /etc/systemd/system/fidfh-interdits.service <<'CONF'
[Unit]
Description=FIDFH : decisions de CrowdSec appliquees par le Caddy du proxy

[Service]
Type=oneshot
ExecStart=/bin/bash /opt/fidfh/proxy/crowdsec-interdits.sh
CONF
cat > /etc/systemd/system/fidfh-interdits.timer <<'CONF'
[Unit]
Description=FIDFH : decisions de CrowdSec appliquees par le Caddy du proxy, chaque minute

[Timer]
OnStartupSec=30
OnUnitActiveSec=60
AccuracySec=10

[Install]
WantedBy=timers.target
CONF
systemctl daemon-reload
systemctl enable --now fidfh-interdits.timer >/dev/null 2>&1
bash crowdsec-interdits.sh
if ! systemctl is-active fidfh-interdits.timer >/dev/null; then
	die "le minuteur des décisions CrowdSec (fidfh-interdits.timer) n est pas actif"
fi
echo "  minuteur actif ; décisions de CrowdSec appliquées par Caddy à l'adresse réelle du visiteur"

etape "Contrôles"
code=$(requete "http://127.0.0.1/" -o /dev/null -w '%{http_code}')
case "$code" in
	301 | 302 | 307 | 308) ok "HTTP renvoyé vers HTTPS (code $code)" ;;
	*) ko "pas de redirection HTTP → HTTPS (code $code)" ;;
esac
for paire in "id:keycloak" "extranet:drupal" "formations:frappe" "visio:frappe" "sfu:sfu" "vpn:vpn"; do
	nom=$(fidfh_fqdn "${paire%%:*}")
	code=$(requete "https://$nom/" -o /dev/null -w '%{http_code}' --resolve "$nom:443:127.0.0.1")
	[ "$code" != 000 ] && ok "$nom : TLS servi (code $code)" || ko "$nom : pas de réponse TLS"
done
fidfh_resume
echo "== Proxy de la DMZ installé ($(env_get TLS_MODE)) : $(for app in id extranet formations chat visio sfu vpn; do printf '%s ' "$(fidfh_fqdn "$app")"; done)"
