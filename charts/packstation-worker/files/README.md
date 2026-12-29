Copied from `deploy` of [Packstation](https://github.com/packstation/packstation) at af08480. Don't change them here. To update them, copy all four from the version in `appVersion`:

```bash
cp ../packstation/deploy/{clamd.conf,freshclam.conf,packstation.ldb,packstation.yar} charts/packstation-worker/files/
```

Take over the tag and the digest of the ClamAV image from `deploy/compose/compose.worker.yaml` too, in `clamav.image` of `values.yaml`.

The chart replaces only `MaxThreads` and `MaxScanTime` in `clamd.conf`, to match `config.worker.parallel` and `clamav.maxScanTime`.
