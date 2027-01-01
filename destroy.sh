#!/usr/bin/env bash

set -euo pipefail

PROJECT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
cd "$PROJECT_DIR" || exit 1

# Clé age utilisée par SOPS (identique à deploy.sh)
export SOPS_AGE_KEY_FILE="${SOPS_AGE_KEY_FILE:-$HOME/.config/sops/age/keys.txt}"

# La destruction est volontaire et exceptionnelle : elle exige une confirmation
# explicite, en plus de la saisie interactive ci-dessous.
CONFIRM_DESTROY="${CONFIRM_DESTROY:-}"
ASSUME_YES="${ASSUME_YES:-0}"

usage() {
  cat <<'EOF'
Usage : ./destroy.sh [options]

Options :
  --confirm-destroy <valeur>  Confirmation explicite obligatoire (valeur : smb-111).
  --assume-yes                Désactive la saisie interactive (taper DESTRUIRE).
  -h, --help                  Affiche cette aide.

Variables d'environnement équivalentes (rétrocompatibilité) :
  CONFIRM_DESTROY=smb-111, ASSUME_YES=1
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --confirm-destroy)
      if [ "$#" -lt 2 ]; then
        echo "Erreur : --confirm-destroy requiert une valeur (smb-111)." >&2
        exit 1
      fi
      CONFIRM_DESTROY="$2"
      shift
      ;;
    --confirm-destroy=*)
      CONFIRM_DESTROY="${1#*=}"
      ;;
    --assume-yes)
      ASSUME_YES=1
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

case "$ASSUME_YES" in
  0 | 1) ;;
  *)
    echo "Erreur : ASSUME_YES doit valoir 0 ou 1 (reçu : $ASSUME_YES)."
    exit 1
    ;;
esac

if [ "$CONFIRM_DESTROY" != "smb-111" ]; then
  echo "Erreur : destruction non confirmée."
  echo "Relancez avec --confirm-destroy smb-111 (ou CONFIRM_DESTROY=smb-111), et --assume-yes pour le mode non interactif."
  exit 1
fi

if [ ! -f "$SOPS_AGE_KEY_FILE" ]; then
  echo "Erreur : clé age introuvable ($SOPS_AGE_KEY_FILE)."
  exit 1
fi

if ! command -v jq >/dev/null 2>&1; then
  echo "Erreur : jq est requis pour compter les ressources détruites."
  exit 1
fi

if ! command -v terraform >/dev/null 2>&1; then
  echo "Erreur : terraform est requis."
  exit 1
fi

# main.tf est restauré depuis une copie temporaire puis vérifié par git diff :
# exiger un dépôt propre et synchronisé garantit que la référence est fiable.
echo "Vérification que le dépôt est synchronisé avec GitHub..."
git -C "$PROJECT_DIR" fetch origin

if [ -n "$(git -C "$PROJECT_DIR" status --porcelain)" ]; then
  echo "Erreur : l'arbre Git n'est pas propre."
  echo "Commitez et poussez vos changements avant une destruction volontaire."
  exit 1
fi

if ! UPSTREAM=$(git -C "$PROJECT_DIR" rev-parse --abbrev-ref --symbolic-full-name '@{u}' 2>/dev/null); then
  echo "Erreur : la branche courante n'a pas de branche upstream (git push -u origin <branche>)."
  exit 1
fi
if [ "$(git -C "$PROJECT_DIR" rev-parse HEAD)" != "$(git -C "$PROJECT_DIR" rev-parse "$UPSTREAM")" ]; then
  echo "Erreur : la branche locale n'est pas synchronisée avec origin (git push / git pull)."
  exit 1
fi

umask 077
TMP_VARS=$(mktemp --suffix=.tfvars.json)
TMP_PLAN=$(mktemp --suffix=.tfplan)
TMP_MAIN=$(mktemp)
MAIN_TF="$PROJECT_DIR/terraform/main.tf"

# Restaure main.tf à l'identique en cas d'erreur, d'annulation ou d'interruption.
restore_main() {
  if [ -f "$TMP_MAIN" ]; then
    cp "$TMP_MAIN" "$MAIN_TF"
    rm -f "$TMP_MAIN"
  fi
}
trap 'rm -f "$TMP_VARS" "$TMP_PLAN"; restore_main' EXIT

# Compte les protections prevent_destroy présentes dans main.tf.
count_protections() {
  awk '/prevent_destroy = true/ { count++ } END { print count + 0 }' "$MAIN_TF"
}

cd "$PROJECT_DIR/terraform" || exit 1
terraform init -input=false

# Ne rien tenter si le state ne gère plus de VM (déjà détruites ou state perdu).
if [ -z "$(terraform state list 2>/dev/null | grep '^proxmox_virtual_environment_vm\.' || true)" ]; then
  echo "Erreur : aucune VM Proxmox dans le state Terraform, rien à détruire."
  echo "Si les VMs existent encore, leur state a été perdu : voir README (rebuild)."
  exit 1
fi

# Sauvegarde du state avant toute action destructive.
BACKUP_DIR="/root/backups/smb-111-terraform-state-$(date +%F-%H%M%S)-pre-destroy"
install -d -m 0700 "$BACKUP_DIR"
install -m 0600 terraform.tfstate "$BACKUP_DIR/"
if [ -f terraform.tfstate.backup ]; then
  install -m 0600 terraform.tfstate.backup "$BACKUP_DIR/"
fi
echo "State sauvegardé dans $BACKUP_DIR"

# Copie de référence pour restaurer main.tf après l'opération.
cp "$MAIN_TF" "$TMP_MAIN"

if [ "$(count_protections)" -ne 3 ]; then
  echo "Erreur : 3 blocs prevent_destroy attendus dans main.tf (trouvé : $(count_protections))."
  exit 1
fi

# Retire uniquement les blocs lifecycle qui portent prevent_destroy : Terraform
# refuse un plan -destroy tant qu'ils sont présents. Ils sont restaurés à la fin
# (trap) et la restauration est vérifiée avant de rendre la main.
awk '
  /^  lifecycle \{$/ { in_lifecycle = 1; block = $0 ORS; next }
  in_lifecycle {
    block = block $0 ORS
    if ($0 ~ /^  \}$/) {
      if (block !~ /prevent_destroy = true/) printf "%s", block
      in_lifecycle = 0
      block = ""
    }
    next
  }
  { print }
' "$TMP_MAIN" >"$MAIN_TF"

if [ "$(count_protections)" -ne 0 ]; then
  echo "Erreur : retrait des blocs prevent_destroy incomplet, arrêt avant tout plan."
  exit 1
fi

echo -e "\nPlanification de la destruction..."
sops -d secrets.enc.tfvars.json >"$TMP_VARS"
terraform plan -destroy -var-file="$TMP_VARS" -lock-timeout=5m -input=false -out="$TMP_PLAN"

DESTROY_COUNT=$(terraform show -json "$TMP_PLAN" | jq '[.resource_changes[]? | select(.change.actions | index("delete"))] | length')
if [ "$DESTROY_COUNT" -eq 0 ]; then
  echo "Aucune ressource à détruire."
  exit 1
fi

echo -e "\nRessources qui seront détruites ($DESTROY_COUNT) :"
terraform show -json "$TMP_PLAN" |
  jq -r '.resource_changes[]? | select(.change.actions | index("delete")) | "  - " + .address'

echo -e "\n⚠️  Cette opération supprime les VMs, leurs disques, les volumes Longhorn"
echo "    et toutes les données du cluster. Vérifiez les sauvegardes avant de"
echo "    continuer (voir docs/sauvegardes-restauration.md)."

if [ "$ASSUME_YES" != "1" ]; then
  if ! read -r -p "Taper DESTRUIRE pour confirmer : " answer; then
    echo -e "\nConfirmation impossible : utilisez --assume-yes pour une exécution non interactive."
    exit 1
  fi
  if [ "$answer" != "DESTRUIRE" ]; then
    echo "Annulé."
    exit 1
  fi
fi

echo -e "\nDestruction en cours..."
terraform apply -lock-timeout=5m -auto-approve "$TMP_PLAN"

# Archive le state vidé, puis repart d'un state absent pour un bootstrap neuf.
install -m 0600 terraform.tfstate "$BACKUP_DIR/terraform.tfstate.apres-destroy"
rm -f terraform.tfstate terraform.tfstate.backup

# Restauration explicite et vérification avant de rendre la main.
restore_main
trap - EXIT
rm -f "$TMP_VARS" "$TMP_PLAN"

if [ "$(count_protections)" -ne 3 ] || ! git -C "$PROJECT_DIR" diff --quiet -- terraform/main.tf; then
  echo "Erreur : main.tf n'a pas été restauré à l'identique." >&2
  echo "Restaurer avec : git -C \"$PROJECT_DIR\" checkout -- terraform/main.tf" >&2
  exit 1
fi

echo -e "\nDestruction terminée. State archivé dans $BACKUP_DIR."
echo "Lancer un déploiement neuf :"
echo "  ./deploy.sh --fresh-install --assume-yes"
