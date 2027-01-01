import {bindData,dataDialog} from './data';
import {modelDialog} from './models';
import {projectsUI,scopedHosts} from './projects';
import {tasks} from './tasks';
import {installMonitor} from './monitor';
import { Terminal } from '@xterm/xterm';
import { FitAddon } from '@xterm/addon-fit';
import '@xterm/xterm/css/xterm.css';
import './design.css';
import { icon, fox, iconNode, hostColor } from './icons';
import { sidebar, welcome, settings } from './layout';

const api = window.go?.main?.App;
const $ = (id) => document.getElementById(id);
const state = { projects:[],project:'',
 get visible(){return scopedHosts(this.hosts,this.projects,this.project)},
 get runnable(){return scopedHosts(this.hosts,this.projects,this.project,true)},
 nodes:{}, hosts: [], tabs: new Map(), active: null, transfers: new Map(), fileRequest: 0 };
const el = (tag, className, text) => { const n = document.createElement(tag); if (className) n.className = className; if (text !== undefined) n.textContent = text; return n; };

$('app').innerHTML = `
<aside class="sidebar">${sidebar}</aside>
<section id="monitor" hidden></section><main class="workspace home">
  <header class="topbar"><div><span class="eyebrow">工作台</span><strong id="workspace-title">SSH 终端</strong></div><span class="platform-chip">Windows · Go</span></header>
  <div id="warning" class="warning" hidden></div>
  <div class="workspace-bar"><button id="restore-sidebar" class="icon-button" aria-label="显示侧边栏" title="显示侧边栏" hidden>${icon('sidebar')}</button><nav id="tabs" class="tabs" aria-label="终端标签页"></nav><button id="new-session" class="icon-button" aria-label="新建会话" title="新建会话">${icon('plus')}</button><div class="bar-spacer"></div><button id="panel-toggle" class="icon-button active" aria-label="切换文件面板" title="切换文件面板">${icon('panel')}</button></div>
  <section class="work-area">
    <div class="terminal-column"><div id="terminal-area" class="terminal-area">
      <div id="welcome" class="welcome">${welcome}</div>
    </div><div class="terminal-footer"><span id="terminal-status">尚未连接</span><span>UTF-8 <i>·</i> xterm-256color</span></div></div>
    <aside class="file-panel"><div class="panel-heading"><strong>${icon('folder')}文件</strong><span id="file-host" class="file-host">未选择服务器</span><span class="sftp-tag">SFTP</span></div>
      <div class="file-toolbar"><button id="file-up" class="icon-button" title="上一级" aria-label="上一级">↑</button><button id="file-home" class="icon-button" title="主目录" aria-label="主目录">⌂</button><input id="file-path" placeholder="远端目录" aria-label="远端目录"><button id="file-refresh" class="icon-button" title="刷新目录" aria-label="刷新目录">↻</button></div>
      <div class="file-actions"><span id="file-count">远端文件</span><button id="upload" class="subtle">↑ 上传文件</button></div>
      <div id="file-list" class="file-list"><div class="panel-empty"><span>▤</span><p>连接主机后浏览文件</p><small>双击目录打开，点击文件下载</small></div></div>
      <div class="transfer-heading"><span>${icon('transfer')}传输记录</span><span id="transfer-count">0</span></div><div id="transfers" class="transfers"><p class="muted empty-transfer">还没有文件传输</p></div>
    </aside>
  </section>
  <footer class="statusbar"><span><span class="local-dot"></span> <span id="app-status">就绪</span></span><span>SSHFox for Windows</span></footer>
</main>
<dialog id="host-dialog"><form id="host-form"><div class="dialog-heading"><h2 id="host-dialog-title">添加主机</h2><button type="button" class="icon-button" data-close="host-dialog" aria-label="关闭">×</button></div><input name="id" type="hidden"><label>显示名称<input name="name" placeholder="例如：开发服务器" required maxlength="100"></label><div class="form-row"><label>连接方式<select name="relayID"><option value="">直接连接</option></select></label>
<p id="relay-hint" hidden>家庭端需先通过 OpenSSH 建立仅中继回环可用的反向连接。填写中继回环端口与家庭主机登录账号，核对家庭主机指纹。中继离线时不会直连。</p>
<label>主机地址<input name="address" placeholder="IP 地址或域名" required spellcheck="false"></label><label class="port-field">端口<input name="port" type="number" min="1" max="65535" value="22" required></label></div><label>用户名<input name="username" placeholder="例如：ubuntu" required autocomplete="off"></label><label>认证方式<select name="authKind"><option value="password">密码</option><option value="key">私钥文件</option></select></label><label id="key-field" hidden>私钥文件<div class="input-action"><input name="keyPath" placeholder="选择本机私钥文件" readonly><button id="choose-key" type="button" class="subtle">浏览…</button></div></label><p class="form-note">主机信息保存在本机。可在接入时单独授权自动连接。</p><p id="host-error" class="form-error" role="alert"></p><div class="dialog-actions"><button type="button" data-close="host-dialog">取消</button><button type="submit" class="primary">保存主机</button></div></form></dialog>
<dialog id="connect-dialog"><form id="connect-form"><div class="dialog-heading"><h2>连接主机</h2><button type="button" class="icon-button" data-close="connect-dialog" aria-label="关闭">×</button></div><p id="connect-target" class="connection-target"></p><label id="secret-label">密码<input id="connect-secret" type="password" autocomplete="off"></label><p class="form-note">接入后在后台维持连接，关闭终端不影响节点。</p><label id="remember-row"><input type="checkbox" id="remember"> Windows 保护私钥口令，启动时自动接入本次成功连接的节点</label><p id="connect-error" class="form-error" role="alert"></p><div class="dialog-actions"><button type="button" data-close="connect-dialog">取消</button><button id="connect-submit" type="submit" class="primary">连接</button></div></form></dialog>
<dialog id="trust-dialog"><div class="dialog-heading"><h2>核对主机指纹</h2></div><p>这是首次遇到这把主机密钥。请通过可信渠道核对服务器公钥指纹，再允许连接。</p><p id="trust-target" class="connection-target"></p><span id="trust-algorithm" class="eyebrow"></span><code id="trust-fingerprint" class="fingerprint"></code><p class="form-note">确认后只信任这把密钥。以后指纹变化会拒绝连接。</p><div class="dialog-actions"><button id="trust-cancel">取消连接</button><button id="trust-confirm" class="primary">已核对，信任并连接</button></div></dialog>
<dialog id="confirm-dialog"><h2 id="confirm-title"></h2><p id="confirm-text"></p><div class="dialog-actions"><button id="confirm-no">取消</button><button id="confirm-yes" class="danger">确认</button></div></dialog>
${dataDialog}
${modelDialog}
${settings}
<div id="toast" class="toast" role="status" hidden></div>`;

let toastTimer;
let connectEpoch = 0;


let terminalFontSize = Number(localStorage.getItem('sshfox.fontSize')) || 13;
function toast(message) { $('toast').textContent = String(message); $('toast').hidden = false; clearTimeout(toastTimer); toastTimer = setTimeout(() => $('toast').hidden = true, 6500); }
function errorText(error) { return String(error?.message || error || '操作失败'); }
function available() { if (api) return true; toast('当前是界面预览。请运行 SSHFox 桌面应用以连接服务器。'); return false; }
function size(bytes) { if (bytes < 1024) return `${bytes} B`; if (bytes < 1048576) return `${(bytes / 1024).toFixed(1)} KB`; if (bytes < 1073741824) return `${(bytes / 1048576).toFixed(1)} MB`; return `${(bytes / 1073741824).toFixed(2)} GB`; }
function activeTab() { return state.tabs.get(state.active); }
function bytes64(bytes) { let result = ''; for (const b of bytes) result += String.fromCharCode(b); return btoa(result); }
function from64(data) { return Uint8Array.from(atob(data), c => c.charCodeAt(0)); }
function button(text, title, handler) { const b = el('button', 'icon-button', text); b.title = title; b.setAttribute('aria-label', title); b.onclick = handler; return b; }

function confirmAction(title, text) {
  $('confirm-title').textContent = title; $('confirm-text').textContent = text;
  return new Promise(resolve => {
    const dialog = $('confirm-dialog');
    const finish = (answer) => { dialog.close(); dialog.oncancel = null; resolve(answer); };
    $('confirm-yes').onclick = () => finish(true); $('confirm-no').onclick = () => finish(false);
    dialog.oncancel = event => { event.preventDefault(); finish(false); }; dialog.showModal();
  });
}
function trustKey(result) {
  $('trust-algorithm').textContent = result.algorithm; $('trust-fingerprint').textContent = result.fingerprint;
  return new Promise(resolve => {
    const dialog = $('trust-dialog');
    const finish = (answer) => { dialog.close(); dialog.oncancel = null; resolve(answer); };
    $('trust-confirm').onclick = () => finish(true); $('trust-cancel').onclick = () => finish(false);
    dialog.oncancel = event => { event.preventDefault(); finish(false); }; dialog.showModal();
  });
}

function renderHosts() {
  monitor.render();
  const filter = $('host-search').value.toLowerCase(); const parent = $('hosts'); parent.replaceChildren();
  const matches = state.visible.filter(h => `${h.name} ${h.address} ${h.username}`.toLowerCase().includes(filter));
  if (!matches.length) parent.append(state.visible.length?emptyHostCard(true):state.hosts.length?el('p','panel-empty','暂无授权节点，请在项目中分配资源'):emptyHostCard(false));
  for (const host of matches) {
    const connected = state.nodes[host.id]?.online;
    const role=state.projects.find(p=>p.id===state.project)?.grants[host.id];
    const row = el('div', 'host-row' + (activeTab()?.host.id === host.id ? ' selected' : '')); const open = el('button', 'host-open');
    const tile = el('span', `host-icon ${connected ? 'is-connected' : ''}`); tile.innerHTML = icon('server'); tile.style.setProperty('--host-color', hostColor(host.id));
    const info = el('span', 'host-info'); info.append(el('strong','',host.name),el('small','',({private:'专属 · ',shared:'共享 · ',observe:'仅监控 · '}[role]||'')+host.username+'@'+host.address)); open.append(tile, info); open.title = (connected?'打开终端 · ':'接入节点 · ')+host.name; open.onclick = () => {
      const live = [...state.tabs.values()].find(t=>!t.closed && t.host.id===host.id);
      if(live)selectTab(live.id);else if(connected)openTerminal(host);else openConnect(host);
    };
    const actions = el('div', 'host-actions'); actions.append(button('···', `编辑 ${host.name}`, () => editHost(host)), button('⌁', `重置 ${host.name} 的主机指纹`, async () => {
      if (!available() || !await confirmAction('重置主机指纹', `将断开「${host.name}」的现有连接并清除已信任指纹。请先核对服务器身份。下次连接需要重新确认。`)) return;
      try { await api.ResetHostKey(host.id); closeHostTabs(host.id); await refreshHosts(); toast('指纹已重置，下次连接需要重新核对'); } catch (e) { toast(errorText(e)); }
    }), button('×', `删除 ${host.name}`, async () => {
      if (!available() || !await confirmAction('删除主机', `删除「${host.name}」的本机配置，并断开相关终端。服务器上的文件不会被删除。`)) return;
      try { await api.DeleteHost(host.id); closeHostTabs(host.id); await refreshHosts(); } catch (e) { toast(errorText(e)); }
    }));
    row.append(open, actions); parent.append(row);
  }
  const connected = state.visible.filter(h=>state.nodes[h.id]?.online).length;
  $('connection-count').textContent = connected;
  $('app-status').textContent = connected ? `${connected} 个活动连接` : (api ? '就绪' : '浏览器预览');
  $('host-total').textContent = state.visible.length; board.render();
}

function emptyHostCard(hasHosts) {
  const card = el('div', 'empty-host-card'); card.append(iconNode(hasHosts ? 'search' : 'server'));
  card.append(el('strong', '', hasHosts ? '没有匹配的节点' : '还没有服务器'));
  card.append(el('p', '', hasHosts ? '试试其他名称或地址。' : '添加你的服务器，开始分配任务。'));
  if (!hasHosts) { const add = el('button', 'subtle', '添加服务器'); add.onclick = () => editHost(); card.append(add); }
  return card;
}
bindData({$,api,state,el,toast});
const workspace=projectsUI({$,api,state,el,change:()=>{
 selectTab(null);$('host-search').value='';board.switchProject();renderHosts();board.sync();
}});
const board=tasks({$,api,state,el,toast,confirmAction,openConnect});
$('find-host').onclick=()=>{if($('app').classList.contains('sidebar-hidden'))toggleSidebar();$('host-search').focus();};
async function openTerminal(host){
 const live=[...state.tabs.values()].find(t=>!t.closed&&t.host.id===host.id);
 if(live){selectTab(live.id);return;}
 try{
  const r=await api.OpenNodeTerminal(host.id);
  createTerminal(r.sessionID,host);
  await api.StartTerminal(r.sessionID);
 }catch(e){toast(errorText(e));}
}
$('sidebar-add').onclick = () => editHost();
const monitor = installMonitor({$,el,api,state,openConnect,openTerminal,editHost});
function mode(nodes){
  $('overview').setAttribute('aria-selected',String(!nodes));
  $('monitor-link').setAttribute('aria-selected',String(nodes));
  $('compose').hidden=nodes; $('add-host').hidden=!nodes;
  $('resources-link').classList.toggle('selected',nodes);
}
function showMonitor() {
  mode(true);
  if ($('app').classList.contains('sidebar-hidden')) toggleSidebar();
  document.querySelector('.workspace').hidden = true;
  $('monitor').hidden = false;
  $('monitor-link').classList.add('selected');
  $('overview').classList.remove('selected');
  monitor.open();
}
$('monitor-link').onclick = showMonitor;
$('overview').onclick = () => selectTab(null);
$('new-session').onclick = () => { selectTab(null); $('find-host').click(); };
$('compose').onclick=()=>{selectTab(null);board.reset();};
$('resources-link').onclick=showMonitor;
$('jobs-link').onclick=()=>{selectTab(null);$('job-list').scrollIntoView({block:'nearest'});board.sync();};
function togglePanel(force) {
  const hide = force === undefined ? !$('app').classList.contains('panel-hidden') : !force;
  $('app').classList.toggle('panel-hidden', hide); $('panel-toggle').classList.toggle('active', !hide); $('panel-toggle').setAttribute('aria-pressed', String(!hide)); $('panel-visible').checked = !hide;
  localStorage.setItem('sshfox.panelVisible', String(!hide));
}
$('panel-toggle').onclick = () => togglePanel(); $('show-files').onclick = showMonitor;
function toggleSidebar() { if (!$('monitor').hidden) selectTab(state.active); const hidden = $('app').classList.toggle('sidebar-hidden'); $('restore-sidebar').hidden = !hidden; }
$('sidebar-toggle').onclick = toggleSidebar; $('restore-sidebar').onclick = toggleSidebar;
$('open-settings').onclick = () => { renderAccess(); $('font-size').value = String(terminalFontSize); $('panel-visible').checked = !$('app').classList.contains('panel-hidden'); $('settings-dialog').showModal(); };
$('font-size').onchange = event => { terminalFontSize = Number(event.target.value); localStorage.setItem('sshfox.fontSize', String(terminalFontSize)); for (const tab of state.tabs.values()) { tab.terminal.options.fontSize = terminalFontSize; if (tab.id === state.active) tab.fit.fit(); } };
$('panel-visible').onchange = event => togglePanel(event.target.checked);
if (localStorage.getItem('sshfox.panelVisible') === 'false') togglePanel(false);
document.addEventListener('keydown', event => { if (event.ctrlKey && event.key.toLowerCase() === 'k' && !document.querySelector('dialog[open]')) { event.preventDefault(); selectTab(null); $('find-host').click(); } });
for (const [id, name] of [['file-up', 'arrow'], ['file-home', 'home'], ['file-refresh', 'refresh'], ['upload', 'upload']]) $(id).innerHTML = icon(name) + (id === 'upload' ? ' 上传' : '');
async function refreshHosts() {
  const result = await api.GetState(); state.hosts = result.hosts;workspace.refresh(await api.Projects());
  $('warning').textContent = result.warning; $('warning').hidden = !result.warning;
  // 页面重新加载时接回仍由 Go 持有的会话，避免后台连接成为不可见的孤儿。
  for (const session of result.sessions || []) {
    const host = state.hosts.find(h => h.id === session.hostID); if (!host) continue;
    const existing = state.tabs.get(session.id);
    if (existing) { existing.host = host; continue; }
    createTerminal(session.id, host);
    if (!session.started) api.StartTerminal(session.id).catch(e => toast(errorText(e)));
  }
  for (const item of result.transfers || []) state.transfers.set(item.id, item);
  renderTransfers(); renderHosts(); renderTabs();
}
function editHost(host = null) {
  const form = $('host-form'); form.reset(); form.querySelector('[type=submit]').textContent=host?'保存':'保存并接入'; $('host-error').textContent = ''; $('host-dialog-title').textContent = host ? '编辑主机' : '添加主机';
  const relay=form.elements.relayID,addr=form.elements.address,port=form.elements.port;
  relay.replaceChildren(new Option('直接连接',''),...state.hosts.filter(h=>!h.relayID&&h.id!==host?.id).map(h=>new Option('家庭节点 · 经 '+h.name,h.id)));
  relay.value=host?.relayID||'';
  relay.onchange=()=>{
    const via=!!relay.value;
    $('relay-hint').hidden=!via;addr.readOnly=via;
    addr.value=via?'127.0.0.1':(host&&!host.relayID?host.address:'');
    port.value=via?(host?.relayID?host.port:22022):host&&!host.relayID?host.port:22;
    port.min=via?1024:1;
  };
  relay.onchange();
  if (host) for (const key of ['id', 'name', 'address', 'port', 'username', 'authKind', 'keyPath']) form.elements[key].value = host[key] || '';
  $('key-field').hidden = form.elements.authKind.value !== 'key'; $('host-dialog').showModal(); form.elements.name.focus();
}
let targets = [];
function openConnect(host, group = [host]) {
  targets = group;
  $('remember-row').hidden=host.authKind!=='key';
  $('remember').checked=false;
  if (!available()) return;
  connectEpoch++;
  $('connect-form').dataset.host = host.id; $('connect-error').textContent = ''; $('connect-secret').value = ''; $('connect-submit').disabled = false; $('connect-submit').textContent = '连接';
  $('connect-target').textContent = group.length > 1 ? '使用同一把私钥连接 '+group.length+' 台：'+group.map(h=>h.name).join('、') : `${host.name} · ${host.username}@${host.address}:${host.port}`;
  $('secret-label').firstChild.textContent = host.authKind === 'key' ? '私钥口令（未加密可留空）' : '密码';
  $('connect-dialog').showModal(); $('connect-secret').focus();
}
$('host-form').elements.authKind.onchange = () => $('key-field').hidden = $('host-form').elements.authKind.value !== 'key';
$('choose-key').onclick = async () => { if (!available()) return; try { const file = await api.ChoosePrivateKey(); if (file) $('host-form').elements.keyPath.value = file; } catch (e) { toast(errorText(e)); } };
$('host-form').onsubmit = async event => {
  event.preventDefault(); if (!available()) return;
  const host = Object.fromEntries(new FormData(event.target)); host.port = Number(host.port);
  try { const saved=await api.SaveHost(host); await refreshHosts(); $('host-dialog').close(); if(!host.id)openConnect(saved); } catch (e) { $('host-error').textContent = errorText(e); }
};
$('connect-form').onsubmit = async event => {
  event.preventDefault(); const host = state.hosts.find(h => h.id === event.target.dataset.host); if (!host) return;
  const epoch = connectEpoch;
  $('connect-submit').disabled = true; $('connect-submit').textContent = '正在连接…'; $('connect-error').textContent = '';
  const secret = $('connect-secret').value; const auth = host.authKind === 'key' ? { password: '', passphrase: secret } : { password: secret, passphrase: '' };
  const batch = targets.slice();
  const failures = [];
  try {
    for (const target of batch) {
      if (epoch !== connectEpoch || !$('connect-dialog').open) break;
      const label = target.name+' · '+target.username+'@'+target.address+':'+target.port;
      $('connect-target').textContent = label;
      try {
        for (let attempt=0;attempt<3;attempt++) {
          const result = await api.ConnectNode(target.id,auth);
          if (epoch !== connectEpoch || !$('connect-dialog').open) {
            if(result.status==='connected')await api.DisconnectNode(target.id);
            return;
          }
          if (result.status === 'trust_required') {
            $('trust-target').textContent = label;
            if (!await trustKey(result)) return;
            if (epoch !== connectEpoch) return;
            if (attempt===2) throw new Error('主机密钥反复变化，请检查配置');
            await api.ConfirmHostKey(result.token);
            continue;
          }
          if (result.status !== 'connected') throw new Error('未能建立连接');
          if(target.authKind==='key' && $('remember').checked) await api.RememberLogin(target.id);
          break;
        }
      } catch(e) {
        failures.push(target.name+' · '+errorText(e));
        if (batch.length===1 || /私钥解析失败/.test(errorText(e))) {
          $('connect-error').textContent = failures.join('；');
          return;
        }
      }
    }
    if (epoch !== connectEpoch) return;
    $('connect-dialog').close();
    await refreshHosts();
    await readNodes(); board.sync();
    if (failures.length) toast(failures.join('；'));
  } catch(e) { toast(errorText(e)); }
  finally {
    auth.password=''; auth.passphrase='';
    if (epoch===connectEpoch) {
      $('connect-submit').disabled=false;
      $('connect-submit').textContent='连接';
    }
  }
};
$('connect-dialog').addEventListener('close', () => { connectEpoch++; $('connect-secret').value = ''; });
document.querySelectorAll('[data-close]').forEach(b => b.onclick = () => $(b.dataset.close).close());
$('add-host').onclick = () => editHost(); $('welcome-add').onclick = () => editHost(); $('host-search').oninput = renderHosts;

function renderTabs() {
  const parent = $('tabs'); parent.replaceChildren();
  for (const [id, tab] of state.tabs) {
    const row = el('div', `terminal-tab ${id === state.active ? 'active' : ''}`); const select = el('button', 'tab-select');
    select.append(el('span', tab.closed ? 'tab-dot closed' : 'tab-dot'), el('span', '', tab.host.name)); select.onclick = () => selectTab(id);
    row.append(select, button('×', `关闭 ${tab.host.name} 终端`, () => closeTab(id))); parent.append(row);
  }
  const home = el('button', 'home-tab' + (!state.active ? ' active' : '')); home.innerHTML = icon('grid') + '<span>任务工作台</span>'; home.onclick = () => selectTab(null); parent.prepend(home);
  const tab = activeTab(); $('workspace-title').textContent = tab?.host.name || 'SSH 终端';
  $('overview').classList.toggle('selected', $('monitor').hidden); $('file-host').textContent = tab?.host.name || '未选择服务器'; $('terminal-status').textContent = tab ? `${tab.closed ? '已断开' : '已连接'} · ${tab.host.username}@${tab.host.address}:${tab.host.port}` : '尚未连接';
}
function createTerminal(id, host) {
  const container = el('div', 'terminal-instance'); $('terminal-area').append(container);
  const terminal = new Terminal({ cursorBlink: true, fontSize: terminalFontSize, fontFamily: '"Cascadia Code", Consolas, "Microsoft YaHei UI", monospace', lineHeight: 1.25, scrollback: 10000, theme: { background: '#10141a', foreground: '#d7dce2', cursor: '#4ade80', selectionBackground: '#2c4f6b', black: '#2b303b', red: '#e06c75', green: '#98c379', yellow: '#e5c07b', blue: '#61afef', magenta: '#c678dd', cyan: '#56b6c2', white: '#c8cdd4', brightBlack: '#4b5263', brightRed: '#ef8b92', brightGreen: '#b5d99c', brightYellow: '#f0d399', brightBlue: '#89c4f4', brightMagenta: '#d9a0e8', brightCyan: '#7fd1da', brightWhite: '#f2f4f7' } });
  const fit = new FitAddon(); terminal.loadAddon(fit); terminal.open(container);
  const tab = { id, host, terminal, fit, container, closed: false, input: Promise.resolve(), currentDir: '', files: null }; state.tabs.set(id, tab);
  terminal.onData(data => { if (!tab.closed) tab.input = tab.input.then(() => api.TerminalInput(id, bytes64(new TextEncoder().encode(data)))).catch(e => toast(errorText(e))); });
  terminal.onResize(({ cols, rows }) => { if (!tab.closed) api.ResizeTerminal(id, cols, rows).catch(() => {}); });
  selectTab(id); renderHosts();
}
function selectTab(id) {
  mode(false);
  $('monitor').hidden = true;
  $('monitor-link').classList.remove('selected');
  const workspace = document.querySelector('.workspace');
  workspace.hidden = false;
  workspace.classList.toggle('home',!id);
  state.active = id; $('welcome').hidden = !!activeTab();
  for (const [key, tab] of state.tabs) tab.container.hidden = key !== id;
  renderTabs(); renderHosts(); const tab = activeTab();
  requestAnimationFrame(() => { if (tab) { tab.fit.fit(); tab.terminal.focus(); } });
  if (tab && !tab.closed) loadDirectory(tab.currentDir); else emptyFiles();
}
async function closeTab(id) {
  const tab = state.tabs.get(id); if (!tab) return;
  if (!tab.closed && !await confirmAction('关闭终端', `关闭「${tab.host.name}」的交互终端并取消该终端的文件传输。前台程序可能结束，后台节点和独立作业不受影响。`)) return;
  try { await api.CloseTerminal(id); } catch (e) { toast(errorText(e)); }
  removeTab(id);
}
function removeTab(id) {
  const tab = state.tabs.get(id); if (!tab) return; tab.terminal.dispose(); tab.container.remove(); state.tabs.delete(id);
  if (state.active === id) selectTab([...state.tabs.keys()].at(-1) || null); else renderTabs(); renderHosts();
}
function closeHostTabs(hostID) { for (const [id, tab] of state.tabs) if (tab.host.id === hostID) removeTab(id); }
new ResizeObserver(() => { const tab = activeTab(); if (tab && !tab.container.hidden) tab.fit.fit(); }).observe($('terminal-area'));

function fileControls(enabled) { for (const id of ['file-up', 'file-home', 'file-path', 'file-refresh', 'upload']) $(id).disabled = !enabled; }
function emptyFiles() { state.fileRequest++; fileControls(false); $('file-path').value = ''; $('file-count').textContent = '远端文件'; const box = el('div', 'panel-empty'); box.append(iconNode('folder', 'empty-folder'), el('p', '', '尚未选择服务器'), el('small', '', '打开一个服务器终端，浏览它的文件。')); $('file-list').replaceChildren(box); }
async function loadDirectory(dir = '') {
  const tab = activeTab(); if (!tab || tab.closed) return emptyFiles();
  const request = ++state.fileRequest; fileControls(false); $('file-count').textContent = '正在读取…';
  try {
    const result = await api.ListDirectory(tab.id, dir);
    if (request !== state.fileRequest || state.active !== tab.id) return;
    tab.currentDir = result.path; tab.files = result.entries; $('file-path').value = result.path; $('file-count').textContent = `${result.entries.length} 个项目`;
    const list = $('file-list'); list.replaceChildren();
    if (!result.entries.length) list.append(el('p', 'panel-empty', '这个目录是空的'));
    for (const entry of result.entries) {
      const row = el('div', 'file-row'); const name = el('button', `file-name ${entry.isDir ? 'directory' : ''}`); name.append(iconNode(entry.isDir ? 'folder' : entry.isLink ? 'link' : 'file', 'file-icon'), el('span', '', entry.name)); name.title = `${entry.path}\n${entry.modified}`;
      if (entry.isDir || entry.isLink) name.ondblclick = () => loadDirectory(entry.path);
      else name.onclick = () => downloadFile(entry.path);
      row.append(name, el('small', 'file-size', entry.isDir ? '目录' : entry.isLink ? '链接' : size(entry.size)));
      list.append(row);
    }
  } catch (e) { if (request === state.fileRequest) { $('file-count').textContent = '读取失败'; const box = el('div', 'panel-empty'); box.append(el('p', 'form-error', errorText(e)), el('small', '', '可点击刷新重试')); $('file-list').replaceChildren(box); } }
  finally { if (request === state.fileRequest) fileControls(!tab.closed); }
}
$('file-refresh').onclick = () => loadDirectory(activeTab()?.currentDir); $('file-home').onclick = () => loadDirectory('');
$('file-up').onclick = () => { const dir = activeTab()?.currentDir || '/'; loadDirectory(dir.slice(0, dir.lastIndexOf('/')) || '/'); };
$('file-path').onkeydown = event => { if (event.key === 'Enter') loadDirectory(event.target.value); };
$('upload').onclick = async () => { const tab = activeTab(); if (!tab || tab.closed) return; try { await api.UploadFile(tab.id, tab.currentDir); } catch (e) { toast(errorText(e)); } };
async function downloadFile(path) { const tab = activeTab(); if (!tab || tab.closed) return; try { await api.DownloadFile(tab.id, path); } catch (e) { toast(errorText(e)); } }
function renderTransfers() {
  const list = $('transfers'); list.replaceChildren();
  const statuses = { running: '传输中', completed: '已完成', cancelled: '已取消', failed: '失败' };
  const records=[...state.transfers.values()].sort((a,b)=>b.order-a.order);
  const running=records.filter(item=>item.status==='running');
  const finished=records.filter(item=>item.status!=='running');
  for(const item of finished.splice(20))state.transfers.delete(item.id);
  $('transfer-count').textContent=state.transfers.size;
  for (const item of [...running,...finished]) {
    const row = el('div', 'transfer-item'); const header = el('div', 'transfer-title'); header.append(el('span', '', `${item.direction === 'upload' ? '↑' : '↓'} ${item.name}`));
    if (item.status === 'running') header.append(button('×', '取消传输', () => api.CancelTransfer(item.id).catch(e => toast(errorText(e)))));
    row.append(header); const progress = el('progress'); progress.max = Math.max(item.total, item.done, 1); progress.value = item.done; row.append(progress);
    const note = el('small', item.status === 'failed' ? 'form-error' : 'muted', `${statuses[item.status]} · ${size(item.done)} / ${size(item.total)}`); if (item.error) note.title = item.error; row.append(note); if (item.error) row.append(el('small', 'transfer-error', item.error)); list.append(row);
  }
  if (!state.transfers.size) list.append(el('p', 'muted empty-transfer', '还没有文件传输'));
}
async function renderAccess(){
 const box=$('auto-list');box.replaceChildren();
 if(!api)return;
 const saved=await api.AutoHosts();
 for(const h of state.hosts){
  const enabled=saved.includes(h.id),online=state.nodes[h.id]?.online;
  if(!enabled&&!state.nodes[h.id])continue;
  const row=el('div','preference-row');
  row.append(el('span','',h.name));
  if(h.authKind==='key'&&(online||enabled)){
    const change=el('button','subtle',enabled?'取消自动接入':'授权自动接入');
    change.onclick=async()=>{try{
     if(enabled)await api.ForgetLogin(h.id);
     else await api.RememberLogin(h.id);
     await renderAccess();
    }catch(e){toast(errorText(e));}};
    row.append(change);
  }
  if(state.nodes[h.id]){
    const stop=el('button','subtle','断开后台');
    stop.onclick=async()=>{await api.DisconnectNode(h.id);await readNodes();renderAccess();};
    row.append(stop);
  }
  box.append(row);
 }
}
let reading=false,nodeVersion=0;
async function readNodes(){
 if(reading)return;
 reading=true;
 try{
  const latest=await api.NodeChanges(nodeVersion);
  if(latest.version===nodeVersion)return;
  nodeVersion=latest.version;
  state.nodes=latest.nodes||{};
  renderHosts();
 }finally{reading=false;}
}
async function boot(){
 await refreshHosts();board.switchProject();await readNodes();
 const ids=await api.AutoHosts();
 for(const via of [false,true])await Promise.all(ids.filter(id=>!state.nodes[id]&&!!state.hosts.find(h=>h.id===id)?.relayID===via).map(async id=>{
   try{await api.ConnectSaved(id);await readNodes();}
   catch(e){toast((state.hosts.find(h=>h.id===id)?.name||'节点')+' · '+errorText(e));}
 }));
 board.sync();
}
if (api) {
  window.runtime.EventsOn('sessions:changed', () => refreshHosts().catch(e => toast(errorText(e))));
  window.runtime.EventsOn('terminal:data', ({ id, data }) => state.tabs.get(id)?.terminal.write(from64(data)));
  window.runtime.EventsOn('terminal:closed', ({ id, message }) => { const tab = state.tabs.get(id); if (!tab) return; tab.closed = true; tab.terminal.writeln(`\r\n\x1b[90m[${message}]\x1b[0m`); renderHosts(); renderTabs(); if (state.active === id) emptyFiles(); });
  window.runtime.EventsOn('transfer:update', info => { const old = state.transfers.get(info.id); state.transfers.set(info.id, info); renderTransfers(); if (info.status === 'completed' && old?.status !== 'completed' && info.direction === 'upload' && state.active === info.sessionID) loadDirectory(activeTab()?.currentDir); });
  boot().catch(e=>toast(errorText(e)));setInterval(()=>readNodes().catch(()=>{}),1500);
} else { $('warning').hidden = false; $('warning').textContent = '界面预览模式。SSH 与文件传输请在桌面应用中使用。'; renderHosts(); }
emptyFiles();
