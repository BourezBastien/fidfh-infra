#!/usr/bin/env bash
#
# Briques communes de chaque VM, exécuté en root DANS la VM par scripts/role.sh
# (répertoire courant : /opt/fidfh/common). Idempotent.
#
#   1. Docker Engine, depuis le dépôt officiel Debian (clé signée, suite du
#      système), avec les greffons Compose et Buildx ;
#   2. journaux de conteneurs bornés (/etc/docker/daemon.json) ;
#   3. cadvisor (compose.yaml), sur l'adresse de la VM.
#
# Sources : guide « Install Docker Engine on Debian » (docs.docker.com),
# consigné dans docs/decisions.md. Aucun secret.

. /opt/fidfh/common/lib.sh

etape "Docker Engine (dépôt officiel, suite $(. /etc/os-release && echo "$VERSION_CODENAME"))"
if [ ! -f /etc/apt/sources.list.d/docker.sources ]; then
	apt-get install -y -qq ca-certificates curl >/dev/null
	install -m 0755 -d /etc/apt/keyrings
	curl -fsSL https://download.docker.com/linux/debian/gpg -o /etc/apt/keyrings/docker.asc
	chmod a+r /etc/apt/keyrings/docker.asc
	cat > /etc/apt/sources.list.d/docker.sources <<EOF
Types: deb
URIs: https://download.docker.com/linux/debian
Suites: $(. /etc/os-release && echo "$VERSION_CODENAME")
Components: stable
Architectures: $(dpkg --print-architecture)
Signed-By: /etc/apt/keyrings/docker.asc
EOF
	apt-get update -qq
fi
apt-get install -y -qq docker-ce docker-ce-cli containerd.io docker-buildx-plugin \
	docker-compose-plugin >/dev/null
if [ ! -f /etc/docker/daemon.json ]; then
	install -d /etc/docker
	# Journaux bornés : sans limite, un conteneur bavard remplit le disque.
	printf '{\n  "log-driver": "json-file",\n  "log-opts": { "max-size": "10m", "max-file": "3" }\n}\n' \
		> /etc/docker/daemon.json
	systemctl restart docker
fi
systemctl enable docker >/dev/null 2>&1 || true
systemctl is-active docker >/dev/null || die "Docker ne tourne pas"
echo "  $(docker --version) ; $(docker compose version --short)"

etape "cadvisor (métriques des conteneurs, port 8081 réservé à la supervision)"
env_init
env_set FIDFH_IP "$FIDFH_IP"
docker compose pull --quiet 2>/dev/null || docker compose pull
compose_up
wait_healthy 180 || { docker compose logs --tail 30 >&2; die "cadvisor ne devient pas sain"; }
ok "cadvisor sain sur $FIDFH_IP:8081"
fidfh_resume
