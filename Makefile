#
# Copyright (C) 2008-2019 Jerrykuku
#
# This is free software, licensed under the Apache License, Version 2.0 .
#

include $(TOPDIR)/rules.mk

LUCI_NAME:=luci-theme-argon
PKG_NAME:=$(LUCI_NAME)
LUCI_TITLE:=Argon Theme
PKG_VERSION:=2.5.0
PKG_RELEASE:=20261230

override CONFIG_LUCI_CSSTIDY:=

# Bundle and minify pure native CSS modules safely (preserving :is()/:not(),
# @media and (...), calc() operators, and quoted SVG data URIs), then stamp MD5.
define Build/Prepare/luci-theme-argon
	mkdir -p $(PKG_BUILD_DIR)/htdocs/luci-static/argon/css
	awk '\
		BEGIN { q = ""; c = 0; out = "" } \
		{ line = $$0 "\n"; n = length(line); \
		  for (i = 1; i <= n; i++) { \
		    ch = substr(line, i, 1); nx = (i < n) ? substr(line, i + 1, 1) : ""; \
		    if (c) { if (ch == "*" && nx == "/") { c = 0; i++ } continue } \
		    if (q != "") { out = out ch; if (ch == "\\") { i++; out = out substr(line, i, 1) } else if (ch == q) q = ""; continue } \
		    if (ch == "\"" || ch == "\047") { q = ch; out = out ch; continue } \
		    if (ch == "/" && nx == "*") { c = 1; i++; if (length(out) && substr(out, length(out), 1) !~ /[ {;,:>(}]/) out = out " "; continue } \
		    if (ch ~ /[ \t\r\n]/) { if (length(out) && substr(out, length(out), 1) !~ /[ {;,:>(}]/) out = out " "; continue } \
		    if (ch ~ /[{;,}>)]/) { if (length(out) && substr(out, length(out), 1) == " ") out = substr(out, 1, length(out) - 1); if (ch == "}" && length(out) && substr(out, length(out), 1) == ";") out = substr(out, 1, length(out) - 1) } \
		    if (ch == "0" && nx == "." && length(out) && substr(out, length(out), 1) ~ /[: (,\/-]/) continue; \
		    out = out ch \
		  } \
		} \
		END { sub(/ $$/, "", out); printf "%s", out } \
	' $(CURDIR)/css/[0-9]*.css > $(PKG_BUILD_DIR)/htdocs/luci-static/argon/css/cascade.css
	for rel in css/cascade.css img/argon.svg icon/apple-icon-144x144.png icon/manifest.json; do \
		hash=$$($(MKHASH) md5 $(PKG_BUILD_DIR)/htdocs/luci-static/argon/$$rel | cut -c1-8); \
		find $(PKG_BUILD_DIR)/ucode -type f -name '*.ut' \
			-exec $(SED) "s|\(/$$rel\)\"|\1?v=$$hash\"|g" {} +; \
	done
endef

define Package/luci-theme-argon/postrm
#!/bin/sh
[ -n "$${IPKG_INSTROOT}" ] || {
	uci -q delete luci.themes.Argon
	if [ "$$(uci -q get luci.main.mediaurlbase)" = "/luci-static/argon" ]; then
		fb=$$(uci -q show luci.themes 2>/dev/null | sed -n "s/^luci\.themes\.[^.=]*='\(.*\)'$$/\1/p" | head -n 1)
		[ -n "$$fb" ] && uci -q set luci.main.mediaurlbase="$$fb"
	fi
	uci -q commit luci
	rm -rf /tmp/luci-indexcache.* /var/run/luci-ssr 2>/dev/null
}
exit 0
endef

include $(TOPDIR)/feeds/luci/luci.mk

# call BuildPackage - OpenWrt buildroot signature
