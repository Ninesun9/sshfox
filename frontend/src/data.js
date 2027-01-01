export const dataDialog=`<dialog id="data-panel">
 <div class="dialog-heading"><div><span id="data-project" class="dialog-eyebrow"></span><h2>数据资源</h2></div>
 <button id="new-data" class="primary">＋ 登记文件</button></div>
 <div id="catalog"></div>
 <form id="data-editor" hidden>
 <label>资源名称<input id="asset-name" required maxlength="48" placeholder="例如 行业公开资料 · 周报"></label>
 <label>主源节点<select id="asset-source" required></select></label>
 <label>远端普通文件的绝对路径<input id="asset-path" required placeholder="/srv/export/report.csv"></label>
 <p>请选择已完成写入的文件或数据库导出快照。副本按内容保留历史，源文件删除不会影响已保存版本。</p>
 <strong>副本节点</strong><div id="data-targets"></div>
 <strong>允许其他项目导出已校验版本</strong><div id="data-shares"></div>
 <p>默认仅本项目。授权包含历史和后续版本，接收项目还需副本节点的「仅导出」或执行授权。只共享可公开或已获许可的资料。</p>
 <div class="dialog-actions"><button type="button" id="discard-data">返回</button><button class="primary">保存登记</button></div>
 </form>
 <p role="status" id="data-status"></p>
 <div class="dialog-actions"><button id="cancel-data" hidden>取消传输</button><button data-close="data-panel">关闭</button></div>
</dialog>`;

export function bindData({$,api,state,el,toast}){
 const panel=$('data-panel'),list=$('catalog'),form=$('data-editor'),status=$('data-status');
 const host=id=>state.hosts.find(h=>h.id===id)?.name||'节点已移除';
 const title=p=>p.company+' · '+p.name;
 const owner=()=>state.projects.find(p=>p.id===state.project);
 const checked=id=>[...$(id).querySelectorAll('input:checked')].map(x=>x.value);
 const allowed=id=>state.runnable.some(h=>h.id===id);
 let editing,working=false;
 function toggle(id,value,text,yes){
   const row=el('label','data-check'),input=el('input');
   input.type='checkbox';input.value=value;input.checked=yes;
   row.append(input,document.createTextNode(text));$(id).append(row);
 }
 function edit(d){
   editing=d;
   list.hidden=true;form.hidden=false;$('new-data').hidden=true;status.textContent='';
   const source=$('asset-source');
   source.replaceChildren(...state.runnable.map(h=>new Option(h.name,h.id)));
   $('asset-name').value=d?.name||'';
   $('asset-path').value=d?.path||'';
   source.disabled=$('asset-path').readOnly=!!d;
   if(d)source.value=d.source;
   source.onchange=()=>{
     $('data-targets').replaceChildren();
     for(const h of state.runnable)if(h.id!==source.value)toggle('data-targets',h.id,h.name,d?.targets?.includes(h.id));
     if(!$('data-targets').childElementCount)$('data-targets').textContent='暂无其他可写节点，可先登记主源。';
   };
   source.onchange();
   $('data-shares').replaceChildren();
   for(const p of state.projects)if(p.id!==state.project)toggle('data-shares',p.id,title(p),d?.shares?.includes(p.id));
   if(!$('data-shares').childElementCount)$('data-shares').textContent='暂无其他项目';
 }
 async function run(fn){
   if(working)return;
   working=true;
   for(const n of [list,form,$('new-data'),panel.querySelector('[data-close]')])n.inert=true;
   $('cancel-data').hidden=false;
   try{await fn();state.projects=await api.Projects();render()}
   catch(e){status.textContent=String(e)}
   finally{working=false;$('cancel-data').hidden=true;
     for(const n of [list,form,$('new-data'),panel.querySelector('[data-close]')])n.inert=false;
   }
 }
 $('cancel-data').onclick=()=>api.CancelDataTransfer();
 panel.oncancel=e=>{if(working)e.preventDefault()};
 function render(){
   form.hidden=true;list.hidden=false;$('new-data').hidden=false;list.replaceChildren();
   $('data-project').textContent=title(owner());
   for(const p of state.projects)for(const d of p.data||[]){
     const own=p.id===state.project;
     if(!own&&!d.shares?.includes(state.project))continue;
     const card=el('section','asset'),top=el('div','asset-line');
     top.append(el('strong','',d.name),el('small','',own?'本项目':'来自 '+title(p)));
     card.append(top);
     if(own){
       card.append(el('p','',host(d.source)+' · '+d.path+'\n副本位置  '+(d.targets?.map(host).join('、')||'未选择')));
       const configure=el('button','subtle','编辑授权'),sync=el('button','subtle','同步并校验');
       configure.onclick=()=>edit(d);sync.disabled=!allowed(d.source)||!d.targets?.length;
       sync.onclick=()=>run(async()=>{
         status.textContent='正在通过本机传输并校验，请保持窗口打开…';
         const r=await api.SyncDataset(p.id,d.id);
         status.textContent=Object.entries(r).map(([id,msg])=>host(id)+' · '+msg).join('\n');
       });
       card.append(configure,sync);
       for(const reader of state.projects.filter(q=>d.shares?.includes(q.id))){
         const revoke=el('button','subtle','撤销共享 · '+title(reader));
         revoke.onclick=()=>run(async()=>{
           await api.SaveDataset(p.id,{...d,copies:[],shares:d.shares.filter(id=>id!==reader.id)});
           status.textContent='已撤销该项目对本资源的导出授权。';
         });
         card.append(revoke);
       }
     }
     let count=0;
     for(const v of [...(d.copies||[])].reverse()){
       const canExport=allowed(v.host)||owner().grants[v.host]==='export';
       if(!own&&!canExport)continue;
       count++;
       const row=el('div','asset-line'),exportBtn=el('button','subtle','导出副本');
       exportBtn.disabled=!canExport;
       exportBtn.onclick=()=>run(async()=>{
         status.textContent='选择本机新文件，导出前会重新校验版本。';
         await api.ExportReplica(state.project,p.id,d.id,v.host,v.digest);
         status.textContent='';
       });
       row.title=v.digest;
       row.append(el('small','',host(v.host)+' · '+v.bytes+' B · '+v.digest.slice(0,12)+' · '+new Date(v.checked).toLocaleString()),exportBtn);
       card.append(row);
     }
     if(!count)card.append(el('p','','暂无可导出的已校验版本'));
     list.append(card);
   }
   if(!list.childElementCount)list.append(el('p','','登记项目文件，选择保存副本的节点。文件内容不会发给模型，副本以普通文件保存在目标账号下。'));
 }
 $('open-data').onclick=async()=>{
   if(!state.project){toast('请先选择或新建企业项目');return}
   try{state.projects=await api.Projects();status.textContent='';render();panel.showModal()}catch(e){toast(e)}
 };
 $('new-data').onclick=()=>state.runnable.length?edit(null):toast('请先授权一个可执行节点');
 $('discard-data').onclick=()=>{status.textContent='';render()};
 form.onsubmit=e=>{
   e.preventDefault();
   run(async()=>{
     await api.SaveDataset(state.project,{id:editing?.id||'',name:$('asset-name').value,source:$('asset-source').value,path:$('asset-path').value,targets:checked('data-targets'),shares:checked('data-shares')});
     status.textContent='登记已保存。点击同步并校验后才会传输。';
   });
 };
}
