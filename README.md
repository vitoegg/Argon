# Argon

Dark-only pure CSS LuCI theme for ImmortalWrt 25.12.

## Architecture

- `css/` - Modular pure native CSS (`00-base.css`, `10-layout.css`, `20-forms-tables.css`, `25-widgets-overlays.css`, `30-pages.css`), bundled, minified, and MD5-stamped into `cascade.css` by `Makefile` at package build time.
- `ucode/argon.uc` - Server-side navigation renderer with in-process + tmpfs caching (`/var/run/luci-ssr`), root password status cache, and session-scoped UCI dirty detection.
- `ucode/argon/overview.uc` - Theme SSR Overview accelerator with JSON delta polling, consuming standard OpenWrt `ubus` RPCs (`getCPUUsage`, `luci.docker`, `network.interface`) and `base.lmo` catalogs, with automatic fallback to CSR `admin_status/index` when non-Argon themes are active.
- `ucode/template/themes/argon/` - Main shell (`header.ut`, `footer.ut`, `head_meta.ut`), zero-framework SSR shell (`ssr.ut`, `overview.ut`), and single-request chiaroscuro eclipse & silk-caustic glass login console (`sysauth.ut`).
- `htdocs/luci-static/argon/` - Vector brand mark (`img/argon.svg`) and indexed PWA touch icon (`icon/`), content-hashed at build time.
- `root/` - Theme `uci-defaults` activation (`40_luci-theme-argon`) and `menu.d` SSR overview binding (`luci-theme-argon.json`).

## Acknowledgments

- [Argon](https://github.com/jerrykuku/luci-theme-argon) - Original LuCI theme inspiration by Jerrykuku.
