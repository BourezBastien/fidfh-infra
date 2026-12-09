#!/usr/bin/env python3
"""Inventaire en lecture seule de la zone fidfh.org sur Cloudflare.

    python3 zone_inventory.py        jeton, zone, tous les enregistrements, réglages

Le jeton vient de l'environnement (CF_API_TOKEN) et n'est jamais affiché.
L'outil ne fait que des GET : rien n'est écrit, rien n'est supprimé.
Le transport est celui de cloudflare_dns.py (URL contrôlée, résolution qui
refuse toute adresse non publique, certificat vérifié, aucune redirection
suivie).
"""

import os
import sys

import cloudflare_dns
from cloudflare_dns import Cloudflare, DnsError

ZONE = os.environ.get("CF_ZONE_ID", cloudflare_dns.DEFAULT_ZONE)
SETTINGS_WANTED = (
	"ssl",
	"always_use_https",
	"automatic_https_rewrites",
	"min_tls_version",
	"security_level",
	"websockets",
	"http3",
	"0rtt",
	"early_hints",
	"waf",
	"development_mode",
)


def main() -> int:
	api = Cloudflare(os.environ.get("CF_API_TOKEN", ""), ZONE)
	try:
		verify = api.ask("GET", "/user/tokens/verify").get("result") or {}
		print(f"jeton : {verify.get('status')}")
	except DnsError as error:
		print(f"jeton : vérification non disponible ({error})")

	zone = api.ask("GET", f"/zones/{ZONE}").get("result") or {}
	print(f"zone : {zone.get('name')} ({zone.get('status')}, plan {(zone.get('plan') or {}).get('name')})")
	print(f"serveurs de noms : {', '.join(zone.get('name_servers') or [])}")

	records = api.records()
	print(f"\nenregistrements ({len(records)}) :")
	for record in sorted(records, key=lambda item: (item["name"], item["type"])):
		comment = (record.get("comment") or "")[:70]
		created = (record.get("created_on") or "")[:10]
		print(
			f"{record['type']:6} {record['name']:44} -> {record['content'][:58]:58} "
			"proxied={proxied!s:5} ttl={ttl:5} id={ident:12} créée={created} {comment}".format(
				proxied=record["proxied"], ttl=record["ttl"], ident=record["id"][:12], created=created, comment=comment
			)
		)

	settings = {item["id"]: item.get("value") for item in (api.ask("GET", f"/zones/{ZONE}/settings").get("result") or [])}
	print("\nréglages notables :")
	for key in SETTINGS_WANTED:
		if key in settings:
			print(f"  {key:26} = {settings[key]}")
	return 0


if __name__ == "__main__":
	try:
		sys.exit(main())
	except DnsError as error:
		print(f"erreur : {error}", file=sys.stderr)
		sys.exit(1)
