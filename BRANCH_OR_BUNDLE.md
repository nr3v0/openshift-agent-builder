# Handing this repository to someone to test

How to give a fixed version of this repository to a customer or colleague: a tagged release they
clone, or a tarball when they cannot reach GitHub. Written for the maintainer.

The repository is public (`https://github.com/nr3v0/openshift-agent-builder`, Apache 2.0, see
`LICENSE` and `NOTICE`), so nothing has to be copied or stripped first.

## 1. Tag the version they will test

Tag a release before handing it out. `main` keeps changing; a tag means their results refer to one
exact version, and fixes can go on `main` without moving what they test.

```sh
git switch main && git pull
git tag -a v0.1.0 -m "First version for customer testing"
git push origin v0.1.0
```

Use the next `vX.Y.Z` for each later hand-out; never move or reuse a tag.

## 2a. They can reach GitHub: send the link and the tag

One clone per cluster (the repository is meant to be cloned once per cluster):

```sh
git clone --branch v0.1.0 https://github.com/nr3v0/openshift-agent-builder.git my-cluster
cd my-cluster
make init EXAMPLE=compact      # or sno, tnf, tna, ha-workers
```

From there [QUICKSTART.md](QUICKSTART.md) walks through the rest.

To move to a later version:

```sh
git fetch --tags
git checkout v0.1.1
```

Their own files are not affected: `secrets.env` is gitignored, and `cluster.env` is theirs to keep
(and to commit in their clone if they want a record).

## 2b. They cannot reach GitHub: send a tarball

```sh
git archive --format=tar.gz --prefix=openshift-agent-builder-v0.1.0/ \
  -o openshift-agent-builder-v0.1.0.tar.gz v0.1.0
```

`git archive` exports tracked files only, so local files stay behind: `secrets.env`, `cluster.env`
if it is not committed, `bin/`, `ocp/`, `tmp/`, and anything listed in `.git/info/exclude`.

On their side:

```sh
tar xzf openshift-agent-builder-v0.1.0.tar.gz
cd openshift-agent-builder-v0.1.0
make init EXAMPLE=compact
```

`make clients` still needs internet access to download `openshift-install`, `oc`, `butane` and
`yq`. Without it, follow [docs/DISCONNECTED.md](docs/DISCONNECTED.md) and put the clients in `bin/` by hand.

## 3. What to tell them

- **Start with [QUICKSTART.md](QUICKSTART.md).** Every variable is described in
  [cluster.env.example](cluster.env.example); every target in [USAGE.md](USAGE.md).
- **What has been tested and what has not:** [docs/ASSUMPTIONS.md](docs/ASSUMPTIONS.md) and the T
  items in [TODO.md](TODO.md). The targets that act on BMCs, power, disks and node reboots have not
  all been run on hardware in their current form. Start on machines that may be wiped.
- **Two defaults that trip people up:**
  - BMC certificates are verified. A BMC with its factory self-signed certificate needs
    `BMC_CERT_VERIFICATION=Disabled` in `cluster.env` (or `BMC_CA_FILE`).
  - The virtual-media targets need `BMnn_VMEDIA`; `make discover` prints the line to add.
- **The agent ISO holds their pull secret** (and the BMC credentials for two-node with fencing).
  Publish it only where the BMCs can reach it. `make wait` removes the published copy after the
  install; `make unpublish-iso` does it by hand.
- **`ocp/auth/` is the only copy** of the kubeconfig and kubeadmin password. Back it up outside
  the clone.

## 4. How they report back

- A GitHub issue on the repository, or the failing command and its full output sent directly.
- Useful to include: the tag they used, `make showconfig` (it prints the paths of the secret files, not their contents), and the output of
  `make validate`.
- Never send `secrets.env`, the ISO, anything under `ocp/auth/`, the pull secret or BMC passwords.
