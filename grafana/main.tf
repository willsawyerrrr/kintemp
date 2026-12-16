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

# Every `service.name` Kintemp sends telemetry as, in namespace `kintemp`.
locals {
  services = {
    "ios" = "native"
  }
}

module "service" {
  source   = "git::https://github.com/willsawyerrrr/platform.git//terraform/modules/grafana-service?ref=main"
  for_each = local.services

  service_namespace = "kintemp"
  service_name      = each.key
  kind              = each.value
  folder_uid        = "services"
}

module "app" {
  source = "git::https://github.com/willsawyerrrr/platform.git//terraform/modules/grafana-app?ref=main"

  service_namespace = "kintemp"
  title             = "Kintemp"
  services          = local.services
  folder_uid        = "services"
}

moved {
  from = module.ios
  to   = module.service["ios"]
}
