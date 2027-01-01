import {metricRows} from './metrics.js';
import {icon} from './icons.js';

export function installMonitor({$, el, api, state, openConnect, openTerminal, editHost}) {
  const page = $('monitor');
  page.innerHTML = `
    <div class="monitor-head"><h1>资源监控</h1><span id="scope"></span>
      <button id="batch-key" hidden>密钥批量连接</button><button id="pause">暂停显示</button><button class="primary" id="sample">立即采集</button></div>
    <div class="filters"><input type="search" id="query" aria-label="搜索服务器" placeholder="搜索名称、地址或用户">
      <select id="filter" aria-label="连接状态"><option>全部</option><option>已连接</option><option>未连接</option><option>需关注</option></select>
      曲线<select id="period" aria-label="历史曲线时间"><option value="1">1 分钟</option><option value="5" selected>5 分钟</option><option value="15">15 分钟</option></select>排序<select id="order" aria-label="排序"><option>名称</option><option>负载低优先</option><option>可用内存多优先</option></select></div>
    <div class="totals"></div>
    <p id="sampling-note"></p><div class="machines"></div>`;
  const history = new Map();
  let paused=false,scope;
  function rows() {
    return state.visible.map(host=>{
      const sample=state.nodes[host.id];
      const id=sample?.online?host.id:null;
      const stale=sample?.at && Date.now()-sample.at>30000;
      const data=stale?null:sample?.data;
      return {host,id,data,ratio:data?data.load/data.cores:null,error:stale?'数据已过期':sample?.error,at:sample?.at};
    });
  }
  function refresh(){
    for(const {id} of rows()) if(id)api.RefreshNode(id);
    render();
  }
  const gib = n => (n / 1048576).toFixed(1) + ' GiB';
  function render() {
    for(const id of history.keys())if(!state.nodes[id])history.delete(id);
    for(const [id,sample] of Object.entries(state.nodes)){
      if(!sample.at)continue;
      const buffer=history.get(id)||[];
      if(buffer.at(-1)?.at!==sample.at) buffer.push(sample);
      history.set(id,buffer.filter(p=>sample.at-p.at<=900000).slice(-900));
    }
    // 暂停只冻结采样显示。切换项目、授权或节点身份后不得保留旧操作。
    const key=JSON.stringify([state.project,state.visible,state.projects?.find(p=>p.id===state.project)?.grants]);
    if(key!==scope){
      scope=key;paused=false;$('pause').textContent='暂停显示';
      page.querySelector('.machines').replaceChildren();
      $('batch-key').hidden=true;$('batch-key').onclick=null;
    }
    if(paused)return;
    if (page.hidden) return;
    const all = rows(), q = $('query').value.trim().toLowerCase();
    const list = all.filter(({host,id,error,ratio}) =>
      [true,!!id,!id,!!error || ratio >= 1][$('filter').selectedIndex] &&
      [host.name,host.address,host.username].join(' ').toLowerCase().includes(q));
    const batch = list.filter(r=>!r.id && r.host.authKind==='key').map(r=>r.host);
    const sameKey = batch.length>1 && batch.every(h=>h.keyPath && h.keyPath===batch[0].keyPath);
    $('batch-key').hidden = !sameKey;
    $('batch-key').textContent = '密钥连接 '+batch.length+' 台';
    $('batch-key').onclick = () => { if(sameKey) openConnect(batch[0],batch); };
    const score = r => [0,r.ratio ?? Infinity, r.data ? -r.data.memoryKiB : Infinity][$('order').selectedIndex];
    list.sort((a,b) => score(a)-score(b) || a.host.name.localeCompare(b.host.name,'zh'));
    $('scope').textContent = list.length + ' / ' + all.length;
    const valid = list.filter(r => r.data);
    const sum = key => valid.reduce((n,r) => n+r.data[key],0);
    const values = [valid.length+' / '+list.length,sum('cores'),gib(sum('memoryKiB')),gib(sum('diskKiB'))];
    page.querySelector('.totals').replaceChildren(...['近期采集','逻辑核','可用内存','可用磁盘'].map((label,i)=>{
      const box = el('div');
      box.append(el('span','',label),el('strong','',i && !valid.length ? '—' : values[i]));
      return box;
    }));
    $('sampling-note').textContent = (paused ? '已暂停' : '后台每 5 秒采集已接入的 Linux 节点') + ' · 汇总筛选范围内 30 秒内的有效数据，每个主机配置计一次 · 首轮采集后计算 CPU 和网速 · 滑过曲线查看历史 · 网速按各自峰值缩放';
    const grid = page.querySelector('.machines');
    grid.replaceChildren();
    if (!list.length) {
      const empty = el('div','monitor-empty');
      empty.append(el('strong','',all.length ? '没有匹配的服务器' : '还没有服务器'),
        el('p','',all.length ? '尝试其他名称或连接状态。' : '添加并连接 Linux 服务器后，在这里查看实时负载、内存和磁盘空间。'));
      const action = el('button','',all.length ? '清除筛选' : '添加服务器');
      action.onclick = () => { if (!all.length) return editHost(); $('query').value=''; $('filter').selectedIndex=0; render(); };
      empty.append(action); grid.append(empty);
    }
    for (const {host,id,data,ratio,error,at} of list) {
      const card = el('article',error?'busy':!id ? 'offline' : error || ratio >= 1 ? 'busy' : data ? 'ready' : '');
      const head = el('div','machine-head');
      const name = el('button','',host.name);
      name.title = host.username+'@'+host.address+':'+host.port;
      name.onclick = () => id ? openTerminal(host) : openConnect(host);
      const action = el('button','icon-button');
      action.innerHTML = icon(id ? 'refresh' : 'link');
      action.title = id ? '重新采集' : '连接服务器';

      action.onclick = id ? () => {api.RefreshNode(id);} : name.onclick;
      head.append(name,action); card.append(head);
      if (data) {
        const bar = el('div','load-bar'), fill = el('div');
        fill.style.width = Math.min(100,ratio*100)+'%'; bar.append(fill);
        card.append(el('div','','负载 '+data.load.toFixed(2)+' / '+data.cores+' 核'),bar,
          el('div','','可用内存  '+gib(data.memoryKiB)),el('div','','可用磁盘  '+gib(data.diskKiB)),
          el('time','',new Date(at).toLocaleTimeString()));
        metricRows(card,history.get(id) || [],Number($('period').value),el);
      } else {
        card.append(el('div','machine-state',error || (id ? '等待采集' : '未连接')),el('time','',name.title));
      }
      grid.append(card);
    }
  }
  for (const key of ['query','filter','order','period']) $(key).oninput = render;
  $('pause').onclick = () => { paused=!paused; $('pause').textContent=paused?'继续显示':'暂停显示'; paused ? render() : refresh(); };
  $('sample').onclick = ()=>{paused=false;$('pause').textContent='暂停显示';refresh();};

  return {render,open:render};
}
