# cert-manager-wrapper (example)

A tiny wrapper chart pinned to an old cert-manager (`v1.14.5`) so you can try helmup:

```
cp -R examples/cert-manager-wrapper /tmp/try-helmup && cd /tmp/try-helmup && git init -q && git add -A && git commit -qm base
claude
> /helmup:upgrade . latest
```

It deliberately uses `installCRDs`, which cert-manager renamed to `crds.enabled` in v1.15, and
pins `image.tag`, so the upgrade has a real breaking change and a real pin to carry forward.
