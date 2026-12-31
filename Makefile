#
# Copyright (C) 2008-2019 Jerrykuku
#
# This is free software, licensed under the Apache License, Version 2.0 .
#

include $(TOPDIR)/rules.mk

LUCI_NAME:=luci-theme-argon
PKG_NAME:=$(LUCI_NAME)
LUCI_TITLE:=Argon Theme
# csstidy predates modern CSS syntax such as :is() and nested calc()
LUCI_MINIFY_CSS:=0

define Build/Prepare/luci-theme-argon
	mkdir -p $(PKG_BUILD_DIR)/htdocs/luci-static/argon/css
	cat $(CURDIR)/css/[0-9]*.css > $(PKG_BUILD_DIR)/htdocs/luci-static/argon/css/cascade.css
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
