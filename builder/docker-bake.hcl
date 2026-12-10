# Production images for the zamkara/Comma fork.
# Upstream Dockerfiles stay authoritative: the targets below reuse their build
# stages and only replace the final runtime layer.

variable "REVISION" { default = "unknown" }

# Token that replaces the API origin in the Web and Admin bundles.
# web-entrypoint.sh swaps it for $COMMA_API_URL when the container starts,
# so the image does not depend on a domain.
variable "API_URL_TOKEN" { default = "__COMMA_RUNTIME_API_BASE_URL__" }

group "default" { targets = ["comma", "web", "minio", "mc"] }

# Server: upstream runtime stage, unchanged (it needs ffmpeg, libheif, curl, sh).
target "comma" {
  context    = "."
  dockerfile = "systems/Dockerfile"
  target     = "runtime"
  args       = { SALIX_APP_REVISION = REVISION }
}

target "_upstream-web-build" {
  context    = "."
  dockerfile = "selfhost/Web.Dockerfile"
  target     = "build"
  args       = { COMMA_API_BASE_URL = API_URL_TOKEN }
}

target "web" {
  context    = "builder"
  dockerfile = "web.Dockerfile"
  contexts   = { upstream-web = "target:_upstream-web-build", repo = "." }
  args       = { API_URL_TOKEN = API_URL_TOKEN }
}

target "_upstream-minio-build" {
  context    = "selfhost"
  dockerfile = "Storage.Dockerfile"
  target     = "minio-build"
}

target "_upstream-mc-build" {
  context    = "selfhost"
  dockerfile = "Storage.Dockerfile"
  target     = "mc-build"
}

target "minio" {
  context    = "builder"
  dockerfile = "storage.Dockerfile"
  target     = "minio"
  contexts   = { upstream-minio = "target:_upstream-minio-build", upstream-mc = "target:_upstream-mc-build" }
}

target "mc" {
  inherits = ["minio"]
  target   = "mc"
}
