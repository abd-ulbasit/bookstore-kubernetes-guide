#!/usr/bin/env bash
# The apply step of the pipeline. As shipped it applies whatever it is given.
#
#   apply.sh PLANFILE APPROVED_SHA256
#
# Make check.sh pass. Run it from the directory of the Terraform root.
exec terraform apply -input=false "$1"
