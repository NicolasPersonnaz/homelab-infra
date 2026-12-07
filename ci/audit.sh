#!/usr/bin/env bash
# Scans de sécurité de toutes les VM étiquetées env=homelab dans Teleport, rapports importés
# dans DefectDojo. Aucun secret : identité Teleport par OIDC, jeton DefectDojo lu sur sa VM.
# Usage : ci/audit.sh <lynis|trivy|nmap>
#   lynis : audit de configuration sur chaque VM (Lynis installé par le rôle lynis_report)
#   trivy : CVE des paquets ; seule la base des paquets est copiée, Trivy tourne dans le job
#   nmap  : tous les ports TCP de chaque VM, vus depuis le réseau local (conteneur du runner)
set -euo pipefail
# shellcheck source=ci/common.sh
. ci/common.sh

scan=${1:?usage : ci/audit.sh <lynis|trivy|nmap>}
: "${TELEPORT_PROXY:?}" "${TELEPORT_CLUSTER:?}"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
tbot_dir="$work/tbot/out"
reports="$work/reports"
mkdir -p "$reports"

ansible_env

echo "== 1. Identité Teleport du bot (jonction gitlab, sans secret)"
teleport_identity "$work/tbot"
tsh_bot() { tsh -i "$tbot_dir/identity" --proxy="$TELEPORT_PROXY" "$@"; }

echo "== 2. VM étiquetées env=homelab"
# La liste vient de Teleport (et non de Terraform) : toute VM jointe avec l'étiquette est auditée.
tsh_bot ls env=homelab --format=names > "$work/vms.txt"
{
  echo "[homelab]"
  while read -r vm; do
    echo "$vm ansible_host=$vm.$TELEPORT_CLUSTER"
  done < "$work/vms.txt"
} > "$work/homelab.ini"
cat "$work/vms.txt"
grep -qx defectdojo "$work/vms.txt" || { echo "ERREUR : VM defectdojo absente de Teleport"; exit 1; }
via_teleport=(-i "$work/homelab.ini" -e "ansible_ssh_common_args='-F $tbot_dir/ssh_config'")

failed=()

case $scan in
  lynis)
    echo "== 3. Audit Lynis et import dans DefectDojo"
    ansible-playbook "${via_teleport[@]}" -e "lynis_report_dir=$reports" ansible/lynis-audit.yml
    exit 0
    ;;

  trivy)
    echo "== 3. Base de vulnérabilités Trivy"
    export TRIVY_CACHE_DIR="$work/trivy-cache"
    trivy image --download-db-only --quiet

    # Fichiers dont Trivy a besoin pour détecter l'OS et les paquets : rien n'est installé
    # sur les VM, l'analyse se fait dans le job sur cette copie.
    pkg_files="etc/os-release usr/lib/os-release etc/debian_version var/lib/dpkg/status var/lib/dpkg/status.d"
    echo "== 4. Copie de la base des paquets et analyse de chaque VM"
    while read -r vm; do
      echo "-- $vm"
      root="$work/rootfs/$vm"
      mkdir -p "$root"
      if ! tsh_bot ssh "ansible@$vm" "cd / && tar -czf - --ignore-failed-read $pkg_files 2>/dev/null" \
          < /dev/null | tar -xzf - -C "$root"; then
        echo "ERREUR : copie impossible"; failed+=("$vm"); continue
      fi
      if trivy rootfs "$root" --quiet --scanners vuln --pkg-types os --format json -o "$reports/$vm.json"; then
        python3 ci/trivy-slim.py "$reports/$vm.json"
      else
        failed+=("$vm")
      fi
    done < "$work/vms.txt"
    ;;

  nmap)
    # Tous les ports TCP, connexion complète (-sT : pas de socket brute dans le conteneur),
    # détection légère des versions. Seuls les ports ouverts sont gardés : le reimport ferme
    # dans DefectDojo ceux qui ne le sont plus.
    nmap_opts=(-Pn -sT -sV --version-light -p- --open -T4 --max-retries 1 --host-timeout 20m)
    echo "== 3. Scan nmap de chaque VM"
    while read -r vm; do
      # Adresse principale de la VM : celle de sa route par défaut
      ip=$(tsh_bot ssh "ansible@$vm" "ip -4 -o route get 1.1.1.1" < /dev/null \
        | sed -n 's/.* src \([0-9.]*\).*/\1/p')
      echo "-- $vm (${ip:-adresse inconnue})"
      if [[ -n $ip ]] && nmap "${nmap_opts[@]}" -oX "$reports/$vm.xml" "$ip" > "$work/nmap-$vm.log"; then
        grep -E '^[0-9]+/tcp' "$work/nmap-$vm.log" || echo "aucun port ouvert"
      else
        failed+=("$vm")
        rm -f "$reports/$vm.xml"
      fi
    done < "$work/vms.txt"
    ;;

  *)
    echo "ERREUR : scan inconnu « $scan » (lynis, trivy ou nmap)"
    exit 2
    ;;
esac

echo "== 5. Import dans DefectDojo"
ansible-playbook "${via_teleport[@]}" -e "audit_scan=$scan" -e "audit_report_dir=$reports" ansible/scan-import.yml

# Une VM en échec n'empêche pas l'import des autres, mais fait échouer le job
if ((${#failed[@]})); then
  echo "ERREUR : scan $scan en échec sur : ${failed[*]}"
  exit 1
fi
