# Unit Testing Helm charts
Unit tests for the yugabyte helm charts, which can be used to validate helm templates
gives us our expected results.

This is leveraging https://github.com/helm-unittest/helm-unittest

See https://github.com/quintush/helm-unittest/blob/master/DOCUMENT.md for details on creating new
tests

## Install
```
$ helm plugin install https://github.com/helm-unittest/helm-unittest.git
```

## Run tests
```
$ cd stable/yugabyte
$ helm unittest -f "tests/test_*.yaml" .
```

## Exercise certmanager-init on Linux

The Helm tests check how the chart selects the init container, mounts and issuer
references. The runtime tests execute each rendered Bash command for both the
master and tserver. A template assertion alone cannot catch a directory losing
search permission through a symlink.

Run from `stable/yugabyte` as a non-root user with Bash, GNU coreutils, OpenSSL,
Helm, Python 3.10+ and PyYAML. Use a disposable Linux environment when testing
changes to the chart because this runs shell code from the checkout.

```bash
set -o pipefail
helm template retry . -s templates/service.yaml --set tls.enabled=true,tls.certManager.enabled=true |
  python3 tests/certmanager_init.py -v
```

The tests generate a temporary CA and leaf credentials, redirect the three mount
paths into a temporary directory and reuse it across init attempts. No cluster,
database or real Secret is required. To reproduce only the original failure,
append `Master.test_retry_on_same_volumes TServer.test_retry_on_same_volumes`
to the Python command and render a checkout of the unfixed chart, keeping
the test runner from this branch.

A retry in the same Pod can retain the link in the `/opt/certs` emptyDir.
A replacement Pod normally starts with an empty link directory but can inherit
a damaged `/mnt/disk0/certs` on its persistent volume. The suite covers both
states and checks that unrelated paths survive. Rotation here means running
init again with replacement files. Process reload and Kubernetes API defaulting
are outside these filesystem tests.
