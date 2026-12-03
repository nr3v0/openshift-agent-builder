# custom-openshift/

Any `*.yaml` file placed here is copied into `ocp/openshift/` by `make agent-image` and applied by
the installer while the cluster comes up. Use it for install-time manifests this builder does not
generate: a `MachineConfig` you already have as YAML, a `PerformanceProfile`, a `Network` tweak.

- Files are copied as they are. Nothing is rendered: no `${VARIABLES}`.
- The installer does not validate extra manifests. A typo here surfaces as a cluster operator that
  never becomes available, not as an error at build time.
- Do not put secrets here; this directory is tracked by git.

If the manifest needs values from `cluster.env`, add a template to `templates/day0/` instead and
name it in `DAY0_MANIFESTS`.
