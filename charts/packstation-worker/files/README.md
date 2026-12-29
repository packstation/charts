Copied from `deploy` of [Packstation](https://github.com/packstation/packstation) at 2d8262d. Don't change them here. To update them, copy all six from the version in `appVersion`:

```bash
cp ../packstation/deploy/{clamav.sh,clamd.conf,freshclam.conf,packstation.ldb,packstation.yar,signatures.sh} charts/packstation-worker/files/
```

Take over the tag and the digest of the ClamAV image from `deploy/compose/compose.worker.yaml` too, in `clamav.image` of `values.yaml`.

The chart replaces only `MaxScanTime` in `clamd.conf`, to match `clamav.maxScanTime`. `clamav.sh` sets `MaxThreads` for `config.worker.parallel`.
