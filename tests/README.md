# Tests

Ce qui éprouve les fichiers de ce dépôt, et ce qui éprouve les machines.

## Dans la CI (à chaque envoi sur `main`)

`.github/workflows/ci.yml`. Rien ne sort sur le réseau ; durée : une à deux
minutes. En local, depuis la racine du dépôt :

```bash
# 1. shellcheck, sur tous les scripts (niveau « warning »)
find scripts stacks images tests -name '*.sh' -print0 | xargs -0 shellcheck --severity=warning

# 2. Chaque rôle a sa pile et sa commande (9 rôles, test et production)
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
| `piles/controle.sh` | chaque rôle de la table des machines a ses deux scripts de pile et sa commande à la racine (un rôle sans pile ne se voyait qu'au premier passage de sa machine) |
| `compose-yaml/controle.py` | une clé répétée arrête une pile à son lancement ; le chargeur strict la refuse ici |
| `compose-yaml/rendu.py` | chaque variable lue par un fichier Compose est déclarée dans le `.env.example` ou a une valeur par défaut ; le rendu passe |
| `dns/test_cloudflare_dns.py` | le plan, l'application, les doublons, la suppression : contre une API simulée |

Les images (`images/frappe`, `images/drupal`, `images/caddy`) sont construites
par leur propre chaîne quand leur dossier change. Leur construction arrête
l'image sur un contrôle qui échoue (syntaxe des PHP, configuration nginx, API
de `openid_connect`, motif d'hôte de confiance, `drush`, applications
annoncées).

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

## Ce qu'aucun test d'ici ne couvre

- **Un navigateur** : les flux de connexion sont simulés (requêtes HTTP). Le
  parcours complet — formulaire Keycloak, retour, session ouverte — reste à
  rejouer à la main.
- **Cloudflare et les certificats reconnus** : il faut le jeton de la zone.
  En attendant, les certificats viennent d'une autorité locale.
- **Un appareil dans le VPN**, **la visio entre deux navigateurs**.
- **La batterie des 39 tests** du plan, sur machines recréées de zéro : elle
  reste à écrire ; les contrôles de pile en sont la base.
