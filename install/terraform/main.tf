provider "google" {
  project = var.project
  region  = var.region
  zone    = var.zone
}

data "google_client_config" "default" {}

resource "time_offset" "three_days_future" {
  offset_days = 3
}

locals {
  labels = {
    for key, value in var.labels : key => {
      division   = value.division
      org        = value.org
      team       = value.team
      project    = value.project
      keep-until = value.keep-until != null ? value.keep-until : formatdate("YYYY-MM-DD", time_offset.three_days_future.rfc3339)
    }
  }
}

provider "kubernetes" {
  host                   = "https://${google_container_cluster.primary.endpoint}"
  token                  = data.google_client_config.default.access_token
  cluster_ca_certificate = base64decode(google_container_cluster.primary.master_auth[0].cluster_ca_certificate)
}

provider "helm" {
  kubernetes {
    host                   = "https://${google_container_cluster.primary.endpoint}"
    token                  = data.google_client_config.default.access_token
    cluster_ca_certificate = base64decode(google_container_cluster.primary.master_auth[0].cluster_ca_certificate)
  }
}

resource "random_string" "random_project_guid" {
  length  = 5
  upper   = false
  numeric = false
  special = false
}

locals {

  project_guid = coalesce(var.project_guid, random_string.random_project_guid.result)

  course = {
    test     = "o11y--course--field--100-e2e--test"
    prod     = "o11y--course--field--100-e2e--serverless"
    customer = "o11y--course--field--100-e2e--customer"
  }
  # Fallback to a default if the variable doesn't match a known key
  selected_course = try(
    local.course[var.environment],
    local.course["prod"]
  )

  install_image = "us-central1-docker.pkg.dev/elastic-sa/tbekiares/install:${local.selected_course}"

  # String interpolation combining both variables
  cluster_name = "${local.labels.gcp_labels.project}-${var.deployment_name}-${local.project_guid}"

  short_cluster_name = "${local.labels.gcp_labels.project}-${local.project_guid}"
}

module "elastic" {
  source = "./modules/elastic" # Relative path to your module

  # Pass required variables into the module
  es_cluster_region         = var.es_cluster_region
  es_cloud_apikey           = var.es_cloud_apikey
  es_cloud_url              = var.es_cloud_url
  es_cluster_name           = local.cluster_name
  es_cluster_hosted_version = var.es_cluster_hosted_version
  es_cluster_type           = var.es_cluster_type
  elasticsearch_url         = var.elasticsearch_url
  elasticsearch_apikey      = var.elasticsearch_apikey
  elasticsearch_username    = var.elasticsearch_username
  elasticsearch_password    = var.elasticsearch_password
  fleet_url                 = var.fleet_url
  kibana_url                = var.kibana_url
  ingest_url                = var.ingest_url
}

resource "random_bytes" "access_password" {
  length = 12
}

# Windows username: "win" prefix + 8 lowercase letters (max 20 chars, no special chars)
resource "random_string" "windows_username" {
  length  = 11
  upper   = false
  numeric = false
  special = false
}

# Windows password: 24 alphanumeric chars, meets complexity (upper + lower + numeric = 3 categories)
resource "random_password" "windows_password" {
  length      = 24
  upper       = true
  lower       = true
  numeric     = true
  special     = false
  min_upper   = 4
  min_lower   = 4
  min_numeric = 4
}

resource "google_container_cluster" "primary" {
  name     = local.cluster_name
  location = var.zone

  release_channel {
    channel = "REGULAR"
  }

  remove_default_node_pool = true
  initial_node_count       = 1
  deletion_protection      = false

  # Constrain the pod/service ranges. Without this, GKE auto-allocates a full
  # /14 pod block per cluster from the default network's 10.0.0.0/9, which
  # caps the project at ~32 concurrent demo clusters and exhausts the VPC. A
  # /20 (4096 pod IPs) is ample for a 1-node demo cluster.
  ip_allocation_policy {
    cluster_ipv4_cidr_block  = "/20"
    services_ipv4_cidr_block = "/24"
  }

  resource_labels = local.labels.gcp_labels
}

# admin (namespace = null) is untainted and takes every pod not pinned
# elsewhere. Trading pools are tainted + labeled dedicated=<namespace>; Kyverno
# (below) injects the matching nodeSelector/toleration into pods in those
# namespaces, so the k8s/*.yaml manifests stay pool-agnostic.
# Names use short_cluster_name: GKE caps node pool names at 40 chars.
locals {
  node_pools = {
    admin = {
      name      = "${local.short_cluster_name}-pool"
      namespace = null
    }
    na = {
      name      = "${local.short_cluster_name}-na-pool"
      namespace = "trading-na"
    }
    emea = {
      name      = "${local.short_cluster_name}-emea-pool"
      namespace = "trading-emea"
    }
  }
}

resource "google_container_node_pool" "pools" {
  for_each = local.node_pools

  name       = each.value.name
  cluster    = google_container_cluster.primary.id
  location   = var.zone
  node_count = 1

  node_config {
    machine_type = var.machine_type
    image_type   = "COS_CONTAINERD"
    disk_type    = var.disk_type
    disk_size_gb = var.disk_size_gb

    metadata = {
      disable-legacy-endpoints = "true"
    }

    shielded_instance_config {
      enable_secure_boot          = false
      enable_integrity_monitoring = true
    }

    labels = merge(
      local.labels.gcp_labels,
      each.value.namespace == null ? {} : { dedicated = each.value.namespace }
    )

    # Keeps everything without a matching toleration off the trading pools.
    dynamic "taint" {
      for_each = each.value.namespace == null ? [] : [each.value.namespace]
      content {
        key    = "dedicated"
        value  = taint.value
        effect = "NO_SCHEDULE"
      }
    }
  }

  management {
    auto_repair  = true
    auto_upgrade = true
  }

  upgrade_settings {
    max_surge       = 1
    max_unavailable = 0
  }
}

resource "kubernetes_service_account_v1" "install" {
  metadata {
    name      = "${var.job_name}-sa"
    namespace = var.job_namespace
  }
}

resource "kubernetes_cluster_role_binding_v1" "install" {
  metadata {
    name = "${var.job_name}-admin-binding"
  }

  role_ref {
    api_group = "rbac.authorization.k8s.io"
    kind      = "ClusterRole"
    name      = "cluster-admin" # Use a more restrictive role in production
  }

  subject {
    kind      = "ServiceAccount"
    name      = kubernetes_service_account_v1.install.metadata[0].name
    namespace = var.job_namespace
  }
}

resource "google_service_account" "instance_admin" {
  account_id   = "${local.short_cluster_name}-ia"
  display_name = "${local.cluster_name} Instance Admin Service Account"
  project      = var.project
}

resource "google_service_account_key" "instance_admin" {
  service_account_id = google_service_account.instance_admin.name
}

# GKE names node VMs after their managed instance group: MIG
# "gke-<cluster>-<pool>-<hash>-grp" creates instances
# "gke-<cluster>-<pool>-<hash>-<suffix>". Derive the instance-name prefix from
# the actual MIG URLs rather than reimplementing GKE's name truncation.
# MIG URL: .../projects/<p>/zones/<z>/instanceGroupManagers/<name>-grp
locals {
  primary_node_name_prefixes = [
    for url in flatten([for p in google_container_node_pool.pools : p.managed_instance_group_urls]) :
    "projects/${var.project}/zones/${element(split("/", url), length(split("/", url)) - 3)}/instances/${trimsuffix(element(split("/", url), length(split("/", url)) - 1), "-grp")}-"
  ]
}

resource "google_project_iam_member" "instance_admin_role" {
  project = var.project

  role   = "roles/compute.instanceAdmin.v1"
  member = "serviceAccount:${google_service_account.instance_admin.email}"

  condition {
    title       = "Restrict to cluster node pool instances"
    description = "Allows instanceAdmin.v1 only on Compute instances in the ${local.cluster_name} node pools."
    expression = join(" || ", [
      for p in local.primary_node_name_prefixes :
      "(resource.type == \"compute.googleapis.com/Instance\" && resource.name.startsWith(\"${p}\"))"
    ])
  }
}

# --- Dedicated-pool scheduling via Kyverno -----------------------------------
# Kyverno mutates pods in each dedicated namespace to pin them to their pool,
# and DaemonSets cluster-wide to tolerate the pools, so the k8s/*.yaml
# manifests stay pool-agnostic. Policies: charts/dedicated-pool-policies.
resource "helm_release" "kyverno" {
  name             = "kyverno"
  repository       = "https://kyverno.github.io/kyverno"
  chart            = "kyverno"
  version          = var.kyverno_version
  namespace        = "kyverno"
  create_namespace = true
  wait             = true
  timeout          = 600

  # Only the admission controller is needed for admission-time mutation.
  values = [yamlencode({
    backgroundController = { enabled = false }
    cleanupController    = { enabled = false }
    reportsController    = { enabled = false }
  })]

  depends_on = [google_container_node_pool.pools]
}

resource "helm_release" "dedicated_pool_policies" {
  name      = "dedicated-pool-policies"
  chart     = "${path.module}/charts/dedicated-pool-policies"
  namespace = helm_release.kyverno.namespace
  wait      = true

  values = [yamlencode({
    dedicatedNamespaces = sort(compact([for p in local.node_pools : p.namespace]))
  })]
}

# Kyverno registers webhook rules for a policy shortly after the policy is
# created; give it a moment before anything that must be mutated is applied.
resource "time_sleep" "kyverno_policies_ready" {
  create_duration = "30s"
  depends_on      = [helm_release.dedicated_pool_policies]
}

resource "kubernetes_namespace_v1" "chaos_mesh" {
  metadata {
    name = "chaos-mesh"
  }

  depends_on = [google_container_node_pool.pools]
}

# https://chaos-mesh.org/docs/production-installation-using-helm/
# GKE nodes use COS_CONTAINERD, so the daemon must use the containerd runtime
# and socket.
resource "helm_release" "chaos_mesh" {
  name       = "chaos-mesh"
  repository = "https://charts.chaos-mesh.org"
  chart      = "chaos-mesh"
  version    = var.chaos_mesh_version
  namespace  = kubernetes_namespace_v1.chaos_mesh.metadata[0].name

  create_namespace = false
  wait             = true
  timeout          = 600

  set {
    name  = "chaosDaemon.runtime"
    value = "containerd"
  }

  set {
    name  = "chaosDaemon.socketPath"
    value = "/run/containerd/containerd.sock"
  }

  # chaos-daemon must get its dedicated-pool toleration from Kyverno.
  depends_on = [time_sleep.kyverno_policies_ready]
}

resource "kubernetes_secret_v1" "chaos_secrets" {
  metadata {
    name      = "gcp-chaos-secret"
    namespace = kubernetes_namespace_v1.chaos_mesh.metadata[0].name
  }

  # The provider base64-encodes values in `data` once (Kubernetes' own
  # encoding). `private_key` is already the base64-encoded JSON key, which is
  # the format Chaos Mesh expects in the `service_account` field.
  data = {
    service_account = google_service_account_key.instance_admin.private_key
  }

  type = "Opaque"

  depends_on = [google_project_iam_member.instance_admin_role]
}

resource "kubernetes_job_v1" "install" {
  metadata {
    name      = var.job_name
    namespace = var.job_namespace
  }

  spec {
    backoff_limit = var.job_backoff_limit

    template {
      metadata {
        labels = {
          app = var.job_name
        }
      }

      spec {
        restart_policy       = "Never"
        service_account_name = kubernetes_service_account_v1.install.metadata[0].name

        container {
          name  = "install"
          image = local.install_image

          env {
            name  = "COURSE"
            value = local.selected_course
          }
          env {
            name  = "ELASTICSEARCH_URL"
            value = module.elastic.elasticsearch_url
          }
          env {
            name  = "ELASTICSEARCH_APIKEY"
            value = module.elastic.elasticsearch_apikey
          }
          env {
            name  = "ACCESS_PASSWORD"
            value = random_bytes.access_password.base64
          }
          env {
            name  = "FLEET_URL"
            value = module.elastic.fleet_url
          }
          env {
            name  = "KIBANA_URL"
            value = module.elastic.kibana_url
          }
          env {
            name  = "INGEST_URL"
            value = module.elastic.ingest_url
          }
          env {
            name  = "WINDOWS_HOST_IP"
            value = google_compute_instance.windows_server.network_interface[0].network_ip
          }
          env {
            name  = "WINDOWS_HOST_USERNAME"
            value = random_string.windows_username.result
          }
          env {
            name  = "WINDOWS_HOST_PASSWORD"
            value = random_password.windows_password.result
          }
        }
      }
    }
  }

  wait_for_completion = true

  timeouts {
    create = var.job_timeout
  }

  depends_on = [
    google_container_node_pool.pools,
    time_sleep.kyverno_policies_ready,
    google_compute_instance.windows_server,
    terraform_data.scrub_windows_credentials,
    google_compute_firewall.windows_ingress_from_pods,
    google_compute_firewall.windows_egress_internet
  ]
}

locals {
  windows_startup_auth = <<-EOT
      $username = '${random_string.windows_username.result}'
      $password = '${random_password.windows_password.result}'
      $securePassword = ConvertTo-SecureString $password -AsPlainText -Force
      if (-not (Get-LocalUser -Name $username -ErrorAction SilentlyContinue)) {
        New-LocalUser -Name $username -Password $securePassword -PasswordNeverExpires
        Add-LocalGroupMember -Group "Administrators" -Member $username
      }

      Add-WindowsCapability -Online -Name OpenSSH.Server~~~~0.0.1.0
      Start-Service sshd
      Set-Service -Name sshd -StartupType 'Automatic'
    EOT
}

resource "google_compute_instance" "windows_server" {
  name         = "${local.cluster_name}-windows"
  machine_type = "n2-standard-4"
  zone         = var.zone

  tags = ["windows-rdp"]

  boot_disk {
    initialize_params {
      image = "windows-cloud/windows-2025"
      size  = 100
      type  = "pd-balanced"
    }
  }

  network_interface {
    network = "default"

    access_config {
      # Ephemeral public IP
    }
  }

  metadata = {
    sysprep-specialize-script-ps1 = local.windows_startup_auth
  }

  labels = local.labels.gcp_labels

  timeouts {
    create = var.job_timeout
  }

  # The scrub below removes this key out-of-band; don't let Terraform restore it.
  lifecycle {
    ignore_changes = [metadata]
  }
}

# Remove the sysprep script (contains the admin credentials) from instance
# metadata once the guest agent reports setup finished.
resource "terraform_data" "scrub_windows_credentials" {
  triggers_replace = [google_compute_instance.windows_server.instance_id]

  provisioner "local-exec" {
    interpreter = ["/bin/bash", "-c"]
    command     = <<-EOT
      set -euo pipefail
      for i in $(seq 1 60); do
        if gcloud compute instances get-serial-port-output "$INSTANCE" --zone "$ZONE" --project "$PROJECT" 2>/dev/null | grep -q "Instance setup finished"; then
          gcloud compute instances remove-metadata "$INSTANCE" --zone "$ZONE" --project "$PROJECT" --keys=sysprep-specialize-script-ps1
          exit 0
        fi
        sleep 10
      done
      echo "Timed out waiting for Windows setup to finish; metadata NOT removed" >&2
      exit 1
    EOT
    environment = {
      INSTANCE = google_compute_instance.windows_server.name
      ZONE     = var.zone
      PROJECT  = var.project
    }
  }
}

# Allow ingress to the Windows VM from k8s pods only (any port/protocol)
resource "google_compute_firewall" "windows_ingress_from_pods" {
  name    = "${local.cluster_name}-windows-ingress-pods"
  network = "default"

  allow {
    protocol = "all"
  }

  source_ranges = [google_container_cluster.primary.cluster_ipv4_cidr]
  target_tags   = ["windows-rdp"]
}

# Allow full egress from the Windows VM to the internet
resource "google_compute_firewall" "windows_egress_internet" {
  name      = "${local.cluster_name}-windows-egress-internet"
  network   = "default"
  direction = "EGRESS"

  allow {
    protocol = "all"
  }

  destination_ranges = ["0.0.0.0/0"]
  target_tags        = ["windows-rdp"]
}
