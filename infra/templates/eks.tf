# Reference template: EKS via the pinned AWS community modules. The LLM adapts
# the "# <ADAPT>" values from platform.json into infra/generated/aws/main.tf.

terraform {
  required_version = ">= 1.5"
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
  }
  backend "s3" {} # state bucket supplied at `terraform init`
}

provider "aws" {
  region = "ap-south-1" # <ADAPT: region>
}

data "aws_availability_zones" "available" {
  state = "available"
}

module "vpc" {
  source  = "terraform-aws-modules/vpc/aws"
  version = "~> 5.0"

  name = "idea-board-vpc"
  cidr = "10.20.0.0/16"
  azs  = slice(data.aws_availability_zones.available.names, 0, 2)

  private_subnets = ["10.20.1.0/24", "10.20.2.0/24"]
  public_subnets  = ["10.20.101.0/24", "10.20.102.0/24"]

  enable_nat_gateway = true
  single_nat_gateway = true

  public_subnet_tags  = { "kubernetes.io/role/elb" = 1 }
  private_subnet_tags = { "kubernetes.io/role/internal-elb" = 1 }

  tags = { env = "managed", managed-by = "terraform" }
}

module "eks" {
  source  = "terraform-aws-modules/eks/aws"
  version = "~> 20.0"

  cluster_name                   = "idea-board"
  cluster_version                = "1.30"
  cluster_endpoint_public_access = true

  vpc_id     = module.vpc.vpc_id
  subnet_ids = module.vpc.private_subnets

  eks_managed_node_groups = {
    default = {
      instance_types = ["t3.small"] # <ADAPT: instance_type>
      min_size       = 1            # <ADAPT: min_nodes>
      max_size       = 3            # <ADAPT: max_nodes>
      desired_size   = 1            # <ADAPT: min_nodes>
    }
  }

  tags = { env = "managed", managed-by = "terraform" }
}

output "cluster_name" {
  value = module.eks.cluster_name
}

output "update_kubeconfig_command" {
  value = "aws eks update-kubeconfig --name ${module.eks.cluster_name} --region ap-south-1"
}

# --- Managed Postgres: one "prod" instance for the real app, one "dev" instance
# shared by every /ops PR preview. Neither is a pod — both live outside the
# cluster, so `terraform destroy`-ing the cluster no longer destroys the data.

variable "postgres_user" {
  type = string
}

variable "postgres_password" {
  type      = string
  sensitive = true
}

variable "postgres_db" {
  type    = string
  default = "ideas"
}

variable "dev_postgres_db" {
  type    = string
  default = "ideas_dev"
}

resource "aws_db_subnet_group" "db" {
  name       = "idea-board-db-subnets"
  subnet_ids = module.vpc.private_subnets
  tags       = { env = "managed", managed-by = "terraform" }
}

resource "aws_security_group" "db" {
  name_prefix = "idea-board-db-"
  vpc_id      = module.vpc.vpc_id

  ingress {
    description     = "Postgres from EKS nodes only"
    from_port       = 5432
    to_port         = 5432
    protocol        = "tcp"
    security_groups = [module.eks.node_security_group_id]
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = { env = "managed", managed-by = "terraform" }
}

resource "aws_db_instance" "prod" {
  identifier              = "idea-board-prod-db"
  engine                  = "postgres"
  engine_version          = "16"
  instance_class          = "db.t4g.micro" # <ADAPT: db_tier>
  allocated_storage       = 20
  storage_type            = "gp3"
  db_name                 = var.postgres_db
  username                = var.postgres_user
  password                = var.postgres_password
  db_subnet_group_name    = aws_db_subnet_group.db.name
  vpc_security_group_ids  = [aws_security_group.db.id]
  publicly_accessible     = false
  multi_az                = false # single-AZ, cheapest — no HA standby
  backup_retention_period = 1
  skip_final_snapshot     = true  # case-study project; set false + deletion_protection=true for real prod
  deletion_protection     = false

  tags = { env = "managed", managed-by = "terraform" }
}

# Dev is intentionally NOT adapted by db_tier — it's one shared, low-stakes
# instance for every PR preview, always the cheapest tier regardless of
# environment sizing. Only "prod" above scales with platform.json's sizing intent.
resource "aws_db_instance" "dev" {
  identifier              = "idea-board-dev-db"
  engine                  = "postgres"
  engine_version          = "16"
  instance_class          = "db.t4g.micro"
  allocated_storage       = 20
  storage_type            = "gp3"
  db_name                 = var.dev_postgres_db
  username                = var.postgres_user
  password                = var.postgres_password
  db_subnet_group_name    = aws_db_subnet_group.db.name
  vpc_security_group_ids  = [aws_security_group.db.id]
  publicly_accessible     = false
  multi_az                = false
  backup_retention_period = 1
  skip_final_snapshot     = true
  deletion_protection     = false

  tags = { env = "managed", managed-by = "terraform" }
}

output "prod_db_host" {
  value = aws_db_instance.prod.address
}

output "prod_db_port" {
  value = aws_db_instance.prod.port
}

output "dev_db_host" {
  value = aws_db_instance.dev.address
}

output "dev_db_port" {
  value = aws_db_instance.dev.port
}
