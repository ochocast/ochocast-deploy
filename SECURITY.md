# Security

## Reporting a vulnerability

Please do not open a public issue. Use GitHub's private vulnerability reporting
(Security > Report a vulnerability) on this repository, or on
[ochocast/ochocast](https://github.com/ochocast/ochocast) for the application itself. Say what is
affected, how to reproduce it, and its impact. You get an answer within five working days.

## Supported versions

The latest chart release receives fixes. Images are built from each commit of the application's
`main` (`docs/versions.md`); a fixable critical vulnerability in them fails the image workflow, and
the chart's default tag only moves to builds that passed it.

## Verifying what you deploy

```bash
cosign verify ghcr.io/ochocast/ochocast-deploy/ochocast-backend:contract-1 \
  --certificate-identity-regexp 'https://github.com/ochocast/ochocast-deploy/.github/workflows/images.yml@refs/heads/main$' \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com
```

The chart itself (`oci://ghcr.io/ochocast/charts/ochocast`) is signed the same way by
`.github/workflows/release.yml`, from the release tag: its identity ends in `@refs/tags/v<version>`.

An image is signed, and gets its commit tag, only after both platforms pass the vulnerability gate.
Each image passes or fails on its own; `contract-<N>` moves only when all seven passed and the
end-to-end test too. Tags named `candidate-*` are builds that may have failed it: do not deploy them.
