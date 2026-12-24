# jumpnode-scripts

`mirror-image.sh` pulls images from a source registry and pushes them to Harbor. The cluster cannot pull from the internet, so every image must be in Harbor first.

## Before you run it

Log in to Harbor with your Harbor user, and set the destination:

```bash
docker login <harbor-host> -u '<harbor-user>' -p <harbor-password>
export HARBOR_DEST=<harbor-host>/<project>/blue-dots-economy    # or pass --dest on each command
```

The default source is `ghcr.io/blue-dots-economy`. Public images need no source login.

## Mirror images

An image is `<service>:<tag>` or `<repo>/<service>:<tag>`. It is pulled from `<source>/<image>` and pushed to `<dest>/<image>`.

```bash
# one image
bash mirror-image.sh signals-search:sha-b31cb0b

# several images
bash mirror-image.sh signals-dpg/api:202609-s1-rc7 keycloak-server:202610-s1-rc1

# every image in a list file
bash mirror-image.sh -f mirror-list.blue-dots-economy.txt
```

## Other sources and destinations

```bash
# pull from another registry, push to another Harbor path
bash mirror-image.sh --source docker.io --dest <harbor-host>/<project> library/kong:3.9

# third-party images (source Docker Hub, destination is the project root)
bash mirror-image.sh --source docker.io --dest <harbor-host>/<project> -f mirror-list.thirdparty.txt
```

`--source` and `--dest` override the `GHCR_SOURCE` and `HARBOR_DEST` environment variables.

## Private images

Log in to the source registry first. For GHCR use a GitHub username and a classic PAT with `read:packages`, authorized for the organization's SSO:

```bash
docker login ghcr.io -u <github-username> -p <ghcr-token>
bash mirror-image.sh adhoc-scripts/signals-s3-export:sha-19e756e
```

## List files

One image per line. Blank lines and lines starting with `#` are ignored. A line can end with a full source reference, to pull that image from somewhere other than the default source:

```
signals-search:sha-b31cb0b
keycloak-init:alpine-3.20 docker.io/shashank04515/keycloak-init:alpine-3.20
```

- `mirror-list.blue-dots-economy.txt`: application images, destination `<harbor-host>/<project>/blue-dots-economy`
- `mirror-list.thirdparty.txt`: third-party images, destination `<harbor-host>/<project>`, run with `--source docker.io`

## Notes

- Each image is removed from the jump node's local Docker cache after it is pushed.
- The script stops at the first image that fails. Fix it and run again for the remaining images.
- An entry that does not match `<repo>/<service>:<tag>` is skipped with a message.
