#!/usr/bin/env python3
"""Sert le préseed d'une VM FIDFH, et rien d'autre.

Lancé par vm-create.sh, pour la durée d'une seule installation :

    { printf '%s\\n' "$PHRASE_LUKS"; cat preseed.cfg; } |
        python3 serve-preseed.py <port> <adresse> <jeton>

L'entrée standard porte la phrase de passe LUKS sur sa première ligne, puis le
préseed. Deux chemins répondent, et eux seuls :

  - /<jeton>/preseed.cfg   : le préseed (il contient lui aussi la phrase de
                             passe et le hachage du mot de passe de bastien) ;
  - /<jeton>/passphrase    : la phrase de passe seule, que la commande finale
                             de l'installateur reprend pour lier Clevis à Tang.
                             Elle ne figure donc dans aucune commande affichée.

Les deux traversent le pont de la VM, en HTTP. Pour qu'un voisin du pont ne
puisse pas les lire pendant l'installation :

  - le jeton est tiré au hasard (256 bits) par vm-create.sh et ne figure que
    sur la ligne de noyau de la VM concernée ;
  - aucune liste de dossier, aucun fichier lu, aucune autre méthode : le contenu
    arrive par l'entrée standard au lancement et reste en mémoire.

Le journal des requêtes part sur stderr (vm-create.sh le garde dans
factory/http-<vmid>.log), sans le jeton.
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
        if self.path == CHEMIN_PRESEED:
            corps = CORPS
        elif self.path == CHEMIN_PHRASE:
            corps = PHRASE
        else:
            self.repond(404)
            return
        self.send_response(200)
        self.send_header("Content-Type", "text/plain; charset=utf-8")
        self.send_header("Content-Length", str(len(corps)))
        self.end_headers()
        self.wfile.write(corps)

    def do_HEAD(self):
        self.repond(404)

    def log_message(self, format_, *args):
        # Le chemin demandé porte le jeton : il est masqué dans le journal.
        texte = format_ % args
        texte = texte.replace(JETON, "…")
        sys.stderr.write("%s %s\n" % (self.address_string(), texte))
        sys.stderr.flush()


def main():
    global CHEMIN_PRESEED, CHEMIN_PHRASE, CORPS, PHRASE, JETON
    if len(sys.argv) != 4:
        sys.stderr.write(__doc__)
        sys.exit(2)
    port, adresse, jeton = sys.argv[1], sys.argv[2], sys.argv[3]
    JETON = jeton
    CHEMIN_PRESEED = "/" + jeton + "/preseed.cfg"
    CHEMIN_PHRASE = "/" + jeton + "/passphrase"
    bruts = sys.stdin.buffer.read()
    PHRASE, separateur, CORPS = bruts.partition(b"\n")
    if not separateur or not PHRASE or not CORPS:
        sys.stderr.write("serve-preseed : entrée standard incomplète (phrase de passe puis préseed)\n")
        sys.exit(2)
    # Signale à vm-create.sh qu'il peut effacer le fichier rendu.
    sys.stderr.write("serve-preseed : prêt\n")
    sys.stderr.flush()
    serveur = http.server.HTTPServer((adresse, int(port)), Traitement)
    serveur.serve_forever()


if __name__ == "__main__":
    main()
