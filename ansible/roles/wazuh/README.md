# Wazuh sur la VM wazuh

SIEM du homelab : Wazuh **4.14.11** tout-en-un (indexer, manager + filebeat, tableau de bord), installé par l'**assistant d'installation officiel**, épinglé et vérifié par empreinte. Les VM du homelab envoient leurs événements par l'agent Wazuh (rôle `wazuh_agent`, posé par la CI).

```mermaid
flowchart LR
    VMs["VM du homelab<br/>agent Wazuh"] -->|"1514 événements<br/>1515 inscription"| M["wazuh-manager"]
    subgraph W["VM wazuh"]
        M --> FB["filebeat"] --> IX[("wazuh-indexer")]
        D["wazuh-dashboard"] --> IX
        D --> M
    end
    U["Poste (navigateur)"] -->|"HTTPS 443<br/>certificat CA interne"| D
```

## Choix et raisons

| Choix | Pourquoi |
|---|---|
| Assistant officiel, version épinglée (`wazuh_version`, `wazuh_install_sha256`) | Méthode supportée par Wazuh ; le script installe exactement cette version |
| Installation une seule fois (témoin `wazuh-install-files.tar`) | Le relancer réinstallerait tout : les montées de version se préparent à part |
| Paquets bloqués (`hold`) | Indexer, manager et dashboard doivent changer ensemble, jamais par `apt upgrade` |
| Certificats internes de l'indexeur et mots de passe générés sur la VM | Rangés dans `/opt/wazuh/wazuh-install-files.tar` (root, `0600`) : jamais affichés, jamais dans le dépôt |
| Tableau de bord avec le certificat de la CA interne | Même confiance que GitLab, DefectDojo et Grafana |
| Ports 1514 et 1515 ouverts aux seules VM du homelab (`host_vars/wazuh.yml`) | L'inscription des agents est sans mot de passe : le pare-feu en limite l'accès |
| Agent à la même version que le manager, bloqué | Un agent plus récent que le manager est refusé |
| Debian 13 (`-i`) | Hors liste « recommandée » de l'assistant, qui avertit sans bloquer |

## Installation

Après le `deploy` qui crée la VM (baseline, pare-feu, agents sur les autres VM) :

```bash
cd /root/homelab-infra/ansible
ansible-playbook wazuh.yml --skip-tags restic
# Mot de passe du compte admin du tableau de bord
tsh ssh root@wazuh "tar -xOf /opt/wazuh/wazuh-install-files.tar wazuh-install-files/wazuh-passwords.txt | grep -A1 \"'admin'\""
```

Le tableau de bord est sur `https://wazuh.<domaine>` (nom à ajouter dans le DNS ou le `/etc/hosts` du poste). Les agents inscrits avant l'installation du manager réessaient seuls.

## Règles et configuration des agents

Versionnées dans `files/`, jamais modifiées depuis le tableau de bord (le rôle les écraserait) :

- `local_rules.xml` : bruit connu réduit (Lynis, AIDE, sudo d'Ansible) et détections propres au homelab (sudo par un autre compte qu'`ansible`, SSH direct hors `gestion`, clés SSH ou configuration Teleport modifiées, pare-feu arrêté). Le manager vérifie les règles (`wazuh-analysisd -t`) avant de redémarrer.
- `local_rules.xml` (suite) : journal d'audit du serveur Teleport (échecs de connexion, force brute à 5 échecs en 5 minutes, accès SSH refusés, changements de rôles ou d'utilisateurs) et décisions CrowdSec d'ALZ (bannissements, plus forts pour la force brute et les CVE).
- `local_decoder.xml` : décodage des lignes de `/var/log/crowdsec.log` (IP, scénario, durée, action).
- `agent.conf` : configuration poussée à tous les agents par le manager (surveillance en temps réel des clés SSH et de `/etc/teleport.yaml`).

Tester une ligne de journal contre les règles : `/var/ossec/bin/wazuh-logtest` sur la VM `wazuh`.

## Sauvegarde

`restic_paths` (`host_vars/wazuh.yml`) : configuration et règles locales (`/var/ossec/etc`, dont les clés des agents), certificats et mots de passe. Les alertes indexées ne sont pas sauvegardées.

## Suite

- Journaux d'audit de Teleport (connexions, commandes) envoyés à Wazuh.
- Journaux d'OPNsense (syslog) une fois le réseau de lab en place.
