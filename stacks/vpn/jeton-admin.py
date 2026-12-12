#!/usr/bin/env python3
"""NetBird — jeton personnel d'un compte, sans navigateur.

En environnement de test, personne ne se connecte au tableau de bord : ce
script fait la même chose que lui, avec le compte de test « alice » (créé par
configure-realm.sh).

En production, il sert à l'amorçage : la première connexion, qui crée le
domaine NetBird et en fait l'administrateur, se fait avec le compte d'amorçage
du realm interne (install.sh). Le compte, son mot de passe, le nom et la durée
du jeton sont alors donnés par l'environnement :

  NETBIRD_LOGIN                 le compte (défaut : alice)
  NETBIRD_LOGIN_PASSWORD_KEY    la clé du .env qui porte son mot de passe
                                (défaut : TEST_ALICE_PASSWORD)
  NETBIRD_TOKEN_NAME            le nom du jeton personnel (défaut : fidfh-test)
  NETBIRD_TOKEN_DAYS            sa durée en jours (défaut : 1)

Une page de connexion qui revient trois fois de suite est un formulaire que ce
script ne sait pas remplir (vue à l'amorçage de production : la fiche à
compléter d'un compte sans adresse) : il s'arrête en le disant.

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
import http.cookiejar
import json
import os
import re
import secrets
import socket
import ssl
import sys
import urllib.error
import urllib.parse
import urllib.request

CLIENT = "netbird_client"
PORT_RESEAU = 53000
# Ceux de management.json (ligne de commande). Le « api » des exemples NetBird
# est une coutume d'Auth0 : Keycloak Interne ne le connaît pas et refuse toute
# la demande (« invalid_scope ») — vu au rodage.
SCOPES = "openid profile email offline_access"
LOGIN = os.environ.get("NETBIRD_LOGIN", "alice")
CLE_MOT_DE_PASSE = os.environ.get("NETBIRD_LOGIN_PASSWORD_KEY", "TEST_ALICE_PASSWORD")
NOM_JETON = os.environ.get("NETBIRD_TOKEN_NAME", "fidfh-test")
try:
    DUREE_JETON = int(os.environ.get("NETBIRD_TOKEN_DAYS", "1"))
except ValueError:
    arreter("NETBIRD_TOKEN_DAYS n'est pas un nombre de jours")
if not 1 <= DUREE_JETON <= 365:  # bornes de l'API (spec de NetBird)
    arreter("NETBIRD_TOKEN_DAYS doit être entre 1 et 365 jours")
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


def tracer(message):
    """Une ligne d'avancement, sur le canal d'erreur : des codes, des chemins et
    des noms de champs — jamais une valeur (ni le mot de passe, ni un code)."""
    sys.stderr.write("  %s\n" % message)


def chemin_de(url):
    """L'hôte et le chemin d'une adresse, sans sa chaîne de requête."""
    decoupe = urllib.parse.urlsplit(url)
    return decoupe.netloc + decoupe.path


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


MOT_DE_PASSE = secret_du_dotenv(CLE_MOT_DE_PASSE)


class ConnexionPublique(http.client.HTTPSConnection):
    """Connexion au proxy de la DMZ, sous le nom public (SNI) du service."""

    def __init__(self, hote, contexte):
        super().__init__(hote, 443, context=contexte, timeout=20)

    def connect(self):
        brut = socket.create_connection((PROXY_IP, self.port), self.timeout)
        self.sock = self._context.wrap_socket(brut, server_hostname=self.host)


# Keycloak tient sa session de connexion dans des cookies : sans eux, chaque
# envoi du formulaire rouvre une session vide, et la page de connexion revient
# indéfiniment (vu au rodage). Un seul pot de cookies, pour tout l'échange.
JAR = http.cookiejar.CookieJar()


class SansRedirection(urllib.request.HTTPRedirectHandler):
    """Les redirections reviennent à l'appelant : c'est lui qui les suit, une à une (et personne ne joint l'adresse de rappel)."""

    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


class VersLeProxy(urllib.request.HTTPSHandler):
    """HTTPS sous le nom public, joint par l'adresse du proxy de la DMZ."""

    def __init__(self, contexte):
        super().__init__()
        self.contexte = contexte

    def https_open(self, requete):
        return self.do_open(self.une_connexion, requete, context=self.contexte, check_hostname=None)

    def une_connexion(self, hote, **kwargs):
        return ConnexionPublique(hote, self.contexte)


OUVREUR = urllib.request.build_opener(
    urllib.request.ProxyHandler({}),
    SansRedirection(),
    VersLeProxy(ssl.create_default_context(cafile=os.environ.get("FIDFH_CACERT") or None)),
    urllib.request.HTTPCookieProcessor(JAR),
)


def ouvrir(url, methode="GET", corps=None, entetes=None):
    """Requête HTTP. Les redirections ne sont pas suivies : c'est l'appelant qui décide."""
    decoupe = urllib.parse.urlsplit(url)
    requete = urllib.request.Request(url, data=corps, method=methode, headers=dict(entetes or {}))
    try:
        reponse = OUVREUR.open(requete, timeout=20)
    except urllib.error.HTTPError as erreur:
        reponse = erreur  # une réponse comme une autre, une redirection comprise
    except urllib.error.URLError as erreur:
        motif = erreur.reason
        if isinstance(motif, ssl.SSLError):
            arreter("TLS refusé vers %s : %s (autorité locale absente du faisceau ?)" % (decoupe.hostname, motif.verify_message))
        arreter("%s injoignable : %s" % (decoupe.hostname, motif))
    except OSError as erreur:
        arreter("%s injoignable : %s" % (decoupe.hostname, erreur))
    try:
        brut = reponse.read()
        return reponse.status, {k.lower(): v for k, v in reponse.headers.items()}, brut
    finally:
        reponse.close()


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
empreinte_precedente = None
repetitions = 0
for etape in range(ETAPES_MAX):
    etat, entetes, brut = ouvrir(courante, methode, corps, {"Content-Type": FORMULAIRE})
    if etat in (301, 302, 303, 307, 308):
        suivante = entetes.get("location", "")
        tracer("étape %s : %s %s" % (etape + 1, etat, "rappel du client" if suivante.startswith(rappel) else chemin_de(suivante)))
        if suivante.startswith(rappel):
            reponse = urllib.parse.parse_qs(urllib.parse.urlsplit(suivante).query)
            if (reponse.get("state") or [""])[0] != etat_attendu:
                arreter("état de la connexion inattendu (réponse d'un autre échange)")
            code = (reponse.get("code") or [""])[0]
            if not code:
                # Un renvoi sans code porte le motif du refus (public, sans secret).
                arreter("Keycloak a refusé la demande de connexion : %s — %s" % (
                    (reponse.get("error") or ["sans motif"])[0],
                    " ".join((reponse.get("error_description") or [""])[0].split())))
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
        arreter("page sans formulaire à %s" % chemin_de(courante))
    formulaire_trouve = next((f for f in formulaires if 'name="username"' in f), formulaires[0])
    action = re.search(r'action="([^"]*)"', formulaire_trouve)
    if not action:
        arreter("formulaire sans action à %s" % chemin_de(courante))
    champs = {}
    for balise in re.findall(r"<input\b[^>]*>", formulaire_trouve):
        nom = re.search(r'\bname="([^"]*)"', balise)
        valeur = re.search(r'\bvalue="([^"]*)"', balise)
        if nom:
            champs[html.unescape(nom.group(1))] = html.unescape(valeur.group(1)) if valeur else ""
    avis = re.search(r'class="kc-feedback-text"[^>]*>(.*?)</', page, re.S)
    tracer("étape %s : page %s, %s formulaire(s), champs [%s]%s%s" % (
        etape + 1, chemin_de(courante), len(formulaires), ", ".join(champs),
        ", envoi vers " + chemin_de(urllib.parse.urljoin(courante, html.unescape(action.group(1)))),
        ", avis « %s »" % " ".join(avis.group(1).split()) if avis else ""))
    # Une page qui revient, champs identiques : un envoi que Keycloak refuse
    # (un formulaire à remplir autrement). Deux refus suffisent pour le dire.
    empreinte_page = (chemin_de(courante), tuple(sorted(champs)))
    if empreinte_page == empreinte_precedente:
        repetitions += 1
    else:
        repetitions, empreinte_precedente = 0, empreinte_page
    if repetitions >= 2:
        arreter("la page %s revient : envoi refusé par Keycloak (mot de passe refusé, ou formulaire [%s] à remplir autrement)" % (
            chemin_de(courante), ", ".join(champs)))
    if "username" in champs:
        champs["username"], champs["password"] = LOGIN, MOT_DE_PASSE
    courante = urllib.parse.urljoin(courante, html.unescape(action.group(1)))
    methode, corps = "POST", formulaire(champs)
if not code:
    arreter("connexion non terminée après %s étapes (avis ci-dessus)" % ETAPES_MAX)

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
# L'identifiant vient d'une réponse : il n'entre dans un chemin d'API que s'il
# a la forme attendue (un UUID : lettres hexadécimales et tirets, 36 caractères).
if not isinstance(identifiant, str) or not re.fullmatch(r"[0-9a-fA-F-]{36}", identifiant):
    arreter("l'API de gestion ne rend pas un identifiant de compte attendable")
etat, _, brut = api("POST", "/api/users/%s/tokens" % identifiant, acces,
                    {"name": NOM_JETON, "expires_in": DUREE_JETON})
if etat != 200:
    arreter("création du jeton personnel : code %s" % etat)
jeton = json.loads(brut).get("plain_token", "")
if not jeton:
    arreter("jeton personnel absent de la réponse de NetBird")
sys.stdout.write(jeton)
