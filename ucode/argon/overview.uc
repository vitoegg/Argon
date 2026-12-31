'use strict';

import { access, glob, lsdir, readfile, stat } from 'fs';
import { cursor } from 'uci';
import { hash, statvfs } from 'luci.core';
const argon = require('luci.argon'), esc = argon.esc, cache_get = argon.cache_get, cache_put = argon.cache_put;

const ZONE_RGB = { lan: '144, 240, 144', wan: '240, 144, 144' };
const PROTO_NAME = { static: 'Static address', dhcp: 'DHCP client', dhcpv6: 'DHCPv6 client', ppp: 'PPP', pppoe: 'PPPoE', none: 'Unmanaged' };
const DOCKER_ST = {
	running: ['Running'], starting: ['Starting', '#d29922'], unhealthy: ['Unhealthy', '#e5534b'],
	restarting: ['Restarting', '#d29922'], paused: ['Paused', '#8b949e'], stopped: ['Not Running', '#e5534b']
};
const MOUNT_SKIP = { '/': 1, '/rom': 1, '/tmp': 1, '/dev': 1, '/overlay': 1 };

let static_info = null, uci_cache = null, uci_mtime = null, ports_cache = null, ports_mtime = null;

const sig_of = s => sprintf('%08x', hash(`${s ?? ''}`));
const strip_vlan = d => { const i = index(d, '.'); return i > 0 ? substr(d, 0, i) : d; };
const as_list = v => type(v) == 'array' ? v : (v ? filter(split(v, ' '), length) : []);

function fmt_unit(n, base, units, prec) {
	if (n == null) return '?';
	let u = 0, v = +n;
	while (v >= base && u < length(units) - 1) { v /= base; u++; }
	return u == 0 ? sprintf('%d %s', v, units[0]) : sprintf(`%.${prec}f %s`, v, units[u]);
}

const fmt_iec = (n, p) => fmt_unit(n, 1024.0, ['B', 'KiB', 'MiB', 'GiB', 'TiB', 'PiB'], p ?? 2);
const fmt_si = (n, suf) => fmt_unit(n ?? 0, 1000.0, [suf, 'k' + suf, 'M' + suf, 'G' + suf, 'T' + suf], 2);

function fmt_dur(sec) {
	sec = int(sec ?? 0);
	const d = int(sec / 86400), h = int((sec % 86400) / 3600), m = int((sec % 3600) / 60), s = sec % 60;
	return d ? `${d}d ${h}h ${m}m ${s}s` : h ? `${h}h ${m}m ${s}s` : m ? `${m}m ${s}s` : `${s}s`;
}

function fmt_date(epoch, lang) {
	const t = localtime(epoch), g = gmtime(epoch);
	if (!t || !g) return '?';
	if (substr(lang ?? '', 0, 2) != 'zh')
		return sprintf('%04d-%02d-%02d %02d:%02d:%02d', t.year, t.mon, t.mday, t.hour, t.min, t.sec);
	const dd = t.yday == g.yday ? 0 : (t.year > g.year || (t.year == g.year && t.yday > g.yday)) ? 1 : -1;
	const off = dd * 1440 + (t.hour - g.hour) * 60 + (t.min - g.min), am = off < 0 ? -off : off;
	const tz = !off ? 'UTC' : (am % 60) ? sprintf('GMT%+d:%02d', int(off / 60), am % 60) : sprintf('GMT%+d', off / 60);
	return sprintf('%d年%d月%d日 %s %02d:%02d:%02d', t.year, t.mon, t.mday, tz, t.hour, t.min, t.sec);
}

function pbar_pair(val, max_v, is_bytes) {
	const vn = +val || 0, mn = +max_v || 100, pc = mn > 0 ? min(max(int(vn * 100 / mn), 0), 100) : 0;
	const fv = is_bytes ? fmt_iec(vn, 2) : `${vn}`, fm = is_bytes ? fmt_iec(mn, 2) : `${mn}`;
	return [ `${fv} / ${fm} (${pc}%)`, sprintf('%.2f%%', pc) ];
}

const pbar_html = (pair, key) => `<div class="cbi-progressbar"${key ? ` data-pbar="${key}"` : ''} title="${esc(pair[0])}"><div style="width:${pair[1]}"></div></div>`;

function kv_table(rows, raw_val) {
	let h = '<table class="table">';
	for (let r in rows)
		h += `<tr class="tr"><td class="td left" width="33%">${esc(r[0])}</td><td class="td left">${raw_val ? r[1] : esc(r[1])}</td></tr>`;
	return h + '</table>';
}

const item_list = pairs => '<span>' + join('', map(pairs, p => `<span class="nowrap"><strong>${p[0]}: </strong>${p[1]}</span><br>`)) + '</span>';

function card(title, body, hide_lbl, sec_key, hidden) {
	return `<div class="cbi-section fade-in" data-sec="${esc(title)}"${sec_key == 'dhc' ? ' id="sec-dhc"' : ''}${hidden ? ' style="display:none"' : ''}><div class="cbi-title"><h3>${esc(title)}<span class="label" data-style="inactive">${hide_lbl}</span></h3></div><div${sec_key ? ` data-sec-b="${sec_key}"` : ''}>${body}</div></div>`;
}

function get_static() {
	if (static_info) return static_info;
	const osr = readfile('/etc/os-release') ?? '';
	const target = match(osr, /OPENWRT_BOARD=['"]?([^'"\n]+)/)?.[1] ?? '';
	const desc = match(osr, /OPENWRT_RELEASE=['"]?([^'"\n]+)/)?.[1] ?? '';
	const upstream = trim(match(readfile('/etc/banner') ?? '', /(OpenWrt [0-9][^·\n]+)/)?.[1] ?? '');
	const model = (trim(readfile('/tmp/sysinfo/model') ?? readfile('/proc/device-tree/model') ?? '')
		|| match(readfile('/etc/board.json') ?? '', /"model"\s*:\s*\{[^}]*"name"\s*:\s*"([^"]+)"/s)?.[1]
		|| '?') + (readfile('/etc/bench.log') || '');
	const kernel = trim(readfile('/proc/sys/kernel/osrelease') ?? '');
	const cpu_raw = readfile('/proc/cpuinfo') ?? '';
	const cpu_model = match(cpu_raw, /model name\s*:\s*([^\n]+)/)?.[1] ?? '?';
	const core_ids = {};
	let threads = 0, temp_path = null;
	for (let l in split(cpu_raw, '\n')) {
		if (substr(l, 0, 9) == 'processor') threads++;
		else if (substr(l, 0, 7) == 'core id') core_ids[trim(substr(l, index(l, ':') + 1))] = 1;
	}
	const want = index(cpu_raw, 'GenuineIntel') >= 0 ? 'coretemp' : index(cpu_raw, 'AuthenticAMD') >= 0 ? 'k10temp' : null;
	if (want) {
		for (let h in glob('/sys/class/hwmon/hwmon*')) {
			if (trim(readfile(`${h}/name`) ?? '') != want) continue;
			for (let tf in glob(`${h}/temp*_input`)) {
				const lbl = trim(readfile(replace(tf, '_input', '_label')) ?? '');
				if (substr(lbl, 0, 11) == 'Package id ' || substr(lbl, 0, 5) == 'Core ' || lbl == 'Tctl' || lbl == 'Tdie') { temp_path = tf; break; }
			}
			temp_path ??= access(`${h}/temp1_input`) ? `${h}/temp1_input` : null;
			if (temp_path) break;
		}
	}
	static_info = {
		target, model, kernel, cpu_model, temp_path,
		firmware: upstream ? `${desc} / ${upstream}` : desc,
		cpu_cores: `${length(keys(core_ids)) || threads}C ${threads}T`,
		ports_table: index(readfile('/www/luci-static/resources/view/status/include/29_ports.js') ?? '', 'No port information available') >= 0,
		has_docker: access('/usr/share/rpcd/ucode/luci.docker') == true,
		has_odhcp6c: access('/usr/sbin/odhcp6c') == true
	};
	return static_info;
}

function get_ports(ubus) {
	const mt = `${stat('/etc/config')?.mtime ?? 0}`;
	if (ports_cache && ports_mtime == mt) return ports_cache;
	const name = `ports-${mt}`, hit = cache_get(name);
	if (hit) { ports_mtime = mt; return (ports_cache = split(hit, '\n')); }
	let devs = map(filter(ubus?.call('luci', 'getBuiltinEthernetPorts')?.result || [], p => p?.device), p => p.device);
	const ok = length(devs) > 0;
	if (!ok) devs = filter(lsdir('/sys/class/net') || [], n => match(n, /^eth[0-9]+$/));
	sort(devs, (a, b) => length(a) - length(b) || (a < b ? -1 : a > b ? 1 : 0));
	if (ok) { cache_put(name, join('\n', devs), 'ports-'); ports_mtime = mt; ports_cache = devs; }
	return devs;
}

function get_uci_maps(uci, ubus, sid) {
	const mt = `${stat('/etc/config')?.mtime ?? 0}`;
	if (!uci_cache || uci_mtime != mt) {
		const c = uci ?? cursor();
		const br_ports = {}, port_nets = {}, net_zone = {}, smacs = {};
		let domain = '';
		const net_uci = c.get_all('network') || {};
		const lan_dev = net_uci.lan?.device || 'br-lan';
		for (let k, s in net_uci)
			if (s['.type'] == 'device' && s.type == 'bridge' && s.name)
				br_ports[s.name] = as_list(s.ports);
		for (let k, s in net_uci) {
			if (s['.type'] != 'interface' || !s.device || substr(s.device, 0, 1) == '@') continue;
			const d = s.device;
			for (let pd in (br_ports[d] || [strip_vlan(d)])) {
				const bd = strip_vlan(pd);
				port_nets[bd] ??= [];
				push(port_nets[bd], { name: k, dev: d, is_br: br_ports[d] != null, is_vlan: index(d, '.') >= 0 });
			}
		}
		for (let k, s in (c.get_all('firewall') || {}))
			if (s['.type'] == 'zone' && s.name)
				for (let nn in as_list(s.network)) net_zone[nn] = s.name;
		for (let k, s in (c.get_all('dhcp') || {})) {
			if (s['.type'] == 'dnsmasq' && s.domain) domain = s.domain;
			if (s['.type'] == 'host' && s.mac)
				for (let mc in as_list(s.mac)) smacs[lc(mc)] = 1;
		}
		uci_mtime = mt;
		uci_cache = { port_nets, net_zone, smacs, domain, lan_dev };
	}
	if (!ubus || !sid) return uci_cache;
	if ((stat(`/var/run/rpcd/uci-${sid}/dhcp`)?.size ?? 0) <= 0 && (stat('/tmp/.uci/dhcp')?.size ?? 0) <= 0)
		return uci_cache;
	const smacs = { ...uci_cache.smacs };
	for (let k, s in (ubus.call('uci', 'get', { ubus_rpc_session: sid, config: 'dhcp', type: 'host' })?.values || {}))
		if (s?.mac)
			for (let mc in as_list(s.mac)) smacs[lc(mc)] = 1;
	return { ...uci_cache, smacs };
}

function collect_snapshot(env) {
	const st = get_static(), umap = get_uci_maps(env.uci, env.ubus, env.ctx?.authsession);
	const ubus = env.ubus, _ = env._, lang = env.dispatcher.lang;
	const texts = {}, bars = {};

	let freq = null, temp = null;
	const freq_khz = trim(readfile('/sys/devices/system/cpu/cpu0/cpufreq/scaling_cur_freq') ?? '');
	if (length(freq_khz) && +freq_khz > 0) freq = sprintf('%.0fMHz', +freq_khz / 1000.0);
	if (st.temp_path) {
		const raw = trim(readfile(st.temp_path) ?? '');
		if (length(raw)) temp = sprintf('%.1f°C', +raw / 1000.0);
	}
	const suf = (freq && temp) ? ` (${freq}, ${temp})` : freq ? ` (${freq})` : temp ? ` (${temp})` : '';
	const up = +(split(readfile('/proc/uptime') ?? '0', ' ')[0] || 0);
	const ld = split(readfile('/proc/loadavg') ?? '0 0 0', ' ');
	texts.arch = `${st.cpu_model} x ${st.cpu_cores}${suf}`;
	texts.time = fmt_date(time(), lang);
	texts.up = fmt_dur(up);
	texts.load = sprintf('%.2f, %.2f, %.2f', +(ld[0] || 0), +(ld[1] || 0), +(ld[2] || 0));
	texts.cpu = ubus.call('luci', 'getCPUUsage')?.cpuusage ?? '0%';

	const m = {};
	for (let l in split(readfile('/proc/meminfo') ?? '', '\n')) {
		const i = index(l, ':');
		if (i > 0) m[substr(l, 0, i)] = int(substr(l, i + 1)) * 1024;
	}
	const tot = m.MemTotal || 0, avail = m.MemAvailable ?? ((m.MemFree || 0) + (m.Buffers || 0));
	bars.mem_a = pbar_pair(avail, tot, true);
	bars.mem_u = pbar_pair(tot > (m.MemFree || 0) ? tot - (m.MemFree || 0) : 0, tot, true);
	if (m.Buffers) bars.mem_b = pbar_pair(m.Buffers, tot, true);
	if (m.Cached) bars.mem_c = pbar_pair(m.Cached, tot, true);
	if ((m.SwapTotal || 0) > 0) bars.mem_s = pbar_pair(m.SwapFree || 0, m.SwapTotal, true);

	const sto_rows = [], seen = {};
	const add_sto = (lbl, p, bdev) => {
		const dev_id = stat(p)?.dev, k = dev_id != null ? `d:${dev_id}` : `p:${p}`;
		if (seen[k] || (bdev && seen[`b:${bdev}`])) return;
		const s = statvfs(p);
		if (s && s.blocks > 0) {
			seen[k] = 1;
			if (bdev) seen[`b:${bdev}`] = 1;
			const key = `sto_${length(sto_rows)}`, pr = pbar_pair((s.blocks - s.bfree) * s.bsize, s.blocks * s.bsize, true);
			bars[key] = pr;
			push(sto_rows, [lbl, key, pr]);
		}
	};
	add_sto(_('Disk space'), '/', null);
	add_sto(_('Temp space'), '/tmp', null);
	for (let l in split(readfile('/proc/mounts') ?? '', '\n')) {
		const f = split(l, ' ');
		if (length(f) >= 3 && substr(f[0], 0, 1) == '/' && !MOUNT_SKIP[f[1]])
			add_sto(`${f[0]} (${f[1]})`, f[1], f[0]);
	}
	const ss = sig_of(join('|', map(sto_rows, r => r[0])));

	const port_devs = get_ports(ubus);
	const ifaces = ubus.call('network.interface', 'dump')?.interface ?? [], by_name = {};
	for (let i in ifaces) by_name[i.interface] = i;

	const nd = {};
	if (!st.ports_table) {
		for (let l in split(readfile('/proc/net/dev') ?? '', '\n')) {
			const i = index(l, ':'), d = i > 0 ? trim(substr(l, 0, i)) : '';
			if (index(port_devs, d) >= 0)
				nd[d] = map(filter(split(substr(l, i + 1), ' '), length), x => +x);
		}
	}
	const pt = {}, pb = {}, ports = [];
	for (let dev in port_devs) {
		const carrier = trim(readfile(`/sys/class/net/${dev}/carrier`) ?? '0') == '1';
		const speed = +(trim(readfile(`/sys/class/net/${dev}/speed`) ?? '-1'));
		const duplex = trim(readfile(`/sys/class/net/${dev}/duplex`) ?? '');
		if (st.ports_table) {
			const row = [
				carrier ? _('Connected') : _('No link'),
				(carrier && speed > 0) ? `${speed} Mb/s` : '-',
				(!carrier || !duplex) ? '-' : duplex == 'full' ? _('Full Duplex') : duplex == 'half' ? _('Half Duplex') : duplex
			];
			pt[dev] = row;
			push(ports, { dev, row });
		} else {
			const s = nd[dev] || [0,0,0,0,0,0,0,0,0,0,0,0,0,0];
			let sp_t = carrier ? _('Connected') : _('no link'), sp_ti = '';
			if (carrier && speed > 0 && duplex) {
				const dh = duplex == 'half' ? '\u202f(H)' : '';
				sp_t = speed < 1000 ? `${speed}\u202fM${dh}` : `${sprintf('%g', speed / 1000.0)}\u202fGbE${dh}`;
				sp_ti = sprintf(_('Speed: %d Mbit/s, Duplex: %s'), speed, duplex);
			}
			const tv = [fmt_iec(s[0],2),fmt_si(s[1],'Pkts.'),fmt_si(s[7],'Pkts.'),fmt_si(s[2],'Pkts.'),fmt_si(s[3],'Pkts.'),fmt_iec(s[8],2),fmt_si(s[9],'Pkts.'),fmt_si(s[10],'Pkts.'),fmt_si(s[11],'Pkts.'),`${s[13]}`];
			const info = [carrier ? 1 : 0, sp_t, sp_ti, fmt_iec(s[8], 1), fmt_iec(s[0], 1), tv];
			pb[dev] = info;
			push(ports, { dev, carrier, info });
		}
	}

	let doc_up = false, doc_rows = [], ds = 'none';
	if (st.has_docker) {
		const data = ubus.call('luci.docker', 'status') || {};
		doc_up = data.running === true;
		const list = doc_up && type(data.containers) == 'array' ? sort(data.containers, (a, b) => a.name < b.name ? -1 : a.name > b.name ? 1 : 0) : [];
		doc_rows = map(list, c => {
			const sp = DOCKER_ST[c.state] || DOCKER_ST.stopped;
			return [c.name, c.image || '', _(sp[0]), sp[1] || '', c.status || '', c.cpu != null ? sprintf('%.1f%%', c.cpu) : '-', c.memory != null ? fmt_iec(c.memory, 1) : '-'];
		});
		ds = sig_of(`${doc_up}:${join('|', map(doc_rows, r => `${r[0]}:${r[1]}`))}`);
	}

	const wan4 = [], wan6 = [], s4 = {}, s6 = {}, odhcp6c = {}, wu = {};
	for (let ifc in ifaces) {
		for (let r in (ifc.route || [])) {
			if (r.target == '0.0.0.0' && r.mask == 0 && !s4[ifc.interface]) { s4[ifc.interface] = 1; push(wan4, ifc); }
			if (r.target == '::' && r.mask == 0 && !s6[ifc.interface]) { s6[ifc.interface] = 1; push(wan6, ifc); }
		}
	}
	if (st.has_odhcp6c) for (let ifc in wan6) {
		const dev = ifc.proto == 'dhcpv6' ? (ifc.l3_device || ifc.device) : null;
		if (dev) { const m = ubus.call(`odhcp6c.${dev}`, 'get_statistics'); if (m) odhcp6c[dev] = m; }
	}
	const wsig_parts = [];
	for (let pair in [ ...map(wan4, w => [w, false]), ...map(wan6, w => [w, true]) ]) {
		const ifc = pair[0], v6 = pair[1], k = `${v6 ? '6' : '4'}:${ifc.interface}`;
		if (ifc.uptime > 0) wu[k] = fmt_dur(ifc.uptime);
		const addrs = join(',', map((v6 ? ifc['ipv6-address'] : ifc['ipv4-address']) || [], a => `${a.address}/${a.mask}`));
		const pfx = v6 ? join(',', map(ifc['ipv6-prefix'] || [], p => `${p.address}/${p.mask}`)) : '';
		push(wsig_parts, `${k}:${ifc.proto}:${ifc.l3_device || ifc.device}:${addrs}:${pfx}:${ifc.uptime > 0 ? 1 : 0}`);
	}
	const ws = sig_of(join('|', wsig_parts));

	const ct_cnt = trim(readfile('/proc/sys/net/netfilter/nf_conntrack_count') ?? '');
	const ct_max = trim(readfile('/proc/sys/net/netfilter/nf_conntrack_max') ?? '');
	if (length(ct_max)) bars.net_ct = pbar_pair(ct_cnt, ct_max, false);
	let online = 0, ldev = ` ${umap.lan_dev}`, llen = length(ldev);
	for (let l in split(readfile('/proc/net/arp') ?? '', '\n'))
		if (index(l, ' 0x2 ') >= 0 && substr(l, -llen) == ldev) online++;
	texts.online = `${online}`;

	const dhc_rows = [], le = {}, lsig_parts = [];
	const raw_leases = trim(readfile('/tmp/dhcp.leases') ?? '');
	if (length(raw_leases)) {
		const now = time();
		for (let l in split(raw_leases, '\n')) {
			const f = split(l, ' ');
			if (length(f) < 4) continue;
			const exp = +f[0] ? (+f[0] - now) : false, mac = uc(f[1]), ml = lc(mac), host = f[3] == '*' ? '' : f[3];
			const disp = host ? (length(umap.domain) ? `${host} (${host}.${umap.domain})` : host) : '-';
			const rem = exp === false ? _('unlimited') : exp <= 0 ? _('expired') : fmt_dur(exp);
			const resv = umap.smacs[ml] ? 1 : 0;
			le[ml] = rem;
			push(dhc_rows, [disp, f[2], mac, ml, host, rem, exp === false || exp <= 0, resv]);
			push(lsig_parts, `${ml}:${f[2]}:${disp}:${resv}`);
		}
	}
	const ls = sig_of(join('|', lsig_parts));

	return {
		st, umap, by_name, texts, bars, sto_rows, ports, pt, pb,
		doc_up, doc_rows, wan4, wan6, odhcp6c, wu, ct_max,
		dhc_rows, le, ss, ds, ws, ls
	};
}

const render_sto_body = sto_rows => kv_table(map(sto_rows, r => [r[0], pbar_html(r[2], r[1])]), true);

function render_ports_body(snap, env) {
	const st = snap.st, _ = env._, N_ = env.N_, resource = env.resource, umap = snap.umap, by_name = snap.by_name;
	if (st.ports_table) {
		let h = `<table class="table" style="table-layout:fixed"><tr class="tr table-titles"><th class="th">${esc(_('Port'))}</th><th class="th">${esc(_('Status'))}</th><th class="th">${esc(_('Speed'))}</th><th class="th">${esc(_('Duplex'))}</th></tr>`;
		if (!length(snap.ports)) return h + `<tr class="tr placeholder"><td class="td" colspan="4"><em>${esc(_('No port information available'))}</em></td></tr></table>`;
		for (let i = 0; i < length(snap.ports); i++) {
			const p = snap.ports[i], r = p.row;
			h += `<tr class="tr cbi-rowstyle-${(i % 2) + 1}" data-port="${esc(p.dev)}"><td class="td" data-title="${esc(_('Port'))}">${esc(p.dev)}</td><td class="td" data-title="${esc(_('Status'))}" data-pk="st">${esc(r[0])}</td><td class="td" data-title="${esc(_('Speed'))}" data-pk="sp">${esc(r[1])}</td><td class="td" data-title="${esc(_('Duplex'))}" data-pk="dp">${esc(r[2])}</td></tr>`;
		}
		return h + '</table>';
	}
	const sl = map(['Received bytes','Received packets','Received multicast','Receive errors','Receive dropped','Transmitted bytes','Transmitted packets','Transmit errors','Transmit dropped','Collisions seen'], k => esc(_(k)));
	let h = '<div class="ports-grid">';
	for (let p in snap.ports) {
		const info = p.info, tv = info[5], sp_a = length(info[2]) ? ` title="${esc(info[2])}"` : '';
		const nets = umap.port_nets[p.dev] || [], zseen = {}, zones = [];
		for (let n in nets) { const zn = umap.net_zone[n.name] || ''; if (!zseen[zn]) { zseen[zn] = 1; push(zones, zn); } }
		if (!length(zones)) push(zones, '');
		const zbars = join('', map(zones, zn => `<div class="zonebadge" style="cursor:help;flex:1;height:3px;--zone-color-rgb:${ZONE_RGB[zn] || '238, 238, 238'};background-color:rgb(var(--zone-color-rgb))"></div>`));
		let ntip = length(nets) ? esc(N_(length(nets), 'Part of network:', 'Part of networks:')) : esc(_('Port is not part of any network'));
		for (let n in nets) {
			const zn = umap.net_zone[n.name], rgb = ZONE_RGB[zn] || '238, 238, 238';
			const ic = (n.is_br ? 'bridge' : n.is_vlan ? 'vlan' : 'ethernet') + (by_name[n.name]?.up ? '' : '_disabled');
			ntip += `<br><span class="ifacebadge" style="margin:.125em 0"><span class="zonebadge" title="${esc(zn ? sprintf(_('Part of zone %q'), zn) : _('No zone assigned'))}" style="--zone-color-rgb:${rgb};background-color:rgb(var(--zone-color-rgb))">\u202f</span>\u202f${esc(n.name)}: <img title="${esc(n.dev)}" src="${resource}/icons/${ic}.svg"></span>`;
		}
		const tpairs = [];
		for (let idx = 0; idx < 10; idx++) push(tpairs, [sl[idx], `<span data-pt="${idx}">${esc(tv[idx])}</span>`]);
		h += `<div class="ifacebox" data-port="${esc(p.dev)}" style="margin:.25em;width:100px"><div class="ifacebox-head" style="font-weight:bold">${esc(p.dev)}</div><div class="ifacebox-body"><img data-pk="ic" src="${resource}/icons/port_${p.carrier ? 'up' : 'down'}.svg"><br><span data-pk="sp"${sp_a}>${esc(info[1])}</span></div><div class="ifacebox-head cbi-tooltip-container" data-pk="zb" style="display:flex;opacity:${p.carrier ? 1 : 0.25}">${zbars}<span class="cbi-tooltip left">${ntip}</span></div><div class="ifacebox-body"><div class="cbi-tooltip-container" style="text-align:left;font-size:80%">\u25b2\u202f<span data-pk="tx">${esc(info[3])}</span><br>\u25bc\u202f<span data-pk="rx">${esc(info[4])}</span><span class="cbi-tooltip">${item_list(tpairs)}</span></div></div></div>`;
	}
	return h + '</div>';
}

function render_doc_body(snap, _) {
	let h = `<table class="table" style="table-layout:fixed"><tr class="tr table-titles"><th class="th">${esc(_('Name'))}</th><th class="th">${esc(_('Status'))}</th><th class="th">CPU</th><th class="th">${esc(_('Memory'))}</th></tr>`;
	if (!length(snap.doc_rows)) {
		const empty = snap.doc_up ? `<em>${esc(_('No information available'))}</em>` : `<span style="color:#e5534b;font-weight:bold">${esc(_('Not Running'))}</span>`;
		return h + `<tr class="tr placeholder"><td class="td" colspan="4">${empty}</td></tr></table>`;
	}
	for (let i = 0; i < length(snap.doc_rows); i++) {
		const r = snap.doc_rows[i], nm = length(r[1]) ? `<span title="${esc(r[1])}">${esc(r[0])}</span>` : esc(r[0]);
		const st_a = (length(r[4]) ? ` title="${esc(r[4])}"` : '') + (length(r[3]) ? ` style="color:${r[3]};font-weight:bold"` : '');
		h += `<tr class="tr cbi-rowstyle-${(i % 2) + 1}" data-cname="${esc(r[0])}"><td class="td" data-title="${esc(_('Name'))}">${nm}</td><td class="td" data-title="${esc(_('Status'))}"><span data-dk="st"${st_a}>${esc(r[2])}</span></td><td class="td" data-title="CPU" data-dk="cpu">${esc(r[5])}</td><td class="td" data-title="${esc(_('Memory'))}" data-dk="mem">${esc(r[6])}</td></tr>`;
	}
	return h + '</table>';
}

function render_wan_boxes(snap, env) {
	const _ = env._, resource = env.resource, odhcp6c = snap.odhcp6c;
	const box = (ifc, v6) => {
		const dev = ifc.l3_device || ifc.device || '', wk = `${v6 ? '6' : '4'}:${ifc.interface}`;
		const items = [[esc(_('Protocol')), esc(PROTO_NAME[ifc.proto] ? _(PROTO_NAME[ifc.proto]) : (ifc.proto || _('Not connected')))]];
		if (v6) for (let p in (ifc['ipv6-prefix'] || [])) push(items, [esc(_('Prefix Delegated')), esc(`${p.address}/${p.mask}`)]);
		for (let a in (v6 ? (ifc['ipv6-address'] || []) : (ifc['ipv4-address'] || []))) push(items, [esc(_('Address')), esc(`${a.address}/${a.mask}`)]);
		let gw = v6 ? '::' : '0.0.0.0';
		for (let r in (ifc.route || [])) if (r.target == gw && r.mask == 0 && r.nexthop) { gw = r.nexthop; break; }
		push(items, [esc(_('Gateway')), esc(gw)]);
		for (let d in filter(ifc['dns-server'] || [], x => v6 ? index(x, ':') >= 0 : index(x, ':') < 0)) push(items, [esc(_('DNS')), esc(d)]);
		if (ifc.uptime > 0) push(items, [esc(_('Connected')), `<span data-wan-up="${esc(wk)}">${esc(fmt_dur(ifc.uptime))}</span>`]);
		if (v6 && ifc.proto == 'dhcpv6' && odhcp6c[dev]) {
			const tp = []; for (let k, v in odhcp6c[dev]) push(tp, [esc(replace(k, 'dhcp_', 'DHCPv6 ')), `${v} pkts`]);
			push(items, [esc(_('DHCPv6 Statistics')), `<span class="cbi-tooltip-container">📊<span class="cbi-tooltip">${item_list(tp)}</span></span>`]);
		}
		const tun = substr(dev,0,6)=='pppoe-' || substr(dev,0,4)=='ppp-' || substr(dev,0,2)=='wg' || substr(dev,0,3)=='tun' || substr(dev,0,3)=='tap';
		const br = !tun && length(dev) && access(`/sys/class/net/${dev}/bridge`) == true;
		const ic = tun ? 'tunnel' : br ? 'bridge' : index(dev, '.') >= 0 ? 'vlan' : dev ? 'ethernet' : 'ethernet_disabled';
		const dlbl = `${tun ? _('Tunnel Interface') : br ? _('Bridge') : _('Ethernet Adapter')}: "${dev}"`;
		const mac = !tun && dev ? uc(trim(readfile(`/sys/class/net/${dev}/address`) ?? '')) : '';
		const ditems = [[esc(_('Device')), esc(dlbl)]];
		if (length(mac) && mac != '00:00:00:00:00:00') push(ditems, [esc(_('MAC address')), esc(mac)]);
		return `<div class="ifacebox"><div class="ifacebox-head center ${length(dev) && ifc.proto != 'none' ? 'active' : ''}"><strong>${esc(v6 ? _('IPv6 Upstream') : _('IPv4 Upstream'))}</strong></div><div class="ifacebox-body left">${item_list(items)}<div><span class="ifacebadge"><img src="${resource}/icons/${ic}.svg" title="">${item_list(ditems)}</span></div></div></div>`;
	};
	return join('', map(snap.wan4, w => box(w, false))) + join('', map(snap.wan6, w => box(w, true)));
}

function render_dhc_body(snap, readonly, _) {
	if (!length(snap.dhc_rows)) return '';
	const rtip = esc(_('Reserve a specific IP address for this device')), rlbl = esc(_('Reserve IP'));
	const cols = [esc(_('Hostname')), esc(_('IPv4 address')), esc(_('MAC address')), 'DUID', esc(_('IAID')), esc(_('Remaining time'))];
	let h = `<h3>${esc(_('Active DHCPv4 Leases'))}</h3><table id="status_leases" class="table leases"><tr class="tr table-titles">`;
	for (let c in cols) h += `<th class="th">${c}</th>`;
	if (!readonly) h += `<th class="th cbi-section-actions">${esc(_('Static Lease'))}</th>`;
	h += '</tr>';
	for (let i = 0; i < length(snap.dhc_rows); i++) {
		const r = snap.dhc_rows[i];
		h += `<tr class="tr cbi-rowstyle-${(i % 2) + 1}"><td class="td" data-title="${cols[0]}">${esc(r[0])}</td><td class="td" data-title="${cols[1]}">${esc(r[1])}</td><td class="td" data-title="${cols[2]}">${esc(r[2])}</td><td class="td" data-title="DUID">-</td><td class="td" data-title="${cols[4]}">-</td><td class="td" data-title="${cols[5]}" data-lease-exp="${esc(r[3])}">${r[6] ? `<em>${esc(r[5])}</em>` : esc(r[5])}</td>`;
		if (!readonly)
			h += `<td class="td cbi-section-actions" data-title="${esc(_('Static Lease'))}"><button class="cbi-button cbi-button-apply" data-reserve-mac="${esc(r[3])}" data-reserve-ip="${esc(r[1])}" data-reserve-host="${esc(r[4])}" data-tooltip="${rtip}"${r[7] ? ' disabled' : ''}>${rlbl}</button></td>`;
		h += '</tr>';
	}
	return h + '</table>';
}

function render_cards(snap, env) {
	const st = snap.st, _ = env._, hide = esc(_('Hide')), readonly = env.dispatched?.readonly == true;
	const sys_html = card(_('System'), kv_table([
		[_('Hostname'), esc(argon.get_hostname())],
		[_('Model'), esc(st.model)],
		[_('Architecture'), `<span data-k="arch">${esc(snap.texts.arch)}</span>`],
		[_('Target Platform'), esc(st.target)],
		[_('Firmware Version'), esc(st.firmware)],
		[_('Kernel Version'), esc(st.kernel)],
		[_('Local Time'), `<span data-k="time">${esc(snap.texts.time)}</span>`],
		[_('Uptime'), `<span data-k="up">${esc(snap.texts.up)}</span>`],
		[_('Load Average'), `<span data-k="load">${esc(snap.texts.load)}</span>`],
		[_('CPU usage (%)'), `<span data-k="cpu">${esc(snap.texts.cpu)}</span>`]
	], true), hide, null, false);

	const mkeys = [];
	for (let p in [['Total Available','mem_a'],['Used','mem_u'],['Buffered','mem_b'],['Cached','mem_c'],['Swap free','mem_s']])
		if (snap.bars[p[1]]) push(mkeys, [_(p[0]), pbar_html(snap.bars[p[1]], p[1])]);

	return join('', [
		sys_html,
		card(_('Memory'), kv_table(mkeys, true), hide, null, false),
		card(_('Storage'), render_sto_body(snap.sto_rows), hide, 'sto', false),
		card(_('Port status'), render_ports_body(snap, env), hide, 'prt', false),
		st.has_docker ? card(_('Container status'), render_doc_body(snap, _), hide, 'doc', false) : '',
		card(_('Network'), `<div class="network-status-table" data-sec-b="wan">${render_wan_boxes(snap, env)}</div>` + kv_table([[_('Active Connections'), length(snap.ct_max) ? pbar_html(snap.bars.net_ct, 'net_ct') : '?'], [_('Online Users'), `<span data-k="online">${esc(snap.texts.online)}</span>`]], true), hide, null, false),
		card(_('DHCP Leases'), render_dhc_body(snap, readonly, _), hide, 'dhc', !length(snap.dhc_rows))
	]);
}

function render_delta(snap, env) {
	const http = env.http, _ = env._, readonly = env.dispatched?.readonly == true, sh = {};
	if (http.formvalue('ss') != snap.ss) sh.sto = render_sto_body(snap.sto_rows);
	if (http.formvalue('ws') != snap.ws) sh.wan = render_wan_boxes(snap, env);
	if (http.formvalue('ls') != snap.ls) sh.dhc = render_dhc_body(snap, readonly, _);
	const out = { t: snap.texts, b: snap.bars, wu: snap.wu, le: snap.le, sig: { ss: snap.ss, ds: snap.ds, ws: snap.ws, ls: snap.ls } };
	if (snap.st.ports_table) out.pt = snap.pt; else out.pb = snap.pb;
	if (snap.st.has_docker) {
		if (http.formvalue('ds') == snap.ds) out.dc = map(snap.doc_rows, r => [r[0], r[2], r[3], r[4], r[5], r[6]]);
		else sh.doc = render_doc_body(snap, _);
	}
	if (length(keys(sh))) out.sh = sh;
	return sprintf('%.0J', out);
}

function render(env) {
	const http = env.http, ctx = env.ctx, dp = env.dispatcher, _ = env._;
	const snap = collect_snapshot(env);
	if (http.formvalue('partial') == '1') {
		http.header('Cache-Control', 'no-store');
		http.prepare_content('application/json; charset=UTF-8');
		return render_delta(snap, env);
	}

	const poll_sec = +env.config.main.pollinterval || 5;
	const js_cfg = replace(sprintf(
		'SH=%J,HI=%J,SID=%J,UBUS=%J,PURL=%J,RES=%J,SIG=%J',
		_('Show'), _('Hide'), ctx.authsession, env.config.main.ubuspath || '/ubus/',
		dp.build_url('admin/status/overview') + '?partial=1',
		env.resource,
		{ ss: snap.ss, ds: snap.ds, ws: snap.ws, ls: snap.ls }
	), '</', '<\\/');

	const script = `(()=>{
const V=document.getElementById('view'),${js_cfg};let G=SIG;
const setT=(e,v)=>{if(e&&e.textContent!==v)e.textContent=v;};
const sync=()=>V.querySelectorAll('.cbi-section[data-sec]').forEach(s=>{
	if(s.id==='sec-dhc'&&!s.querySelector('table'))return;
	const h=localStorage.getItem(s.dataset.sec)==='hide',b=s.querySelector('.cbi-title .label'),c=s.children[1];
	if(!h&&!c.style.display)return;
	if(b){b.className=h?'label notice':'label';b.dataset.style=h?'active':'inactive';setT(b,h?SH:HI);}
	if(c)c.style.display=h?'none':'';
});
sync();
const patch=d=>{
	if(!d)return;
	if(d.sh)for(const[k,h]of Object.entries(d.sh)){const c=V.querySelector('[data-sec-b="'+k+'"]');if(c)c.innerHTML=h;if(k==='dhc'){const s=document.getElementById('sec-dhc');if(s)s.style.display=h?'':'none';}}
	for(const[k,v]of Object.entries(d.t||{}))setT(V.querySelector('[data-k="'+k+'"]'),v);
	for(const[k,v]of Object.entries(d.b||{})){const e=V.querySelector('[data-pbar="'+k+'"]');if(e){if(e.title!==v[0])e.title=v[0];const f=e.firstElementChild;if(f&&f.style.width!==v[1])f.style.width=v[1];}}
	for(const[dev,r]of Object.entries(d.pt||{})){const tr=V.querySelector('[data-port="'+CSS.escape(dev)+'"]');if(tr){setT(tr.querySelector('[data-pk="st"]'),r[0]);setT(tr.querySelector('[data-pk="sp"]'),r[1]);setT(tr.querySelector('[data-pk="dp"]'),r[2]);}}
	for(const[dev,p]of Object.entries(d.pb||{})){
		const bx=V.querySelector('[data-port="'+CSS.escape(dev)+'"]');if(!bx)continue;
		const ic=bx.querySelector('[data-pk="ic"]'),w=RES+'/icons/port_'+(p[0]?'up':'down')+'.svg';if(ic&&!ic.src.endsWith(w))ic.src=w;
		const sp=bx.querySelector('[data-pk="sp"]');if(sp){setT(sp,p[1]);p[2]?sp.title=p[2]:sp.removeAttribute('title');}
		const zb=bx.querySelector('[data-pk="zb"]');if(zb)zb.style.opacity=p[0]?'1':'0.25';
		setT(bx.querySelector('[data-pk="tx"]'),p[3]);setT(bx.querySelector('[data-pk="rx"]'),p[4]);
		p[5]?.forEach((v,i)=>setT(bx.querySelector('[data-pt="'+i+'"]'),v));
	}
	for(const c of(d.dc||[])){const tr=V.querySelector('[data-cname="'+CSS.escape(c[0])+'"]');if(!tr)continue;const st=tr.querySelector('[data-dk="st"]');if(st){setT(st,c[1]);st.style.color=c[2]||'';st.style.fontWeight=c[2]?'bold':'';c[3]?st.title=c[3]:st.removeAttribute('title');}setT(tr.querySelector('[data-dk="cpu"]'),c[4]);setT(tr.querySelector('[data-dk="mem"]'),c[5]);}
	for(const[k,v]of Object.entries(d.wu||{}))setT(V.querySelector('[data-wan-up="'+CSS.escape(k)+'"]'),v);
	for(const[k,v]of Object.entries(d.le||{}))setT(V.querySelector('[data-lease-exp="'+CSS.escape(k)+'"]'),v);
	if(d.sig)G=d.sig;
	if(d.sh)sync();
};
V.addEventListener('click',e=>{
	const b=e.target.closest('.cbi-title .label'),r=e.target.closest('button[data-reserve-mac]');
	if(b){const s=b.closest('.cbi-section[data-sec]');localStorage.getItem(s.dataset.sec)==='hide'?localStorage.removeItem(s.dataset.sec):localStorage.setItem(s.dataset.sec,'hide');return sync();}
	if(r&&!r.disabled){r.disabled=true;r.classList.add('spinning');const v={ip:r.dataset.reserveIp,mac:[r.dataset.reserveMac]};if(r.dataset.reserveHost)v.name=r.dataset.reserveHost;const rst=()=>{r.disabled=false;r.classList.remove('spinning');};fetch(UBUS,{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({jsonrpc:'2.0',id:1,method:'call',params:[SID,'uci','add',{config:'dhcp',type:'host',values:v}]})}).then(res=>res.ok?location.reload():rst(),rst);}
});
SSR.poll(()=>fetch(PURL+'&'+new URLSearchParams(G),{credentials:'same-origin'}).then(r=>r.status===403?(location.reload(),null):r.ok?r.json():null).then(patch),${poll_sec});
})();`;

	env.include(`themes/${env.theme}/ssr`, {
		heading: _('Status'),
		body: render_cards(snap, env),
		poll: true,
		script
	});
	return null;
}

function prewarm() {
	get_static();
	get_uci_maps(cursor());
}

return { render, prewarm };
