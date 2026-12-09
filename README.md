# homelab-infra

Infrastructure as Code d'un homelab Proxmox : **Terraform** crée les VM, **Ansible** les configure et les durcit, **GitLab CI** enchaîne le tout. Tous les accès passent par **Teleport**. **DefectDojo** suit les scans de sécurité (Lynis, Trivy, nmap), **Grafana** affiche les métriques. Les données sont sauvegardées chaque semaine avec **restic** sur le NAS.

Objectif : un homelab reconstructible à partir du dépôt, sans geste manuel répété et sans secret stocké, où chaque choix peut être justifié.

## Vue d'ensemble

```mermaid
flowchart LR
    Dev["git push"] --> CI["GitLab CI<br/>(VM gitlab)"]
    CI -->|"1. plan / apply<br/>jeton API restreint"| PVE["Proxmox VE"]
    PVE -->|"clone du template<br/>cloud-init 9000"| VMs["VM Debian 13"]
    CI -->|"2. identité du bot<br/>OIDC GitLab, sans secret"| TP["Teleport"]
    CI -->|"3. Ansible via Teleport"| VMs
    VMs -->|"métriques<br/>(collecteur OTel)"| GF["VM grafana<br/>Prometheus + Grafana"]
    CI -->|"4. scans Lynis, Trivy, nmap"| DD["VM defectdojo"]
    VMs -->|"restic hebdomadaire<br/>(append-only)"| NAS["NAS : rest-server"]
    GES["gestion"] -->|"snapshot à la demande<br/>API Proxmox"| PVE
```

| VM | Rôle | Configurée par |
|---|---|---|
| `gestion` | Machine d'administration : copie de travail, CA interne, `tbot` | à la main + `gestion.yml`, `playbooks/tbot.yml` |
| `gitlab` | GitLab CE (Omnibus) et runner Docker | `gitlab.yml` (depuis `gestion`) |
| `defectdojo` | Suivi des vulnérabilités (rapports Lynis) | CI (`homelab.yml`), puis `defectdojo.yml` |
| `grafana` | Prometheus (réception des métriques) et Grafana | CI (`homelab.yml`), puis `grafana.yml` |
| `wazuh` | SIEM : Wazuh tout-en-un, agents sur toutes les VM | CI (`homelab.yml`), puis `wazuh.yml` |
| `dfir` | Réponse à incident : IRIS (dossiers) et Velociraptor (collecte), agents sur toutes les VM | CI (`homelab.yml`), puis `dfir.yml` |
| `lynis-test` | Référence « avant durcissement », volontairement **non durcie** | CI (`homelab.yml`) |
| `hardening-test` | Développement du rôle de durcissement | CI (`homelab.yml`) |
| `opnsense` | Pare-feu du réseau de lab isolé (`vmbr1`) | à la console puis interface web ([docs/opnsense.md](docs/opnsense.md)) |

La liste des VM est dans [`terraform/vms.tf`](terraform/vms.tf).

Machines hors Terraform (inventaire `[externes]`) : `alz` (serveur web, CrowdSec) et `teleport` (serveur Teleport). Seuls l'agent Wazuh et, sur `alz`, le compte `ansible` des scans hebdomadaires (étiquette Teleport `env=homelab`) y sont gérés, par `externes.yml` depuis `gestion` ; elles ne passent jamais par `homelab.yml`.

## Organisation du dépôt

```
terraform/   VM Proxmox (for_each sur var.vms), état hébergé par GitLab
ansible/     rôles (roles/), playbooks, inventaire, variables par VM (host_vars/)
ci/          scripts des jobs : plan.sh, deploy.sh, audit.sh, common.sh
nas/         services Docker du NAS : rest-server (cible restic), maintenance des dépôts
docs/        audit Lynis de référence, réseau de lab OPNsense
.gitlab-ci.yml
```

Détails : [terraform/README.md](terraform/README.md), [ansible/README.md](ansible/README.md), et les README des rôles `gitlab`, `defectdojo`, `hardening`, `monitoring`, `wazuh`, `iris`, `velociraptor_server`, `restic`, `proxmox_snapshot`, ainsi que [nas/rest-server](nas/rest-server/README.md) et [nas/restic-maintenance](nas/restic-maintenance/README.md).

## Le pipeline

| Étape | Jobs | Ce qui est vérifié ou fait |
|---|---|---|
| `check` | `ansible-lint`, `terraform-validate` | Profil `production`, `terraform fmt` et `validate` |
| `security` | `gitleaks`, `semgrep` | Aucun secret dans tout l'historique Git, analyse statique |
| `plan` | `terraform-plan` | Plan relu avant tout déploiement (branche `main` protégée) |
| `deploy` | `deploy` (**manuel**) | Voir ci-dessous |
| `deploy` | `lynis-audit`, `trivy-scan`, `nmap-scan` | Scans de sécurité : chaque semaine (pipeline programmé) ou à la demande (boutons manuels), jamais à chaque push |

Ce que fait `deploy` ([ci/deploy.sh](ci/deploy.sh)) :

1. Le bot `homelab-ci` obtient une identité Teleport de courte durée grâce au jeton OIDC du job (méthode de jonction `gitlab`). Aucun secret n'est stocké.
2. Il génère une clé SSH jetable, détruite avec le conteneur.
3. `terraform apply` crée les VM manquantes.
4. Les VM pas encore connues de Teleport reçoivent un jeton de jonction de 15 minutes, utilisé une seule fois en SSH direct (`bootstrap.yml`).
5. Toutes les VM sont configurées **à travers Teleport** (`homelab.yml` : socle, agent Teleport, collecteur OTel, durcissement).
6. Un second passage doit afficher `changed=0`, sinon le job échoue.

## Tutoriels

Toutes les commandes se lancent depuis la VM `gestion` (`tsh ssh root@gestion`, dépôt dans `/root/homelab-infra`), sauf mention contraire.

### Ajouter une VM

1. Ajoute une entrée dans `terraform/vms.tf` :
   ```hcl
   mavm = {
     ip        = "192.168.1.80"
     cores     = 2
     memory    = 2048
     disk_size = 20
   }
   ```
2. Si elle expose un service, déclare ses ports dans `ansible/host_vars/mavm.yml` :
   ```yaml
   hardening_firewall_tcp_ports: [80, 443]
   ```
3. Commit et push sur `main`.
4. Dans GitLab, relis le job `terraform-plan`, puis lance `deploy`.

Résultat : la VM existe, a rejoint Teleport avec l'étiquette `env=homelab`, est durcie et envoie ses métriques à Grafana. L'audit Lynis suit automatiquement. Pour t'y connecter : `tsh ssh root@mavm`.

### Recréer une VM

Lance le job `deploy` avec la variable `REPLACE_VMS=mavm` (plusieurs noms séparés par des espaces). Le remplacement n'est jamais automatique : une VM absente de Teleport peut simplement avoir un agent arrêté.

### Modifier un rôle Ansible

```bash
cd ansible
ansible-lint --profile production
ansible-playbook homelab.yml --check --diff   # ou gitlab.yml, grafana.yml…
```

Les VM créées par Terraform sont configurées par le job `deploy`. Les applications qui ont besoin de la CA interne (`gitlab`, `defectdojo`, `grafana`, `wazuh`, `dfir`) ont leur playbook, lancé depuis `gestion`, où se trouve la clé de la CA.

### Sauvegarder, restaurer, revenir en arrière

Reconstruire = `terraform apply` + playbooks Ansible + `restic restore` des données. Trois niveaux :

| Besoin | Outil | Quand |
|---|---|---|
| Données de `gitlab`, `defectdojo`, `grafana` et `gestion` (bases, dépôts, état Terraform, clés, CA) | rôle `restic` → rest-server sur le NAS | chaque dimanche à 3 h |
| Rétention (4 sauvegardes hebdomadaires) et `restic check` | `nas/restic-maintenance`, sur le NAS | chaque dimanche à 5 h |
| Retour arrière après une mise à jour ratée | rôle `proxmox_snapshot` (3 derniers `avant_maj_*`) | à la demande |

```bash
cd ansible
ansible-playbook snapshot.yml -l gitlab           # snapshot avant une mise à jour
ansible-playbook gitlab.yml --tags all,snapshot   # snapshot puis playbook complet
# Sur la VM : restic déjà configuré pour son dépôt
restic-nas snapshots
restic-nas restore latest --target /tmp/restauration
```

Les mots de passe restic ne sont jamais dans le dépôt : saisis au prompt (ou déposés une fois sur la VM), et conservés hors de l'infrastructure.

### Installer la supervision

Après le premier `deploy` qui crée la VM `grafana` :

```bash
cd ansible
ansible-playbook grafana.yml --check --diff
ansible-playbook grafana.yml
tsh ssh root@grafana cat /etc/grafana/admin-password   # mot de passe du compte admin
```

Grafana est servi en HTTPS par la CA interne. Ajoute le nom `grafana.<domaine>` dans le DNS ou le `/etc/hosts` de ton poste, et fais confiance à la CA (voir [le README de GitLab](ansible/roles/gitlab/README.md)). Le tableau de bord « Homelab : VM » est dans le dossier « Homelab ».

### Auditer les VM et suivre les failles

Trois scans, lancés par [ci/audit.sh](ci/audit.sh) sur toutes les VM `env=homelab` de Teleport :

| Job | Ce qui est mesuré | Comment |
|---|---|---|
| `lynis-audit` | Configuration (durcissement) | Lynis sur chaque VM, en root |
| `trivy-scan` | CVE des paquets Debian | Sans agent : seule la base `dpkg` est copiée par Teleport, Trivy l'analyse dans le job. Puis croisement des failles Critical/High avec le catalogue [CISA KEV](https://www.cisa.gov/known-exploited-vulnerabilities-catalog) (failles activement exploitées), affiché dans le journal du job |
| `nmap-scan` | Ports TCP ouverts et services | Tous les ports, depuis le conteneur du runner : ce que voit une machine du réseau local |

- **Chaque semaine** : pipeline programmé sur `main` (**Build > Pipeline schedules**), le lundi à 6 h. Le job `deploy` en est exclu.
- **À la demande** : sur un pipeline de `main`, boutons manuels (`allow_failure` : ils ne bloquent pas le pipeline). Pour tout lancer d'un coup : **Run** sur le pipeline programmé.
- **Durées mesurées** (6 VM, pipeline 36) : Lynis 2 min 19, Trivy 2 min 47, nmap 25 min 34 (tous les ports TCP). C'est pourquoi aucun scan ne tourne à chaque push.
- **Résultat** : dans DefectDojo, un produit par VM, avec un engagement par scan (« Audit Lynis continu (CI) », « Scan Trivy continu (CI) », « Scan nmap continu (CI) »). Chaque scan met à jour le même test (`reimport`) : les failles corrigées et les ports refermés sont fermés, les nouveaux sont ajoutés.
- **Une seule VM** : `tsh ssh root@<vm>` puis `lynis audit system --quick`, ou relancer le job concerné.

### Mesurer un durcissement à la main

```bash
tsh ssh root@<vm> "lynis audit system --quick --no-colors"
```

### Terraform hors CI (rare)

```bash
cd terraform
sudo ./tf.sh plan
```

L'état est hébergé par GitLab. Ne lance jamais `apply` en même temps que la CI.

## Sécurité : les choix

| Choix | Pourquoi |
|---|---|
| Teleport pour tous les accès, SSH direct limité à `gestion` par le pare-feu | Accès tracés, certificats courts, aucune clé statique à faire tourner |
| Bot CI joint par OIDC GitLab (`static_jwks`) | Rien à voler dans GitLab : l'identité ne vaut que pour un job de `main` protégée |
| Jetons de jonction de 15 min créés par `tctl tokens add`, jamais affichés | Une VM neuve rejoint le cluster sans secret durable |
| CA interne (clé sur `gestion`), HTTPS partout | Aucun port ouvert vers Internet, aucun jeton Cloudflare |
| Rôle `hardening` mesuré avec Lynis | Le gain est prouvé : indice **67 → 85** (voir [le rôle](ansible/roles/hardening/README.md)) |
| Métriques **poussées** par OpenTelemetry | Aucun port d'écoute ajouté sur les VM. Le récepteur n'accepte que les adresses des VM |
| Jeton DefectDojo lu dans Django au moment de l'import, sur sa VM | Aucun jeton d'API stocké dans la CI |
| Trivy sans agent : copie de la base des paquets par Teleport | Rien à installer ni à mettre à jour sur les VM ; base de vulnérabilités téléchargée une fois par job |
| Trivy épinglé par version et somme SHA-256 | Outil compromis en mars 2026 (v0.69.4) : une version n'entre dans l'image qu'après vérification |
| Réseau de lab derrière OPNsense (`vmbr1`, sans IP sur l'hôte) | Les exercices offensifs n'atteignent jamais le réseau de la maison ([docs/opnsense.md](docs/opnsense.md)) |
| Versions épinglées (GitLab, Teleport, Grafana, collecteur, DefectDojo) et `apt-mark hold` | Une montée de version est un commit, pas une surprise |
| Sauvegardes restic vers rest-server en `--append-only`, un compte par VM (`--private-repos`) | Une VM compromise ne peut ni effacer ni lire les sauvegardes des autres ; seule la maintenance, sur le NAS, supprime |
| `gitleaks` sur tout l'historique, dépôt public | Les valeurs réelles vivent dans des fichiers ignorés par Git (`*.example` fournis) |

## Résultats vérifiés

- Création d'une VM depuis le template en 8 à 9 s (`terraform apply`).
- Pipeline complet : une VM ajoutée dans `vms.tf` est créée, jointe à Teleport et configurée sans intervention. Second passage `changed=0`.
- Durcissement : Lynis **67 → 85**, DefectDojo 2 Medium et 44 Low → 0 Medium et 18 Low (même image, même version de Lynis).
- Job `deploy` n°121 : `defectdojo` durcie (`changed=18`), puis `changed=0` sur toutes les VM au second passage.

- Supervision : VM `grafana` créée par le pipeline 23 (job `deploy` en 14 min 20), puis `grafana.yml` (`failed=0`, second passage `changed=0`). Les 5 VM envoient leurs métriques. Le port de réception n'est joignable que depuis les VM. Détails dans [le rôle monitoring](ansible/roles/monitoring/README.md).
- Audit continu (job `lynis-audit` du pipeline 23) : 5 VM auditées et importées dans DefectDojo. Failles actives : `lynis-test` 2 Medium et 44 Low (référence non durcie) ; VM durcies : 1 à 2 Medium et 18 à 21 Low.
- Optimisation de la CI (pipelining Ansible, `sysctl` en un seul fichier) : étape d'idempotence de **258 s à 78 s**. Job `deploy` sans nouvelle VM : 2 min 46 (n°143), contre 14 min 20 pour le job qui créait `grafana` (n°135, dont environ 3 min 30 propres à une VM neuve : paquets et base AIDE).

- Sauvegarde (2026-11-03) : rôle `restic` sur `gitlab` (`changed=0` au second passage), première sauvegarde en 37 s. `restic forget` depuis la VM refusé (`403 Forbidden`, append-only). Restauration des fichiers vérifiée : secrets et configuration identiques, base `gzip -t` OK, bundles git lisibles. Maintenance du NAS : `check` sans erreur.
- Sauvegarde étendue à `defectdojo`, `grafana` et `gestion` : secrets générés sans affichage, `changed=0` au second passage, restaurations vérifiées (dump SQL complet, `integrity_check` SQLite `ok`, CA identique), compte `defectdojo` refusé sur le dépôt `gitlab` (`401`), maintenance du NAS sans erreur sur les 4 dépôts.
- Snapshots : `snapshot.yml -l gitlab` crée `avant_maj_<date>` par l'API Proxmox ; au 4ᵉ passage, le plus ancien est supprimé (3 conservés). Sans tag, `gitlab.yml` ne prend aucun snapshot.

## Limites

- Le runner tourne sur la VM `gitlab` (exécuteur Docker non privilégié) : un job compromis est sur la même machine que la forge. C'est un compromis de ressources assumé.
- Un seul hôte Proxmox : pas de haute disponibilité. `gestion` et sa CA sont des points uniques de défaillance (sauvegardés sur le NAS).
- Sauvegarde : une seule copie, sur le NAS (pas de copie hors site). Restauration complète de GitLab (`gitlab-backup restore` sur une VM neuve) et retour arrière sur snapshot pas encore testés. Pas d'alerte en cas d'échec.
- `lynis-test` reste volontairement non durcie : c'est la référence de comparaison.
- Les faux positifs marqués à la main dans DefectDojo (PKGS-7388 notamment) le sont par test : ils réapparaissent comme actifs dans l'engagement « Audit Lynis continu (CI) ». C'est pourquoi les VM durcies y affichent 1 à 2 Medium au lieu de 0 : vérifié, ce sont uniquement PKGS-7388 (dépôt de sécurité au format deb822, que Lynis ne lit pas) et FIRE-4512 sur les VM sans Docker (Lynis cherche des règles iptables, le pare-feu est en nftables). TIME-3185 apparaît aussi selon l'heure de l'audit : faux positif vérifié (`NTPSynchronized=yes`, décalage de quelques ms), Lynis mesure l'âge de `/run/systemd/timesync/synchronized`, qui n'est pas mis à jour à chaque synchronisation.
- La base AIDE est créée au premier durcissement : les logiciels installés ensuite (GitLab, Grafana…) apparaissent comme des ajouts tant que la base n'est pas mise à jour (`aide --update`).
- Le scan nmap part de la VM `gitlab` (conteneur du runner) : sur `gitlab` elle-même, les ports ouverts aux conteneurs (`docker0`) apparaissent aussi. Le NAS et l'hôte Proxmox, hors `env=homelab`, ne sont pas scannés.
- Le récepteur des métriques (remote write) n'a pas d'authentification applicative : il est protégé par TLS et par le filtrage des adresses sources.
