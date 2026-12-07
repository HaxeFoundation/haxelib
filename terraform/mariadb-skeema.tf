# A read-only MariaDB user for `skeema diff` in CI (see ../skeema/ and ../.github/actions/skeema-diff/).
#
# Skeema's default workspace (temp-schema) runs the CREATE TABLE statements from the .sql files
# in a temporary schema on the same server, so this user also gets full privileges on that schema only.
# It has SELECT and nothing else on the haxelib schema.
# https://www.skeema.io/docs/requirements/#privileges

locals {
  haxelib-mariadb-skeema-user = "skeema"
}

resource "random_password" "haxelib-mariadb-skeema-password" {
  length  = 32
  special = false
}

resource "kubernetes_secret_v1" "haxelib-mariadb-skeema" {
  metadata {
    name = "${local.haxelib-mariadb.name}-skeema"
    labels = {
      # Let the operator update the user when the password changes.
      "k8s.mariadb.com/watch" = ""
    }
  }

  data = {
    username = local.haxelib-mariadb-skeema-user
    password = random_password.haxelib-mariadb-skeema-password.result
  }
}

resource "kubernetes_manifest" "haxelib-mariadb-user-skeema" {
  manifest = {
    apiVersion = "k8s.mariadb.com/v1alpha1"
    kind       = "User"
    metadata = {
      name      = "${local.haxelib-mariadb.name}-skeema"
      namespace = "default"
    }
    spec = {
      mariaDbRef = {
        name = kubernetes_manifest.haxelib-mariadb.manifest.metadata.name
      }
      name = local.haxelib-mariadb-skeema-user
      host = "%"
      passwordSecretKeyRef = {
        name = kubernetes_secret_v1.haxelib-mariadb-skeema.metadata[0].name
        key  = "password"
      }
    }
  }
}

resource "kubernetes_manifest" "haxelib-mariadb-grant-skeema-haxelib" {
  manifest = {
    apiVersion = "k8s.mariadb.com/v1alpha1"
    kind       = "Grant"
    metadata = {
      name      = "${local.haxelib-mariadb.name}-skeema-haxelib"
      namespace = "default"
    }
    spec = {
      mariaDbRef = {
        name = kubernetes_manifest.haxelib-mariadb.manifest.metadata.name
      }
      privileges = ["SELECT"]
      database   = kubernetes_manifest.haxelib-mariadb-database-haxelib.manifest.spec.name
      table      = "*"
      username   = kubernetes_manifest.haxelib-mariadb-user-skeema.manifest.spec.name
      host       = kubernetes_manifest.haxelib-mariadb-user-skeema.manifest.spec.host
    }
  }
}

resource "kubernetes_manifest" "haxelib-mariadb-grant-skeema-tmp" {
  manifest = {
    apiVersion = "k8s.mariadb.com/v1alpha1"
    kind       = "Grant"
    metadata = {
      name      = "${local.haxelib-mariadb.name}-skeema-tmp"
      namespace = "default"
    }
    spec = {
      mariaDbRef = {
        name = kubernetes_manifest.haxelib-mariadb.manifest.metadata.name
      }
      privileges = ["ALL PRIVILEGES"]
      # Skeema's temp-schema. `_` is a wildcard in database names of GRANT statements, so it is escaped.
      # The operator puts the name in backticks as is.
      database = "\\_skeema\\_tmp"
      table    = "*"
      username = kubernetes_manifest.haxelib-mariadb-user-skeema.manifest.spec.name
      host     = kubernetes_manifest.haxelib-mariadb-user-skeema.manifest.spec.host
    }
  }
}
