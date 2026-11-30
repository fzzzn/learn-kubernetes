terraform {
  required_version = ">= 0.14.0"

  required_providers {
    openstack = {
      source  = "terraform-provider-openstack/openstack"
      version = "~> 1.53.0"
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.6"
    }
    tls = {
      source  = "hashicorp/tls"
      version = "~> 4.0"
    }
  }
}

provider "openstack" {
  application_credential_id     = var.openstack_application_credential_id
  application_credential_secret = var.openstack_application_credential_secret
  auth_url                      = var.openstack_auth_url
  region                        = var.openstack_region
}

resource "random_password" "vm" {
  length           = 10
  special          = true
  override_special = "!@#$%&*+-_="
}

resource "random_string" "bootstrap_token_id" {
  length  = 6
  upper   = false
  special = false
}

resource "random_string" "bootstrap_token_secret" {
  length  = 16
  upper   = false
  special = false
}

# Pre-generate the cluster CA so workers can verify the API server certificate
# during `kubeadm join` instead of setting `unsafeSkipCAVerification: true`.
# Only `cert_pem` is sent to workers; `private_key_pem` goes solely to the
# control plane.
resource "tls_private_key" "kubernetes_ca" {
  algorithm = "RSA"
  rsa_bits  = 2048
}

resource "tls_self_signed_cert" "kubernetes_ca" {
  private_key_pem = tls_private_key.kubernetes_ca.private_key_pem

  subject {
    common_name = "kubernetes"
  }

  validity_period_hours = 87600
  is_ca_certificate     = true

  allowed_uses = [
    "cert_signing",
    "key_encipherment",
    "server_auth",
    "client_auth",
  ]
}
