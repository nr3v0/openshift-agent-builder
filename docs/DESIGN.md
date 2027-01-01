# Design: why it is put together this way

This builder is the distillation of a line of per-cluster Makefiles that were copied from one
cluster to the next for years. Each copy drifted. The design below is mostly a list of the ways
those copies went wrong, turned into structure so they cannot go wrong that way again.

## One clone is one cluster

There is no `CLUSTER=` switch and no directory of clusters. A clone holds one `cluster.env`, one
`ocp/` with one kubeconfig, one `tmp/`.

*Why:* with several clusters in one tree, every command needs to be told which cluster it means,
and the day it is not told, it acts on the wrong one. A clone gives each cluster its own history
too: `git log cluster.env` is the change record of that cluster.

*Cost:* improvements to the builder reach existing clones by `git pull` from the starter (keep it
as a remote), not automatically.

## The Makefile is thin; scripts hold the logic

The Makefile declares variables, the dependency graph and the order of day-2 steps. Anything with
a loop or a condition is a script in `scripts/`, and anything two scripts need is a function in
`scripts/lib.sh`: the address to ssh to, the ssh options, the Redfish transport and its TLS
choice, wait-and-retry, publishing an ISO, the balance-slb check. Tool defaults live once, in
`defaults.mk`, which the Makefile includes and `lib.sh` reads, so a script run by hand and a make
target cannot disagree. The Makefile carries `.NOTPARALLEL`: its prerequisites are steps in an
order, not independent jobs.

*Why:* Make recipes are a poor programming language (every line a new shell, `$$` everywhere, no
functions worth the name) and cannot be linted or run on their own. A script can be read top to
bottom, checked with `bash -n` and `shellcheck`, and run by hand when you want to see what one
step does:

```sh
set -a; . <(sed 's/\$(HOME)/$HOME/g' cluster.env); set +a    # roughly what make does
scripts/render-agent-config.sh /dev/stdout
```

## One environment file, per-host blocks

Everything site-specific is in `cluster.env`. Hosts are blocks of variables, `BM01_*` to `BM32_*`;
a block exists when `BMnn_HOSTNAME` is set.

*Why not a host stanza per node in the template?* Because that is how it was, and adding a node
meant copying forty lines of YAML and changing six values in them. The copies were where the bugs
lived: an interface named twice, the second node carrying the first node's MAC. Now a node is six
lines of data, and the forty lines exist once per network layout in `templates/hosts/`.

*Why not YAML or JSON for the data?* Make can include an env file natively, the shell can read it,
and it diffs cleanly. The price is Make's syntax rules (no quotes, no trailing comments), which
`make validate` checks.

## Rendering is strict

`scripts/render.sh` runs GNU `envsubst` restricted to the variables that actually occur in the
template, after checking that each of them is set and non-empty. A missing variable stops the
render and is named.

*Why:* the previous generation gave every variable a default (`?= example.com`). A typo in a
variable name then produced a valid-looking config with a default in it, and the install failed
forty minutes later or, worse, succeeded. With no defaults for site values, the failure happens at
render time, on your workstation, with the variable's name in the message.

Tool behaviour does have defaults (`STORAGE ?= none`, `RELEASE_CHANNEL ?= stable`); they are listed
at the top of the Makefile and marked `[default]` in `cluster.env.example`. The line is: a default
is allowed when it describes how the builder behaves, never when it describes your site.

Plain `envsubst` substitutes text, so numbers stay numbers (`replicas: 3`, not `"3"`) without a
conversion pass.

## What envsubst cannot do, yq does afterwards

envsubst has no loops and no conditionals. So templates carry the fixed shape, and scripts then
set, with `yq`, whatever is a list or optional: NTP sources, DNS servers, replica counts, the
arbiter pool, the platform section, fencing credentials, mirror sources, trust bundles.

*Why not a real template language (Jinja, Helm, ytt)?* Another tool to install and another
language for the reader to know. The split here has a useful side effect: a template is valid YAML
you can read as the document it will become, and the script next to it reads as the list of
decisions taken on top.

## One install-config template; topology is applied to it

There is one `install-config.yaml.tpl`. `scripts/render-install-config.sh` applies the topology:
replica counts from the roles in the host blocks, `platform: none` or `baremetal` with VIPs, the
arbiter pool, fencing credentials.

*Why:* four near-identical templates drift exactly as four near-identical Makefiles did.

`TOPOLOGY` is nevertheless **declared** in the env file rather than inferred from the host blocks,
and the two are cross-checked. Two masters could be a two-node-with-fencing cluster or a
three-node cluster with a block missing; only you know which, and the difference is not one to
guess at.

When the env file has no `TOPOLOGY` line it is `standard` (control plane plus workers, from
`defaults.mk`). That is safe to default because the cross-check still runs: an SNO, two-node or
three-node set of host blocks without a `TOPOLOGY` line stops at `make configs` instead of being
built as something else.

## Secrets never pass through a template

The pull secret, SSH key, CA bundles and BMC credentials are not in `cluster.env` and are never
handed to envsubst. `cluster.env` names *files*; scripts read them and inject the content with
`yq strenv()` after rendering. `secrets.env` is parsed line by line, never `source`d or included by
Make.

*Why:* (1) `cluster.env` can then be committed, which is the point of the clone-per-cluster model.
(2) Passwords contain `$`, `#`, quotes and backslashes; Make and the shell each mangle a different
subset of those, silently. A BMC password that Make truncated at `#` renders a fencing credential
that is wrong in a way you discover during the first real failover. (3) `make showconfig` and
`make -n` cannot leak what Make never held.

Rendered files that contain secrets exist only in `tmp/` (mode 700) and `ocp/`, both gitignored.

## Checks run before the expensive step

In order of cost: `make validate` (seconds, no network), `make dns-check` (seconds),
`check-config` (part of every render), `make validate-manifests` (the installer's own validation,
half a minute), then the ISO build and a 45-minute install. Each layer exists because the layer
after it reports the same mistake later and less clearly. `check-config` in particular covers what
the installer accepts but should not: duplicate MACs, a rendezvous address that belongs to a
worker, a pod MTU that does not fit, a mirror with no credentials in the pull secret.

## Always re-render, always rebuild

Configs depend on a phony `FORCE` target and the ISO is rebuilt on every `make agent-image`.

*Why:* the real inputs are environment variables, which Make cannot see as prerequisites. A
timestamp rule would reuse yesterday's config after today's edit to `cluster.env`. Rendering takes
a second; installing from a stale ISO takes an afternoon.

## Network layouts are fragments; vendors are data

`NET_LAYOUT` picks `templates/hosts/<layout>.yaml.tpl`, per host if needed (an arbiter with one
NIC next to masters with bonds). A new layout is a new file, not a new branch in a script.

The Redfish script likewise has no `if dell / if hpe`. What differs between BMC vendors is where
the system and the virtual CD live in the Redfish tree, and those are values in the host block
(`BMnn_BMC_ADDRESS`, `BMnn_VMEDIA`). Neither has a default: a guessed virtual-media path would be a
vendor default by another name. `make discover` prints both.

## The env file is code

Make includes `cluster.env`, so Make syntax in it is evaluated: `$(shell ...)` runs, on every
target. That is what makes `$(HOME)` work, and it means an env file from someone else deserves
the reading a script would get. Three things narrow what a value can do: `make validate` checks
that host names, addresses, MACs, serials and device paths have the shape of one; `NODE=` must be
exactly one host of the file, checked before any recipe runs; and hardware discovery strips what
a BMC or a disk reports down to the characters such values really have before writing the block
you paste.

## ssh host keys are checked once there is something to check

A node has one host key while it runs the agent ISO and another once it is installed, so during
the install there is no key worth remembering and checking is off. After install-complete,
`make wait` creates `ocp/known_hosts`; from then on the scripts record each node's key at the
first connection and refuse a different one. Those scripts act on what a node tells them
(`slb-rollout` decides to uncordon, discovery writes disk names), so the answer should come from
the node. The file sits in `ocp/` because that directory already is "this installation": building
a new ISO moves it aside, and the reinstalled cluster starts with no recorded keys. The first
connection is still taken on trust, and the discovery live ISO is never checked.

## Day 2 is a baseline, then a hand-off

`postinstall/` contains only what is needed before a GitOps controller can sensibly take over
(node networking operator, storage, registry) plus the controller itself. See
[DAY2.md](DAY2.md). Each component is split into `operator/` and `instance/` because a custom
resource cannot be applied until the operator's CRD exists; the Makefile waits for the CRD, then
applies the instance with retries (the admission webhook comes up after the CRD does).

## Destructive actions ask twice

Power off, restart, virtual-media boot, fence test, disk wipe and the balance-slb pivot require
`CONFIRM=yes`. `make bmc-off NODE=master1` on the wrong terminal tab is otherwise one Enter key
away from an outage.

## KUBECONFIG is pinned

The Makefile sets `KUBECONFIG` to `ocp/auth/kubeconfig`, overriding the environment. Every `oc`
call in a target therefore talks to this clone's cluster, even if your shell has another cluster's
kubeconfig exported. To point a target elsewhere on purpose, say so on the command line:
`make status KUBECONFIG=/path/to/other`.
