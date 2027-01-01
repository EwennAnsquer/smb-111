#!/usr/bin/env bash

set -euo pipefail

PROJECT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
cd "$PROJECT_DIR" || exit 1

# Clé age utilisée par SOPS (Terraform, Ansible et secret sops-age de Flux)
export SOPS_AGE_KEY_FILE="${SOPS_AGE_KEY_FILE:-$HOME/.config/sops/age/keys.txt}"

if [ ! -f "$SOPS_AGE_KEY_FILE" ]; then
  echo "Erreur : clé age introuvable ($SOPS_AGE_KEY_FILE)."
  exit 1
fi

if ! command -v jq >/dev/null 2>&1; then
  echo "Erreur : jq est requis pour vérifier le plan Terraform."
  exit 1
fi

# Options CLI (les variables d'environnement restent acceptées comme alias)
ALLOW_DIRTY="${ALLOW_DIRTY:-0}"
ALLOW_DESTRUCTIVE_PLAN="${ALLOW_DESTRUCTIVE_PLAN:-0}"
ASSUME_YES="${ASSUME_YES:-0}"
CERT_WAIT_TIMEOUT="${CERT_WAIT_TIMEOUT:-1200}"
FRESH_INSTALL="${FRESH_INSTALL:-0}"
SERIALIZE="${SERIALIZE:-0}"
SSH_WAIT_TIMEOUT="${SSH_WAIT_TIMEOUT:-300}"

usage() {
  cat <<'EOF'
Usage : ./deploy.sh [options]

Options :
  --fresh-install             Force un nouveau bootstrap Flux (gotk-* rafraîchis
                              à l'aplatissement ; confirmation demandée).
  --assume-yes                Désactive les confirmations interactives.
  --allow-dirty               Autorise un arbre Git sale (les changements locaux
                              ne seront pas déployés par Flux).
  --allow-destructive-plan    Autorise un plan Terraform qui supprime des
                              ressources (VMs, disques).
  --serial                    Sérialise Terraform (-parallelism=1) et Ansible
                              (un hôte à la fois) pour limiter les pics réseau.
  --ssh-wait-timeout <sec>    Délai d'attente SSH par hôte (défaut : 300).
  --cert-wait-timeout <sec>   Attente maximale de la réconciliation Flux et de
                              l'émission des certificats (défaut : 1200).
  -h, --help                  Affiche cette aide.

Variables d'environnement équivalentes (rétrocompatibilité) :
  FRESH_INSTALL=1, ASSUME_YES=1, ALLOW_DIRTY=1,
  ALLOW_DESTRUCTIVE_PLAN=1, SERIALIZE=1, SSH_WAIT_TIMEOUT=<sec>,
  CERT_WAIT_TIMEOUT=<sec>
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --fresh-install)
      FRESH_INSTALL=1
      ;;
    --assume-yes)
      ASSUME_YES=1
      ;;
    --allow-dirty)
      ALLOW_DIRTY=1
      ;;
    --allow-destructive-plan)
      ALLOW_DESTRUCTIVE_PLAN=1
      ;;
    --serial)
      SERIALIZE=1
      ;;
    --ssh-wait-timeout)
      if [ "$#" -lt 2 ]; then
        echo "Erreur : --ssh-wait-timeout requiert une valeur en secondes." >&2
        exit 1
      fi
      SSH_WAIT_TIMEOUT="$2"
      shift
      ;;
    --ssh-wait-timeout=*)
      SSH_WAIT_TIMEOUT="${1#*=}"
      ;;
    --cert-wait-timeout)
      if [ "$#" -lt 2 ]; then
        echo "Erreur : --cert-wait-timeout requiert une valeur en secondes." >&2
        exit 1
      fi
      CERT_WAIT_TIMEOUT="$2"
      shift
      ;;
    --cert-wait-timeout=*)
      CERT_WAIT_TIMEOUT="${1#*=}"
      ;;
    -h | --help)
      usage
      exit 0
      ;;
    --)
      shift
      break
      ;;
    *)
      echo "Erreur : option inconnue : $1" >&2
      usage >&2
      exit 1
      ;;
  esac
  shift
done
if [ "$#" -gt 0 ]; then
  echo "Erreur : arguments positionnels non supportés : $*" >&2
  usage >&2
  exit 1
fi

# FRESH_CLUSTER est l'ancien nom, conservé comme alias déprécié
if [ -n "${FRESH_CLUSTER:-}" ]; then
  echo "Avertissement : FRESH_CLUSTER est déprécié, utilisez --fresh-install (ou FRESH_INSTALL=1)."
  if [ "$FRESH_INSTALL" != "1" ]; then
    FRESH_INSTALL="$FRESH_CLUSTER"
  fi
fi

validate_bool() {
  local name="$1"
  local value="$2"
  case "$value" in
    0 | 1) ;;
    *)
      echo "Erreur : $name doit valoir 0 ou 1 (reçu : $value)."
      exit 1
      ;;
  esac
}

validate_bool ALLOW_DIRTY "$ALLOW_DIRTY"
validate_bool ALLOW_DESTRUCTIVE_PLAN "$ALLOW_DESTRUCTIVE_PLAN"
validate_bool ASSUME_YES "$ASSUME_YES"
validate_bool FRESH_INSTALL "$FRESH_INSTALL"
validate_bool SERIALIZE "$SERIALIZE"

TERRAFORM_PARALLELISM_ARGS=()
ANSIBLE_SERIAL_ARGS=()
if [ "$SERIALIZE" = "1" ]; then
  TERRAFORM_PARALLELISM_ARGS=(-parallelism=1)
  ANSIBLE_SERIAL_ARGS=(-e "deploy_serial=1")
fi

case "$SSH_WAIT_TIMEOUT" in
  '' | *[!0-9]*)
    echo "Erreur : --ssh-wait-timeout / SSH_WAIT_TIMEOUT doit être un nombre de secondes (reçu : $SSH_WAIT_TIMEOUT)."
    exit 1
    ;;
esac
if [ "$SSH_WAIT_TIMEOUT" -le 0 ]; then
  echo "Erreur : --ssh-wait-timeout / SSH_WAIT_TIMEOUT doit être supérieur à 0."
  exit 1
fi

case "$CERT_WAIT_TIMEOUT" in
  '' | *[!0-9]*)
    echo "Erreur : --cert-wait-timeout / CERT_WAIT_TIMEOUT doit être un nombre de secondes (reçu : $CERT_WAIT_TIMEOUT)."
    exit 1
    ;;
esac
if [ "$CERT_WAIT_TIMEOUT" -le 0 ]; then
  echo "Erreur : --cert-wait-timeout / CERT_WAIT_TIMEOUT doit être supérieur à 0."
  exit 1
fi

# Nettoyage automatique des fichiers temporaires à la fin du script
TMP_VARS=$(mktemp --suffix=.tfvars.json)
TMP_ANSIBLE_VARS=$(mktemp --suffix=.yml)
TMP_PLAN=$(mktemp --suffix=.tfplan)
trap 'rm -f "$TMP_VARS" "$TMP_ANSIBLE_VARS" "$TMP_PLAN"' EXIT

# 0. Flux synchronise depuis GitHub : tout doit être poussé avant le bootstrap
echo -e "Vérification que le dépôt est synchronisé avec GitHub..."
git -C "$PROJECT_DIR" fetch origin

if [ -n "$(git -C "$PROJECT_DIR" status --porcelain)" ]; then
  if [ "$ALLOW_DIRTY" != "1" ]; then
    echo "Erreur : l'arbre Git n'est pas propre."
    echo "Flux déploie depuis GitHub : les modifications locales ne seront jamais appliquées."
    echo "Commitez et poussez vos changements, ou relancez avec --allow-dirty."
    exit 1
  fi
  echo "Avertissement : --allow-dirty activé, les modifications locales ne seront pas déployées par Flux."
fi

if ! UPSTREAM=$(git -C "$PROJECT_DIR" rev-parse --abbrev-ref --symbolic-full-name '@{u}' 2>/dev/null); then
  echo "Erreur : la branche courante n'a pas de branche upstream (git push -u origin <branche>)."
  exit 1
fi
if [ "$(git -C "$PROJECT_DIR" rev-parse HEAD)" != "$(git -C "$PROJECT_DIR" rev-parse "$UPSTREAM")" ]; then
  echo "Erreur : la branche locale n'est pas synchronisée avec origin (git push / git pull)."
  exit 1
fi

# 0 bis. Mode fresh : forcer un nouveau bootstrap Flux
if [ "$FRESH_INSTALL" = "1" ]; then
  KUBECONFIG_LOCAL="${KUBECONFIG:-$HOME/.kube/config-k3s}"

  echo -e "\nMode --fresh-install : préparation d'un nouveau bootstrap Flux."
  echo "Ce mode ne détruit ni les VMs, ni les volumes Longhorn, ni les données."
  echo "Il exige un state Terraform sans VM, obtenu via ./destroy.sh (voir README)."

  # Sécurité : ne pas bootstrapper par-dessus un Flux encore actif
  if command -v kubectl >/dev/null 2>&1 && [ -f "$KUBECONFIG_LOCAL" ]; then
    if kubectl --kubeconfig "$KUBECONFIG_LOCAL" --request-timeout=5s \
      -n flux-system get deploy source-controller >/dev/null 2>&1; then
      echo "Erreur : Flux est encore actif sur le cluster ($KUBECONFIG_LOCAL)."
      echo "Détruisez d'abord le cluster avec ./destroy.sh avant d'utiliser --fresh-install."
      exit 1
    fi
  fi

  if [ "$ASSUME_YES" != "1" ]; then
    if ! read -r -p "Confirmer le nouveau bootstrap Flux (gotk-* rafraîchis à l'aplatissement) ? [oui/N] " answer; then
      echo -e "\nConfirmation impossible : utilisez --assume-yes pour une exécution non interactive."
      exit 1
    fi
    case "$answer" in
      oui | OUI | Oui) ;;
      *)
        echo "Annulé."
        exit 1
        ;;
    esac
  fi

  # Les gotk-* existants sont conservés : la kustomization statique de
  # flux/clusters/prod les référence et doit rester constructible pendant le
  # bootstrap. Celui-ci régénère flux-system/gotk-*, puis l'aplatissement
  # remplace les copies racine par la version générée.
  echo "Les gotk-* existants sont conservés jusqu'à l'aplatissement."
fi

# 1. Déploiement Terraform
cd "$PROJECT_DIR/terraform" || exit 1
terraform init -input=false

# FRESH_INSTALL suppose un state sans VM : la destruction passe par destroy.sh,
# qui sauvegarde le state et restaure les blocs prevent_destroy.
if [ "$FRESH_INSTALL" = "1" ] &&
  [ -n "$(terraform state list 2>/dev/null | grep '^proxmox_virtual_environment_vm\.' || true)" ]; then
  echo "Erreur : des VMs sont encore présentes dans le state Terraform." >&2
  echo "Lancez ./destroy.sh avant --fresh-install (ne jamais retirer prevent_destroy à la main)." >&2
  exit 1
fi

if [ "$SERIALIZE" = "1" ]; then
  echo -e "\nMode --serial : Terraform (-parallelism=1) et Ansible (un hôte à la fois)."
fi

sops -d secrets.enc.tfvars.json >"$TMP_VARS"
terraform plan -var-file="$TMP_VARS" -lock-timeout=5m -input=false \
  "${TERRAFORM_PARALLELISM_ARGS[@]}" -out="$TMP_PLAN"

# Un plan qui supprime des ressources (VMs, disques) doit être explicitement autorisé.
if [ "$ALLOW_DESTRUCTIVE_PLAN" != "1" ] &&
  terraform show -json "$TMP_PLAN" | jq -e '[.resource_changes[]? | select(.change.actions | index("delete"))] | length > 0' >/dev/null; then
  echo "Erreur : le plan Terraform supprime des ressources (VMs ou disques inclus)." >&2
  echo "Après sauvegarde, relancez avec --allow-destructive-plan si c'est intentionnel." >&2
  exit 1
fi

terraform apply -lock-timeout=5m -auto-approve \
  "${TERRAFORM_PARALLELISM_ARGS[@]}" "$TMP_PLAN"

# On se place dans le dossier ansible en avance pour avoir accès à inventory.ini
cd "$PROJECT_DIR/ansible" || exit 1

echo -e "\nRécupération dynamique des adresses IP depuis l'inventaire Ansible..."
# Extraction des IPs : on cherche "ansible_host=", on coupe la ligne et on garde juste l'IP
mapfile -t NODES < <(awk -F'ansible_host=' '/ansible_host=/ {split($2, a, " "); print a[1]}' inventory.ini)

if [ "${#NODES[@]}" -eq 0 ]; then
  echo "Erreur : Aucune adresse IP trouvée dans inventory.ini."
  exit 1
fi

echo "IPs trouvées : ${NODES[*]}"

# 2. Vérification des collections Ansible requises par le playbook
echo -e "\nVérification des collections Ansible (community.general, community.sops)..."
ansible-galaxy collection install -r requirements.yml

# 3. Attente SSH avec timeout par hôte
echo -e "\nAttente de l'ouverture du port SSH (timeout ${SSH_WAIT_TIMEOUT}s par hôte)..."
ansible-playbook -i inventory.ini preflight.yml -e "ssh_wait_timeout=${SSH_WAIT_TIMEOUT}"

# 4. Lancement d'Ansible
echo -e "\nPréparation des variables Ansible (secrets SOPS + clé age pour Flux)..."
sops -d group_vars/secrets.enc.yml >"$TMP_ANSIBLE_VARS"

# Injection de la clé age dans les variables (variable sops_age_key du playbook)
{
  printf '\nsops_age_key: |\n'
  sed 's/^/  /' "$SOPS_AGE_KEY_FILE"
} >>"$TMP_ANSIBLE_VARS"

echo -e "\nLancement du playbook Ansible..."
ansible-playbook -i inventory.ini playbook.yml -e @"$TMP_ANSIBLE_VARS" \
  "${ANSIBLE_SERIAL_ARGS[@]}"

# 5. Le bootstrap Flux a commité gotk-components.yaml et gotk-sync.yaml sur GitHub
echo -e "\nMise à jour du dépôt local (fichiers gotk-* générés par Flux)..."
git -C "$PROJECT_DIR" pull --ff-only

# 6. Aplatir : sortir les fichiers gotk-* du sous-dossier flux-system/
FLUX_PATH="$PROJECT_DIR/flux/clusters/prod" # doit correspondre à target_path dans group_vars/all.yml
STATIC_KUSTOMIZATION="$FLUX_PATH/kustomization.yml"

if [ -d "$FLUX_PATH/flux-system" ]; then
  # La kustomization statique racine remplace celle générée dans flux-system/.
  # On refuse de supprimer cette dernière si le remplacement n'est pas présent.
  if [ ! -f "$STATIC_KUSTOMIZATION" ]; then
    echo "Erreur : $STATIC_KUSTOMIZATION est absent." >&2
    echo "Refus de supprimer la kustomization générée par Flux sans kustomization statique." >&2
    exit 1
  fi

  echo -e "\nAplatissement du dossier flux-system..."
  if compgen -G "$FLUX_PATH/flux-system/gotk-*.yaml" >/dev/null; then
    mv -f "$FLUX_PATH"/flux-system/gotk-*.yaml "$FLUX_PATH/"
  else
    echo "Avertissement : aucun fichier gotk-*.yaml dans flux-system/."
  fi

  # Seul le dossier généré est supprimé : le kustomization.yml statique à la
  # racine est conservé et référence les gotk-* désormais aplatis.
  rm -rf "$FLUX_PATH/flux-system"

  git -C "$PROJECT_DIR" add -A "$FLUX_PATH"
  if ! git -C "$PROJECT_DIR" diff --cached --quiet; then
    git -C "$PROJECT_DIR" commit -m "Flux: aplatir les gotk-* en conservant la kustomization statique"
    git -C "$PROJECT_DIR" push

    echo "Fichiers gotk-* déplacés et poussés."
  else
    echo "Aucun changement à committer."
  fi
fi

# 7. Attendre la convergence Flux et l'émission des certificats (DNS-01 OVH).
# Le kubeconfig administrateur est utilisé pour ne jamais dépendre d'un jeton OIDC.
echo -e "\nAttente de la réconciliation Flux et des certificats (timeout ${CERT_WAIT_TIMEOUT}s)..."
WAIT_KUBECONFIG="$HOME/.kube/config-k3s"
if [ ! -f "$WAIT_KUBECONFIG" ]; then
  echo "Erreur : kubeconfig administrateur introuvable ($WAIT_KUBECONFIG)." >&2
  exit 1
fi

WAIT_DEADLINE=$((SECONDS + CERT_WAIT_TIMEOUT))
KUSTOMIZATIONS=(flux-system infra-controllers infra-configs apps)

while :; do
  KUSTOMIZATIONS_READY=1
  for ks in "${KUSTOMIZATIONS[@]}"; do
    ks_state=$(kubectl --kubeconfig "$WAIT_KUBECONFIG" -n flux-system get kustomization "$ks" \
      -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)
    if [ "$ks_state" != "True" ]; then
      KUSTOMIZATIONS_READY=0
      break
    fi
  done
  if [ "$KUSTOMIZATIONS_READY" = "1" ]; then
    break
  fi
  if [ "$SECONDS" -ge "$WAIT_DEADLINE" ]; then
    echo "Erreur : les kustomizations Flux ne sont pas toutes prêtes après ${CERT_WAIT_TIMEOUT}s." >&2
    kubectl --kubeconfig "$WAIT_KUBECONFIG" -n flux-system get kustomizations >&2 || true
    exit 1
  fi
  sleep 5
done
echo "Flux réconcilié."

while :; do
  CERTS_NOT_READY=$(kubectl --kubeconfig "$WAIT_KUBECONFIG" get certificates -A \
    -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.status.conditions[?(@.type=="Ready")].status}{"\n"}{end}' 2>/dev/null |
    awk '$2 != "True" { printf "%s ", $1 }')
  CERTS_COUNT=$(kubectl --kubeconfig "$WAIT_KUBECONFIG" get certificates -A --no-headers 2>/dev/null | wc -l)
  if [ "$CERTS_COUNT" -gt 0 ] && [ -z "$CERTS_NOT_READY" ]; then
    break
  fi
  if [ "$SECONDS" -ge "$WAIT_DEADLINE" ]; then
    echo "Erreur : les certificats ne sont pas tous prêts après ${CERT_WAIT_TIMEOUT}s." >&2
    kubectl --kubeconfig "$WAIT_KUBECONFIG" get certificates -A >&2 || true
    exit 1
  fi
  sleep 5
done
echo "Certificats prêts."

echo -e "\nDéploiement terminé. Suivi de Flux :"
echo "  export KUBECONFIG=~/.kube/config-k3s"
echo "  flux get kustomizations"
echo "  flux get helmreleases -A"
