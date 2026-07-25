# Conftest/OPA policy — gate 4 of the validation gauntlet (Part C).
# Runs in CI against `terraform show -json plan`. Blocks off-policy infrastructure.
package main

# Deny a publicly accessible managed database (AWS RDS).
deny[msg] {
  rc := input.resource_changes[_]
  rc.type == "aws_db_instance"
  rc.change.after.publicly_accessible == true
  msg := sprintf("database %v must not be publicly accessible", [rc.address])
}

# Deny a publicly accessible managed database (GCP Cloud SQL) — same rule, GCP shape.
# NOTE: verify this against a real `terraform show -json` plan during rollout;
# nested-block field paths in the plan JSON can differ by provider version.
deny[msg] {
  rc := input.resource_changes[_]
  rc.type == "google_sql_database_instance"
  ipc := rc.change.after.settings[_].ip_configuration[_]
  ipc.ipv4_enabled == true
  msg := sprintf("database %v must not have a public IPv4 address", [rc.address])
}

# Deny more nodes than policy allows (example: desired_size on an EKS node group).
deny[msg] {
  rc := input.resource_changes[_]
  rc.change.after.scaling_config[_].desired_size > 6
  msg := sprintf("%v exceeds max_node_count (6)", [rc.address])
}

# Require standard tags on taggable resources.
deny[msg] {
  rc := input.resource_changes[_]
  tags := rc.change.after.tags
  not tags.env
  msg := sprintf("%v is missing required tag: env", [rc.address])
}
