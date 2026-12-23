# Plan-only tests using a mocked Google provider: no credentials or network access required.

mock_provider "google" {
  mock_data "google_project" {
    defaults = {
      number = "123456789012"
    }
  }
}

variables {
  project_id  = "test-project-123"
  environment = "dev"
}

run "outputs" {
  command = plan

  assert {
    condition     = output.region == "europe-north1" && output.cluster_location == "europe-north1-a"
    error_message = "region and cluster_location should be the default region and zone."
  }

  assert {
    condition     = output.vpc_cidr == "10.20.0.0/16"
    error_message = "vpc_cidr should be the whole VPC /16."
  }

  assert {
    condition     = output.node_cidr == cidrsubnet(output.vpc_cidr, 4, 0) && output.services_cidr == cidrsubnet(output.vpc_cidr, 4, 1) && output.pods_cidr == cidrsubnet(output.vpc_cidr, 2, 1)
    error_message = "The node, Service and pod ranges must all be carved from vpc_cidr."
  }

  assert {
    condition     = output.master_ipv4_cidr == "172.16.0.0/28"
    error_message = "master_ipv4_cidr should be the control plane /28."
  }

  assert {
    condition     = nonsensitive(output.project_id) == "test-project-123"
    error_message = "project_id should be the project of this stack."
  }

  assert {
    condition     = issensitive(output.project_id)
    error_message = "project_id must be sensitive so terraform output does not print it."
  }

  assert {
    condition     = !issensitive(output.region) && !issensitive(output.vpc_cidr) && !issensitive(output.master_ipv4_cidr) && !issensitive(output.cluster_location)
    error_message = "The range and location outputs must stay readable with terraform output -raw."
  }
}

run "vpc_cidr_follows_the_variable" {
  command = plan

  variables {
    vpc_cidr = "10.21.0.0/16"
  }

  assert {
    condition     = output.vpc_cidr == "10.21.0.0/16" && output.node_cidr == "10.21.0.0/20" && output.pods_cidr == "10.21.64.0/18"
    error_message = "vpc_cidr and the derived ranges should follow the vpc_cidr variable."
  }
}

run "full_session_node_counts" {
  command = plan

  variables {
    gke_min_node_count = 3
    gke_max_node_count = 4
  }

  assert {
    condition     = var.gke_min_node_count == 3 && var.gke_max_node_count == 4
    error_message = "A full-platform session (start at 3, room for 4) must be accepted."
  }
}

run "rejects_max_below_min" {
  command = plan

  variables {
    gke_min_node_count = 3
    gke_max_node_count = 2
  }

  expect_failures = [var.gke_max_node_count]
}

run "rejects_zero_max" {
  command = plan

  variables {
    gke_min_node_count = 0
    gke_max_node_count = 0
  }

  expect_failures = [var.gke_max_node_count]
}

run "rejects_fractional_max" {
  command = plan

  variables {
    gke_max_node_count = 3.5
  }

  expect_failures = [var.gke_max_node_count]
}

run "rejects_negative_min" {
  command = plan

  variables {
    gke_min_node_count = -1
  }

  expect_failures = [var.gke_min_node_count]
}

run "default_disk_type" {
  command = plan

  assert {
    condition     = var.gke_disk_type == "pd-balanced"
    error_message = "The nodes should use pd-balanced boot disks by default."
  }
}

run "accepts_standard_disks" {
  command = plan

  variables {
    gke_disk_type    = "pd-standard"
    gke_disk_size_gb = 30
  }

  assert {
    condition     = var.gke_disk_type == "pd-standard" && var.gke_disk_size_gb == 30
    error_message = "Smaller boot disks outside the SSD quota must be accepted."
  }
}

run "accepts_ssd_disks" {
  command = plan

  variables {
    gke_disk_type = "pd-ssd"
  }

  assert {
    condition     = var.gke_disk_type == "pd-ssd"
    error_message = "pd-ssd must be accepted."
  }
}

run "rejects_unknown_disk_type" {
  command = plan

  variables {
    gke_disk_type = "local-ssd"
  }

  expect_failures = [var.gke_disk_type]
}
