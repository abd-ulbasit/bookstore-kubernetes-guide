# The terraform ruleset ships inside tflint, so nothing is downloaded. The "all"
# preset adds the module-authoring rules: documented and typed variables,
# documented outputs, a standard file layout and declared provider versions.
plugin "terraform" {
  enabled = true
  preset  = "all"
}
