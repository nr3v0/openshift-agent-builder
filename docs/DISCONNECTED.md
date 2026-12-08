# Disconnected installs

Installing from a mirror registry instead of `quay.io` and `registry.redhat.io`.

## What you need first

- A container registry reachable from the nodes, with enough space (a release is roughly 20 GB;
  operator catalogs add tens of GB each depending on how much you select).
- The registry's CA certificate as a PEM file.
- Credentials for the registry **in the pull secret file**. Merge them in:
  ```sh
  podman login --authfile $HOME/.openshift/pull-secret.json registry.example.com:8443
  ```
- For mirroring: a machine that reaches both the internet and the registry, or one on each side
  and a disk to carry between them (oc-mirror's mirror-to-disk, disk-to-mirror; not wrapped here).

## Settings

```make
MIRROR_REGISTRY=registry.example.com:8443
MIRROR_CA_FILE=/path/registry-ca.pem
```

That is enough for the install config to gain:

```yaml
imageDigestSources:
  - source: quay.io/openshift-release-dev/ocp-release
    mirrors: [registry.example.com:8443/openshift/release-images]
  - source: quay.io/openshift-release-dev/ocp-v4.0-art-dev
    mirrors: [registry.example.com:8443/openshift/release]
additionalTrustBundle: <CA_TRUST_BUNDLE_FILE + MIRROR_CA_FILE>
```

The two repository paths are where oc-mirror v2 puts a release. If your mirror was laid out
differently, set `MIRROR_RELEASE_IMAGES_REPO` and `MIRROR_RELEASE_REPO`.

`check-config` fails the render if the mirror host has no entry in the pull secret (the installer
only warns) and warns if a mirror is configured without a CA.

## Mirroring

```sh
make clients CLIENTS="ocp butane yq oc-mirror"
make mirror-config          # renders tmp/<cluster>/imageset-config.yaml - read and edit the template first
make mirror                 # oc-mirror --v2 to docker://MIRROR_REGISTRY
```

`templates/mirror/imageset-config.yaml.tpl` mirrors the release channel for `RELEASE_VERSION`
(`stable-5.0` for both `5.0` and `5.0.1`; the operator catalog is `v5.0` either way) and
the operators the local day-2 baseline can install. **Add every operator your GitOps repository
installs.** Trim what you do not use; ODF alone is a large share of the volume.

oc-mirror writes generated cluster resources to
`tmp/mirror/working-dir/cluster-resources/`: `ImageDigestMirrorSet`, `ImageTagMirrorSet`,
`CatalogSource`, and release signatures.

## Installing

If that directory exists when you run `make agent-image`, its YAML files are copied into the
install as `openshift/mirror-*.yaml`, so the cluster comes up already knowing the mirror for
operator images and with the mirrored catalogs defined. Otherwise apply them afterwards:

```sh
make mirror-apply           # disables the default catalog sources, applies cluster-resources
```

Disconnected nodes also need, on your network: NTP (`NTP_SERVERS`), DNS, and for `MINIMAL_ISO` or
PXE a web server holding the rootfs (`BOOT_ARTIFACTS_BASE_URL`).

## Pitfalls

- **The CA must be trusted in three places**, and they are separate: by the *workstation* (for
  oc-mirror and `oc`; add it to the system trust store), by the *installer and nodes* (the
  `additionalTrustBundle`, done by `MIRROR_CA_FILE`), and by the *cluster's image configuration*
  for image streams and builds (`image.config.openshift.io/cluster` `additionalTrustedCA`, a day-2
  item for your repository).
- **Mirror by digest, pull by digest.** `imageDigestSources` only redirects digest references.
  Images referenced by tag need an `ImageTagMirrorSet`, which oc-mirror generates for what it
  mirrored and nobody generates for what it did not.
- **OLM dependencies are not optional.** An operator whose dependency package is missing from the
  mirrored catalog shows up in the console and then fails to install with an unresolvable
  constraint. ODF pulls in a dozen packages; the template lists them. Package names shift between
  releases, so check against the catalog:
  ```sh
  oc-mirror list operators --catalog registry.redhat.io/redhat/redhat-operator-index:v5.0   # or browse OperatorHub on a connected cluster
  ```
- **Default catalog sources must be disabled** (`mirror-apply` does), or the marketplace pods spend
  their time failing to reach the internet and the console shows operators that cannot be installed.
- **The release in the mirror must be the release the installer embeds.** Mirroring `stable-5.0`
  today and installing with an `openshift-install` downloaded next month can mean a release that
  is not in the mirror. Pin `RELEASE_VERSION=5.0.x` for disconnected work and download the clients
  once: with an exact version `make mirror-config` writes `minVersion` and `maxVersion` into the
  channel, so that one release is what gets mirrored.
- **oc-mirror's cache is large and lives in your home directory by default.** Use `--cache-dir` on
  a filesystem with room if the default fills up; the workspace (`MIRROR_WORKSPACE`, default
  `tmp/mirror`) holds the metadata you need to keep for incremental runs and for
  `cluster-resources`. `make clean` leaves it alone (it removes `tmp/<cluster>` only); do not delete it by hand casually.
- **Additional images** (must-gather, support tools, guest OS images for virtualization, UBI) are
  not operators and are not mirrored unless listed under `additionalImages`.
- **Cluster updates** in a disconnected environment need the OpenShift Update Service or manual
  release-image updates; out of scope here.
