#!/usr/bin/env python3
"""Enregistrements DNS de fidfh.org sur Cloudflare, tenus à l'identique.

    python3 cloudflare_dns.py plan                       ce qui diffère, sans rien écrire
    python3 cloudflare_dns.py apply                      crée et met à jour
    python3 cloudflare_dns.py apply --clean-duplicates   … et supprime les doublons
    python3 cloudflare_dns.py delete <nom> --yes         retire un ancien nom

Les enregistrements attendus sont dans records.json. Le script ne touche qu'aux
noms qui y figurent, et à ceux qu'on lui donne explicitement à supprimer :
exécuté deux fois de suite, le second passage ne fait rien.

Le jeton vient de l'environnement, jamais de la ligne de commande :
CF_API_TOKEN, « Zone : DNS : Edit » sur la zone. Il n'est jamais affiché.
"""

import argparse
import http.client
import ipaddress
import json
import os
import re
import socket
import ssl
import sys
import urllib.parse

# Seule adresse appelée par ce script : ni variable d'environnement ni argument
# ne peut la changer.
API_HOST = "api.cloudflare.com"
API = f"https://{API_HOST}/client/v4"
DEFAULT_ZONE = "e524a3d2d617273092e73a7659b9c100"
RECORDS_FILE = os.path.join(os.path.dirname(os.path.abspath(__file__)), "records.json")
TYPES = ("A", "AAAA", "CNAME")
MANAGED_FIELDS = ("content", "proxied", "ttl", "comment")


class DnsError(Exception):
	"""Un réglage manque, ou Cloudflare a refusé."""


def checked_url(path: str) -> str:
	"""Adresse complète d'un appel, après contrôle du schéma et de l'hôte."""
	url = f"{API}{path}"
	parts = urllib.parse.urlsplit(url)
	if parts.scheme != "https" or parts.hostname != API_HOST:
		raise DnsError(f"appel refusé vers {url}")
	return url


def is_public(address: str) -> bool:
	ip = ipaddress.ip_address(address.split("%")[0])
	return ip.is_global and not ip.is_multicast and not ip.is_reserved


def public_addresses(host: str) -> list:
	"""Adresses d'un nom, après refus de toute adresse non publique."""
	try:
		infos = socket.getaddrinfo(host, 443, type=socket.SOCK_STREAM)
	except socket.gaierror as error:
		raise DnsError(f"{host} : résolution impossible ({error})") from error
	addresses = list(dict.fromkeys(info[4][0] for info in infos))
	for address in addresses:
		if not is_public(address):
			raise DnsError(f"{host} : {address} n'est pas une adresse publique, appel refusé")
	return addresses


class PinnedHTTPSConnection(http.client.HTTPSConnection):
	"""Connexion à une adresse déjà contrôlée. Le certificat reste vérifié pour
	le nom de l'API : un changement de résolution entre le contrôle et la
	connexion est sans effet."""

	def __init__(self, address: str):
		super().__init__(address, timeout=30, context=ssl.create_default_context())

	def connect(self):
		sock = socket.create_connection((self.host, 443), self.timeout)
		self.sock = self._context.wrap_socket(sock, server_hostname=API_HOST)


def pinned_request(method: str, url: str, headers: dict, body) -> tuple:
	"""Envoi à une adresse vérifiée. Aucune redirection n'est suivie : une
	réponse 3xx remonte comme un refus."""
	parts = urllib.parse.urlsplit(url)
	target = parts.path + (f"?{parts.query}" if parts.query else "")
	try:
		connection = PinnedHTTPSConnection(public_addresses(parts.hostname)[0])
		connection.request(method, target, body=body, headers={**headers, "Host": API_HOST})
		response = connection.getresponse()
		status, text = response.status, response.read().decode("utf-8")
		connection.close()
	except (OSError, http.client.HTTPException, ssl.SSLError) as error:
		raise DnsError(f"{API_HOST} injoignable ({error})") from error
	return status, text


class Cloudflare:
	"""L'API de Cloudflare, limitée aux enregistrements d'une zone."""

	def __init__(self, token: str, zone: str, transport=pinned_request):
		# Un jeton ne contient que des caractères imprimables d'imprimerie. Un
		# contrôle est posé avant le premier appel : une fin de ligne Windows
		# dans le fichier du jeton (vue le 2026-12-10) serait sinon recopiée par
		# le message d'erreur de la bibliothèque HTTP.
		if not token:
			raise DnsError("CF_API_TOKEN absent de l'environnement")
		if not re.fullmatch(r"[\x21-\x7e]+", token):
			raise DnsError("CF_API_TOKEN : caractère interdit (fin de ligne Windows ou espace dans le fichier du jeton)")
		if not re.fullmatch(r"[0-9a-f]{32}", zone):
			raise DnsError("CF_ZONE_ID : identifiant de zone invalide (32 caractères hexadécimaux)")
		self.zone = zone
		self.headers = {"Authorization": f"Bearer {token}", "Content-Type": "application/json"}
		# transport(méthode, url, en-têtes, corps) -> (statut, texte)
		self.transport = transport

	def ask(self, method: str, path: str, payload=None) -> dict:
		"""Réponse complète de Cloudflare ; un refus, la redirection comprise, lève DnsError."""
		body = json.dumps(payload).encode("utf-8") if payload is not None else None
		status, text = self.transport(method, checked_url(path), self.headers, body)
		try:
			answer = json.loads(text)
		except ValueError:
			answer = {}
		if not isinstance(answer, dict):
			answer = {}
		if status >= 300 or not answer.get("success"):
			errors = "; ".join(f"{e.get('code')}: {e.get('message')}" for e in answer.get("errors", []))
			raise DnsError(f"Cloudflare a refusé {method} {path} (HTTP {status}) {errors}".strip())
		return answer

	def call(self, method: str, path: str, payload=None):
		return self.ask(method, path, payload).get("result")

	def records(self) -> list:
		"""Tous les enregistrements de la zone."""
		found, page = [], 1
		while True:
			answer = self.ask("GET", f"/zones/{self.zone}/dns_records?per_page=500&page={page}")
			found.extend(answer.get("result") or [])
			if page >= (answer.get("result_info") or {}).get("total_pages", 1):
				return found
			page += 1

	def create(self, record):
		return self.call("POST", f"/zones/{self.zone}/dns_records", {f: record[f] for f in ("type", "name", *MANAGED_FIELDS)})

	def update(self, record_id, record):
		self.call("PATCH", f"/zones/{self.zone}/dns_records/{record_id}", {f: record[f] for f in MANAGED_FIELDS})

	def delete(self, record_id):
		self.call("DELETE", f"/zones/{self.zone}/dns_records/{record_id}")


def load_records(path=RECORDS_FILE) -> list:
	"""Enregistrements attendus, contrôlés."""
	with open(path, encoding="utf-8") as handle:
		records = json.load(handle)
	if not isinstance(records, list) or not records:
		raise DnsError(f"{os.path.basename(path)} : liste d'enregistrements attendue")
	seen = set()
	for record in records:
		name = record.get("name", "").lower().rstrip(".")
		if record.get("type") not in TYPES:
			raise DnsError(f"{name or '?'} : type {', '.join(TYPES)} attendu")
		if not name.endswith(".fidfh.org"):
			raise DnsError(f"{name or '?'} : nom attendu sous fidfh.org")
		if not isinstance(record.get("content"), str) or not record["content"]:
			raise DnsError(f"{name} : contenu attendu")
		if not isinstance(record.get("proxied"), bool):
			raise DnsError(f"{name} : proxied vrai ou faux")
		record["name"] = name
		record.setdefault("ttl", 1)
		record.setdefault("comment", "")
		if record["proxied"] and record["ttl"] != 1:
			raise DnsError(f"{name} : un enregistrement proxied a pour TTL 1 (automatique)")
		if (record["type"], name) in seen:
			raise DnsError(f"{name} : doublon dans {os.path.basename(path)}")
		seen.add((record["type"], name))
	return records


def differs(actual: dict, wanted: dict) -> list:
	"""Champs qui diffèrent entre la zone et le réglage attendu. Un texte absent
	vaut chaîne vide ; « proxied » faux reste faux."""
	changes = []
	for field in MANAGED_FIELDS:
		current = actual.get(field)
		if field in ("comment", "content") and current is None:
			current = ""
		if current != wanted[field]:
			changes.append(field)
	return changes


def compare(zone_records: list, wanted: list) -> dict:
	"""Écart entre la zone et les enregistrements attendus. Le plus ancien
	enregistrement de même nom et type sert de référence ; les autres sont des
	doublons. Rien d'autre n'est regardé ni touché."""
	plan = {"create": [], "update": [], "duplicate": [], "unchanged": []}
	for record in wanted:
		same = [r for r in zone_records if r["type"] == record["type"] and r["name"].lower().rstrip(".") == record["name"]]
		if not same:
			plan["create"].append(record)
			continue
		primary, *others = sorted(same, key=lambda r: r.get("created_on") or "")
		fields = differs(primary, record)
		plan["update" if fields else "unchanged"].append((primary, record, fields))
		plan["duplicate"].extend(others)
	return plan


def show(plan: dict) -> None:
	for record in plan["create"]:
		print(f"à créer     {record['type']} {record['name']} → {record['content']} (proxied={record['proxied']})")
	for actual, record, fields in plan["update"]:
		print(f"à mettre à jour {record['type']} {record['name']} : {', '.join(fields)}")
	for record in plan["duplicate"]:
		print(f"doublon     {record['type']} {record['name']} id={record['id']} contenu={record['content']}")
	for actual, record, fields in plan["unchanged"]:
		print(f"conforme    {record['type']} {record['name']}")
	if all(not plan[key] for key in ("create", "update", "duplicate")):
		print("Rien à faire : la zone est conforme.")


def delete_names(api: Cloudflare, names: list, confirmed: bool) -> int:
	"""Supprime tous les enregistrements des noms donnés, type compris."""
	targets = {name.lower().rstrip(".") for name in names}
	found = [r for r in api.records() if r["name"].lower().rstrip(".") in targets]
	if not found:
		print("Rien à supprimer : aucun de ces noms n'existe dans la zone.")
		return 0
	for record in found:
		print(f"à supprimer {record['type']} {record['name']} id={record['id']} contenu={record['content']}")
	if not confirmed:
		print("Rien supprimé : ajouter --yes.")
		return 0
	for record in found:
		api.delete(record["id"])
		print(f"supprimé   {record['type']} {record['name']}")
	return 0


def run(argv=None, transport=pinned_request) -> int:
	parser = argparse.ArgumentParser(description="Enregistrements DNS de fidfh.org sur Cloudflare.")
	parser.add_argument("action", choices=("plan", "apply", "delete"))
	parser.add_argument("names", nargs="*", help="avec delete : noms à retirer")
	parser.add_argument("--clean-duplicates", action="store_true", help="avec apply : supprime les doublons")
	parser.add_argument("--yes", action="store_true", help="avec delete : confirmer la suppression")
	parser.add_argument("--records", default=RECORDS_FILE, help=f"fichier des enregistrements attendus ({os.path.basename(RECORDS_FILE)})")
	args = parser.parse_args(argv)

	try:
		api = Cloudflare(os.environ.get("CF_API_TOKEN", ""), os.environ.get("CF_ZONE_ID", DEFAULT_ZONE), transport)
		if args.action == "delete":
			if not args.names:
				parser.error("delete attend au moins un nom")
			return delete_names(api, args.names, args.yes)
		plan = compare(api.records(), load_records(args.records))
		show(plan)
		if args.action == "plan":
			return 0
		for record in plan["create"]:
			api.create(record)
			print(f"créé       {record['type']} {record['name']}")
		for actual, record, fields in plan["update"]:
			api.update(actual["id"], record)
			print(f"mis à jour {record['name']} : {', '.join(fields)}")
		if args.clean_duplicates:
			for record in plan["duplicate"]:
				api.delete(record["id"])
				print(f"doublon supprimé {record['type']} {record['name']} id={record['id']}")
		elif plan["duplicate"]:
			print(f"{len(plan['duplicate'])} doublon(s) laissé(s) : --clean-duplicates pour les retirer")
		return 0
	except DnsError as error:
		print(f"erreur : {error}", file=sys.stderr)
		return 1


if __name__ == "__main__":
	sys.exit(run())
