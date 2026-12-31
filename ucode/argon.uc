'use strict';

import { glob, lsdir, mkdir, readfile, readlink, rename, stat, unlink, writefile } from 'fs';
import { entityencode, striptags } from 'html';
import { getspnam, getuid, hash } from 'luci.core';

const CACHE_DIR = '/var/run/luci-ssr';
const UID = getuid();
const esc = s => entityencode(`${s ?? ''}`, true);

let host_raw = null, host_val = '?', shadow_mt = -1, nopass_val = false, nav_mem = {}, acl_sid = null, acl_hash = '';

function cache_get(name) {
	return stat(CACHE_DIR)?.uid == UID ? (readfile(`${CACHE_DIR}/${name}`) || null) : null;
}

function cache_put(name, data, prefix, keep_sub) {
	mkdir(CACHE_DIR, 0700);
	const dst = `${CACHE_DIR}/${name}`, tmp = `${CACHE_DIR}/.${name}.${readlink('/proc/self') ?? 0}`;
	if (writefile(tmp, data) != null && rename(tmp, dst) == true) {
		if (prefix)
			for (let old in glob(`${CACHE_DIR}/${prefix}*`))
				if (old != dst && (!keep_sub || index(old, keep_sub) < 0)) unlink(old);
	} else unlink(tmp);
}

function get_hostname() {
	const raw = trim(readfile('/proc/sys/kernel/hostname') ?? '');
	if (raw !== host_raw) {
		host_raw = raw;
		host_val = striptags(raw || '?');
	}
	return host_val;
}

function root_nopass() {
	if (UID != 0) return false;
	const mt = stat('/etc/shadow')?.mtime ?? 0;
	if (mt !== shadow_mt) {
		shadow_mt = mt;
		nopass_val = getspnam('root')?.pwdp === '';
	}
	return nopass_val;
}

function has_leaf(node, d) {
	if (d > 6 || !node) return false;
	if (node.action && node.action.type != 'firstchild') return true;
	for (let k, v in (node.children || {}))
		if (v?.satisfied && has_leaf(v, d + 1)) return true;
	return false;
}

function sorted_kids(node, leaf_check) {
	const kids = [];
	for (let k, v in (node?.children || {}))
		if (v?.satisfied && v.title != null && (!leaf_check || has_leaf(v, 0)))
			push(kids, { n: k, v, o: +(v.order ?? 1000) });
	sort(kids, (a, b) => a.o != b.o ? a.o - b.o : (a.n < b.n ? -1 : a.n > b.n ? 1 : 0));
	return kids;
}

function mark_active(html, dpath, mode, url_fn) {
	if (length(dpath) < 2) return html;
	const u1 = esc(url_fn(`${mode}/${dpath[1]}`)), m1 = `<li class="slide"><a href="${u1}" class="menu"`, p1 = index(html, m1);
	if (p1 >= 0) {
		html = substr(html, 0, p1) + `<li class="slide active"><a href="${u1}" class="menu active"` +
			replace(substr(html, p1 + length(m1)), '<ul class="slide-menu">', '<ul class="slide-menu active">', 1);
		html = replace(html, '<ul class="nav">', '<ul class="nav active">', 1);
	} else {
		const f1 = `<li><a href="${u1}" class="food"`;
		if (index(html, f1) >= 0)
			html = replace(replace(html, '<ul class="nav">', '<ul class="nav active">', 1), f1, `<li class="active"><a href="${u1}" class="food active"`, 1);
	}
	if (length(dpath) >= 3) {
		const u2 = esc(url_fn(`${mode}/${dpath[1]}/${dpath[2]}`));
		html = replace(html, `<li><a href="${u2}" class="food"`, `<li class="active"><a href="${u2}" class="food active"`, 1);
	}
	return html;
}

function render_nav(dp, ctx, _) {
	const dpath = ctx.path ?? [], mode = dpath[0] || 'admin', url_fn = dp.build_url, sid = ctx.authsession || '';
	const mt = `${stat('/usr/share/luci/menu.d')?.mtime ?? 0}_${stat('/etc/config')?.mtime ?? 0}`;
	const safe = s => replace(`${s ?? ''}`, /[^A-Za-z0-9_-]/g, '');
	if (!sid || sid !== acl_sid) {
		acl_hash = sprintf('%08x', hash(sprintf('%J', ctx.authacl?.['access-group'] || {})));
		if (sid) acl_sid = sid;
	}
	const key = `nav-${mt}-${safe(dp.lang || 'en')}-${safe(ctx.authuser || 'anon')}-${safe(mode)}-${acl_hash}.html`;

	let hit = nav_mem[key], tree = null, tabs_idx = hit?.[0] ?? '', base_html = hit?.[1] ?? '';
	if (!length(base_html)) {
		const cached = cache_get(key);
		if (cached) {
			const nl = index(cached, '\n');
			if (nl >= 0) {
				tabs_idx = substr(cached, 0, nl);
				base_html = substr(cached, nl + 1);
				nav_mem = { [key]: [tabs_idx, base_html] };
			}
		}
	}
	if (!length(base_html)) {
		tree = dp.menu_json(ctx.authacl ?? {});
		const root = tree?.children?.[mode];
		if (!root) return { mainmenu: '', tabmenu: '' };
		const tpaths = [];
		function walk_main(node, prefix, lvl) {
			if (lvl > 2) return '';
			const kids = sorted_kids(node, true);
			if (!length(kids)) return '';
			let out = '';
			for (let c in kids) {
				const url = `${prefix}/${c.n}`, sub = walk_main(c.v, url, lvl + 1), has = length(sub) > 0;
				if (lvl == 2 && length(sorted_kids(c.v, false))) push(tpaths, url);
				out += `<li${has ? ' class="slide"' : ''}><a href="${esc(url_fn(url))}" class="${has ? 'menu' : 'food'}" data-title="${esc(replace(c.v.title, / /g, '_'))}">${esc(_(c.v.title))}</a>${sub}</li>`;
			}
			return `<ul class="${lvl == 1 ? 'nav' : 'slide-menu'}">${out}</ul>`;
		}
		base_html = walk_main(root, mode, 1);
		tabs_idx = length(tpaths) ? `,${join(',', tpaths)},` : '';
		if (length(base_html)) {
			nav_mem = { [key]: [tabs_idx, base_html] };
			cache_put(key, `${tabs_idx}\n${base_html}`, 'nav-', `nav-${mt}-`);
		}
	}

	let tabmenu = '';
	if (length(dpath) >= 3 && index(tabs_idx, `,${mode}/${dpath[1]}/${dpath[2]},`) >= 0) {
		tree ??= dp.menu_json(ctx.authacl ?? {});
		function walk_tabs(node, prefix, depth) {
			const kids = sorted_kids(node, false);
			if (!length(kids)) return '';
			let out = '<ul class="tabs">', act_child = null;
			for (let c in kids) {
				const act = (dpath[depth] == c.n);
				if (act) act_child = c;
				out += `<li class="tabmenu-item-${esc(c.n)}${act ? ' active' : ''}"><a href="${esc(url_fn(`${prefix}/${c.n}`))}">${esc(_(c.v.title))}</a></li>`;
			}
			return out + '</ul>' + (act_child ? walk_tabs(act_child.v, `${prefix}/${act_child.n}`, depth + 1) : '');
		}
		let cur = tree, p = '';
		for (let i = 0; i < 3 && cur; i++) {
			cur = cur?.children?.[dpath[i]];
			p = p ? `${p}/${dpath[i]}` : dpath[i];
		}
		if (cur) tabmenu = walk_tabs(cur, p, 3);
	}

	return { mainmenu: mark_active(base_html, dpath, mode, url_fn), tabmenu };
}

function get_changes(ubus, sid) {
	if (!sid) return { count: 0, changes: null };
	let dirty = false;
	for (let dir in [`/var/run/rpcd/uci-${sid}`, '/tmp/.uci']) {
		for (let f in (lsdir(dir) || []))
			if ((stat(`${dir}/${f}`)?.size ?? 0) > 0) { dirty = true; break; }
		if (dirty) break;
	}
	if (!dirty) return { count: 0, changes: null };
	const changes = ubus?.call('uci', 'changes', { ubus_rpc_session: sid })?.changes ?? {};
	let count = 0;
	for (let k, v in changes)
		if (type(v) == 'array') count += length(v);
	return { count, changes: count ? changes : null };
}

function prewarm() {
	get_hostname();
	root_nopass();
}

return { esc, cache_get, cache_put, get_hostname, root_nopass, render_nav, get_changes, prewarm };
