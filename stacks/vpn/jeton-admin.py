#!/usr/bin/env python3
"""NetBird — jeton personnel du compte de test, sans navigateur (test seulement).

En production, la première connexion d'un administrateur au tableau de bord se
fait dans un navigateur, et le jeton personnel s'y crée. En environnement de
test, personne ne s'y connecte : ce script fait la même chose que le tableau de
bord, avec le compte de test « alice » (créé par configure-realm.sh).

  1. connexion de « alice » à Keycloak Interne par le chemin public (le proxy
     de la DMZ) : code d'autorisation et PKCE, rappel sur l'adresse de la ligne
     de commande NetBird (http://localhost:53000), autorisé pour ce client ;
  2. jeton d'accès échangé au point d'émission des jetons ;
  3. jeton personnel NetBird créé par l'API de gestion, qui accepte le jeton de
     la connexion comme « Bearer » (README du dépôt NetBird, « Accepted
     credentials ») : POST /api/users/{id}/tokens.

Le jeton personnel est écrit sur la sortie standard, pour le script qui
l'appelle (setup-key.sh le lit dans NETBIRD_PAT) : il n'est jamais affiché.

Paramètres, tous donnés par l'environnement :
  NETBIRD_DOMAIN         nom public de NetBird (test-vpn.fidfh.org)
  KC_ISSUER              émetteur de Keycloak Interne (https://…/auth/realms/…)
  FIDFH_PILE             dossier de la pile : son .env (0600, root) porte le mot
                         de passe du compte de test (TEST_ALICE_PASSWORD), lu ici
  DMZ_PROXY_IP           adresse du proxy de la DMZ, qui sert le nom public
  FIDFH_IP_DMZ           adresse de l'écouteur HTTP de l'API de gestion
  FIDFH_CACERT           autorités reconnues (facultatif : celles du système)
"""

import base64
import hashlib
import html
import http.client
import json
import os
import re
import secrets
import socket
import ssl
import sys
import urllib.parse

CLIENT = "netbird_client"
PORT_RESEAU = 53000
SCOPES = "openid profile email offline_access api"
NOM_JETON = "fidfh-test"
DUREE_JETON = 86400  # un jour : le temps du rodage
ETAPES_MAX = 12


def arreter(message):
    """Rend le motif d'arrêt sur le canal d'erreur, sans secret."""
    sys.stderr.write("erreur : %s\n" % message)
    sys.exit(1)


def parametre(nom):
    valeur = os.environ.get(nom, "")
    if not valeur:
        arreter("%s absent de l'environnement" % nom)
    return valeur


NOM_PUBLIC = parametre("NETBIRD_DOMAIN")
EMETTEUR = parametre("KC_ISSUER")
PROXY_IP = parametre("DMZ_PROXY_IP")
IP_DMZ = parametre("FIDFH_IP_DMZ")


def secret_du_dotenv(nom):
    """Valeur d'une variable du .env de la pile, écrite par install.sh (0600, root)."""
    chemin = os.path.join(parametre("FIDFH_PILE"), ".env")
    try:
        with open(chemin, encoding="utf-8") as fichier:
            lignes = fichier.read().splitlines()
    except OSError as erreur:
        arreter(".env de la pile illisible : %s" % erreur)
    for ligne in lignes:
        if ligne.startswith(nom + "="):
            valeur = ligne[len(nom) + 1:]
            if valeur:
                return valeur
    arreter("%s absent du .env de la pile" % nom)


MOT_DE_PASSE = secret_du_dotenv("TEST_ALICE_PASSWORD")


class ConnexionPublique(http.client.HTTPSConnection):
    """Connexion au proxy de la DMZ, sous le nom public (SNI) du service."""

    def __init__(self, hote, contexte):
        super().__init__(hote, 443, context=contexte, timeout=20)

    def connect(self):
        brut = socket.create_connection((PROXY_IP, self.port), self.timeout)
        self.sock = self._context.wrap_socket(brut, server_hostname=self.host)


def ouvrir(url, methode="GET", corps=None, entetes=None):
    """Requête HTTP. Les redirections ne sont pas suivies : c'est l'appelant qui décide."""
    decoupe = urllib.parse.urlsplit(url)
    if decoupe.scheme == "https":
        contexte = ssl.create_default_context(cafile=os.environ.get("FIDFH_CACERT") or None)
        connexion = ConnexionPublique(decoupe.hostname, contexte)
    else:
        connexion = http.client.HTTPConnection(decoupe.hostname, decoupe.port or 80, timeout=20)
    chemin = decoupe.path + ("?" + decoupe.query if decoupe.query else "")
    demande = dict(entetes or {})
    try:
        connexion.request(methode, chemin, body=corps, headers=demande)
        reponse = connexion.getresponse()
        brut = reponse.read()
        return reponse.status, {k.lower(): v for k, v in reponse.getheaders()}, brut
    except ssl.SSLError as erreur:
        arreter("TLS refusé vers %s (%s) : autorité locale absente du faisceau ?" % (decoupe.hostname, erreur.reason))
    except OSError as erreur:
        arreter("%s injoignable : %s" % (decoupe.hostname, erreur))
    finally:
        connexion.close()


FORMULAIRE = "application/x-www-form-urlencoded"
JSON = "application/json"


def formulaire(champs):
    return urllib.parse.urlencode(champs).encode()


def api(methode, chemin, jeton, corps=None):
    """Appel de l'API de gestion : l'écouteur HTTP de la VM, l'en-tête Host du nom public."""
    entetes = {"Host": NOM_PUBLIC, "Authorization": "Bearer " + jeton}
    if corps is not None:
        entetes["Content-Type"] = JSON
        corps = json.dumps(corps).encode()
    return ouvrir("http://%s:8080%s" % (IP_DMZ, chemin), methode, corps, entetes)


# --- 1. Connexion : code d'autorisation et PKCE ---------------------------------
etat, _, brut = ouvrir(EMETTEUR + "/.well-known/openid-configuration")
if etat != 200:
    arreter("découverte OpenID de Keycloak Interne : code %s" % etat)
decouverte = json.loads(brut)
verificateur = secrets.token_urlsafe(64)
defi = base64.urlsafe_b64encode(hashlib.sha256(verificateur.encode()).digest()).rstrip(b"=").decode()
etat_attendu = secrets.token_urlsafe(24)
rappel = "http://localhost:%d" % PORT_RESEAU
courante = decouverte["authorization_endpoint"] + "?" + urllib.parse.urlencode({
    "client_id": CLIENT,
    "redirect_uri": rappel,
    "response_type": "code",
    "scope": SCOPES,
    "state": etat_attendu,
    "code_challenge": defi,
    "code_challenge_method": "S256",
})
methode, corps = "GET", None
code = None
for _ in range(ETAPES_MAX):
    etat, entetes, brut = ouvrir(courante, methode, corps, {"Content-Type": FORMULAIRE})
    if etat in (301, 302, 303, 307, 308):
        suivante = entetes.get("location", "")
        if suivante.startswith(rappel):
            reponse = urllib.parse.parse_qs(urllib.parse.urlsplit(suivante).query)
            code = (reponse.get("code") or [""])[0]
            if (reponse.get("state") or [""])[0] != etat_attendu:
                arreter("état de la connexion inattendu (réponse d'un autre échange)")
            break
        courante, methode, corps = suivante, "GET", None
        continue
    if etat != 200:
        arreter("connexion : code %s à %s" % (etat, urllib.parse.urlsplit(courante).netloc))
    page = brut.decode("utf-8", "replace")
    # Le formulaire qui porte la saisie du compte, sinon le seul de la page (une
    # étape sans saisie, comme une confirmation).
    formulaires = re.findall(r"(<form\b.*?</form>)", page, re.S)
    if not formulaires:
        arreter("page sans formulaire à %s" % urllib.parse.urlsplit(courante).path)
    formulaire_trouve = next((f for f in formulaires if 'name="username"' in f), formulaires[0])
    action = re.search(r'action="([^"]*)"', formulaire_trouve)
    if not action:
        arreter("formulaire sans action à %s" % urllib.parse.urlsplit(courante).path)
    champs = {}
    for balise in re.findall(r"<input\b[^>]*>", formulaire_trouve):
        nom = re.search(r'\bname="([^"]*)"', balise)
        valeur = re.search(r'\bvalue="([^"]*)"', balise)
        if nom:
            champs[html.unescape(nom.group(1))] = html.unescape(valeur.group(1)) if valeur else ""
    if "username" in champs:
        champs["username"], champs["password"] = "alice", MOT_DE_PASSE
    courante = urllib.parse.urljoin(courante, html.unescape(action.group(1)))
    methode, corps = "POST", formulaire(champs)
if not code:
    arreter("connexion non terminée après %s étapes" % ETAPES_MAX)

# --- 2. Jeton d'accès --------------------------------------------------------------
etat, _, brut = ouvrir(decouverte["token_endpoint"], "POST", formulaire({
    "grant_type": "authorization_code",
    "code": code,
    "redirect_uri": rappel,
    "client_id": CLIENT,
    "code_verifier": verificateur,
}), {"Content-Type": FORMULAIRE})
if etat != 200:
    arreter("échange du code d'autorisation : code %s" % etat)
acces = json.loads(brut)["access_token"]

# --- 3. Jeton personnel --------------------------------------------------------------
etat, _, brut = api("GET", "/api/users/current", acces)
if etat != 200:
    arreter("API de gestion NetBird avec le jeton de connexion : code %s" % etat)
identifiant = json.loads(brut)["id"]
etat, _, brut = api("POST", "/api/users/%s/tokens" % identifiant, acces,
                    {"name": NOM_JETON, "expires_in": DUREE_JETON})
if etat != 200:
    arreter("création du jeton personnel : code %s" % etat)
jeton = json.loads(brut).get("plain_token", "")
if not jeton:
    arreter("jeton personnel absent de la réponse de NetBird")
sys.stdout.write(jeton)
