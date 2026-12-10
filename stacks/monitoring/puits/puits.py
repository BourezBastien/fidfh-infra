#!/usr/bin/env python3
"""Puits de réception des alertes — environnement de test de la pile « monitoring ».

Un serveur HTTP et un serveur SMTP minimaux, en boucle locale de la VM, qui gardent
ce qu'Alertmanager leur envoie. La batterie (tests M4 et M5) lit les compteurs :

    GET  http://127.0.0.1:8088/recus?alerte=<nom>    {"mail": N, "discord": N}
    POST http://127.0.0.1:8088/remise-a-zero         {}

« mail » compte les courriels reçus par le serveur SMTP (port 2525) dont le texte
contient le nom de l'alerte ; « discord », les notifications reçues par HTTP. En
production, ce service n'existe pas : les vrais récepteurs (SMTP o2switch, Discord).

Bibliothèque standard seulement. Rien d'écrit sur disque, rien de sensible : les
alertes de test ne parlent que des machines de test.
"""

import json
import re
import socketserver
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlsplit

PORT_HTTP = 8088
PORT_SMTP = 2525
GARDES = 200  # nombre de messages gardés, pour le diagnostic

VERROU = threading.Lock()
COURRIELS = []
DISCORD = []


def compter(nom):
    """Livraisons dont le texte contient le nom de l'alerte, dans chaque fil."""
    with VERROU:
        return {
            "mail": sum(1 for texte in COURRIELS if nom in texte),
            "discord": sum(1 for texte in DISCORD if nom in texte),
        }


class Http(BaseHTTPRequestHandler):
    """Les quatre chemins du puits ; rien n'est journalisé."""

    def log_message(self, format, *args):  # noqa: A002 - signature imposée
        pass

    def repondre(self, code, corps):
        corps = json.dumps(corps).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(corps)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(corps)

    def do_GET(self):
        adresse = urlsplit(self.path)
        if adresse.path == "/recus":
            nom = (parse_qs(adresse.query).get("alerte") or [""])[0]
            if not re.fullmatch(r"[A-Za-z0-9_-]{1,64}", nom):
                self.repondre(400, {"erreur": "alerte : un nom d alerte est attendu"})
                return
            self.repondre(200, compter(nom))
            return
        if adresse.path == "/tout":
            # Le diagnostic : les derniers messages reçus, tronnés.
            with VERROU:
                self.repondre(200, {
                    "mail": [texte[:2000] for texte in COURRIELS[-GARDES:]],
                    "discord": [texte[:2000] for texte in DISCORD[-GARDES:]],
                })
            return
        self.repondre(404, {"erreur": "chemin inconnu"})

    def do_POST(self):
        taille = int(self.headers.get("Content-Length") or 0)
        corps = self.rfile.read(taille).decode("utf-8", "replace") if taille else ""
        if urlsplit(self.path).path == "/remise-a-zero":
            with VERROU:
                COURRIELS.clear()
                DISCORD.clear()
            self.repondre(200, {})
            return
        # Tout le reste est une notification (le webhook Discord).
        with VERROU:
            DISCORD.append(corps)
            del DISCORD[:-GARDES]
        self.repondre(200, {})


class Smtp(socketserver.StreamRequestHandler):
    """SMTP en clair, sans authentification : ce que reçoit le puits compte."""

    def handle(self):
        self.wfile.write(b"220 puits.fidfh.test ESMTP puits\r\n")
        message = []
        donnees = False
        while True:
            ligne = self.rfile.readline(65536)
            if not ligne:
                return
            if donnees:
                if ligne in (b".\r\n", b".\n"):
                    donnees = False
                    with VERROU:
                        COURRIELS.append(b"".join(message).decode("utf-8", "replace"))
                        del COURRIELS[:-GARDES]
                    self.wfile.write(b"250 OK\r\n")
                else:
                    message.append(ligne)
                continue
            commande = ligne.decode("utf-8", "replace").strip()
            majuscules = commande.upper()
            if majuscules.startswith("EHLO"):
                # Ni STARTTLS, ni AUTH : le puits reçoit en clair, sans secret.
                self.wfile.write(b"250-puits\r\n250 SIZE 10485760\r\n")
            elif majuscules.startswith("HELO"):
                self.wfile.write(b"250 puits\r\n")
            elif majuscules.startswith(("MAIL FROM", "RCPT TO")) or majuscules in ("RSET", "NOOP"):
                self.wfile.write(b"250 OK\r\n")
            elif majuscules == "DATA":
                message = []
                donnees = True
                self.wfile.write(b"354 Fin du message par un point seul\r\n")
            elif majuscules == "QUIT":
                self.wfile.write(b"221 puits\r\n")
                return
            else:
                self.wfile.write(b"502 Commande inconnue\r\n")


def main():
    socketserver.TCPServer.allow_reuse_address = True
    serveur_smtp = socketserver.ThreadingTCPServer(("0.0.0.0", PORT_SMTP), Smtp)
    serveur_smtp.daemon_threads = True
    threading.Thread(target=serveur_smtp.serve_forever, daemon=True).start()
    serveur_http = ThreadingHTTPServer(("0.0.0.0", PORT_HTTP), Http)
    serveur_http.daemon_threads = True
    serveur_http.serve_forever()


if __name__ == "__main__":
    main()
