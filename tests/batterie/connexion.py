#!/usr/bin/env python3
"""Joue le rôle d'un navigateur pour la batterie, avec la bibliothèque standard seule.

    python3 connexion.py ouvrir       se connecter à une application
    python3 connexion.py demande      une requête, avec la session du pot
    python3 connexion.py formulaire   envoyer le formulaire qui porte un champ nommé
    python3 connexion.py deconnexion  fermer la session d'un site Frappe, puis aller à
                                      sa page de connexion (FIDFH_PAGE : page qui porte
                                      le jeton du site ; FIDFH_SUITE : page ensuite)
    python3 connexion.py fermer       oublier la session (efface le pot)

Paramètres, tous par l'environnement (aucun secret en argument de commande) :
    FIDFH_POT           fichier du pot de cookies (0600, dans /dev/shm)
    FIDFH_URL           adresse de départ, ou de la requête
    FIDFH_UTILISATEUR   compte (ouvrir)
    FIDFH_MDP           mot de passe (ouvrir ; vide : le formulaire n'est pas envoyé)
    FIDFH_RESOLUTION    « nom=ip », séparés par des espaces : ces noms publics sont
                        joints par une autre adresse que celle du DNS (les noms
                        internes, servis par l'inverseur de la VM VPN)
    FIDFH_METHODE       GET (défaut) ou POST (demande)
    FIDFH_CORPS         corps d'un POST, urlencodé (demande)
    FIDFH_CHERCHER      expression cherchée dans le corps de la réponse (demande)
    FIDFH_SUIVRE        « non » : les redirections ne sont pas suivies (demande ;
                        elles le sont par défaut)
    FIDFH_FORMULAIRE    nom du champ qui désigne le formulaire à envoyer (formulaire)

La sortie est un seul objet JSON : des codes, des chemins sans leur chaîne de
requête, des noms de paramètres, des noms d'hôte, la méthode et la présence d'un
corps. Jamais un cookie, un jeton, une valeur de paramètre ni un corps de
réponse. « ouvrir » suit les redirections une à une, remplit une fois le
formulaire qui demande le compte, et rend la main quand la page n'est plus une
redirection, au bout du compte d'étapes, ou devant un refus de connexion.
"""

import html
import http.client
import http.cookiejar
import json
import os
import re
import socket
import ssl
import sys
import urllib.error
import urllib.parse
import urllib.request

ETAPES_MAX = 15
REDIRECTIONS = (301, 302, 303, 307, 308)
FORMULAIRE = "application/x-www-form-urlencoded"


def arreter(message):
	sys.stderr.write("connexion : %s\n" % message)
	sys.exit(1)


def parametre(nom, defaut=""):
	return os.environ.get(nom, defaut)


POT = parametre("FIDFH_POT")
if not POT:
	arreter("FIDFH_POT absent de l'environnement")

RESOLUTION = {}
for paire in parametre("FIDFH_RESOLUTION").split():
	nom, _, ip = paire.partition("=")
	if nom and ip:
		RESOLUTION[nom] = ip


class Connexion(http.client.HTTPSConnection):
	"""Joint un nom public par l'adresse que fixe FIDFH_RESOLUTION, sinon par le DNS."""

	def __init__(self, hote, contexte):
		super().__init__(hote, 443, context=contexte, timeout=20)

	def connect(self):
		brut = socket.create_connection((RESOLUTION.get(self.host, self.host), self.port), self.timeout)
		self.sock = self._context.wrap_socket(brut, server_hostname=self.host)


class SansRedirection(urllib.request.HTTPRedirectHandler):
	"""Les redirections reviennent à l'appelant : c'est lui qui les suit, une à une."""

	def redirect_request(self, req, fp, code, msg, headers, newurl):
		return None


class Gestionnaire(urllib.request.HTTPSHandler):
	def __init__(self, contexte):
		super().__init__()
		self.contexte = contexte

	def https_open(self, requete):
		return self.do_open(self.une_connexion, requete, context=self.contexte, check_hostname=None)

	def une_connexion(self, hote, **kwargs):
		return Connexion(hote, self.contexte)


CONTEXTE = ssl.create_default_context()


def charger():
	"""Le pot de cookies du fichier (JSON), ou vide."""
	pot = http.cookiejar.CookieJar()
	if os.path.exists(POT):
		with open(POT, encoding="utf-8") as fichier:
			for valeurs in json.load(fichier):
				point = valeurs["domain"].startswith(".")
				pot.set_cookie(
					http.cookiejar.Cookie(
						version=0,
						name=valeurs["name"],
						value=valeurs["value"],
						port=None,
						port_specified=False,
						domain=valeurs["domain"],
						domain_specified=point,
						domain_initial_dot=point,
						path=valeurs["path"],
						path_specified=True,
						secure=valeurs["secure"],
						expires=valeurs["expires"],
						discard=valeurs["expires"] is None,
						comment=None,
						comment_url=None,
						rest={"HttpOnly": ""} if valeurs["httponly"] else {},
						rfc2109=False,
					)
				)
	return pot


def sauver(pot):
	"""Les cookies du pot, en JSON, dans un fichier 0600 (écrasé, jamais créé lisible)."""
	descripteur = os.open(POT, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
	try:
		os.write(
			descripteur,
			json.dumps(
				[
					{
						"name": cookie.name,
						"value": cookie.value,
						"domain": cookie.domain,
						"path": cookie.path,
						"secure": cookie.secure,
						"expires": cookie.expires,
						"httponly": cookie.has_nonstandard_attr("HttpOnly"),
					}
					for cookie in pot
				]
			).encode(),
		)
	finally:
		os.close(descripteur)


def ouvrir(url, methode="GET", corps=None, entetes=None):
	"""Une requête, sans suivre les redirections. Le pot est lu puis écrit."""
	pot = charger()
	ouvreur = urllib.request.build_opener(
		urllib.request.ProxyHandler({}),
		SansRedirection(),
		Gestionnaire(CONTEXTE),
		urllib.request.HTTPCookieProcessor(pot),
	)
	requete = urllib.request.Request(
		url,
		data=corps,
		method=methode,
		headers={
			"User-Agent": "fidfh-batterie",
			**({"Content-Type": FORMULAIRE} if corps is not None else {}),
			**(entetes or {}),
		},
	)
	try:
		reponse = ouvreur.open(requete, timeout=20)
	except urllib.error.HTTPError as erreur:
		reponse = erreur  # une réponse comme une autre, une redirection comprise
	except (urllib.error.URLError, OSError) as erreur:
		sauver(pot)
		arreter("%s injoignable (%s)" % (urllib.parse.urlsplit(url).hostname, getattr(erreur, "reason", erreur)))
	try:
		brut = reponse.read()
		return reponse.status, {k.lower(): v for k, v in reponse.headers.items()}, brut
	finally:
		sauver(pot)
		reponse.close()


def suivre(url, methode="GET", corps=None):
	"""Suit les redirections (un GET après chacune), jusqu'à la page finale ou au
	bout du compte d'étapes : rend l'état, les en-têtes, le corps et l'adresse."""
	etat, entetes, brut = None, {}, b""
	for _ in range(ETAPES_MAX):
		etat, entetes, brut = ouvrir(url, methode, corps)
		if etat not in REDIRECTIONS or not entetes.get("location"):
			break
		url, methode, corps = urllib.parse.urljoin(url, entetes["location"]), "GET", None
	return etat, entetes, brut, url


def decoder(brut):
	"""Le corps en texte. Les séquences d'échappement de JSON (« \\u00e9 ») sont
	décodées : un message d'erreur encodé en JSON se lit comme une page."""
	texte = brut.decode("utf-8", "replace")
	return re.sub(r"\\u([0-9a-fA-F]{4})", lambda m: chr(int(m.group(1), 16)), texte)


def sans_requete(url):
	"""L'adresse sans sa chaîne de requête ni son fragment."""
	parts = urllib.parse.urlsplit(url)
	return urllib.parse.urlunsplit((parts.scheme, parts.netloc, parts.path, "", ""))


def adresse(url):
	"""Le nom d'hôte et le chemin d'une adresse ; rien pour une adresse vide."""
	if not url:
		return None, None
	parts = urllib.parse.urlsplit(url)
	return parts.hostname, parts.path


def noms_parametres(url):
	"""Noms des paramètres de la chaîne de requête, sans leurs valeurs."""
	return sorted(urllib.parse.parse_qs(urllib.parse.urlsplit(url).query))


def formulaire_de(page, marqueur):
	"""Champs du premier formulaire qui porte la marque, et l'adresse où il
	s'envoie ; (None, "") s'il n'y en a pas."""
	for formulaire in re.findall(r"(<form\b.*?</form>)", page, re.S):
		if marqueur not in formulaire:
			continue
		action = re.search(r'action="([^"]*)"', formulaire)
		champs = {}
		for balise in re.findall(r"<input\b[^>]*>", formulaire):
			nom = re.search(r'\bname="([^"]*)"', balise)
			if nom:
				valeur = re.search(r'\bvalue="([^"]*)"', balise)
				champs[html.unescape(nom.group(1))] = html.unescape(valeur.group(1)) if valeur else ""
		return champs, (html.unescape(action.group(1)) if action else "")
	return None, ""


class Sortie(dict):
	"""L'objet JSON de sortie, écrit une seule fois en fin de programme."""

	def ecrire(self):
		print(json.dumps(self))


def connexion():
	"""Se connecter : suivre les redirections, saisir le compte une fois au plus."""
	url = parametre("FIDFH_URL")
	utilisateur = parametre("FIDFH_UTILISATEUR")
	mot_de_passe = parametre("FIDFH_MDP")
	if not url or not utilisateur:
		arreter("FIDFH_URL et FIDFH_UTILISATEUR sont requis")
	etat, entetes, brut, url = suivre(url)
	saisies = 0
	champs, action = formulaire_de(decoder(brut), 'name="username"')
	if champs is not None and mot_de_passe:
		champs["username"], champs["password"] = utilisateur, mot_de_passe
		etat, entetes, brut, url = suivre(urllib.parse.urljoin(url, action or url), "POST", urllib.parse.urlencode(champs).encode())
		saisies = 1
	page = decoder(brut)
	hote, chemin = adresse(url)
	Sortie(
		code=etat,
		hote=hote,
		chemin=chemin,
		saisies=saisies,
		formulaire_connexion=formulaire_de(page, 'name="username"')[0] is not None,
		refus="n'a pas accès à cette application" in page or "n'a pas accès à ce site" in page,
		inacheve=etat in REDIRECTIONS and bool(entetes.get("location")),
	).ecrire()


def demande():
	"""Une requête avec la session du pot ; les redirections sont suivies, et une
	boucle (une adresse déjà visitée) est signalée."""
	url = parametre("FIDFH_URL")
	suivre_redirections = parametre("FIDFH_SUIVRE", "oui") != "non"
	methode = parametre("FIDFH_METHODE", "GET") or "GET"
	# Un corps vide n'est pas un corps : la batterie pose la variable, vide,
	# pour une lecture. Un corps vide envoyé comme formulaire avec un GET
	# rendait 400 sur toute lecture (vu au rodage : aucune session reconnue).
	corps = parametre("FIDFH_CORPS") or None
	etat, entetes, brut = ouvrir(url, methode, corps.encode() if corps is not None else None)
	visitees = [sans_requete(url)]
	boucle = False
	while suivre_redirections and etat in REDIRECTIONS and entetes.get("location") and not boucle:
		url = urllib.parse.urljoin(url, entetes["location"])
		boucle = sans_requete(url) in visitees
		if boucle:
			break
		visitees.append(sans_requete(url))
		etat, entetes, brut = ouvrir(url)
	hote, chemin = adresse(url)
	localisation = urllib.parse.urljoin(url, entetes.get("location", "")) if entetes.get("location") else ""
	hote_lien, chemin_lien = adresse(localisation)
	cherché = parametre("FIDFH_CHERCHER")
	page = decoder(brut)
	Sortie(
		code=etat,
		hote=hote,
		chemin=chemin,
		etapes=len(visitees),
		boucle=boucle,
		visitees=[adresse(a)[0] for a in visitees],
		location_hote=hote_lien,
		location_chemin=chemin_lien,
		location_parametres=noms_parametres(localisation) if localisation else [],
			cherche=bool(re.search(cherché, page)) if cherché else None,
			methode=methode,
			corps_envoye=corps is not None,
			formulaire_connexion=formulaire_de(page, 'name="username"')[0] is not None,
		).ecrire()


def envoyer_formulaire():
	"""Envoyer le formulaire qui porte le champ FIDFH_FORMULAIRE, puis suivre."""
	url = parametre("FIDFH_URL")
	marqueur = 'name="%s"' % parametre("FIDFH_FORMULAIRE")
	# L'adresse donnée peut d'abord renvoyer (une déconnexion) : les
	# redirections sont suivies jusqu'à la page qui porte le formulaire.
	etat, entetes, brut, url = suivre(url)
	champs, action = formulaire_de(decoder(brut), marqueur)
	hote, chemin = adresse(url)
	if champs is None:
		Sortie(trouve=False, code=etat, hote=hote, chemin=chemin).ecrire()
		return
	etat, entetes, brut, finale = suivre(urllib.parse.urljoin(url, action or url), "POST", urllib.parse.urlencode(champs).encode())
	hote, chemin = adresse(finale)
	Sortie(
		trouve=True,
		code=etat,
		hote=hote,
		chemin=chemin,
		formulaire_connexion=formulaire_de(decoder(brut), 'name="username"')[0] is not None,
		inacheve=etat in REDIRECTIONS and bool(entetes.get("location")),
	).ecrire()


def deconnexion():
	"""Fermer la session d'un site Frappe comme son interface le fait : un POST à
	« /api/method/logout » (GET y est refusé), avec le jeton anti-falsification de
	la session, écrit dans ses pages ; puis aller à la page de connexion, renvoi
	par renvoi. Rend la page finale — jamais le jeton."""
	url = parametre("FIDFH_URL")
	origine = "https://%s" % urllib.parse.urlsplit(url).netloc
	jeton = ""
	for chemin in (parametre("FIDFH_PAGE"), "/app"):
		if not chemin:
			continue
		_, _, brut, _ = suivre(origine + chemin)
		trouve = re.search(r"""csrf_token["']?\s*[:=]\s*["']([A-Za-z0-9_-]+)""", decoder(brut))
		if trouve:
			jeton = trouve.group(1)
			break
	if not jeton:
		Sortie(trouve=False, hote=urllib.parse.urlsplit(origine).netloc, chemin="/api/method/logout").ecrire()
		return
	etat, _, _ = ouvrir(origine + "/api/method/logout", "POST", entetes={"X-Frappe-CSRF-Token": jeton})
	jeton = ""
	if etat != 200:
		Sortie(trouve=True, code=etat, hote=urllib.parse.urlsplit(origine).netloc, chemin="/api/method/logout").ecrire()
		return
	etat, _, brut, finale = suivre(origine + (parametre("FIDFH_SUITE") or "/login"))
	hote, chemin = adresse(finale)
	page = decoder(brut)
	Sortie(
		trouve=True,
		code=etat,
		hote=hote,
		chemin=chemin,
		formulaire_confirmlogout=formulaire_de(page, 'name="confirmLogout"')[0] is not None,
		formulaire_connexion=formulaire_de(page, 'name="username"')[0] is not None,
	).ecrire()


def fermer():
	if os.path.exists(POT):
		os.remove(POT)
	Sortie(ferme=True).ecrire()


{
	"ouvrir": connexion,
	"demande": demande,
	"formulaire": envoyer_formulaire,
	"deconnexion": deconnexion,
	"fermer": fermer,
}.get(sys.argv[1] if len(sys.argv) > 1 else "", lambda: arreter("usage : connexion.py ouvrir|demande|formulaire|deconnexion|fermer"))()
