#!/usr/bin/env python3
"""Pile « monitoring » — rendu des fichiers qui dépendent du .env.

Lancé par install.sh, en root, depuis le dossier de la pile (/opt/fidfh/monitoring) :

    python3 -I render.py

Entrées :
    .env                    les variables de la pile : GRAFANA_ADMIN_PASSWORD, SMTP_*, DISCORD_WEBHOOK_URL ;
    SSO_INTERNE_GRAFANA     le secret partagé du client OAuth « grafana », apporté dans
                            l'environnement par fidfh_secrets_partages (lib.sh) ;
    alertmanager/alertmanager.yml.modele

Sorties — écrites par renommage, ce qu'un montage de dossier suit, et jamais affichées :
    grafana/grafana.env                 les deux secrets de Grafana (0600). Compose le lit
                                        sur l'hôte pour remplir l'environnement du conteneur ;
    alertmanager/alertmanager.yml       la configuration, sans aucun secret : les deux siens
                                        y sont désignés par *_file (0644) ;
    secrets/alertmanager/smtp_password  lus par Alertmanager seul (0400) ;
    secrets/alertmanager/discord_webhook

L'image prom/alertmanager tourne sous « nobody » (uid 65534) : les fichiers de
secrets lui appartiennent, sans quoi elle ne pourrait pas les lire.

Le courriel est configuré dès que l'hôte, le port, l'expéditeur et le
destinataire sont remplis ; l'authentification ne l'est que si un nom d'utilisateur
est écrit. « SMTP_REQUIRE_TLS » à faux (false, 0, non) sert le puits de
l'environnement de test, qui ne parle pas de chiffrement : tout serveur réel
exige le chiffrement (TLS implicite sur le port 465, STARTTLS ailleurs), et la
valeur reste « true » par défaut.

Bibliothèque standard seulement. Aucun secret n'est affiché.
"""

import json
import os
import re
import sys

FICHIER_ENV = ".env"
MODELE = "alertmanager/alertmanager.yml.modele"
CONFIG_ALERTMANAGER = "alertmanager/alertmanager.yml"
ENV_GRAFANA = "grafana/grafana.env"
SECRETS_ALERTMANAGER = "secrets/alertmanager"
PARAMETRES_SMTP = ("SMTP_HOST", "SMTP_PORT", "SMTP_FROM", "SMTP_TO")


def die(message):
    """Signale l'erreur sans rien dire d'autre, et sort en échec."""
    print(f"ERREUR : {message}", file=sys.stderr)
    sys.exit(1)


def lire_env(chemin):
    """Lit un .env (« CLE=valeur » ; une ligne commençant par « # » est un commentaire).

    Les guillemets qui entourent toute une valeur sont retirés, comme Compose le fait.
    """
    valeurs = {}
    with open(chemin, encoding="utf-8") as fichier:
        for ligne in fichier:
            ligne = ligne.strip()
            if not ligne or ligne.startswith("#") or "=" not in ligne:
                continue
            cle, valeur = ligne.split("=", 1)
            valeur = valeur.strip()
            if len(valeur) >= 2 and valeur[0] == valeur[-1] and valeur[0] in "\"'":
                valeur = valeur[1:-1]
            valeurs[cle.strip()] = valeur
    return valeurs


def ecrire(chemin, contenu, mode, proprietaire=None):
    """Écrit un fichier par renommage, avec ses droits et son propriétaire.

    Le fichier provisoire n'est lisible que par son propriétaire ; les droits
    définitifs, plus serrés, sont posés après le renommage. Un secret n'est
    donc lisible par d'autres à aucun moment.
    """
    os.makedirs(os.path.dirname(chemin) or ".", exist_ok=True)
    provisoire = chemin + ".provisoire"
    descripteur = os.open(provisoire, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(descripteur, "w", encoding="utf-8", newline="\n") as fichier:
        fichier.write(contenu)
    if proprietaire is not None:
        os.chown(provisoire, proprietaire[0], proprietaire[1])
    os.replace(provisoire, chemin)
    os.chmod(chemin, mode)


def rendre(modele, valeurs):
    """Remplace les marques du modèle.

    « @@CLE@@ » devient la valeur, entre guillemets : une chaîne JSON, que YAML
    accepte telle quelle, donc sans souci de caractères spéciaux. « @@BRUT CLE@@ »
    l'écrit telle quelle (un booléen YAML). Le bloc « @@SI CLE@@ … @@FIN@@ »
    n'est gardé que si CLE est vrai (non vide).

    Une ligne de commentaire (« # ») passe telle quelle : elle n'est ni une
    marque, ni à remplacer, ce qui laisse l'en-tête du modèle documenter la syntaxe.
    """
    sortie = []
    gardes = []

    def chercher(cle):
        if cle not in valeurs:
            die(f"« {cle} » manque au rendu de {MODELE}")
        return valeurs[cle]

    def remplacer(correspondance):
        return json.dumps(chercher(correspondance.group(1)))

    def remplacer_brut(correspondance):
        return str(chercher(correspondance.group(1)))

    for ligne in modele.splitlines(keepends=True):
        marque = ligne.strip()
        if marque.startswith("#"):
            if all(gardes):
                sortie.append(ligne)
            continue
        if marque.startswith("@@SI "):
            gardes.append(bool(valeurs.get(marque[5:-2].strip())))
            continue
        if marque == "@@FIN@@":
            if not gardes:
                die(f"« @@FIN@@ » sans « @@SI @@ » dans {MODELE}")
            gardes.pop()
            continue
        if all(gardes):
            ligne = re.sub(r"@@BRUT ([A-Z0-9_]+)@@", remplacer_brut, ligne)
            sortie.append(re.sub(r"@@([A-Z0-9_]+)@@", remplacer, ligne))
    if gardes:
        die(f"bloc « @@SI @@ » non fermé dans {MODELE}")
    return "".join(sortie)


def vrai(env, cle):
    """La variable vaut-elle vrai ? Faux pour « false », « 0 », « non », « no », « off »."""
    return env.get(cle, "").strip().lower() not in ("false", "0", "non", "no", "off")


def main():
    if not os.path.isfile(FICHIER_ENV):
        die(f"{FICHIER_ENV} introuvable : lancer install.sh depuis le dossier de la pile")
    env = lire_env(FICHIER_ENV)

    secret_sso = os.environ.get("SSO_INTERNE_GRAFANA", "").strip()
    if not secret_sso:
        die("SSO_INTERNE_GRAFANA absent des secrets partagés : lancer d'abord role.sh vpn")
    mot_de_passe_admin = env.get("GRAFANA_ADMIN_PASSWORD", "").strip()
    if not mot_de_passe_admin:
        die("GRAFANA_ADMIN_PASSWORD est vide dans .env : install.sh le tire au hasard")

    os.umask(0o077)

    # --- Grafana : ses deux secrets, que Compose lit sur l'hôte ------------------
    ecrire(
        ENV_GRAFANA,
        f"GF_SECURITY_ADMIN_PASSWORD={mot_de_passe_admin}\n"
        f"GF_AUTH_GENERIC_OAUTH_CLIENT_SECRET={secret_sso}\n",
        0o600,
    )

    # --- Alertmanager : ses deux secrets, à son nom ------------------------------
    import pwd  # module d'Unix seulement, importé au moment de s'en servir

    try:
        nobody = pwd.getpwnam("nobody")
    except KeyError:
        die("utilisateur « nobody » absent du système : c'est celui de l'image prom/alertmanager")
    proprietaire = (nobody.pw_uid, nobody.pw_gid)
    os.makedirs(SECRETS_ALERTMANAGER, exist_ok=True)
    os.chmod(SECRETS_ALERTMANAGER, 0o500)
    os.chown(SECRETS_ALERTMANAGER, proprietaire[0], proprietaire[1])
    ecrire(f"{SECRETS_ALERTMANAGER}/smtp_password", env.get("SMTP_PASSWORD", ""), 0o400, proprietaire)
    ecrire(f"{SECRETS_ALERTMANAGER}/discord_webhook", env.get("DISCORD_WEBHOOK_URL", ""), 0o400, proprietaire)

    # --- Alertmanager : la configuration, sans secret -----------------------------
    port = env.get("SMTP_PORT", "")
    if port and not port.isdigit():
        die("SMTP_PORT doit être un numéro de port")
    valeurs = {
        "SMTP": all(env.get(cle, "") for cle in PARAMETRES_SMTP),
        "SMTP_AUTH": bool(env.get("SMTP_USERNAME", "")),
        "DISCORD": bool(env.get("DISCORD_WEBHOOK_URL", "")),
        "SMTP_SMARTHOST": f"{env.get('SMTP_HOST', '')}:{port}",
        "SMTP_USERNAME": env.get("SMTP_USERNAME", ""),
        "SMTP_FROM": env.get("SMTP_FROM", ""),
        "SMTP_TO": env.get("SMTP_TO", ""),
        "REQUIRE_TLS": "true" if vrai(env, "SMTP_REQUIRE_TLS") else "false",
    }
    with open(MODELE, encoding="utf-8") as fichier:
        ecrire(CONFIG_ALERTMANAGER, rendre(fichier.read(), valeurs), 0o644)


if __name__ == "__main__":
    main()
