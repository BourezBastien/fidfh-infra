# Tests

Ce qui éprouve les fichiers de ce dépôt, et ce qui éprouve les machines.

## Dans la CI (à chaque envoi sur `main`)

`.github/workflows/ci.yml`. Rien ne sort sur le réseau ; durée : une à deux
minutes. En local, depuis la racine du dépôt :

```bash
# 1. shellcheck, sur tous les scripts (niveau « warning »)
find scripts stacks images tests -name '*.sh' -print0 | xargs -0 shellcheck --severity=warning

# 2. Chaque rôle a sa pile et sa commande (les rôles de la table ; le poste de
#    test y est contrôlé à part : ses fichiers, son adresse, son absence en production)
bash tests/piles/controle.sh

# 3. Fichiers Compose : aucune clé en double
python3 tests/compose-yaml/controle.py

# 4. Fichiers Compose : variables déclarées, rendu valide (il faut Docker)
python3 tests/compose-yaml/rendu.py

# 5. Le script DNS contre une API Cloudflare simulée (22 contrôles)
python3 -m unittest discover -s dns -p 'test_*.py'
```

| Test | Ce qu'il éprouve |
|---|---|
| shellcheck | les scripts bash : variables non liées, guillemets, tubes |
| `piles/controle.sh` | chaque rôle de la table des machines a ses deux scripts de pile et sa commande à la racine (un rôle sans pile ne se voyait qu'au premier passage de sa machine) ; l'appareil de test « poste » (test seulement) y est contrôlé à part |
| `compose-yaml/controle.py` | une clé répétée arrête une pile à son lancement ; le chargeur strict la refuse ici |
| `compose-yaml/rendu.py` | chaque variable lue par un fichier Compose est déclarée dans le `.env.example` ou a une valeur par défaut ; le rendu passe |
| `dns/test_cloudflare_dns.py` | le plan, l'application, les doublons, la suppression : contre une API simulée |

Les images (`images/frappe`, `images/drupal`, `images/caddy`) sont construites
par leur propre chaîne quand leur dossier change. Leur construction arrête
l'image sur un contrôle qui échoue (syntaxe des PHP, configuration nginx, API
de `openid_connect`, motif d'hôte de confiance, `drush`, applications
annoncées).

## Depuis l'extérieur, à la main

`.github/workflows/controle-externe.yml` : onglet « Actions », chaîne
« Contrôle depuis l'extérieur », « Run workflow ». Jamais à l'envoi : elle
part d'un exécuteur de GitHub, donc d'une adresse qui n'est ni celle de
l'administration ni le VPN. Elle contrôle que les ports 22, 8006 et 3128 de
l'hôte ne répondent pas, que les consoles (`id.fidfh.org/admin/`,
`vpn.fidfh.org/auth/admin/`) sont refusées (403) et que le tableau de bord et
l'API de NetBird sont absents de `vpn.fidfh.org` (404). Après deux témoins — la
découverte OpenID des deux Keycloak, à 200 : si l'exécuteur n'atteint pas les
sites, la suite ne conclut rien et la chaîne est en échec. À relancer après
tout changement du pare-feu de l'hôte ou des deux inverseurs. Depuis le poste,
l'adresse d'administration est une source admise : ses propres requêtes ne
prouvent aucun refus.

## Sur les machines : le contrôle de chaque pile

Chaque commande de machine finit par `stacks/<pile>/check.sh`, dans la VM.
Sans rien modifier, elle vérifie le service de bout en bout : conteneurs,
réponses, redirection vers Keycloak, ce qui doit être refusé, droits des
fichiers de secrets. Un contrôle en échec arrête la commande avant son « OK ».

Pour relancer les contrôles seuls, depuis l'hôte (machine de test) :

```bash
ssh -i /root/fidfh/factory/id_automation -o IdentitiesOnly=yes \
    -o UserKnownHostsFile=/root/fidfh/factory/known_hosts bastien@10.30.0.104 \
    "sudo -n env FIDFH_ENV=test FIDFH_ROLE=drupal FIDFH_IP=10.30.0.104 sh -c 'cd /opt/fidfh/drupal && bash check.sh'"
```

L'adresse et le rôle de chaque machine sont dans `stacks/common/lib.sh`
(`fidfh_params`).

## Sur les machines : la batterie des 39 tests

`tests/batterie/batterie.sh`, depuis l'hôte Proxmox, en root, dans le dépôt
récupéré (`/root/fidfh/fidfh-infra`). 39 tests : S1–S9 le socle (chiffrement,
durcissement, redémarrage de l'hôte), R1–R6 le réseau (voisinage, zone
Cloudflare, noms, HTTP et TLS), A1–A9 la connexion unique et les applications,
V1–V5 la visio, I1–I5 l'interne par le VPN (depuis l'appareil de test), M1–M5
la supervision. Les tests A et V sont dans `applications.sh`, les I et M dans
`interne.sh` ; ce qu'un test arrête, bannit ou crée est remis en place avant
le test suivant.

```bash
# tous les tests
bash tests/batterie/batterie.sh

# quelques tests
bash tests/batterie/batterie.sh S1 S5 A1 A2

# sans arrêter de VM (les tests qui l'exigent comptent « non joués »)
bash tests/batterie/batterie.sh --sans-arret
```

Un test se termine par l'un des quatre états : **OK** (contrôlé, conforme),
**ECHEC** (contrôlé, non conforme : le détail dit quoi), **MANUEL** (il faut
une personne ou un appareil, ou le test n'a pas été joué), **ABSENT** (le
service que le test concerne n'est pas livré). « 39/39 » exige 39 OK ; le
bilan liste ce qui ne l'est pas et sort en erreur.

Chaque passage s'ajoute à un fichier de résultats :
`/root/fidfh/logs/batterie/<environnement>/passe-<date>.txt`. Une passe est
complète quand son fichier compte 39 lignes, toutes OK : un test raté puis
passé dans le même fichier n'en fait pas une — la batterie entière repart dans
un nouveau fichier. Un test déjà noté OK dans le fichier courant n'est pas
rejoué (reprise après le redémarrage de l'hôte) ; `FIDFH_PASSE=<fichier>`
désigne le fichier de résultats quand on l'impose.

### Une passe complète à 39/39

1. **R1 et R2 depuis le poste** d'abord, par
   `tests/batterie/depuis-le-poste.sh` : le scan depuis Internet (R1) et le
   nom falsifié (R2) ne se jouent pas de l'hôte.
2. **La batterie sur l'hôte** ensuite, dans le même fichier de résultats :
   `FIDFH_PASSE=<fichier> bash tests/batterie/batterie.sh` — les deux lignes
   déjà notées ne sont pas rejouées, et le bilan compte les 39.

### Le redémarrage de l'hôte (S3) se joue en deux temps

```bash
bash tests/batterie/batterie.sh --armer-redemarrage
#   contrôles, puis l'hôte redémarre une minute plus tard
bash tests/batterie/batterie.sh --suite-redemarrage
#   après le retour : les VM se sont déverrouillées seules (Tang),
#   et chaque pile repasse ses contrôles — lancés comme par role.sh, une
#   fois les conteneurs levés, avec trois essais par pile
```

Un contrôle de pile qui ne dit rien n'est pas un contrôle. Un `check.sh`
rendu vide — un arrêt franc de la VM dans les secondes qui suivent la copie de
la pile pouvait le laisser ainsi, et `role.sh` pousse désormais cette copie sur
le disque et en contrôle les sommes (`docs/decisions.md`, 2026-12-12) — passe
toujours. Là où la batterie lit un contrôle (S3, S4), zéro ligne « OK » compte
donc pour un échec, et `role.sh` fait de même à la fin de chaque commande.

### Le jouet de navigation et les navigateurs automatisés

`tests/batterie/connexion.py` joue le rôle d'un navigateur pour les tests A,
avec la bibliothèque standard seule. Sa sortie est un seul objet JSON : des
codes, des chemins sans leur chaîne de requête, des noms de paramètres, des
noms d'hôte — jamais un cookie, un jeton, une valeur de paramètre ni un corps
de réponse. Les mots de passe et jetons passent par l'entrée standard de SSH
et par l'environnement d'un processus root : jamais à l'écran ni en argument
de commande.

`tests/batterie/visio.sh` pilote les navigateurs automatisés portés par la
pile `stacks/poste` (image Playwright, service « navigateur » lancé à la
demande) : deux navigateurs dans une réunion de la visio — les tests V2 à V5.

## Ce qu'aucun test d'ici ne couvre

- **S4**, la phrase de secours : elle se tape à la console de la VM, Tang
  coupé. Non automatisé à ce jour ; tant que rien ne le joue, la batterie le
  note « ECHEC » et une passe ne peut pas atteindre 39/39.
- **Un vrai appareil** : les tests I se jouent depuis l'appareil de test, une
  VM qui tient lieu d'ordinateur inscrit ; l'inscription d'un poste réel dans
  le client NetBird reste un geste humain.
