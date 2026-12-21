packer {
  required_plugins {
    docker = {
      version = "= 1.1.5"
      source  = "github.com/hashicorp/docker"
    }
  }
}

variable "image_version" {
  type    = string
  default = "0.1.0"
}

# A container image stands in for a machine image. The build block carries
# over to a cloud builder. This source block and the docker-tag post-processor
# do not: an amazon-ebs build has its own source (a base AMI, an instance type,
# an SSH user) and no docker-tag step.
source "docker" "node" {
  image  = "ubuntu@sha256:a8417def3fc37c2d8cf513fe69ef871d415a45a27847779fae461c5047710edd" # ubuntu:26.04
  commit = true
  changes = [
    "LABEL org.opencontainers.image.version=${var.image_version}",
  ]
}

build {
  name    = "node-image"
  sources = ["source.docker.node"]

  provisioner "shell" {
    inline = [
      "export DEBIAN_FRONTEND=noninteractive",
      "apt-get update -qq",
      "apt-get install -y -qq --no-install-recommends cloud-init chrony ca-certificates",
      "printf 'net.ipv4.tcp_keepalive_time = 600\\n' > /etc/sysctl.d/90-node-image.conf",
      "apt-get clean && rm -rf /var/lib/apt/lists/*",
    ]
  }

  post-processor "docker-tag" {
    repository = "p10-09/node-image"
    tags       = [var.image_version]
  }
}
