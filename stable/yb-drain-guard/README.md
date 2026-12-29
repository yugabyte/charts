# yb-drain-guard

Runs [drain-guard](https://github.com/yugabyte/yugabyte-db/tree/master/managed/drain-guard), an
admission webhook that refuses evictions of a universe's master and tserver pods while losing one
would be unsafe. YugabyteDB Anywhere installs it, as its own release, once per universe in each
namespace that runs the universe's pods.

All values are described in [values.yaml](values.yaml).

## What the installer must do

This chart is meant to be installed by YugabyteDB Anywhere, not by hand.

- **Before installing**, create the `yb_drain_guard` database, the `drain_guard` role, the
  `ysql_hba_conf_csv` rule for `db.auth`, and the Secret with the role's password or, for `cert`, its
  client certificate. See
  [the migrations README](https://github.com/yugabyte/yugabyte-db/blob/master/managed/drain-guard/migrations/README.md).
- **Check what the chart cannot see.** drain-guard does not work with a universe that has YSQL disabled
  or that sets `node_to_node_encryption_use_client_certificates`. If pods register under multi-cluster
  names, `podAddressTemplate` is required.
- **Set `fips.enabled`** when YugabyteDB Anywhere runs in FIPS mode.
- **Install** with the webhook off, which is the default, and `--wait`. Then upgrade with
  `webhook.enabled=true`.
- **On every later upgrade**, keep passing `webhook.enabled=true`. Without it, the webhook is removed
  and evictions are no longer checked.
- **Upgrade this release when the universe changes**: its version, masters, zones in this namespace,
  number of servers, YSQL port (connection pooling moves it), CA or TLS settings. Nothing else updates
  the values that describe the universe. Upgrade it too after changing the password in
  `db.passwordSecret`, which drain-guard reads only at startup.
- **Before uninstalling or deleting the namespace**, upgrade with `webhook.enabled=false`. Uninstalling
  deletes the pods first. The webhook is registered cluster-wide, so it outlives the namespace.

The order matters because the webhook fails closed: while it is registered and no drain-guard pod is
Ready, every eviction of the universe's pods fails. Before Kubernetes 1.28, so does every other
eviction in the namespace.

## Recovery

If evictions are blocked because the pods cannot start, remove the webhook:

```console
kubectl delete validatingwebhookconfiguration <namespace>-<release>
```

## Tests

```console
helm unittest -f "tests/test_*.yaml" .
```
