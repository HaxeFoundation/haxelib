# The MariaDB cluster that replaced haxelib-mysql-57, a MySQL 5.7 server (removed Dec 2026).
#
# It is managed by mariadb-operator, which is installed in the cluster by
# https://github.com/HaxeFoundation/haxe-terraform (do-k8s-mariadb-operator.tf), together with its CRDs.
# Apply that first: the kubernetes_manifest resources below need the CRDs to exist at plan time.
# https://github.com/mariadb-operator/mariadb-operator/blob/main/docs/replication.md
#
# Topology: 1 primary + 1 replica with semi-synchronous replication, in different nodes.
# When the primary is down, the operator promotes the replica and points the haxelib-mariadb-primary Service to it.
# Galera would need 3 pods (or an arbitrator, which the operator doesn't support), which don't fit in the node pool.
#
# Services created by the operator:
# - haxelib-mariadb-primary: the primary. Use it for everything.
# - haxelib-mariadb-secondary: the replica (read-only).

locals {
  haxelib-mariadb = {
    name  = "haxelib-mariadb"
    image = "mariadb:12.3.4" # LTS
  }
}

# The operator's image, for spec.replication.initContainer below, which requires one.
# Reading it from the operator keeps it in step with the operator's upgrades (and updateStrategy.autoUpdateDataPlane),
# instead of reverting the image the operator sets on every apply.
data "kubernetes_resource" "mariadb-operator" {
  api_version = "apps/v1"
  kind        = "Deployment"
  metadata {
    name      = "mariadb-operator"
    namespace = "mariadb-operator"
  }
}

resource "random_password" "haxelib-mariadb-root-password" {
  length  = 32
  special = false
}

resource "random_password" "haxelib-mariadb-haxelib-password" {
  length  = 32
  special = false
}

resource "random_password" "haxelib-mariadb-replication-password" {
  length  = 32
  special = false
}

resource "kubernetes_secret_v1" "haxelib-mariadb" {
  metadata {
    name = local.haxelib-mariadb.name
    labels = {
      # Let the operator update the users when the passwords change.
      "k8s.mariadb.com/watch" = ""
    }
  }

  data = {
    root-password        = random_password.haxelib-mariadb-root-password.result
    password             = random_password.haxelib-mariadb-haxelib-password.result
    replication-password = random_password.haxelib-mariadb-replication-password.result
  }
}

resource "kubernetes_manifest" "haxelib-mariadb" {
  manifest = {
    apiVersion = "k8s.mariadb.com/v1alpha1"
    kind       = "MariaDB"
    metadata = {
      name      = local.haxelib-mariadb.name
      namespace = "default"
    }
    spec = {
      image = local.haxelib-mariadb.image

      rootPasswordSecretKeyRef = {
        name     = kubernetes_secret_v1.haxelib-mariadb.metadata[0].name
        key      = "root-password"
        generate = false
      }
      # The haxelib database and user are not created with spec.database and spec.username, because the operator
      # creates that database as utf8 and that user with MAX_USER_CONNECTIONS 20, which cannot be configured.
      # They are defined below instead.

      replicas = 2
      replication = {
        enabled = true
        primary = {
          autoFailover = true
        }
        replica = {
          replPasswordSecretKeyRef = {
            name     = kubernetes_secret_v1.haxelib-mariadb.metadata[0].name
            key      = "replication-password"
            generate = false
          }
          # The default (0) marks the replica as not ready whenever it lags at all, e.g. while applying a large
          # DBCacheItem write. A not ready replica cannot be promoted, and blocks node drains through the PDB.
          # With semi-synchronous replication, the committed transactions are already in the replica's relay log,
          # which a failover applies before promoting it, so a short lag doesn't lose data.
          maxLagSeconds = 30
          # Recreate a broken replica (e.g. it cannot resume from the primary's binlog) from a physical backup.
          bootstrapFrom = {
            physicalBackupTemplateRef = {
              name = kubernetes_manifest.haxelib-mariadb-physicalbackup-template.manifest.metadata.name
            }
          }
          recovery = {
            enabled = true
          }
        }
        # With only one replica, there is nothing to wait for when it is down.
        # Commit asynchronously right away, instead of stalling every write for semiSyncAckTimeout (10s).
        semiSyncWaitNoSlave = false
        # The init container that writes the replication config before mariadb starts.
        # It exits within a second, too quickly to be measured by Prometheus. It is the same binary as the agent,
        # so it gets the same resources. Init container requests don't add to the pod's, which are the larger sum of
        # the mariadb and agent containers.
        initContainer = {
          image = data.kubernetes_resource.mariadb-operator.object.spec.template.spec.containers[0].image
          resources = {
            requests = { cpu = "10m", memory = "32Mi" }
            limits   = { memory = "128Mi" }
          }
        }
        # The sidecar the operator uses to manage the instance.
        # Measured (Dec 7 2026, first 3h of production load): memory ~21Mi peak; CPU ~2m.
        agent = {
          resources = {
            requests = { cpu = "10m", memory = "32Mi" }
            limits   = { memory = "128Mi" }
          }
        }
      }

      # Roll out the operator's init container and agent images when the operator is upgraded.
      # Otherwise they stay at the operator version that created the instances.
      updateStrategy = {
        autoUpdateDataPlane = true
      }

      # Based on haxelib-mysql-57 (Nov 30 - Dec 6 2026), which has the same 128M buffer pool:
      # memory ~450Mi steady, 897Mi peak; CPU p99 ~0.11 cores.
      # Measured on the primary (Dec 7 2026, first 3h of production load): memory ~400Mi flat; CPU 50-155m (5m average).
      # No CPU limit, to avoid throttling.
      resources = {
        requests = { cpu = "100m", memory = "640Mi" }
        limits   = { memory = "1Gi" }
      }

      # The current database (Dec 2026) is ~80MB, plus the DBCacheItem cache table (13GB in haxelib-mysql-57,
      # but it starts empty), plus the binlogs. DBCacheItem writes make up most of the binlogs (~1.6GB/day).
      storage = {
        size               = "32Gi"
        storageClassName   = "do-block-storage"
        resizeInUseVolumes = true
      }

      # Settings that matter:
      # - utf8mb4_general_ci:
      #   the collation of the current tables (see ./skeema/), and of new tables.
      #   MariaDB 11.5+ would default utf8mb4 to utf8mb4_uca1400_ai_ci, hence character_set_collations.
      # - max_allowed_packet:
      #   DBCacheItem rows are up to 16MB (mediumblob). A replica needs it as large as the largest event.
      # - binlog_expire_logs_seconds:
      #   how long a replica can be down and still catch up from the binlog.
      #   After that, the operator recreates it from a physical backup (replica.recovery above).
      # - log_warnings=1:
      #   the default (2) also logs an "Aborted connection" warning for every connection closed without
      #   COM_QUIT, which neko's mysql driver does.
      myCnf = <<-EOT
        [mariadb]
        bind-address=*
        default_storage_engine=InnoDB
        skip-name-resolve
        innodb_buffer_pool_size=128M
        max_allowed_packet=64M
        character_set_server=utf8mb4
        collation_server=utf8mb4_general_ci
        character_set_collations=utf8mb4=utf8mb4_general_ci
        binlog_expire_logs_seconds=259200
        log_warnings=1
      EOT

      # One pod per node.
      # The operator also creates a PodDisruptionBudget with minAvailable 50%, i.e. one pod at a time can be drained.
      affinity = {
        antiAffinityEnabled = true
      }

      # A mysqld_exporter Deployment, scraped by kube-prometheus-stack through a ServiceMonitor.
      metrics = {
        enabled = true
        exporter = {
          # Measured (Dec 7 2026, first 3h of production load): memory ~14Mi peak; CPU ~5m.
          resources = {
            requests = { cpu = "10m", memory = "32Mi" }
            limits   = { memory = "128Mi" }
          }
        }
      }
    }
  }
}

# The haxelib database, with the character set and collation of the current tables (skeema/).
resource "kubernetes_manifest" "haxelib-mariadb-database-haxelib" {
  manifest = {
    apiVersion = "k8s.mariadb.com/v1alpha1"
    kind       = "Database"
    metadata = {
      name      = "${local.haxelib-mariadb.name}-haxelib"
      namespace = "default"
    }
    spec = {
      mariaDbRef = {
        name = kubernetes_manifest.haxelib-mariadb.manifest.metadata.name
      }
      name         = "haxelib"
      characterSet = "utf8mb4"
      collate      = "utf8mb4_general_ci"
      # Never drop the database when this resource is deleted. The default (Delete) would.
      cleanupPolicy = "Skip"
    }
  }
}

# The user of haxelib-server.
resource "kubernetes_manifest" "haxelib-mariadb-user-haxelib" {
  manifest = {
    apiVersion = "k8s.mariadb.com/v1alpha1"
    kind       = "User"
    metadata = {
      name      = "${local.haxelib-mariadb.name}-haxelib"
      namespace = "default"
    }
    spec = {
      mariaDbRef = {
        name = kubernetes_manifest.haxelib-mariadb.manifest.metadata.name
      }
      name = "haxelib"
      host = "%"
      passwordSecretKeyRef = {
        name = kubernetes_secret_v1.haxelib-mariadb.metadata[0].name
        key  = "password"
      }
      # It cannot be unlimited: 0 means the default (10).
      # The haxelib-server pods (web, api and files; prod and dev) open up to 10 connections each
      # (MaxRequestWorkers in apache2.conf), i.e. 90 in total with the current replicas.
      # It is kept below max_connections (151), leaving room for the operator, the exporter and backups.
      maxUserConnections = 100
    }
  }
}

resource "kubernetes_manifest" "haxelib-mariadb-grant-haxelib" {
  manifest = {
    apiVersion = "k8s.mariadb.com/v1alpha1"
    kind       = "Grant"
    metadata = {
      name      = "${local.haxelib-mariadb.name}-haxelib"
      namespace = "default"
    }
    spec = {
      mariaDbRef = {
        name = kubernetes_manifest.haxelib-mariadb.manifest.metadata.name
      }
      privileges = ["ALL PRIVILEGES"]
      database   = kubernetes_manifest.haxelib-mariadb-database-haxelib.manifest.spec.name
      table      = "*"
      username   = kubernetes_manifest.haxelib-mariadb-user-haxelib.manifest.spec.name
      host       = kubernetes_manifest.haxelib-mariadb-user-haxelib.manifest.spec.host
    }
  }
}

# Not scheduled. The operator creates a backup from it to recreate a broken replica (replica.bootstrapFrom above).
# The backup is taken from the replica if it is ready, otherwise from the primary,
# so the only replica can be recovered too.
resource "kubernetes_manifest" "haxelib-mariadb-physicalbackup-template" {
  manifest = {
    apiVersion = "k8s.mariadb.com/v1alpha1"
    kind       = "PhysicalBackup"
    metadata = {
      name      = "${local.haxelib-mariadb.name}-physicalbackup-template"
      namespace = "default"
    }
    spec = {
      mariaDbRef = {
        name = local.haxelib-mariadb.name
        # Allow taking the backup while the MariaDB is not ready, i.e. while a replica is broken.
        waitForIt = false
      }
      schedule = {
        suspend = true
      }
      target = "PreferReplica"
      # The backup Job mounts the data volume (ReadWriteOnce) of the pod it backs up, so it must run on the same node.
      podAffinity = true
      podMetadata = {
        labels = {
          # For kubernetes_network_policy_v1.haxelib-mariadb.
          "app.kubernetes.io/name" = "${local.haxelib-mariadb.name}-physicalbackup"
        }
      }
      compression  = "gzip"
      timeout      = "1h"
      maxRetention = "168h" # 7 days
      # Initial estimates, not measured yet.
      resources = {
        requests = { cpu = "100m", memory = "128Mi" }
        limits   = { memory = "512Mi" }
      }
      # The backup is written here before it is uploaded. It must fit the whole database, including DBCacheItem.
      stagingStorage = {
        persistentVolumeClaim = {
          storageClassName = "do-block-storage"
          accessModes      = ["ReadWriteOnce"]
          resources = {
            requests = {
              storage = "32Gi"
            }
          }
        }
      }
      storage = {
        s3 = {
          bucket   = digitalocean_spaces_bucket.haxelib-db-backup.name
          prefix   = "mariadb-physicalbackup"
          endpoint = "${digitalocean_spaces_bucket.haxelib-db-backup.region}.digitaloceanspaces.com"
          region   = digitalocean_spaces_bucket.haxelib-db-backup.region
          # A key restricted to the bucket (do-spaces.tf).
          accessKeyIdSecretKeyRef = {
            name = kubernetes_secret_v1.haxelib-db-backup-spaces.metadata[0].name
            key  = "access-key-id"
          }
          secretAccessKeySecretKeyRef = {
            name = kubernetes_secret_v1.haxelib-db-backup-spaces.metadata[0].name
            key  = "secret-access-key"
          }
          tls = {
            enabled = true
          }
        }
      }
    }
  }
}

# Only the pods that use the database can connect to it.
# Not affected: kubelet probes (Cilium allows traffic from the local node), and `kubectl port-forward`.
resource "kubernetes_network_policy_v1" "haxelib-mariadb" {
  metadata {
    name = local.haxelib-mariadb.name
  }

  spec {
    pod_selector {
      match_labels = {
        "app.kubernetes.io/name"     = "mariadb"
        "app.kubernetes.io/instance" = local.haxelib-mariadb.name
      }
    }
    policy_types = ["Ingress"]

    ingress {
      # haxelib-server (web, api, files; dev and prod)
      from {
        pod_selector {
          match_labels = {
            "app.kubernetes.io/name" = "haxelib-server"
          }
        }
      }
      # kubernetes_cron_job_v1.mariadb-dump (mariadb-dump.tf)
      from {
        pod_selector {
          match_labels = {
            "app.kubernetes.io/name" = "mariadb-dump"
          }
        }
      }
      # Replication between the MariaDB pods.
      from {
        pod_selector {
          match_labels = {
            "app.kubernetes.io/name"     = "mariadb"
            "app.kubernetes.io/instance" = local.haxelib-mariadb.name
          }
        }
      }
      # The physical backup Jobs, created from kubernetes_manifest.haxelib-mariadb-physicalbackup-template.
      from {
        pod_selector {
          match_labels = {
            "app.kubernetes.io/name" = "${local.haxelib-mariadb.name}-physicalbackup"
          }
        }
      }
      # The metrics exporter. The labels are set by the operator.
      from {
        pod_selector {
          match_labels = {
            "app.kubernetes.io/name"     = "exporter"
            "app.kubernetes.io/instance" = "${local.haxelib-mariadb.name}-metrics"
          }
        }
      }
      ports {
        protocol = "TCP"
        port     = "3306"
      }
    }

    # mariadb-operator: SQL, and the agent's HTTP API.
    ingress {
      from {
        namespace_selector {
          match_labels = {
            "kubernetes.io/metadata.name" = "mariadb-operator"
          }
        }
      }
      ports {
        protocol = "TCP"
        port     = "3306"
      }
      ports {
        protocol = "TCP"
        port     = "5555"
      }
    }
  }
}
