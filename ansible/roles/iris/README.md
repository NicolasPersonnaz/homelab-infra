# IRIS et Velociraptor sur la VM dfir

Outils de réponse à incident du homelab :

- **DFIR-IRIS** `v2.4.29` : dossiers d'incident (chronologie, preuves, IOC, tâches), avec le **Docker Compose officiel** épinglé (empreintes vérifiées), en HTTPS par la CA interne.
- **Velociraptor** `0.77.4` (rôles `velociraptor_server` et `velociraptor_client`) : collecte forensique et chasse sur toutes les VM, binaire officiel épinglé (empreinte vérifiée).

```mermaid
flowchart LR
    U["Poste"] -->|"HTTPS 443<br/>CA interne"| IR["IRIS (nginx, app, worker,<br/>PostgreSQL, RabbitMQ)"]
    U -->|"HTTPS 8889"| VG["Velociraptor<br/>interface"]
    A["Agents Velociraptor<br/>(VM du homelab)"] -->|"8000, VM du homelab seulement"| VF["Velociraptor<br/>serveur"]
    subgraph D["VM dfir"]
        IR
        VG --- VF
    end
```

## Choix et raisons

| Choix | Pourquoi |
|---|---|
| IRIS par le Compose officiel du tag `v2.4.29`, images du même tag | Méthode supportée ; un fichier modifié fait échouer l'installation (empreinte) |
| Secrets d'IRIS générés une seule fois sur la VM (`/opt/iris/env.d/20-secrets.env`, root `0600`) | Le modèle officiel contient des valeurs publiques ; rien dans le dépôt |
| `.env` assemblé à partir de `10-config.env` (modèle Ansible) et des secrets | Le Compose officiel lit `.env` ; les réglages restent versionnés |
| Configuration de Velociraptor générée une seule fois sur la VM | La CA et les clés du serveur ne quittent jamais la VM |
| Configuration des agents lue sur le serveur par la CI (`slurp`, `no_log`) | Le certificat de la CA et le nonce d'inscription ne sont jamais dans le dépôt ni dans les journaux du job |
| Agents installés au déploiement suivant l'installation du serveur | Au premier `deploy`, le serveur n'existe pas encore : le rôle s'arrête proprement |
| Port 8000 (agents) ouvert aux seules VM du homelab, 443 et 8889 au LAN | Même principe que Wazuh |
| Pare-feu en mode « hôte Docker » dès la création (`hardening_docker_host`) | Docker est installé après le durcissement : sans cela, la chaîne forward en refus coupe les conteneurs |

## Installation

Après le `deploy` qui crée la VM :

```bash
cd /root/homelab-infra/ansible
ansible-playbook dfir.yml --skip-tags restic
# Mots de passe (lisibles par root seul)
tsh ssh root@dfir "grep IRIS_ADM_PASSWORD /opt/iris/env.d/20-secrets.env"   # compte administrator
tsh ssh root@dfir "cat /etc/velociraptor/admin-password"                   # compte admin
```

Puis un nouveau `deploy` installe l'agent Velociraptor sur toutes les VM.

- IRIS : `https://iris.<domaine>` (nom à ajouter dans le DNS ou le `/etc/hosts` du poste).
- Velociraptor : `https://<ip de dfir>:8889`. L'interface utilise le certificat de la CA propre à Velociraptor (avertissement du navigateur attendu).

## Limites

- Le mot de passe admin de Velociraptor passe en argument de `velociraptor user add` lors de sa création (visible un instant dans la liste des processus de la VM, par root).
- Les collectes Velociraptor ne sont pas sauvegardées (volumineuses, rejouables).

## Suite

- Alertes Wazuh de niveau élevé envoyées dans IRIS (intégration par l'API, clé `IRIS_ADM_API_KEY`).
- Playbooks de réponse : collecte Velociraptor déclenchée depuis une alerte.
