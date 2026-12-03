# Workspace Migration Kit

Full-custom migration tooling for moving persistent Citrix VMs in Azure to
Entra-joined AVD personal desktops.

The design is in [DESIGN.md](DESIGN.md). It covers:

- Why USMT is not the engine (Entra-joined targets are unsupported).
- Rebuild-over-clone strategy for apps, data and developer configuration.
- Thick-image app discovery using an image baseline, multiple evidence sources
  and user confirmation.
- Source-side **Capture Companion** and target-side **Restore Companion** with
  a side-by-side diff and selective restore.
- Capture early, build late, restore on first logon.
- Two-week coexistence with one-way delta sync and cutover rules.
- Pipeline stages, state model, security, retention and test plan.

## Status

Draft for review. No code has been written yet. The first implementation slice
is the read-only inventory collector, manifest schema and capture/restore
engine described in the design.

## Next steps

1. Resolve the open decisions in section 18 of the design.
2. Build the image baseline manifest for the current thick image.
3. Run the read-only inventory on 3-5 pilot developer VMs.
4. Build the engine MVP and validate one end-to-end lab migration.
