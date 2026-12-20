# Repository Guidelines

## Project Structure

- `install.sh` — the main one-command installer for Keenetic/Entware routers (POSIX `sh`, must run under BusyBox ash). Subcommands: `install` (default), `lan-refresh`, `serve`, `status`, `doctor`, `update`, `uninstall`. Published from the `master` branch; users run it via `curl ... | sh`, so every pushed change goes live immediately.
- `tests/test_lan_refresh.py` — tests for the LAN-address auto-refresh helper. Run `SH_BIN=sh JQ_BIN=jq python3 tests/test_lan_refresh.py` before committing changes to `install.sh`; also run `sh -n install.sh`.
- `README.md` — user documentation for `install.sh`.
- `AI_REMOTE_ACCESS_KEENETIC_RUNBOOK.md` and `skills/keenetic-headscale/SKILL.md` — instructions for AI assistants: the user's environment, verified devices and known issues.
- `Headscale_Keenetic_MIPSel.md`, `Headplane_Headscale_admin.md` — guides for a MIPSel router and the Headscale/Headplane VPS.
- `setup-headscale.sh` — older MIPSel setup script; it points Serve at the LAN IP without auto-refresh. Prefer `install.sh`.
- `Headscale_Keenetic_guide.pdf`, `Keenetic_ochistka_fleshki.pdf` — standalone PDF guides; the first predates the installer and LAN auto-refresh.

Keep new guides in the root unless a clear need for subdirectories emerges. Use descriptive filenames that identify the subject and format.

Key verified rule (moy-router-1011, 2026-12-17): Serve targets for services bound to all addresses go to `127.0.0.1`; the Keenetic web UI returns 403 on loopback, so it targets the LAN IP with auto-refresh. Keep the docs and the installer consistent with this.

## Creating and Reviewing Guides

For Keenetic and Headscale setup or troubleshooting, consult `skills/keenetic-headscale/SKILL.md` for the user's environment and known issues.

No build system is configured. When adding or updating a PDF, retain its editable source when available and document the generation method alongside it. Check the final PDF in a viewer, including page breaks, Cyrillic text, command formatting, links, and readability.

For technical instructions, verify commands and URLs against the relevant software versions. Clearly distinguish commands run on a router, a VPS, and a local computer. Do not include real credentials, private keys, or registration tokens.

If Poppler is available, render pages for visual review:

```sh
pdftoppm -png guide.pdf preview/page
```

Create the `preview` directory first; keep generated preview images out of the committed files unless they are intentional deliverables.

## Writing and Naming

Use clear, concise language and descriptive headings. Present procedures in execution order, show commands in separate code blocks, and state expected results where useful. Identify placeholders explicitly so readers do not run example addresses or keys unchanged. Follow the language and terminology of the guide being edited.

## Commits and Pull Requests

The default branch is `master`. Use short, descriptive commit subjects; for installer changes, start with the version, for example `install.sh 1.2.1: loopback Serve targets`. Bump `SCRIPT_VERSION` in `install.sh` with every behavior change. In a pull request, summarize the change, identify affected guides, and explain how the PDF and technical instructions were checked, separating mock tests from checks on a real router. Include screenshots when they help reviewers assess a layout change.
