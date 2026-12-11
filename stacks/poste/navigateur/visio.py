#!/usr/bin/env python3
"""visio.py — navigateurs automatisés des tests de la visio (batterie FIDFH).

Lancé dans le conteneur « navigateur » de l'appareil de test (pile « poste »),
un scénario par action. Rend son compte rendu en JSON sur sa dernière ligne
(« RESULTAT {…} ») et le détail sur l'erreur standard. Un scénario qui
s'interrompt rend quand même un compte rendu (clé « erreur »).

  python3 /scenarios/visio.py creer          --site https://test-visio.fidfh.org
  python3 /scenarios/visio.py conference     --site … --invite Jean
  python3 /scenarios/visio.py salle_attente  --site … --invite Jean --invite2 Marie
  python3 /scenarios/visio.py visiteur       --site …
  python3 /scenarios/visio.py interne        --site https://test-suite.fidfh.org --regles "MAP …"

La visio est celle de Frappe Suite (Meet) : son parcours, ses sélecteurs et
ses réglages de lancement sont ceux de sa propre suite de tests
(_ressources/suite/e2e/meet). Les navigateurs y ont une caméra et un
microphone factices (Chromium, « --use-fake-device-for-media-stream »).

Compte de l'hôte des scénarios : FIDFH_NAV_UTILISATEUR et FIDFH_NAV_MDP, dans
l'environnement du conteneur — jamais en argument, jamais dans une sortie.
"""

import argparse
import json
import os
import re
import sys
import time
from urllib.parse import quote, urlsplit

sys.path.insert(0, "/root/.local/lib/python3.12/site-packages")

from playwright.sync_api import sync_playwright

APERCU = "Ready to join?"
REJOINDRE = re.compile(r"^(Join meeting|Switch here)$")
EN_ATTENTE = "Waiting to be admitted"
# Le texte que la suite de tests de Suite attend après un refus de l'hôte
# (e2e/meet/specs/restricted-meeting.spec.ts) : le toast du frontal déployé.
REFUSE_PAR_HOTE = "The host denied your join request"
# Message de la prévision quand la session d'un invité est close (bannie,
# refusée, expirée).
BANNI = "You can’t join this meeting."
DISPOSITION = '[data-testid="meeting-layout"]'
TUILE = "[data-testid^='participant-tile-']"
DEMANDE = "[data-testid^='join-request-']"
CREER = "/api/v2/method/suite.meet.api.meeting.create"
ACCES = "/api/v2/method/suite.meet.api.meeting.check_meeting_access"
INVITE = "/api/v2/method/suite.meet.api.meeting.join_meeting_as_guest"
# Jeton anti-falsification du bureau, gardé à la connexion (connecter).
JETON_CSRF = ""

# Chromium : caméra et microphone factices, lecture automatique. La dernière
# option lève le contrôle « Local Network Access » (Chromium 142) : ce
# navigateur joue une machine d'Internet sur un appareil de test, qui résout
# les noms publics vers des adresses privées (les règles --host-resolver-rules
# de la batterie) — un vrai navigateur d'Internet résout les mêmes noms vers
# des adresses publiques et ne connaît pas ce blocage.
LANCEMENT = [
	"--use-fake-ui-for-media-stream",
	"--use-fake-device-for-media-stream",
	"--autoplay-policy=no-user-gesture-required",
	"--disable-features=LocalNetworkAccessChecks,PrivateNetworkAccessRestrictions,"
	"PrivateNetworkAccessRespectsRequests,BlockInsecurePrivateNetworkRequests",
]

# Chaque connexion WebRTC créée par la page est gardée : ses statistiques
# disent si le média part vers le serveur de flux.
RACCROCHE = """
(() => {
	const Orig = window.RTCPeerConnection;
	if (!Orig) return;
	window.__fidfh_pcs = [];
	window.RTCPeerConnection = function (...args) {
		const pc = new Orig(...args);
		window.__fidfh_pcs.push(pc);
		return pc;
	};
	window.RTCPeerConnection.prototype = Orig.prototype;
	Object.assign(window.RTCPeerConnection, Orig);
})();
"""


def journal(message):
	sys.stderr.write("visio : %s\n" % message)
	sys.stderr.flush()


def rendu(**compte):
	sys.stdout.write("RESULTAT %s\n" % json.dumps(compte, ensure_ascii=False))
	sys.stdout.flush()


def sans(mot_de_passe, texte):
	"""Un message d'erreur, sans le mot de passe s'il s'y trouvait."""
	return str(texte).replace(mot_de_passe, "<mot-de-passe>")


def lancer(pw, regles):
	"""Un Chromium : le navigateur entier (« chromium ») ; sans lui, celui que
	l'image installe par défaut."""
	args = list(LANCEMENT)
	if regles:
		args.append("--host-resolver-rules=" + regles)
	try:
		return pw.chromium.launch(channel="chromium", headless=True, args=args)
	except Exception as erreur:  # noqa: BLE001 - l'essai suivant dira
		journal("lancement du navigateur entier refusé : %s" % str(erreur)[:160])
	return pw.chromium.launch(headless=True, args=args)


def contexte(navigateur):
	c = navigateur.new_context(
		ignore_https_errors=True,
		permissions=["camera", "microphone"],
		viewport={"width": 1440, "height": 900},
	)
	c.add_init_script(RACCROCHE)
	return c


def connecter(page, site, utilisateur, mot_de_passe):
	"""Ouvre une session : la page demandée renvoie vers le fournisseur
	d'identité, où le formulaire est rempli une fois. Au retour, le jeton
	anti-falsification du bureau est gardé de côté (JETON_CSRF) : les pages de
	la salle (SPA) n'en portent pas, et certaines méthodes de l'hôte s'y
	émettent."""
	global JETON_CSRF
	hote = urlsplit(site).netloc
	page.goto(site + "/app", wait_until="domcontentloaded", timeout=60000)
	page.wait_for_url(lambda u: "/realms/" in urlsplit(u).path, timeout=60000)
	page.fill("#username", utilisateur)
	page.fill("#password", mot_de_passe)
	page.click("#kc-login")
	page.wait_for_url(
		lambda u: urlsplit(u).netloc == hote and "/realms/" not in urlsplit(u).path,
		timeout=60000,
	)
	page.wait_for_load_state("domcontentloaded")
	JETON_CSRF = page.evaluate("() => (window.frappe && (window.frappe.csrf_token || (window.frappe.boot && window.frappe.boot.csrf_token))) || ''")


def api(page, chemin, corps=None, methode=None):
	"""Un appel à l'API du site, avec la session et le jeton anti-falsification
	de la page — Frappe l'écrit dans ses pages (« frappe.csrf_token ») ou dans
	ses informations de démarrage. La page de la salle (SPA) n'en porte pas :
	celui du bureau de la connexion (JETON_CSRF) prend le relais. Rend le code
	HTTP et le corps (tronqué)."""
	return page.evaluate(
		"""async ({chemin, corps, methode, jeton}) => {
			const f = window.frappe || {};
			const csrf = f.csrf_token || (f.boot && f.boot.csrf_token) || jeton || '';
			const r = await fetch(chemin, {
				method: methode || (corps === null ? 'GET' : 'POST'),
				headers: {'Content-Type': 'application/json', 'X-Frappe-CSRF-Token': csrf, 'Accept': 'application/json'},
				body: corps === null ? undefined : JSON.stringify(corps),
				credentials: 'same-origin',
				redirect: 'manual',
			});
			return {code: r.status, corps: (await r.text()).slice(0, 2000)};
		}""",
		{"chemin": chemin, "corps": corps, "methode": methode, "jeton": JETON_CSRF},
	)


def valeur(reponse, cle):
	"""Un champ du corps JSON d'une réponse de l'API (v2 de Frappe : « data »)."""
	try:
		d = json.loads(reponse["corps"])
	except ValueError:
		return None
	return d.get(cle) if isinstance(d, dict) else None


def creer_salle(page, type_, invites):
	reponse = api(page, CREER, {"meeting_type": type_, "allow_guest": invites})
	salle = valeur(reponse, "data") or valeur(reponse, "message")
	if reponse["code"] != 200 or not isinstance(salle, str) or not salle:
		raise RuntimeError(
			"création de la salle refusée (code %s) : %s" % (reponse["code"], reponse["corps"][:200])
		)
	return salle


def supprimer_salle(a, page, salle):
	try:
		# La suppression s'émet du bureau, où le jeton anti-falsification est
		# porté : les pages de la salle (SPA) n'en portent pas, et la requête
		# partait sinon sans jeton (vu au rodage : les salles d'essai
		# restaient sur le site).
		page.goto(a.site + "/app", wait_until="domcontentloaded", timeout=60000)
		api(page, "/api/v2/document/Meet%20Room/" + quote(salle, safe=""), methode="DELETE")
	except Exception as erreur:  # noqa: BLE001 - le compte rendu prime
		journal("salle %s non supprimée : %s" % (salle, str(erreur)[:120]))


def methode_salle(page, salle, nom, corps):
	"""Une méthode du document de la salle (celles de son hôte)."""
	return api(
		page,
		"/api/v2/document/Meet%%20Room/%s/method/%s" % (quote(salle, safe=""), nom),
		corps,
	)


def attendre_texte(page, texte, delai=60):
	deadline = time.time() + delai
	while time.time() < deadline:
		vu = page.get_by_text(texte, exact=False)
		if vu.count() > 0 and vu.first.is_visible():
			return True
		time.sleep(0.5)
	return False


def rejoindre(page, site, salle):
	"""Ouvre la salle et clique sur « Join meeting » ; vrai si la réunion est
	rejointe (sa disposition et son bouton de fin d'appel)."""
	page.goto("%s/meet/%s" % (site, salle), wait_until="domcontentloaded", timeout=60000)
	bouton = page.get_by_role("button", name=REJOINDRE)
	bouton.wait_for(state="visible", timeout=60000)
	bouton.click()
	page.locator(DISPOSITION).wait_for(state="visible", timeout=60000)
	page.get_by_role("button", name="End call").wait_for(state="visible", timeout=30000)
	return True


def entrer_invité(page, site, salle, prenom):
	"""Un invité donne son prénom et demande à entrer."""
	page.goto("%s/meet/%s" % (site, salle), wait_until="domcontentloaded", timeout=60000)
	champ = page.get_by_placeholder("John Doe")
	champ.wait_for(state="visible", timeout=60000)
	champ.fill(prenom)
	bouton = page.get_by_role("button", name=REJOINDRE)
	bouton.wait_for(state="visible", timeout=30000)
	page.wait_for_timeout(300)
	bouton.click()


def video_recue(tuile, delai=45):
	"""La vidéo de la tuile d'un autre participant est-elle reçue et lue ? Le
	critère est celui de la suite de tests de Suite (e2e/meet/helpers/media.ts)."""
	video = tuile.locator("video").first
	video.wait_for(state="visible", timeout=delai * 1000)
	video.evaluate(
		"""(e) => {
			e.muted = true;
			if (e.paused) e.play().catch(() => {});
		}"""
	)
	etat = """(e) => {
		const q = e.getVideoPlaybackQuality ? e.getVideoPlaybackQuality() : null;
		const t = e.srcObject && e.srcObject.getVideoTracks ? e.srcObject.getVideoTracks()[0] : null;
		return {
			currentTime: e.currentTime,
			frames: q ? q.totalVideoFrames : 0,
			live: t ? t.readyState === 'live' : false,
			ready: e.readyState,
		};
	}"""
	deadline = time.time() + delai
	lue = None
	while time.time() < deadline:
		lue = video.evaluate(etat)
		if (lue["frames"] > 0 or lue["currentTime"] > 0) and lue["live"] and lue["ready"] >= 2:
			break
		time.sleep(0.5)
	else:
		return False
	time.sleep(3)
	apres = video.evaluate(etat)
	return apres["currentTime"] > lue["currentTime"] or apres["frames"] > lue["frames"]


def statistiques(page):
	"""Les connexions WebRTC connectées de la page, et leurs octets de vidéo."""
	try:
		return page.evaluate(
			"""async () => {
				const sortie = [];
				for (const pc of window.__fidfh_pcs || []) {
					if (pc.connectionState !== 'connected') continue;
					const stats = await pc.getStats();
					let recues = 0;
					let emises = 0;
					stats.forEach((r) => {
						if (r.type === 'inbound-rtp' && r.kind === 'video') recues += r.bytesReceived;
						if (r.type === 'outbound-rtp' && r.kind === 'video') emises += r.bytesSent;
					});
					sortie.push({etat: pc.connectionState, octetsVideoRecus: recues, octetsVideoEmis: emises});
				}
				return sortie;
			}"""
		)
	except Exception as erreur:  # noqa: BLE001
		journal("statistiques illisibles : %s" % str(erreur)[:120])
		return []


def part_vers_sfu(page):
	"""La page a-t-elle une connexion WebRTC active par laquelle de la vidéo
	est émise vers le serveur de flux ?"""
	for p in statistiques(page):
		if p["octetsVideoEmis"] > 10000:
			return True
	return False


# --- Scénarios --------------------------------------------------------------------


def scenario_creer(a, mdp):
	"""Un compte de l'annuaire crée une réunion dont les invités sans compte
	sont admis, et obtient son lien."""
	navigateur, page = ouverture(a, mdp)
	try:
		salle = creer_salle(page, "open", True)
		page.goto("%s/meet/%s" % (a.site, salle), wait_until="domcontentloaded", timeout=60000)
		apercu = attendre_texte(page, APERCU, 30)
		rendu(salle=salle, lien="/meet/" + salle, apercu=apercu)
		supprimer_salle(a, page, salle)
	finally:
		navigateur.close()


def scenario_conference(a, mdp):
	"""L'hôte rejoint sa réunion ; un invité sans compte entre avec son prénom ;
	la vidéo passe entre les deux navigateurs."""
	navigateur, page = ouverture(a, mdp)
	compte = {"hote_rejoint": False, "invite_rejoint": False, "hote_voit_invite": False, "invite_voit_hote": False}
	salle = None
	try:
		salle = creer_salle(page, "open", True)
		compte["hote_rejoint"] = rejoindre(page, a.site, salle)
		invite = contexte(navigateur)
		page_invite = invite.new_page()
		entrer_invité(page_invite, a.site, salle, a.invite)
		page_invite.locator(DISPOSITION).wait_for(state="visible", timeout=60000)
		compte["invite_rejoint"] = True
		journal("l invité est dans la réunion ; attente de sa vidéo chez l hôte")
		tuile = page.locator(TUILE).filter(has_text=a.invite)
		tuile.wait_for(state="visible", timeout=45000)
		compte["hote_voit_invite"] = video_recue(tuile)
		journal("vidéo de l invité chez l hôte : %s" % compte["hote_voit_invite"])
		if not compte["hote_voit_invite"]:
			journal("connexions de l hôte : %s" % json.dumps(statistiques(page), ensure_ascii=False)[:280])
		l_autre = page_invite.locator(TUILE).filter(has_not_text=a.invite)
		l_autre.first.wait_for(state="visible", timeout=45000)
		compte["invite_voit_hote"] = video_recue(l_autre.first)
		journal("vidéo de l hôte chez l invité : %s" % compte["invite_voit_hote"])
		if not compte["invite_voit_hote"]:
			journal("connexions de l invité : %s" % json.dumps(statistiques(page_invite), ensure_ascii=False)[:280])
		invite.close()
	finally:
		if salle:
			supprimer_salle(a, page, salle)
		rendu(**compte)
		navigateur.close()


def scenario_salle_attente(a, mdp):
	"""Réunion à admission : un invité attend, l'hôte l'admet ; un second attend,
	l'hôte le refuse ; le premier est banni et ne peut plus entrer."""
	navigateur, page = ouverture(a, mdp)
	compte = {"en_attente": False, "admise": False, "refusee": False, "banni": False}
	salle = None
	try:
		salle = creer_salle(page, "restricted", True)
		rejoindre(page, a.site, salle)
		premier = contexte(navigateur)
		page_premier = premier.new_page()
		entrer_invité(page_premier, a.site, salle, a.invite)
		page_premier.get_by_text(EN_ATTENTE, exact=False).first.wait_for(state="visible", timeout=60000)
		compte["en_attente"] = True
		demande = page.locator(DEMANDE).filter(has_text=a.invite)
		demande.wait_for(state="visible", timeout=45000)
		identifiant = demande.first.get_attribute("data-testid").replace("join-request-", "")
		demande.get_by_role("button", name="Admit").click()
		page_premier.locator(DISPOSITION).wait_for(state="visible", timeout=60000)
		compte["admise"] = True
		second = contexte(navigateur)
		page_second = second.new_page()
		entrer_invité(page_second, a.site, salle, a.invite2)
		page_second.get_by_text(EN_ATTENTE, exact=False).first.wait_for(state="visible", timeout=60000)
		demande = page.locator(DEMANDE).filter(has_text=a.invite2)
		demande.wait_for(state="visible", timeout=45000)
		demande.get_by_role("button", name="Deny").click()
		page_second.get_by_text(REFUSE_PAR_HOTE, exact=False).first.wait_for(state="visible", timeout=45000)
		compte["refusee"] = True
		second.close()
		# Le bannissement est celui de l'hôte, sur le document de la salle : la
		# méthode s'émet du bureau, où le jeton anti-falsification est porté.
		page.goto(a.site + "/app", wait_until="domcontentloaded", timeout=60000)
		reponse = methode_salle(page, salle, "ban_guest", {"guest_id": identifiant})
		journal("bannissement : code %s, corps %s" % (reponse["code"], reponse["corps"][:160]))
		page_premier.goto("%s/meet/%s" % (a.site, salle), wait_until="domcontentloaded", timeout=60000)
		# Le banni tente de nouveau d'entrer : sa session close est refusée et
		# le frontal lui répond qu'il ne peut plus joindre cette réunion.
		entrer_invité(page_premier, a.site, salle, a.invite)
		compte["banni"] = attendre_texte(page_premier, BANNI, 45)
		if not compte["banni"]:
			journal("page du banni : %s" % re.sub(r"\s+", " ", page_premier.evaluate("() => document.body.innerText"))[:200])
		premier.close()
	finally:
		if salle:
			supprimer_salle(a, page, salle)
		rendu(**compte)
		navigateur.close()


def scenario_visiteur(a, _mdp):
	"""Un visiteur sans compte ne crée pas de réunion : l'API le refuse, et le
	lien d'une salle inconnue le renvoie vers le fournisseur d'identité."""
	navigateur = lancer(a.pw, a.regles)
	compte = {"creation": None, "renvoie": False}
	try:
		v = contexte(navigateur)
		page = v.new_page()
		# Une réponse du site elle-même, où le visiteur reste sans compte.
		page.goto(a.site + "/api/method/ping", wait_until="domcontentloaded", timeout=60000)
		compte["creation"] = api(page, CREER, {"meeting_type": "open", "allow_guest": True})["code"]
		try:
			page.goto(
				"%s/meet/salle-inconnue-de-la-batterie" % a.site,
				wait_until="domcontentloaded",
				timeout=60000,
			)
			page.wait_for_url(lambda u: "/realms/" in urlsplit(u).path, timeout=45000)
			compte["renvoie"] = True
		except Exception as erreur:  # noqa: BLE001 - le compte rendu dit où
			# Sans renvoi : la page de connexion du site (« Sign in with
			# Keycloak ») ou une page d'erreur claire vaut renvoi — aucun
			# moyen d'entrer, aucune session ; une salle rejouable par un
			# visiteur est un défaut.
			visible = re.sub(r"\s+", " ", page.evaluate("() => document.body.innerText"))
			expli = re.search(
				r"sign in with keycloak|not found|does not exist|introuvable|n'existe pas",
				visible,
				re.I,
			)
			rejouable = page.get_by_placeholder("John Doe").count() > 0
			compte["renvoie"] = bool(expli) and not rejouable
			journal(
				"lien d une salle inconnue : %s ; page « %s »"
				% (str(erreur)[:120], visible[:140])
			)
		v.close()
	finally:
		rendu(**compte)
		navigateur.close()


def scenario_interne(a, mdp):
	"""La visio interne, par le VPN : un compte des équipes y tient une
	réunion, dont le média part au serveur de flux interne ; un visiteur sans
	compte n'y entre pas."""
	navigateur, page = ouverture(a, mdp)
	compte = {
		"hote_rejoint": False,
		"media_vers_sfu": False,
		"page_invite_renvoie": False,
		"acces_invite": None,
		"api_invite": None,
	}
	salle = None
	try:
		salle = creer_salle(page, "open", True)
		compte["hote_rejoint"] = rejoindre(page, a.site, salle)
		deadline = time.time() + 45
		while time.time() < deadline and not part_vers_sfu(page):
			time.sleep(1)
		compte["media_vers_sfu"] = part_vers_sfu(page)
		journal("média de l hôte vers le serveur de flux interne : %s" % compte["media_vers_sfu"])
		if not compte["media_vers_sfu"]:
			journal("connexions de l hôte : %s" % json.dumps(statistiques(page), ensure_ascii=False)[:280])
		v = contexte(navigateur)
		page_v = v.new_page()
		page_v.goto(a.site + "/api/method/ping", wait_until="domcontentloaded", timeout=60000)
		acces = api(page_v, ACCES + "?meeting_id=" + quote(salle, safe=""))
		compte["acces_invite"] = valeur(acces, "data")
		if isinstance(compte["acces_invite"], dict):
			compte["acces_invite"] = compte["acces_invite"].get("allow_guest")
		invitation = api(page_v, INVITE, {"meeting_id": salle, "guest_name": "Visiteur Test"})
		compte["api_invite"] = invitation["code"]
		try:
			page_v.goto("%s/meet/%s" % (a.site, salle), wait_until="domcontentloaded", timeout=60000)
			page_v.wait_for_url(lambda u: "/realms/" in urlsplit(u).path, timeout=45000)
			compte["page_invite_renvoie"] = True
		except Exception as erreur:  # noqa: BLE001 - le compte rendu dit où
			# Sans renvoi : la page de connexion du site (« Sign in with
			# Keycloak »), où le visiteur reste sans compte et sans moyen
			# d'entrer, vaut renvoi ; une salle rejouable est un défaut.
			visible = re.sub(r"\s+", " ", page_v.evaluate("() => document.body.innerText"))
			expli = re.search(r"sign in with keycloak|not found|does not exist", visible, re.I)
			rejouable = page_v.get_by_placeholder("John Doe").count() > 0
			compte["page_invite_renvoie"] = bool(expli) and not rejouable
			journal(
				"lien d invité de la visio interne : %s ; page « %s »"
				% (str(erreur)[:120], visible[:140])
			)
		v.close()
	except Exception as erreur:  # noqa: BLE001 - le compte rendu dit où
		compte["erreur"] = sans(mdp, erreur)[:300]
	finally:
		if salle:
			supprimer_salle(a, page, salle)
		rendu(**compte)
		navigateur.close()


SCENARIOS = {
	"creer": scenario_creer,
	"conference": scenario_conference,
	"salle_attente": scenario_salle_attente,
	"visiteur": scenario_visiteur,
	"interne": scenario_interne,
}


def ouverture(a, mdp):
	"""Un navigateur, et la page d'un compte connecté sur le site."""
	navigateur = lancer(a.pw, a.regles)
	page = contexte(navigateur).new_page()
	page.set_default_timeout(60000)
	connecter(page, a.site, a.utilisateur, mdp)
	return navigateur, page


def main():
	analyseur = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
	analyseur.add_argument("action", choices=sorted(SCENARIOS))
	analyseur.add_argument("--site", required=True, help="origine du site de la visio")
	analyseur.add_argument("--regles", default="", help="règles de résolution de Chromium (MAP nom adresse, …)")
	analyseur.add_argument("--invite", default="Jean")
	analyseur.add_argument("--invite2", default="Marie")
	a = analyseur.parse_args()
	a.utilisateur = os.environ.get("FIDFH_NAV_UTILISATEUR", "")
	mdp = os.environ.get("FIDFH_NAV_MDP", "")
	if not a.utilisateur or not mdp:
		rendu(erreur="FIDFH_NAV_UTILISATEUR et FIDFH_NAV_MDP sont requis dans l'environnement")
		return 2
	debut = time.time()
	a.pw = sync_playwright().start()
	code = 0
	try:
		SCENARIOS[a.action](a, mdp)
	except Exception as erreur:  # noqa: BLE001 - le compte rendu dit où
		rendu(erreur=sans(mdp, erreur)[:400])
		code = 1
	finally:
		a.pw.stop()
	journal("%s : %d s" % (a.action, time.time() - debut))
	return code


if __name__ == "__main__":
	sys.exit(main())
