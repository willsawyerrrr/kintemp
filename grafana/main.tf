terraform {
  required_version = "~> 1.17"

  cloud {
    organization = "willsawyerrrr-dev"

    workspaces {
      name = "kintemp-grafana"
    }
  }

  required_providers {
    grafana = {
      source  = "grafana/grafana"
      version = "~> 5.3"
    }
  }
}

provider "grafana" {
  url = "https://willsawyerrrrdev.grafana.net"
}

module "ios" {
  source            = "git::https://github.com/willsawyerrrr/platform.git//terraform/modules/grafana-service?ref=main"
  service_namespace = "kintemp"
  service_name      = "ios"
  kind              = "native"
  folder_uid        = "services"
}
