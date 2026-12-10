#!/usr/bin/env python3
"""Contrôle des fichiers Compose rendus : toute variable est déclarée.

Compose remplace lui-même les « ${…} » d'un fichier avant d'en confier le
contenu aux conteneurs. Une variable employée mais absente du modèle
(.env.example) est vide en exploitation — Compose n'en dit rien dans le
journal du déploiement. Le 2026-12-10, un point de contrôle écrit
« ${KC_HTTP_RELATIVE_PATH}/health/ready » a ainsi été réduit à
« /health/ready », et Keycloak Interne déclaré malsain.

Deux contrôles par pile :

1. (texte) chaque variable lue par les fichiers Compose est déclarée dans le
   modèle .env.example de la pile, ou possède une valeur par défaut ;
2. (rendu) si « docker compose » est disponible, chaque fichier est rendu
   (« config ») avec une valeur fictive pour chaque variable, transmise par
   l'environnement du processus : erreur de syntaxe, clé en double ou chemin
   de fichier introuvable le font échouer. Du rendu ressort un troisième
   contrôle : aucun conteneur ne doit gagner de privilège nouveau
   (no-new-privileges) — un service ajouté sans l'ancre « x-durci » de sa
   pile est refusé.

    python3 tests/compose-yaml/rendu.py            # de n'importe quel dossier
"""

import glob
import json
import os
import re
import shutil
import subprocess
import sys

VARIABLE = re.compile(r"(?<!\$)\$(?:\{([A-Za-z_][A-Za-z0-9_]*)(:[-+?][^}]*)?\}|([A-Za-z_][A-Za-z0-9_]*))")
DECLAREE = re.compile(r"^([A-Za-z_][A-Za-z0-9_]*)=", re.M)
COMMENTAIRE = re.compile(r"(?m)^\s*#.*$")
SANS_PRIVILEGE_NOUVEAU = "no-new-privileges"


def variables(texte):
    """Variables lues dans un texte : {nom: possède_une_valeur_par_defaut}."""
    trouvées = {}
    for accolades, suffixe, nue in VARIABLE.findall(COMMENTAIRE.sub("", texte)):
        nom = accolades or nue
        trouvées[nom] = trouvées.get(nom, False) or bool(suffixe)
    return trouvées


def valeur_fictive(nom):
    """Valeur d'un type recevable par Compose pour le rendu de contrôle."""
    if nom.endswith("_CIDRS") or nom.endswith("_CIDR"):
        return "10.0.0.0/8"
    if "_IP" in nom or nom.endswith("_ADDRESS"):
        return "127.0.0.1"
    if "PULL_POLICY" in nom:
        return "missing"
    if "PORT" in nom:
        return "18080"
    return "x"


def controle_pile(dossier, avec_docker):
    nom = os.path.basename(dossier)
    presents = sorted(glob.glob(os.path.join(dossier, "compose*.yaml")))
    if not presents:
        return []
    modele = os.path.join(dossier, ".env.example")
    if not os.path.isfile(modele):
        return ["%s : .env.example manque" % nom]
    with open(modele, encoding="utf-8") as flux:
        texte_modele = flux.read()
    declarees = set(DECLAREE.findall(texte_modele))
    # Les fichiers du projet : ceux que COMPOSE_FILE nomme dans le modèle
    # (une pile de plusieurs fichiers, rendus ensemble), sinon tous ceux du
    # dossier. Un fichier hors COMPOSE_FILE n'est pas la pile en service.
    declares = re.search(r"^COMPOSE_FILE=(.+)$", texte_modele, re.M)
    if declares:
        fichiers = [dans(dossier, os.path.join(dossier, partie.strip()))
                    for partie in declares.group(1).split(":") if partie.strip()]
    else:
        fichiers = presents
    for fichier in fichiers:
        if not os.path.isfile(fichier):
            return ["%s : COMPOSE_FILE nomme un fichier absent : %s" % (nom, os.path.basename(fichier))]
    lues = {}
    for fichier in fichiers:
        with open(fichier, encoding="utf-8") as flux:
            for variable, defaut in variables(flux.read()).items():
                lues[variable] = lues.get(variable, False) or defaut
    erreurs = []
    for variable in sorted(v for v in lues if v not in declarees and not lues[v]):
        erreurs.append("%s : variable « %s » lue par Compose, absente de .env.example" % (nom, variable))
    if avec_docker:
        environnement = dict(os.environ)
        environnement.update({variable: valeur_fictive(variable) for variable in lues})
        arguments = []
        for fichier in fichiers:
            arguments += ["-f", fichier]
        commande = [
            "docker", "compose", "--profile", "*",
            "--project-directory", dossier,
            *arguments,
            "config", "--format", "json", "--no-env-resolution",
        ]
        rendu = subprocess.run(commande, env=environnement, capture_output=True, text=True,
                               encoding="utf-8", errors="replace", check=False)
        sortie = (rendu.stderr or "").strip()
        noms = ", ".join(os.path.basename(f) for f in fichiers)
        if rendu.returncode != 0:
            erreurs.append("%s : %s ne se rend pas : %s" % (nom, noms, sortie[-400:]))
        elif "variable is not set" in sortie or "variable is required" in sortie:
            erreurs.append("%s : %s : %s" % (nom, noms, sortie[-400:]))
        else:
            try:
                services = json.loads(rendu.stdout).get("services") or {}
            except ValueError:
                erreurs.append("%s : %s : rendu illisible" % (nom, noms))
            else:
                sans = sorted(
                    service for service, contenu in services.items()
                    if not any(str(option).startswith(SANS_PRIVILEGE_NOUVEAU)
                               for option in ((contenu or {}).get("security_opt") or []))
                )
                if sans:
                    erreurs.append("%s : conteneur(s) sans no-new-privileges : %s" % (nom, ", ".join(sans)))
    return erreurs


def dans(racine, chemin):
    """Chemin résolu, refusé s'il sort de la racine."""
    racine = os.path.realpath(racine)
    resolu = os.path.realpath(chemin)
    if os.path.commonpath([racine, resolu]) != racine:
        raise SystemExit("chemin hors de la racine : %s" % chemin)
    return resolu


# La racine est celle du dépôt, trouvée depuis l'emplacement de ce fichier
# (tests/compose-yaml) : aucun chemin ne vient de l'extérieur.
RACINE = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))


def main():
    avec_docker = shutil.which("docker") is not None
    if not avec_docker:
        print("docker compose absent : seul le contrôle des variables est fait", file=sys.stderr)
    empilement = dans(RACINE, os.path.join(RACINE, "stacks"))
    piles = sorted(p for p in glob.glob(os.path.join(empilement, "*")) if os.path.isdir(p))
    echecs = 0
    for pile in piles:
        erreurs = controle_pile(dans(RACINE, pile), avec_docker)
        if erreurs:
            echecs += 1
            for erreur in erreurs:
                print("ECHEC  %s" % erreur)
        else:
            print("ok     %s" % os.path.basename(pile))
    print("%d pile(s), %d en échec" % (len(piles), echecs))
    return 1 if echecs else 0


if __name__ == "__main__":
    sys.exit(main())
