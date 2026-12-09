#!/usr/bin/env python3
"""Sert le préseed d'une VM FIDFH, et rien d'autre.

Lancé par vm-create.sh, pour la durée d'une seule installation :

    python3 serve-preseed.py <port> <adresse> <jeton> < préseed.cfg

Le préseed contient la phrase de passe LUKS et le hachage du mot de passe de
bastien : il traverse le pont de la VM, en HTTP. Pour qu'un voisin du pont ne
puisse pas le lire pendant l'installation :

  - un seul chemin répond : /<jeton>/preseed.cfg, le jeton étant tiré au hasard
    (256 bits) par vm-create.sh et ne figurant que sur la ligne de noyau de la
    VM concernée ;
  - aucune liste de dossier, aucun fichier lu, aucune autre méthode : le
    contenu arrive par l'entrée standard au lancement et reste en mémoire.

Le journal des requêtes part sur stderr (vm-create.sh le garde dans
factory/http-<vmid>.log).
"""

import http.server
import sys


class Traitement(http.server.BaseHTTPRequestHandler):
	server_version = "fidfh-preseed"
	sys_version = ""

	def repond(self, code):
		self.send_response(code)
		self.send_header("Content-Type", "text/plain; charset=utf-8")
		self.send_header("Content-Length", "0")
		self.end_headers()

	def do_GET(self):
		if self.path != CHEMIN_ATTENDU:
			self.repond(404)
			return
		self.send_response(200)
		self.send_header("Content-Type", "text/plain; charset=utf-8")
		self.send_header("Content-Length", str(len(CORPS)))
		self.end_headers()
		self.wfile.write(CORPS)

	def do_HEAD(self):
		self.repond(404)

	def log_message(self, format_, *args):
		# Le chemin demandé porte le jeton : il est tronqué dans le journal.
		sys.stderr.write("%s %s\n" % (self.address_string(), format_ % args))
		sys.stderr.flush()


def main():
	global CHEMIN_ATTENDU, CORPS
	if len(sys.argv) != 4:
		sys.stderr.write(__doc__)
		sys.exit(2)
	port, adresse, jeton = sys.argv[1], sys.argv[2], sys.argv[3]
	CHEMIN_ATTENDU = "/" + jeton + "/preseed.cfg"
	CORPS = sys.stdin.buffer.read()
	if not CORPS:
		sys.stderr.write("serve-preseed : préseed vide sur l'entrée standard\n")
		sys.exit(2)
	# Signale à vm-create.sh qu'il peut effacer le fichier rendu.
	sys.stderr.write("serve-preseed : prêt\n")
	sys.stderr.flush()
	serveur = http.server.HTTPServer((adresse, int(port)), Traitement)
	serveur.serve_forever()


if __name__ == "__main__":
	main()
