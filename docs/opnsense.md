# OPNsense : réseau de lab isolé

Le réseau de la maison est plat (`192.168.1.0/24` derrière la box, sans VLAN possible). Les exercices de sécurité (simulations d'attaque, échantillons malveillants, VM volontairement vulnérables) ne doivent pas pouvoir l'atteindre. Ils vont dans un réseau de lab derrière un pare-feu OPNsense.

```mermaid
flowchart LR
    Box["Box<br/>192.168.1.254"] --- vmbr0["vmbr0<br/>réseau de la maison"]
    vmbr0 ---|"WAN vtnet1<br/>192.168.1.75"| OPN["VM opnsense"]
    OPN ---|"LAN vtnet0<br/>10.10.10.1"| vmbr1["vmbr1<br/>pont sans port physique"]
    vmbr1 --- Lab["VM du lab<br/>10.10.10.0/24"]
```

Toutes les VM sont sur le même hôte Proxmox : un pont sans port physique suffit, aucun switch manageable n'est nécessaire.

| Choix | Pourquoi |
|---|---|
| `vmbr1` sans adresse IP sur l'hôte | Proxmox ne doit pas router le lab : seul OPNsense relie les deux réseaux |
| LAN en premier (`vtnet0` = `vmbr1`) | Une affectation par défaut des interfaces reste sur le pont isolé |
| WAN débranché à la création (`wan_connected = false`) | Par défaut, OPNsense prend `192.168.1.1` et sert du DHCP sur son LAN : il ne touche le réseau de la maison qu'une fois configuré |
| Lab → maison bloqué, lab → Internet autorisé | Une VM compromise du lab ne voit ni la box, ni le NAS, ni les postes |
| Administration depuis `gestion` uniquement | Même règle que le SSH direct des autres VM |

## Prérequis (sur Proxmox, une fois)

1. Pont `vmbr1` : **sans** IPv4/IPv6, sans passerelle, sans port, démarrage automatique. Si une adresse y était définie, la retirer puis **Appliquer la configuration** (Système > Réseau).
2. ISO d'OPNsense sur le stockage `local`, téléchargée depuis le site officiel et vérifiée (une ISO tronquée ou mal décompressée démarre le noyau puis s'arrête sur `mountroot: unable to (re-)mount root`) :
   ```bash
   cd /var/lib/vz/template/iso
   v=26.7
   wget https://pkg.opnsense.org/releases/$v/OPNsense-$v-dvd-amd64.iso.bz2 \
        https://pkg.opnsense.org/releases/$v/OPNsense-$v-checksums-amd64.sha256
   grep dvd OPNsense-$v-checksums-amd64.sha256 | sed 's/^SHA256 (\(.*\)) = \(.*\)$/\2  \1/' | sha256sum -c -
   bunzip2 OPNsense-$v-dvd-amd64.iso.bz2
   ```
   Le nom de fichier doit correspondre à `var.opnsense.iso` dans `terraform/opnsense.tf`.

Le jeton Terraform n'a pas le droit de créer un pont ni de télécharger une ISO (`PVEVMAdmin`, `PVEDatastoreUser`) : ces deux gestes restent manuels. Le droit `SDN.Use` déjà accordé sur `/sdn/zones/localnetwork` couvre `vmbr1`.

## Installation

1. Job `deploy` : la VM `opnsense` est créée, WAN débranché. Pour repartir d'un disque vierge (installation ratée), lancer le job avec `REPLACE_VMS=proxmox_virtual_environment_vm.opnsense`.
2. Console Proxmox de la VM : se connecter en `installer` / `opnsense`, installer (UFS ou ZFS, disque `da0`), définir le mot de passe `root`, redémarrer. Le disque démarre avant l'ISO.
3. Menu console, option **1** (affecter les interfaces) : pas de LAGG ni de VLAN, **WAN = `vtnet1`**, **LAN = `vtnet0`**. Vérifier avec les adresses MAC affichées dans Proxmox (Matériel).
4. Option **2**, LAN : `10.10.10.1/24`, pas de passerelle, serveur DHCP **désactivé** (les VM du lab ont une IP fixe par cloud-init).
5. Option **2**, WAN : pas de DHCP, `192.168.1.75/24`, passerelle `192.168.1.254`.
6. Brancher le WAN : `wan_connected = true` dans `terraform/opnsense.tf`, commit, relire le plan, `deploy`.

## Première configuration (interface web)

L'interface n'est joignable que depuis le LAN. Pour la première connexion, depuis la console (option **8**, shell) : `pfctl -d` désactive le filtrage le temps de créer la règle d'administration. Il est réactivé au prochain rechargement des règles (**Appliquer**) ou avec `pfctl -e`.

Depuis le poste, `https://192.168.1.75` :

1. **Interfaces > WAN** : décocher *Block private networks* et *Block bogon networks* (le WAN est lui-même un réseau privé).
2. **Pare-feu > Règles > WAN** : autoriser TCP 443 et 22 depuis `192.168.1.42` (`gestion`) vers *WAN address*. Appliquer : le filtrage est de nouveau actif.
3. **Pare-feu > Alias** : `MAISON` = `192.168.1.0/24`.
4. **Pare-feu > Règles > LAN** (dans cet ordre) :
   - autoriser `LAN net` → `LAN address` port 53 (DNS d'OPNsense) ;
   - bloquer `LAN net` → `MAISON` ;
   - autoriser `LAN net` → tout (Internet).
   Supprimer les règles par défaut « LAN net → any » (IPv4 et IPv6) qui précèdent.
5. **Système > Paramètres > Administration** : écouter seulement sur le LAN et le WAN, désactiver la connexion `root` en SSH par mot de passe (clé uniquement).
6. **Système > Firmware** : appliquer les mises à jour mineures.

## Vérifier

```bash
# Depuis une VM du lab
ping -c1 1.1.1.1            # Internet : OK
ping -c1 192.168.1.254      # box : bloqué
nc -zv 192.168.1.42 22      # gestion : bloqué
# Depuis le réseau de la maison (hors gestion)
nc -zv 192.168.1.75 443     # interface web : bloqué
```

## À suivre

- Les VM du lab rejoignent Teleport par le tunnel inverse (connexion sortante) : elles restent administrables sans ouvrir le pare-feu. Pour l'amorçage en SSH direct par la CI, il faudra une route `10.10.10.0/24 via 192.168.1.75` sur `gitlab` et `gestion`, et une règle WAN limitée à ces deux adresses.
- Configuration d'OPNsense en code (API, collection Ansible) une fois la configuration manuelle validée, et sauvegarde de `config.xml`.
