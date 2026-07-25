import os

from ai import iac_generator as iac
from ai.llm_client import ScriptedLLMClient

ROOT = os.path.dirname(os.path.dirname(__file__))
SPEC = os.path.join(ROOT, "platform.json")

# Representative generated GKE Terraform (matches the reference structure).
GOOD_TF = '''
resource "google_compute_network" "vpc" { name = "idea-board-vpc" }
resource "google_container_cluster" "primary" { name = "idea-board" }
resource "google_container_node_pool" "primary_nodes" { name = "idea-board-pool" }
output "cluster_name" { value = "idea-board" }
'''

# Off-allowlist: references a resource not present in the reference/allowlist.
BAD_TF = '''
resource "google_storage_bucket" "leak" { name = "oops" }
output "nothing" { value = "x" }
'''


def test_load_spec_and_sizing():
    spec = iac.load_spec(SPEC)
    assert spec["app"]["name"] == "idea-board"
    assert iac.sizing_for(spec, "staging")["node_size"] == "small"
    assert iac.sizing_for(spec, "production")["node_size"] == "medium"


def test_reference_is_included_in_brief():
    spec = iac.load_spec(SPEC)
    brief = iac.build_brief(spec, "gcp", "staging")
    # the reference template text is embedded (grounding), plus the target values
    assert "google_container_node_pool" in brief
    assert "asia-south1" in brief
    assert "e2-small" in brief          # machine type for node_size=small


def test_db_tier_is_distinct_from_node_machine_type():
    """db_tier and machine_type must never collide — they drive different
    <ADAPT> markers (db_tier: managed Postgres; machine_type: cluster nodes).
    A staging (small) environment should pick a small node type AND a small,
    but DIFFERENT, db tier for each cloud."""
    spec = iac.load_spec(SPEC)

    gcp_brief = iac.build_brief(spec, "gcp", "staging")
    assert "e2-small" in gcp_brief      # node machine type
    assert "db-f1-micro" in gcp_brief   # db tier — not the same value or marker

    aws_brief = iac.build_brief(spec, "aws", "staging")
    assert "t3.small" in aws_brief       # node instance type
    assert "db.t4g.micro" in aws_brief   # db tier — distinct value

    # production (medium) should scale the db tier too, independently of dev's
    # hardcoded-always-cheapest instances (which build_brief never touches).
    prod_gcp_brief = iac.build_brief(spec, "gcp", "production")
    assert "db-n1-standard-1" in prod_gcp_brief
    prod_aws_brief = iac.build_brief(spec, "aws", "production")
    assert "db.t4g.medium" in prod_aws_brief


def test_allowlist_passes_good_tf():
    spec = iac.load_spec(SPEC)
    allowed = spec["providers"]["gcp"]["allowed_resources"]
    assert iac.check_allowlist(GOOD_TF, allowed) == []


def test_allowlist_flags_disallowed_resource():
    spec = iac.load_spec(SPEC)
    allowed = spec["providers"]["gcp"]["allowed_resources"]
    violations = iac.check_allowlist(BAD_TF, allowed)
    assert any("google_storage_bucket" in v for v in violations)


def test_allowlist_allows_managed_db_resources():
    """The managed Postgres resources (prod + shared dev DB) must be on both
    clouds' allowlists, or the IaC gauntlet would reject real generated output."""
    spec = iac.load_spec(SPEC)
    gcp_allowed = spec["providers"]["gcp"]["allowed_resources"]
    gcp_tf = '''
    resource "google_sql_database_instance" "prod" { name = "x" }
    resource "google_sql_database" "prod" { name = "ideas" }
    resource "google_sql_user" "prod" { name = "idea" }
    resource "google_compute_global_address" "private_ip_range" { name = "x" }
    resource "google_service_networking_connection" "private_vpc_connection" { network = "x" }
    resource "google_project_service" "sqladmin" { service = "sqladmin.googleapis.com" }
    '''
    assert iac.check_allowlist(gcp_tf, gcp_allowed) == []

    aws_allowed = spec["providers"]["aws"]["allowed_resources"]
    aws_tf = '''
    resource "aws_db_instance" "prod" { identifier = "x" }
    resource "aws_db_subnet_group" "db" { name = "x" }
    resource "aws_security_group" "db" { name_prefix = "x" }
    '''
    assert iac.check_allowlist(aws_tf, aws_allowed) == []


def test_contract_check():
    assert iac.check_contract(GOOD_TF) == []          # has cluster_name
    assert "cluster_name" in iac.check_contract(BAD_TF)


def test_contract_check_requires_db_outputs_from_spec():
    """main()'s generate subcommand now passes platform.json's
    contract.required_outputs (not just the cluster_name default) — verify the
    full spec-declared list is enforced when explicitly requested that way."""
    spec = iac.load_spec(SPEC)
    required = spec["contract"]["required_outputs"]
    assert set(["cluster_name", "prod_db_host", "prod_db_port", "dev_db_host", "dev_db_port"]) <= set(required)

    missing = iac.check_contract(GOOD_TF, required)   # GOOD_TF only declares cluster_name
    assert "prod_db_host" in missing and "dev_db_host" in missing

    full_tf = GOOD_TF + '''
    output "prod_db_host" { value = "x" }
    output "prod_db_port" { value = 5432 }
    output "dev_db_host" { value = "x" }
    output "dev_db_port" { value = 5432 }
    '''
    assert iac.check_contract(full_tf, required) == []


def test_strip_code_fences_removes_markdown():
    fenced = "```terraform\nresource \"x\" \"y\" {}\n```"
    out = iac.strip_code_fences(fenced)
    assert "```" not in out
    assert out.startswith('resource "x" "y"')


def test_generate_strips_fences_before_writing(tmp_path):
    spec = iac.load_spec(SPEC)
    client = ScriptedLLMClient(["```terraform\n" + GOOD_TF + "\n```"])
    path = iac.generate(spec, "gcp", "staging", client=client, out_dir=str(tmp_path))
    tf = open(path, encoding="utf-8").read()
    assert "```" not in tf
    assert 'output "cluster_name"' in tf


def test_generate_writes_file(tmp_path):
    spec = iac.load_spec(SPEC)
    client = ScriptedLLMClient([GOOD_TF])
    path = iac.generate(spec, "gcp", "staging", client=client, out_dir=str(tmp_path))
    assert os.path.exists(path)
    assert 'output "cluster_name"' in open(path, encoding="utf-8").read()


def test_assert_nondestructive_blocks_protected_delete():
    plan = {"resource_changes": [
        {"address": "google_container_cluster.primary", "type": "google_container_cluster",
         "change": {"actions": ["delete", "create"]}},
    ]}
    issues = iac.assert_nondestructive(plan, ["google_container_cluster"])
    assert len(issues) == 1


def test_assert_nondestructive_allows_create_only():
    plan = {"resource_changes": [
        {"address": "google_container_cluster.primary", "type": "google_container_cluster",
         "change": {"actions": ["create"]}},
    ]}
    assert iac.assert_nondestructive(plan, ["google_container_cluster"]) == []
