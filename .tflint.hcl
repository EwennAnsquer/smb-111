# Configuration TFLint de la CI.
# Le ruleset "recommended" applique les bonnes pratiques Terraform sans
# introduire de règles spécifiques à un fournisseur.
plugin "terraform" {
  enabled = true
  preset  = "recommended"
}
