# The terraform ruleset ships inside tflint, so nothing is downloaded. The "all"
# preset adds the module-authoring rules to "recommended": documented variables,
# documented outputs and the standard module structure.
plugin "terraform" {
  enabled = true
  preset  = "all"
}
