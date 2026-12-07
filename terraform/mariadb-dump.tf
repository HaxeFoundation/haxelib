resource "kubernetes_secret_v1" "mariadb-dump-config" {
  metadata {
    name = "mariadb-dump-config"
  }

  data = {
    "mariadb.cnf" = <<-EOF
      [client]
      host = "haxelib-mariadb-primary"
      port = 3306
      user = "root"
      password = "${kubernetes_secret_v1.haxelib-mariadb.data.root-password}"
      default-character-set = utf8mb4
    EOF
  }
}

resource "kubernetes_cron_job_v1" "mariadb-dump" {
  metadata {
    name = "mariadb-dump"
  }
  spec {
    concurrency_policy = "Forbid"
    schedule           = "0 2 * * *" # at 02:00 daily
    job_template {
      metadata {
        name = "mariadb-dump"
      }
      spec {
        backoff_limit              = 0
        ttl_seconds_after_finished = 60
        template {
          metadata {
            name = "mariadb-dump"
            labels = {
              "app.kubernetes.io/name" = "mariadb-dump"
            }
          }
          spec {
            container {
              name  = "mariadb-dump"
              image = local.haxelib-mariadb.image # the same version as the server
              args = [
                "bash", "-c", <<-EOF
                    set -exo pipefail
                    {
                        # everything except the cache table
                        mariadb-dump \
                            --defaults-extra-file="/mariadb-dump-config/mariadb.cnf" \
                            --single-transaction \
                            --ignore-table=haxelib.DBCacheItem \
                            haxelib
                        # structure only for the cache table
                        mariadb-dump \
                            --defaults-extra-file="/mariadb-dump-config/mariadb.cnf" \
                            --single-transaction \
                            --no-data \
                            haxelib DBCacheItem
                    } \
                        | gzip -c \
                        | rclone rcat "backup:${digitalocean_spaces_bucket.haxelib-db-backup.name}/mariadb-dump/haxelib_$(date +%Y-%m-%d_%H-%M-%S).sql.gz"
                EOF
              ]

              volume_mount {
                name       = "mariadb-dump-config"
                mount_path = "/mariadb-dump-config"
                read_only  = true
              }

              volume_mount {
                name       = "share-bin"
                mount_path = "/share_bin"
                read_only  = true
              }

              env {
                name  = "PATH"
                value = "/share_bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
              }

              # The rclone remote "backup": the haxelib-db-backup bucket (do-spaces.tf),
              # with a key that can only access that bucket.
              dynamic "env" {
                for_each = {
                  RCLONE_CONFIG_BACKUP_TYPE     = "s3"
                  RCLONE_CONFIG_BACKUP_PROVIDER = "DigitalOcean"
                  RCLONE_CONFIG_BACKUP_REGION   = digitalocean_spaces_bucket.haxelib-db-backup.region
                  RCLONE_CONFIG_BACKUP_ENDPOINT = "${digitalocean_spaces_bucket.haxelib-db-backup.region}.digitaloceanspaces.com"
                  RCLONE_CONFIG_BACKUP_ACL      = "private"
                  # Don't try to create the bucket, which the key is not allowed to do.
                  RCLONE_CONFIG_BACKUP_NO_CHECK_BUCKET = "true"
                }
                content {
                  name  = env.key
                  value = env.value
                }
              }
              env {
                name = "RCLONE_CONFIG_BACKUP_ACCESS_KEY_ID"
                value_from {
                  secret_key_ref {
                    name = kubernetes_secret_v1.haxelib-db-backup-spaces.metadata[0].name
                    key  = "access-key-id"
                  }
                }
              }
              env {
                name = "RCLONE_CONFIG_BACKUP_SECRET_ACCESS_KEY"
                value_from {
                  secret_key_ref {
                    name = kubernetes_secret_v1.haxelib-db-backup-spaces.metadata[0].name
                    key  = "secret-access-key"
                  }
                }
              }
            }

            init_container {
              name  = "rclone-binary"
              image = "rclone/rclone:1.61"
              command = [
                "cp", "/usr/local/bin/rclone", "/share_bin/rclone"
              ]

              volume_mount {
                name       = "share-bin"
                mount_path = "/share_bin"
                read_only  = false
              }
            }

            volume {
              name = "mariadb-dump-config"
              secret {
                secret_name = kubernetes_secret_v1.mariadb-dump-config.metadata[0].name
              }
            }

            volume {
              name = "share-bin"
              empty_dir {}
            }
          }
        }
      }
    }
  }
}
