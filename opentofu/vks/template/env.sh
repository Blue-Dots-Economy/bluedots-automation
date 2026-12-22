# Per-environment settings read by install.sh on every run. IMAGES_PUBLIC already exported in the shell wins.
# GHCR_PAT is not stored here; export it only when running create_namespaces_and_secrets.
export IMAGES_PUBLIC="${IMAGES_PUBLIC:-false}"
export IMAGE_REGISTRY="${IMAGE_REGISTRY:-vcr-blralimcouatdev-a8c44-blrcat1sp1.cloudservices.tatacommunications.com/blralimcouatdev}"   # <harbor-host>/<project> substituted into global-images.yaml
# export GHCR_SERVER='<registry-host>'   # host only, no scheme or path
# export GHCR_USER='<harbor-user>'        # single quotes keep any $ in the name
