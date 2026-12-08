resource "random_string" "do-haxelib-bucket-suffix" {
  length  = 8
  lower   = true
  upper   = false
  special = false
}

resource "digitalocean_spaces_bucket" "haxelib" {
  name   = "haxelib-${random_string.do-haxelib-bucket-suffix.result}"
  region = "fra1"
  acl    = "private"
  versioning {
    enabled = true
  }
  # Dumps of the old MySQL 5.7 database. New dumps go to the haxelib-db-backup bucket.
  # Remove the rule after they have all expired (Jan 2027) and no noncurrent versions are left
  # (aws s3api list-object-versions --prefix mysqldump/).
  lifecycle_rule {
    enabled = true
    prefix  = "mysqldump/"
    expiration {
      days = 30
    }
    # The bucket is versioned, so expiration only hides a dump (adds a delete marker).
    # This deletes the hidden versions.
    noncurrent_version_expiration {
      days = 1
    }
  }
}

# Database backups, kept apart from the haxelib bucket, which is partly public (files/*) and served by a CDN.
# Versioning is off, such that the lifecycle rules really delete the expired backups,
# instead of keeping them as noncurrent versions.
resource "digitalocean_spaces_bucket" "haxelib-db-backup" {
  name   = "haxelib-db-backup-${random_string.do-haxelib-bucket-suffix.result}"
  region = "fra1" # not in the cluster's region (lon1)
  acl    = "private"
  # Backups taken by mariadb-operator to recreate a broken replica (mariadb.tf).
  # The operator already deletes them after 7 days (maxRetention), but only when it takes another one.
  lifecycle_rule {
    enabled = true
    prefix  = "mariadb-physicalbackup/"
    expiration {
      days = 14
    }
  }
  # Daily dumps (mariadb-dump.tf).
  lifecycle_rule {
    enabled = true
    prefix  = "mariadb-dump/"
    expiration {
      days = 30
    }
  }
}

# A key that can only access the haxelib-db-backup bucket.
# Creating it requires a DIGITALOCEAN_ACCESS_TOKEN that can manage Spaces keys.
resource "digitalocean_spaces_key" "haxelib-db-backup" {
  name = digitalocean_spaces_bucket.haxelib-db-backup.name
  grant {
    bucket     = digitalocean_spaces_bucket.haxelib-db-backup.name
    permission = "readwrite"
  }
}

resource "kubernetes_secret_v1" "haxelib-db-backup-spaces" {
  metadata {
    name = "haxelib-db-backup-spaces"
  }

  data = {
    access-key-id     = digitalocean_spaces_key.haxelib-db-backup.access_key
    secret-access-key = digitalocean_spaces_key.haxelib-db-backup.secret_key
  }
}

resource "digitalocean_cdn" "haxelib" {
  origin = digitalocean_spaces_bucket.haxelib.bucket_domain_name
  ttl    = 86400 # 1 day
}

resource "digitalocean_spaces_bucket_policy" "haxelib" {
  region = digitalocean_spaces_bucket.haxelib.region
  bucket = digitalocean_spaces_bucket.haxelib.name
  policy = jsonencode({
    "Version" : "2012-10-17",
    "Statement" : [
      {
        "Sid" : "PublicReadGetObject",
        "Effect" : "Allow",
        "Principal" : "*",
        "Action" : "s3:GetObject",
        "Resource" : [
          "arn:aws:s3:::${digitalocean_spaces_bucket.haxelib.name}/files/*"
        ],
      }
    ]
  })
}

data "kubernetes_secret_v1" "haxelib-server-do-spaces" {
  metadata {
    name = "haxelib-server-do-spaces"
  }
}

resource "kubernetes_secret_v1" "rclone-haxelib-s3-to-spaces-config" {
  metadata {
    name = "rclone-haxelib-s3-to-spaces-config"
  }

  data = {
    "rclone.conf" = <<-EOT
      [s3]
      type = s3
      env_auth = true
      region = eu-west-1
      acl = private

      [spaces]
      type = s3
      env_auth = false
      access_key_id = ${data.kubernetes_secret_v1.haxelib-server-do-spaces.data.SPACES_ACCESS_KEY_ID}
      secret_access_key = ${data.kubernetes_secret_v1.haxelib-server-do-spaces.data.SPACES_SECRET_ACCESS_KEY}
      endpoint = ${digitalocean_spaces_bucket.haxelib.region}.digitaloceanspaces.com
      acl = private
    EOT
  }
}
