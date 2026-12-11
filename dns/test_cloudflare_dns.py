"""Règles du script DNS, contre une API Cloudflare simulée. Aucun réseau.

    python3 -m unittest test_cloudflare_dns
"""

import contextlib
import io
import json
import os
import secrets
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import cloudflare_dns as dns

ZONE = "e524a3d2d617273092e73a7659b9c100"
TOKEN = secrets.token_urlsafe(24)


class FakeCloudflare:
	"""Ce que Cloudflare répond, gardé en mémoire."""

	def __init__(self, records=()):
		self.records = [dict(record, id=f"id{number}", created_on=f"2026-01-0{number + 1}") for number, record in enumerate(records)]
		self.calls = []
		self.status = 200

	def __call__(self, method, url, headers, body):
		self.calls.append((method, url.split("/client/v4")[1], headers, json.loads(body) if body else None))
		prefix = f"/zones/{ZONE}/dns_records"
		if method == "GET":
			return 200, json.dumps({"success": True, "result": self.records, "result_info": {"total_pages": 1}})
		record_id = url.rsplit("/", 1)[1]
		if method == "DELETE":
			self.records = [r for r in self.records if r["id"] != record_id]
			return 200, json.dumps({"success": True, "result": {}})
		payload = json.loads(body)
		if method == "POST":
			if self.status >= 400:
				return self.status, json.dumps({"success": False, "errors": [{"code": 1004, "message": "DNS Validation Error"}]})
			self.records.append(dict(payload, id="new", created_on="2026-02-01"))
		else:
			self.records = [dict(r, **payload) if r["id"] == record_id else r for r in self.records]
		return 200, json.dumps({"success": True, "result": {}})


def api(fake, token=TOKEN):
	return dns.Cloudflare(token, ZONE, transport=fake)


def zone_record(**changes):
	record = {"id": "x", "type": "A", "name": "id.fidfh.org", "content": "213.246.57.151", "proxied": True, "ttl": 1, "comment": "", "created_on": "2026-01-01"}
	record.update(changes)
	return record


def wanted(**changes):
	record = {"type": "A", "name": "id.fidfh.org", "content": "213.246.57.151", "proxied": True, "ttl": 1, "comment": ""}
	record.update(changes)
	return record


class TestCompare(unittest.TestCase):
	def test_nothing_on_an_empty_zone(self):
		plan = dns.compare([], [])
		self.assertEqual(plan, {"create": [], "update": [], "duplicate": [], "unchanged": []})

	def test_creates_what_is_missing(self):
		plan = dns.compare([], [wanted()])
		self.assertEqual([r["name"] for r in plan["create"]], ["id.fidfh.org"])
		self.assertEqual(plan["update"], [])

	def test_conforming_record_is_left_alone(self):
		plan = dns.compare([zone_record()], [wanted()])
		self.assertEqual(len(plan["unchanged"]), 1)
		self.assertEqual(plan["create"], plan["update"])

	def test_points_out_each_changed_field(self):
		for changes, field in (
			({"content": "203.0.113.9"}, "content"),
			({"proxied": False}, "proxied"),
			({"comment": "autre"}, "comment"),
		):
			with self.subTest(field=field):
				plan = dns.compare([zone_record(**changes)], [wanted()])
				self.assertEqual(plan["update"][0][2], [field])

	def test_oldest_record_is_the_reference_others_are_duplicates(self):
		older = zone_record(id="old", created_on="2025-01-01")
		newer = zone_record(id="new", content="203.0.113.9", created_on="2026-01-01")
		plan = dns.compare([newer, older], [wanted()])
		self.assertEqual(plan["unchanged"][0][0]["id"], "old")
		self.assertEqual([r["id"] for r in plan["duplicate"]], ["new"])

	def test_records_outside_the_list_are_never_touched(self):
		other = zone_record(id="other", name="www.fidfh.org", content="203.0.113.1")
		self.assertEqual(dns.compare([other], [wanted()])["create"], [wanted()])
		plan = dns.compare([other], [])
		self.assertEqual(plan["create"] + plan["update"] + plan["duplicate"], [])

	def test_name_is_case_insensitive(self):
		plan = dns.compare([zone_record(name="ID.FIDFH.ORG")], [wanted()])
		self.assertEqual(len(plan["unchanged"]), 1)


class TestRecords(unittest.TestCase):
	def test_file_of_the_repository_is_valid(self):
		names = [(r["type"], r["name"], r["proxied"]) for r in dns.load_records()]
		self.assertEqual(
			names,
			[
				("A", "id.fidfh.org", True),
				("A", "extranet.fidfh.org", True),
				("A", "formations.fidfh.org", True),
				("A", "chat.fidfh.org", True),
				("A", "visio.fidfh.org", True),
				("A", "sfu.fidfh.org", False),
				("A", "vpn.fidfh.org", False),
			],
		)

	def test_refuses_a_bad_file(self):
		for content in ("{}", "[]", '[{"type": "TXT", "name": "a.fidfh.org", "content": "x", "proxied": false}]', '[{"type": "A", "name": "a.example.org", "content": "x", "proxied": false}]'):
			with self.subTest(content=content), tempfile.TemporaryDirectory() as folder:
				path = Path(folder) / "records.json"
				path.write_text(content, encoding="utf-8")
				with self.assertRaises(dns.DnsError):
					dns.load_records(str(path))


class TestRun(unittest.TestCase):
	def run_dns(self, *argv, fake=None, env=None):
		fake = fake or FakeCloudflare()
		with patch.dict(os.environ, {"CF_API_TOKEN": TOKEN, "CF_ZONE_ID": ZONE}, clear=False), patch.object(dns, "RECORDS_FILE", str(Path(__file__).with_name("records.json"))):
			if env:
				os.environ.update(env)
			output = io.StringIO()
			with contextlib.redirect_stdout(output):
				code = dns.run(list(argv), transport=fake)
		return code, output.getvalue(), fake

	def test_apply_then_apply_again(self):
		code, out, fake = self.run_dns("apply")
		self.assertEqual(code, 0)
		self.assertIn("créé       A id.fidfh.org", out)
		self.assertIn("créé       A vpn.fidfh.org", out)
		code, out, fake = self.run_dns("apply", fake=fake)
		self.assertEqual((code, fake.records and len(fake.records)), (0, 7))
		self.assertIn("Rien à faire", out)

	def test_plan_writes_nothing(self):
		code, out, fake = self.run_dns("plan")
		self.assertEqual(code, 0)
		self.assertEqual(fake.records, [])
		self.assertIn("à créer", out)

	def test_apply_corrects_a_drifted_record(self):
		fake = FakeCloudflare([zone_record(proxied=False)])
		code, out, fake = self.run_dns("apply", fake=fake)
		self.assertEqual(code, 0)
		self.assertIn("mis à jour id.fidfh.org : proxied", out)
		self.assertTrue(fake.records[0]["proxied"])

	def test_duplicates_go_only_on_request(self):
		fake = FakeCloudflare([zone_record(), zone_record(id="dup", content="203.0.113.9")])
		code, out, fake = self.run_dns("apply", fake=fake)
		self.assertEqual(len(fake.records), 8)
		self.assertIn("doublon(s) laissé(s)", out)
		code, out, fake = self.run_dns("apply", "--clean-duplicates", fake=fake)
		self.assertEqual([r["content"] for r in fake.records if r["name"] == "id.fidfh.org"], ["213.246.57.151"])

	def test_delete_needs_the_names_and_the_confirmation(self):
		fake = FakeCloudflare([zone_record(name="id.fr.fidfh.org")])
		code, out, fake = self.run_dns("delete", "id.fr.fidfh.org", fake=fake)
		self.assertEqual(code, 0)
		self.assertEqual(len(fake.records), 1)
		self.assertIn("Rien supprimé", out)
		code, out, fake = self.run_dns("delete", "id.fr.fidfh.org", "--yes", fake=fake)
		self.assertEqual(fake.records, [])
		self.assertIn("supprimé   A id.fr.fidfh.org", out)

	def test_token_is_never_printed(self):
		fake = FakeCloudflare()
		fake.status = 403
		with contextlib.redirect_stderr(io.StringIO()) as errors:
			code, out, fake = self.run_dns("apply", fake=fake)
		self.assertEqual(code, 1)
		self.assertNotIn(TOKEN, out + errors.getvalue())
		self.assertIn("HTTP 403", errors.getvalue())

	def test_missing_token_names_the_variable(self):
		os.environ.pop("CF_API_TOKEN", None)
		with contextlib.redirect_stderr(io.StringIO()) as errors:
			code = dns.run(["plan"])
		os.environ["CF_API_TOKEN"] = TOKEN
		self.assertEqual(code, 1)
		self.assertIn("CF_API_TOKEN", errors.getvalue())


class TestCalls(unittest.TestCase):
	def test_only_the_api_is_called_over_https_with_the_zone(self):
		fake = FakeCloudflare()
		api(fake).records()
		method, path, headers, body = fake.calls[0]
		self.assertEqual(method, "GET")
		self.assertTrue(path.startswith(f"/zones/{ZONE}/dns_records?"))
		self.assertEqual(headers["Authorization"], f"Bearer {TOKEN}")

	def test_any_other_target_is_refused_before_the_request(self):
		fake = FakeCloudflare()
		with patch.object(dns, "API", "http://127.0.0.1:8080/client/v4"):
			with self.assertRaisesRegex(dns.DnsError, "appel refusé"):
				api(fake).records()
		with patch.object(dns, "API", "https://evil.example.org/client/v4"):
			with self.assertRaisesRegex(dns.DnsError, "appel refusé"):
				api(fake).records()
		self.assertEqual(fake.calls, [])

	def test_a_bad_zone_id_never_reaches_a_path(self):
		fake = FakeCloudflare()
		with self.assertRaisesRegex(dns.DnsError, "CF_ZONE_ID"):
			dns.Cloudflare(TOKEN, "../master", transport=fake)
		with self.assertRaisesRegex(dns.DnsError, "CF_ZONE_ID"):
			dns.Cloudflare(TOKEN, "", transport=fake)

	def test_a_redirect_counts_as_a_refusal(self):
		redirected = dns.Cloudflare(TOKEN, ZONE, transport=lambda *args: (302, ""))
		with self.assertRaisesRegex(dns.DnsError, "HTTP 302"):
			redirected.records()

	def test_non_public_addresses_are_refused(self):
		for address in ("127.0.0.1", "10.30.0.2", "169.254.169.254", "::1", "fe80::1", "100.64.0.1", "0.0.0.0", "224.0.0.1", "fc00::1"):
			with self.subTest(address=address):
				self.assertFalse(dns.is_public(address))
		for address in ("104.16.132.229", "2606:4700::6810:84e5"):
			with self.subTest(address=address):
				self.assertTrue(dns.is_public(address))

	def test_resolution_that_leaves_the_public_range_is_refused(self):
		with patch.object(dns.socket, "getaddrinfo", return_value=[(0, 0, 0, "", ("10.0.0.1", 443))]):
			with self.assertRaisesRegex(dns.DnsError, "pas une adresse publique"):
				dns.public_addresses(dns.API_HOST)


if __name__ == "__main__":
	unittest.main()
