# Argon

Dark-only pure CSS LuCI theme for ImmortalWrt 25.12.

## Architecture

- `css/` - Modular pure native CSS (`00-base.css`, `10-layout.css`, `20-forms-tables.css`, `25-widgets-overlays.css`, `30-pages.css`), concatenated into `cascade.css` by `Makefile` at package build time.
- `ucode/argon.uc` - Server-side navigation renderer with in-process + tmpfs caching (`/var/run/luci-ssr`), root password status cache, and session-scoped UCI dirty detection.
- `ucode/argon/overview.uc` - Theme SSR Overview accelerator with JSON delta polling, consuming standard OpenWrt `ubus` RPCs (`getCPUUsage`, `luci.docker`, `network.interface`) and `base.lmo` catalogs, with automatic fallback to CSR `admin_status/index` when non-Argon themes are active.
- `ucode/template/themes/argon/` - Main shell (`header.ut`, `footer.ut`, `head_meta.ut`), zero-framework SSR shell (`ssr.ut`, `overview.ut`), and password-only orbital-sunrise login (`sysauth.ut`), which submits `root` for LuCI, paints once without animation loops, and hands over to the first page through a cross-document view transition.
- `htdocs/luci-static/argon/` - Vector brand mark (`img/argon.svg`) and indexed PWA touch icon (`icon/`); login hostname typeface (`font/brand.woff2`), Jost Medium subset to `A-Z -` (other characters fall back to the system font). `luci.mk` derives the package version from the latest Git commit and stamps it on asset URLs: `.css` automatically, other assets through `{# ?v=PKG_VERSION #}`.
- `root/` - Theme `uci-defaults` activation (`40_luci-theme-argon`) and `menu.d` SSR overview binding (`luci-theme-argon.json`).

## Acknowledgments

- [Argon](https://github.com/jerrykuku/luci-theme-argon) - Original LuCI theme inspiration by Jerrykuku.
- [Jost](https://github.com/indestructible-type/Jost) - Login hostname typeface, SIL Open Font License 1.1.
