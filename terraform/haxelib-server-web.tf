resource "kubernetes_deployment_v1" "do-haxelib-server" {
  for_each = local.haxelib_server.stage

  metadata {
    name = "haxelib-server-${each.key}"
    labels = {
      "app.kubernetes.io/name"     = "haxelib-server"
      "app.kubernetes.io/instance" = "haxelib-server-${each.key}"
    }
  }

  spec {
    replicas = each.value.replicas

    selector {
      match_labels = {
        "app.kubernetes.io/name"     = "haxelib-server"
        "app.kubernetes.io/instance" = "haxelib-server-${each.key}"
      }
    }

    template {
      metadata {
        labels = {
          "app.kubernetes.io/name"     = "haxelib-server"
          "app.kubernetes.io/instance" = "haxelib-server-${each.key}"
        }
      }

      spec {
        priority_class_name = each.value.priority_class_name

        topology_spread_constraint {
          max_skew           = 1
          topology_key       = "kubernetes.io/hostname"
          when_unsatisfiable = "DoNotSchedule"
          node_taints_policy = "Honor"
          label_selector {
            match_labels = {
              "app.kubernetes.io/instance" = "haxelib-server-${each.key}"
            }
          }
        }

        affinity {
          pod_anti_affinity {
            preferred_during_scheduling_ignored_during_execution {
              weight = 100
              pod_affinity_term {
                label_selector {
                  match_labels = {
                    "app.kubernetes.io/name" : "mariadb"
                    "app.kubernetes.io/instance" : "haxelib-mariadb"
                  }
                }
                topology_key = "kubernetes.io/hostname"
              }
            }
          }
        }

        container {
          image = each.value.image
          name  = "haxelib-server"

          port {
            container_port = 80
          }

          resources {
            requests = {
              cpu = "50m"
              # Measured over 5 days (30 Nov - 5 Dec 2026):
              # prod p50 103Mi / p99 221Mi / max 513Mi, dev p99 152Mi / max 292Mi.
              memory = each.key == "prod" ? "256Mi" : "200Mi"
            }
            limits = {
              memory = "768Mi"
            }
          }

          env {
            name  = "HAXELIB_DB_HOST"
            value = "haxelib-mariadb-primary"
          }
          env {
            name  = "HAXELIB_DB_PORT"
            value = "3306"
          }
          env {
            name  = "HAXELIB_DB_NAME"
            value = "haxelib"
          }
          env {
            name  = "HAXELIB_DB_USER"
            value = "haxelib"
          }
          env {
            name = "HAXELIB_DB_PASS"
            value_from {
              secret_key_ref {
                name = kubernetes_secret_v1.haxelib-mariadb.metadata[0].name
                key  = "password"
              }
            }
          }

          env {
            name  = "HAXELIB_READONLY"
            value = tostring(each.value.readonly)
          }

          env {
            name  = "HAXELIB_CDN"
            value = each.value.HAXELIB_CDN
          }

          env {
            name  = "HAXELIB_S3BUCKET"
            value = each.value.HAXELIB_S3BUCKET
          }
          env {
            name  = "HAXELIB_S3BUCKET_ENDPOINT"
            value = each.value.HAXELIB_S3BUCKET_ENDPOINT
          }
          env {
            name  = "HAXELIB_S3BUCKET_MOUNTED_PATH"
            value = "/var/haxelib-s3fs/bucket"
          }

          env {
            name = "AWS_ACCESS_KEY_ID"
            value_from {
              secret_key_ref {
                name = each.value.AWS_ACCESS_KEY_ID.name
                key  = each.value.AWS_ACCESS_KEY_ID.key
              }
            }
          }
          env {
            name = "AWS_SECRET_ACCESS_KEY"
            value_from {
              secret_key_ref {
                name = each.value.AWS_SECRET_ACCESS_KEY.name
                key  = each.value.AWS_SECRET_ACCESS_KEY.key
              }
            }
          }
          env {
            name  = "AWS_DEFAULT_REGION"
            value = "us-east-1"
          }

          env {
            name = "RCLONE_CONFIG_S3_ACCESS_KEY_ID"
            value_from {
              secret_key_ref {
                name = each.value.AWS_ACCESS_KEY_ID.name
                key  = each.value.AWS_ACCESS_KEY_ID.key
              }
            }
          }
          env {
            name = "RCLONE_CONFIG_S3_SECRET_ACCESS_KEY"
            value_from {
              secret_key_ref {
                name = each.value.AWS_SECRET_ACCESS_KEY.name
                key  = each.value.AWS_SECRET_ACCESS_KEY.key
              }
            }
          }

          volume_mount {
            name              = "pod-haxelib-s3fs"
            mount_path        = "/var/haxelib-s3fs"
            mount_propagation = "HostToContainer"
            read_only         = false
          }

          volume_mount {
            name       = "haxelib-rclone-config"
            mount_path = "/var/www/.rclone.conf"
            sub_path   = "rclone.conf"
            read_only  = true
          }

          volume_mount {
            name       = "legacy"
            mount_path = "/src/www/legacy/haxelib.db"
            sub_path   = "haxelib.db"
            read_only  = true
          }

          # Liveness only checks that Apache accepts TCP connections. The kernel completes the handshake
          # even when all prefork workers are busy, so a saturated (but alive) Apache is not restarted.
          liveness_probe {
            tcp_socket {
              port = 80
            }
            initial_delay_seconds = 10
            period_seconds        = 15
            timeout_seconds       = 5
            failure_threshold     = 3
          }

          # Readiness goes through an Apache worker. When all workers are busy, the pod is taken out of
          # the Service endpoints until it recovers, instead of being killed.
          readiness_probe {
            http_get {
              path = "/httpd-status?auto"
              port = 80
            }
            initial_delay_seconds = 5
            period_seconds        = 10
            timeout_seconds       = 5
            failure_threshold     = 3
            success_threshold     = 1
          }
        }

        container {
          image = "haxe/s3fs:latest"
          name  = "s3fs"
          # Mount the bucket in a subdirectory of the emptyDir, not on the emptyDir itself.
          # kubelet periodically walks emptyDirs to measure their disk usage, skipping directories on other devices.
          # With the bucket mounted on the emptyDir root, the walk went through the whole bucket,
          # costing ~20k ListObjects (R2 Class A operations) per day per mount.
          command = [
            "sh", "-c", "mkdir -p \"$2\" && exec s3fs \"$@\"", "sh",
            each.value.HAXELIB_S3BUCKET, "/var/s3fs/bucket",
            "-f",
            "-o", "url=${each.value.bucket_gateway_url}",
            "-o", "use_path_request_style",
            "-o", "umask=022,uid=33,gid=33", # 33 = www-data
            "-o", "allow_other",
          ]

          security_context {
            privileged = true
          }

          resources {
            requests = {
              cpu = "50m"
              # Measured over 5 days (30 Nov - 5 Dec 2026): max 9Mi.
              memory = "16Mi"
            }
            limits = {
              # If s3fs is killed, the mount breaks for the main container, so keep the limit generous.
              memory = "256Mi"
            }
          }

          env {
            name = "AWSACCESSKEYID"
            value_from {
              secret_key_ref {
                name = each.value.AWS_ACCESS_KEY_ID.name
                key  = each.value.AWS_ACCESS_KEY_ID.key
              }
            }
          }
          env {
            name = "AWSSECRETACCESSKEY"
            value_from {
              secret_key_ref {
                name = each.value.AWS_SECRET_ACCESS_KEY.name
                key  = each.value.AWS_SECRET_ACCESS_KEY.key
              }
            }
          }

          volume_mount {
            name              = "pod-haxelib-s3fs"
            mount_path        = "/var/s3fs"
            mount_propagation = "Bidirectional"
            read_only         = false
          }
        }

        init_container {
          name  = "rclone"
          image = "rclone/rclone:1.61"
          args = [
            "copyto", "--verbose", "do:${digitalocean_spaces_bucket.haxelib.name}/legacy/haxelib.db", "/legacy/haxelib.db"
          ]

          # Init containers run before the others, so these don't add to the pod's requests.
          resources {
            requests = {
              cpu    = "10m"
              memory = "16Mi"
            }
            limits = {
              memory = "128Mi"
            }
          }

          env {
            name = "RCLONE_CONFIG_DO_ACCESS_KEY_ID"
            value_from {
              secret_key_ref {
                name = data.kubernetes_secret_v1.haxelib-server-do-spaces.metadata[0].name
                key  = "SPACES_ACCESS_KEY_ID"
              }
            }
          }
          env {
            name = "RCLONE_CONFIG_DO_SECRET_ACCESS_KEY"
            value_from {
              secret_key_ref {
                name = data.kubernetes_secret_v1.haxelib-server-do-spaces.metadata[0].name
                key  = "SPACES_SECRET_ACCESS_KEY"
              }
            }
          }

          volume_mount {
            name       = "rclone-config"
            mount_path = "/config/rclone"
            read_only  = true
          }

          volume_mount {
            name       = "legacy"
            mount_path = "/legacy"
            read_only  = false
          }
        }

        image_pull_secrets {
          name = local.imagePullSecrets
        }

        security_context {
          fs_group = 33 # www-data
        }

        volume {
          name = "pod-haxelib-s3fs"
          empty_dir {}
        }

        volume {
          name = "legacy"
          empty_dir {}
        }

        volume {
          name = "rclone-config"
          config_map {
            name = kubernetes_config_map_v1.rclone-config.metadata[0].name
          }
        }
        volume {
          name = "haxelib-rclone-config"
          config_map {
            name = kubernetes_config_map_v1.haxelib-rclone-config.metadata[0].name
          }
        }
      }
    }
  }
}

resource "kubernetes_pod_disruption_budget_v1" "do-haxelib-server" {
  # Only for stages with more than one replica. With a single replica, min_available = 1 allows no disruption at all:
  # it blocks node drains, and the scheduler avoids preempting the pod, defeating its best-effort priority class.
  for_each = { for k, v in local.haxelib_server.stage : k => v if v.replicas > 1 }

  metadata {
    name = "haxelib-server-${each.key}"
  }
  spec {
    min_available = 1
    selector {
      match_labels = {
        "app.kubernetes.io/name"     = "haxelib-server"
        "app.kubernetes.io/instance" = "haxelib-server-${each.key}"
      }
    }
  }
}

resource "kubernetes_service_v1" "do-haxelib-server" {
  for_each = local.haxelib_server.stage

  metadata {
    name = "haxelib-server-${each.key}"
  }

  spec {
    selector = {
      "app.kubernetes.io/name"     = "haxelib-server"
      "app.kubernetes.io/instance" = "haxelib-server-${each.key}"
    }

    port {
      name     = "http"
      protocol = "TCP"
      port     = 80
    }
  }
}
