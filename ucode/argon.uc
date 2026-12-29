'use strict';

import { glob, mkdir, readfile, readlink, rename, stat, unlink, writefile } from 'fs';
import { entityencode, striptags } from 'html';
import { getuid, hash } from 'luci.core';

const CACHE_DIR = '/var/run/luci-ssr';
const esc = s => entityencode(`${s ?? ''}`, true);

export function get_hostname() {
	return striptags(trim(readfile('/proc/sys/kernel/hostname') ?? '') || '?');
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
	const u1 = esc(url_fn(`${mode}/${dpath[1]}`));
	const m1 = `<li class="slide"><a href="${u1}" class="menu"`;
	const p1 = index(html, m1);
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

export function render_nav(dp, ctx, _) {
	const dpath = ctx.path ?? [], mode = dpath[0] || 'admin', url_fn = dp.build_url;
	const mt = `${stat('/usr/share/luci/menu.d')?.mtime ?? 0}_${stat('/etc/config')?.mtime ?? 0}`;
	const safe = s => replace(`${s ?? ''}`, /[^A-Za-z0-9_-]/g, '');
	const key = `nav-${mt}-${safe(dp.lang || 'en')}-${safe(ctx.authuser || 'anon')}-${safe(mode)}-${sprintf('%08x', hash(sprintf('%J', ctx.authacl?.['access-group'] || {})))}.html`;
	const cached = stat(CACHE_DIR)?.uid == getuid() ? readfile(`${CACHE_DIR}/${key}`) : null;

	let tree = null, tabs_idx = '', base_html = '';
	if (cached) {
		const nl = index(cached, '\n');
		if (nl >= 0) { tabs_idx = substr(cached, 0, nl); base_html = substr(cached, nl + 1); }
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
			mkdir(CACHE_DIR, 0700);
			const dst = `${CACHE_DIR}/${key}`, tmp = `${CACHE_DIR}/.${key}.${readlink('/proc/self') ?? 0}`;
			if (writefile(tmp, `${tabs_idx}\n${base_html}`) != null && rename(tmp, dst) == true) {
				for (let old in glob(`${CACHE_DIR}/nav-*`))
					if (old != dst && index(old, `nav-${mt}-`) < 0) unlink(old);
			} else unlink(tmp);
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

export function get_changes(ubus, sid) {
	if (!sid) return { count: 0, changes: null };
	let dirty = false;
	for (let f in [ ...glob('/var/run/rpcd/uci-*/*'), ...glob('/tmp/.uci*/*') ])
		if ((stat(f)?.size ?? 0) > 0) { dirty = true; break; }
	if (!dirty) return { count: 0, changes: null };
	const changes = ubus?.call('uci', 'changes', { ubus_rpc_session: sid })?.changes ?? {};
	let count = 0;
	for (let k, v in changes)
		if (type(v) == 'array') count += length(v);
	return { count, changes: count ? changes : null };
}
