"""Contrôle lu par le conteneur backend : le secret de la clé « keycloak » est
bien celui de l'environnement (SSO_CLIENT_SECRET). N'imprime aucun secret.

    docker compose exec -T -i backend bash -c 'cd sites && ../env/bin/python - "$1"' _ <site> \
        < secret-check.py

L'argument facultatif est le site (défaut : client1.localhost).
"""

import os
import sys

import frappe

site = sys.argv[1] if len(sys.argv) > 1 else "client1.localhost"
frappe.init(site=site)
frappe.connect()
frappe.set_user("Administrator")
doc = frappe.get_doc("Social Login Key", "keycloak")
try:
	stored = doc.get_password("client_secret")
except Exception as exc:  # noqa: BLE001 - le compte rendu nomme l'échec, rien d'autre
	print("illisible", type(exc).__name__)
else:
	print("identique" if stored == os.environ.get("SSO_CLIENT_SECRET", "") else "different")
frappe.destroy()
