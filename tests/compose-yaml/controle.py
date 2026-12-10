#!/usr/bin/env python3
"""Contrôle des fichiers Compose : aucune clé en double dans un même nœud.

YAML tolère une clé répétée (la dernière gagne) et Compose lui-même ne
s'arrête qu'à la lecture du fichier, sur la machine, au moment du déploiement.
Deux fois le 2026-12-09, une clé « volumes » ou « environment » ajoutée sous un
service qui en portait déjà une a arrêté la pile (vpn, monitoring). Ce contrôle
lit chaque fichier avec un chargeur qui refuse la répétition, sur le poste et
dans la CI.

Une clé posée explicitement à côté d'une fusion (« << ») n'est pas une
répétition : c'est la façon prévue par YAML de remplacer une valeur héritée.

    python3 tests/compose-yaml/controle.py            # de n'importe quel dossier
"""

import glob
import os
import sys

try:
    import yaml
except ImportError:  # pragma: no cover
    print("PyYAML requis (apt install python3-yaml, ou pip install pyyaml)", file=sys.stderr)
    sys.exit(2)

FUSION = "tag:yaml.org,2002:merge"


class Strict(yaml.SafeLoader):
    """SafeLoader dont chaque nœud de table refuse une clé répétée."""


def construire_table(chargeur, noeud, deep=False):
    vues = set()
    for cle, _ in noeud.value:
        if cle.tag == FUSION:
            continue
        valeur = chargeur.construct_object(cle, deep=True)
        if valeur in vues:
            raise yaml.constructor.ConstructorError(
                None, None,
                "clé en double « %s » (ligne %d)" % (valeur, cle.start_mark.line + 1),
                cle.start_mark,
            )
        vues.add(valeur)
    chargeur.flatten_mapping(noeud)
    return yaml.SafeLoader.construct_mapping(chargeur, noeud, deep=deep)


Strict.add_constructor(yaml.resolver.BaseResolver.DEFAULT_MAPPING_TAG, construire_table)


def controle(fichier):
    """Rend la liste des répétitions d'un fichier (vide s'il est sain)."""
    erreurs = []
    try:
        with open(fichier, encoding="utf-8") as flux:
            for document in yaml.load_all(flux, Loader=Strict):
                # Les documents sont parcourus par le chargeur : c'est lui qui contrôle.
                _ = document
    except yaml.YAMLError as erreur:
        erreurs.append(str(erreur).replace("\n", " "))
    return erreurs


# La racine est celle du dépôt, trouvée depuis l'emplacement de ce fichier
# (tests/compose-yaml) : aucun chemin ne vient de l'extérieur.
RACINE = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
EMPILEMENT = os.path.join(RACINE, "stacks")


def main():
    fichiers = sorted(glob.glob(os.path.join(EMPILEMENT, "*", "compose*.yaml")))
    if not fichiers:
        print("aucun fichier Compose trouvé sous " + EMPILEMENT, file=sys.stderr)
        return 2
    echecs = 0
    for fichier in fichiers:
        if os.path.commonpath([RACINE, os.path.realpath(fichier)]) != RACINE:
            raise SystemExit("chemin hors du dépôt : " + fichier)
        erreurs = controle(fichier)
        if erreurs:
            echecs += 1
            for erreur in erreurs:
                print("ECHEC  %s : %s" % (fichier, erreur))
        else:
            print("ok     %s" % os.path.relpath(fichier, RACINE))
    print("%d fichier(s), %d en échec" % (len(fichiers), echecs))
    return 1 if echecs else 0


if __name__ == "__main__":
    sys.exit(main())
