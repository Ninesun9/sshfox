import {bindFleet} from './fleet.js';
import {jobBoard,filters} from './jobBoard.js';
import {workflow,orchestrate,readOnlyPlan} from './orchestration.js';
import {supervise,alternatives} from './feedback.js';
import {models} from './models';
import {candidates,parsePlan} from './planning';
import {icon,fox} from './icons';

export const taskHome = `
<div class="home-content">
 ${fox('home-fox')}
 <div id="scope-name"></div><h1>今天想完成什么？</h1>
 <div id="conversation" aria-live="polite"></div><div class="connection-card">
   <textarea id="command" rows="3" spellcheck="false" aria-label="描述任务" placeholder="描述你想完成的工作，例如「帮我看看哪些机器适合跑编译」"></textarea>
   <div class="connection-card-footer">
    <select id="target" aria-label="执行节点"></select>
    <select id="model-choice" aria-label="AI 模型"></select><button id="edit-model" class="icon-button" title="模型设置" aria-label="模型设置">${icon('settings')}</button>
    <button id="submit-job" class="connect-arrow primary" title="发送需求" aria-label="发送需求">${icon('arrow')}</button>
   </div>
 </div>
 <button id="stop-review" hidden>停止跟踪与重试（远端作业继续）</button><div class="home-meta"><span id="capacity"></span><label class="fleet-switch"><input type="checkbox" id="fleet-mode">常驻总管 · 离线执行</label></div>
 <div class="home-shortcuts"><button id="check-pool">查看可用算力</button><button id="welcome-add">${icon('plus')}添加节点</button><button id="manual">手动作业</button><button id="find-host" hidden>${icon('server')}管理节点</button><button id="show-files">${icon('grid')}资源监控</button></div>
 <section id="fleet-panel" hidden><div class="ledger-head"><strong>总管任务</strong><span id="fleet-status"></span><button id="fleet-refresh">刷新</button></div><div class="fleet-plan"><select aria-label="执行频率" id="fleet-frequency"><option value="now">立即执行</option><option value="once">定时一次</option><option value="weekly">每周一次</option></select><input id="fleet-at" type="datetime-local" hidden aria-label="首次执行时间"><button id="fleet-example">GEO 周报示例</button></div><div id="fleet-list"></div></section>
 <div class="ledger"><div class="ledger-head"><strong>远端任务</strong><select id="job-filter" aria-label="按作业状态筛选"></select><button id="sync-jobs">刷新状态</button></div><div id="job-list"></div></div>
</div>
<dialog id="manual-dialog"><h2>手动作业</h2><label>执行节点<select id="manual-node"></select></label><label>工作目录<input id="cwd" placeholder="/srv/project"></label><label>Shell 命令<textarea id="manual-command" rows="4"></textarea></label><p id="manual-error" class="form-error"></p><div class="dialog-actions"><button data-close="manual-dialog">取消</button><button class="primary" id="manual-submit">核对作业</button></div></dialog>
<dialog id="job-log"><h2 id="log-title"></h2><pre id="output"></pre><div class="dialog-actions"><button id="fleet-stop" hidden>取消计划</button><button id="log-reload">刷新日志</button><button data-close="job-log">关闭</button></div></dialog>`;

export function tasks({$,api:backend,state,el,toast,confirmAction,openConnect}) {
 const api=backend&&{...backend};
 if(api)for(const k of ['MeasurePath','MeasureNode','SubmitJob','JobOutput'])api[k]=(...args)=>backend[k](state.project,...args);
 const queries=new Map();
 if(api)api.RemoteJobs=id=>{
   const project=state.project,key=JSON.stringify([project,id]);
   if(!queries.has(key))queries.set(key,backend.RemoteJobs(project,id).finally(()=>queries.delete(key)));
   return queries.get(key);
 };
 let records=new Map(),loading=new Set();
 const conversations=new Map();
 let current;
 function switchProject(){
   if(current!==undefined)conversations.set(current,{turns:history.splice(0),bubbles:[...chat.children],draft:input.value,model:choice.value});
   current=state.project;fleet.reset();
   selected='all';
   records=new Map();loading=new Set();logTicket++;reset();
   const saved=conversations.get(current);
   if(saved&&choice.value===saved.model){
     history.push(...saved.turns);chat.replaceChildren(...saved.bubbles);input.value=saved.draft;
     chat.scrollTop=chat.scrollHeight;
   }
 }
 function lock(value){
   busy=value;
   for(const id of ['project','edit-project','new-project','manual','submit-job','model-choice','fleet-mode','fleet-frequency','fleet-at','fleet-example'])$(id).disabled=value;
 }
 let selected='all';
 const filter=$('job-filter');
 for(const key of Object.keys(filters)) filter.add(new Option(filters[key],key));
 filter.onchange=()=>{selected=filter.value; render();};
 let busy=false,logTicket=0;
 const target=$('target');
 const online=h=>state.nodes[h.id]?.online;
 function render(){
   const before=target.value;
   current??=state.project;
   const hosts=state.runnable;
   const key=JSON.stringify(hosts.map(h=>[h.id,h.name,!!online(h)]));
   if(target.dataset.key!==key){
     target.dataset.key=key;
     target.replaceChildren(new Option('自动选机',''),...hosts.map(h=>new Option(h.name+(online(h)?'':' · 未接入'),h.id)));
     target.value=before||'';
   }

   $('capacity').textContent = hosts.filter(online).length+' / '+hosts.length+' 可执行节点在线';
   const list=$('job-list'); list.replaceChildren();
   const {rows,counts,errors}=jobBoard(hosts,records,online,selected);
   for(const option of filter.options) option.textContent=filters[option.value]+' · '+counts[option.value];
   filter.value=selected;
   for(const message of errors) list.append(el('p','form-error',message));
   for(const {host:h,id,kind,text} of rows){
       const row=el('button','job-row '+kind);
       row.title=h.name+' / '+id;
       row.append(el('strong','',h.name),el('code','',id.slice(0,8)),el('span','',text));
       row.disabled=!online(h);
       row.onclick=()=>{
         $('fleet-stop').hidden=true;$('log-reload').hidden=false;$('log-title').textContent=h.name+' / '+id.slice(0,8);
         $('log-reload').onclick=async()=>{
           const ticket=++logTicket;
           $('output').textContent='读取日志…';
           try{
             const out=await api.JobOutput(h.id,id);
             if(ticket===logTicket) $('output').textContent=out||'尚无输出';
           }catch(e){if(ticket===logTicket) $('output').textContent=String(e);}
         };
         $('job-log').showModal(); $('log-reload').click();
       };
       list.append(row);
   }
   $('job-count').textContent=counts.all;
   if(!rows.length && counts.all) list.append(el('p','','暂无符合筛选条件的作业。'));
   if(!list.childElementCount) list.append(el('p','',hosts.some(online)?'暂无作业。提交后可在这里查看日志和退出码。':'接入节点后自动查找远端作业。'));
 }
 let renderFrame;
 function queueRender(){
   if(!renderFrame)renderFrame=requestAnimationFrame(()=>{renderFrame=null;render()});
 }
 async function sync(){
   const cache=records,pending=loading;
   await Promise.all(state.runnable.filter(online).map(async h=>{
     if(pending.has(h.id))return;
     pending.add(h.id);
     try{cache.set(h.id,{jobs:await api.RemoteJobs(h.id)});}
     catch(e){cache.set(h.id,{...cache.get(h.id),error:String(e)});}
     finally{pending.delete(h.id);if(cache===records)queueRender();}
   }));
 }
 $('sync-jobs').onclick=sync;
 const manager=models({$,api,toast,confirmAction});
 const history=[];
 const chat=$('conversation'),input=$('command'),choice=$('model-choice');
 const fleet=bindFleet({$,api,state,el,toast,confirmAction,say,input,lock,target,choice});
 let streaming=null;
 function say(role,text){
   const bubble=el('div','bubble '+role,text);
   chat.append(bubble);chat.scrollTop=chat.scrollHeight;return bubble;
 }
 if(api)window.runtime.EventsOn('planner:delta',text=>{
   if(streaming){streaming.raw=(streaming.raw||'')+text;streaming.textContent=streaming.raw.split('\x60\x60\x60json')[0];chat.scrollTop=chat.scrollHeight;}
 });
 function reset(){
   if(busy){toast('当前任务仍在处理');return;}
   history.length=0;chat.replaceChildren();input.value='';target.value='';input.focus();
 }
 choice.onchange=()=>{history.length=0;chat.replaceChildren();};
 async function execute(plan,goal){
   const model=choice.value;
   const allowed=alternatives(plan.command);
   const names=plan.targets.map(({host:h})=>h.name+' · '+h.username+'@'+h.address+':'+h.port);
   const detail=[$('scope-name').textContent,...names,'目录 '+plan.dir,'',plan.command,'','请检查完整命令。作业将使用上述账号运行，命令和输出会保存在远端。',goal?'将向所选模型发送退出码、命令和过滤后的日志尾部（每次最多 1600 字符，仍可能包含敏感信息）。最多重试两次。自动允许的替代命令：'+(allowed.join('、')||'无，需另行批准'):''].join('\n');
   if(!await confirmAction('批准执行 · '+names.length+' 台',detail)){say('helper','未提交。可以继续修改要求。');return;}
   if(goal){
     let stop=false;
     const btn=$('stop-review');
     btn.hidden=false;btn.onclick=()=>{stop=true;btn.hidden=true;};
     $('edit-model').disabled=true;
     say('helper',plan.targets.map(({host},i)=>'节点 '+(i+1)+' · '+host.name).join('，'));
     try{
       const result=await supervise({api,model,goal,plan,stopped:()=>stop,say:text=>say('helper',text),
         validate:h=>{
           const c=state.runnable.find(x=>x.id===h.id);
           if(!online(h)||!c||['username','port','address'].some(k=>c[k]!==h[k]))throw Error('节点已变化');
         },
         approve:(h,cmd)=>confirmAction('核对 AI 修复方案',[h.name,h.username+'@'+h.address+':'+h.port,plan.dir,cmd,'会将过滤后的结果反馈给当前模型。'].join('\n'))
       });
       history.push({role:'assistant',text:'实际执行记录 '+JSON.stringify(result.rows.map(r=>[r.node,r.attempts.map(a=>a.status)]))+' '+result.report});
     }finally{btn.hidden=true;$('edit-model').disabled=false;await sync();}
     return;
   }
   await Promise.all(plan.targets.map(async({host:h})=>{
     try{
       const current=state.runnable.find(row=>row.id===h.id);
       if(!online(h)||!current||current.username!==h.username||current.port!==h.port||current.address!==h.address)throw Error('节点已离线或配置变化，请重新规划');
       const id=await api.SubmitJob(h.id,plan.dir,plan.command);
       say('helper',h.name+' · 已提交 '+id.slice(0,8));
     }catch(e){say('helper',h.name+' · '+String(e));}
   }));
   await sync();
 }
 $('submit-job').onclick=async()=>{
   if(busy)return;
   const goal=input.value.trim();if(!goal){input.focus();return;}
   if(fleet.active())return fleet.submit(goal);
   const nodes=candidates({hosts:state.runnable,nodes:state.nodes},target.value);
   const pinned=state.runnable.find(h=>h.id===target.value);
   if(pinned&&!online(pinned)){openConnect(pinned);return;}
   if(!choice.value){manager.open();return;}
   lock(true);
   input.value='';say('user',goal);
   const bubble=say('assistant','');
   streaming=bubble;
   const messages=[...history.slice(-16),{role:'user',text:goal}];
   try{
     const resources=nodes.map((n,i)=>({node:i+1,...n.stats}));
     const safe=await readOnlyPlan(api,choice.value,goal,nodes.length);
     const reply=safe?null:await api.PlanTask(choice.value,messages,JSON.stringify(resources));
     const plan=safe||workflow(reply)||parsePlan(reply,nodes);
     history.push({role:'user',text:goal},{role:'assistant',text:plan.answer});
     streaming=null; bubble.textContent=plan.answer||'已生成执行计划';
     if(plan.steps){
       if(!nodes.length||nodes.length>12||(plan.steps.includes('verify')&&nodes.length<4))throw Error('请检查在线节点，本轮最多 12 台，分流至少需要 4 台');
       let stop=false;
       const btn=$('stop-review');
       btn.textContent='停止编排';btn.hidden=false;btn.onclick=()=>{stop=true;btn.hidden=true;};
       $('edit-model').disabled=true;
       try{
         const report=await orchestrate({api,model:choice.value,goal,nodes,steps:plan.steps,say:text=>say('helper',text),stop:()=>stop});
         say('assistant',report);
         history.push({role:'assistant',text:report});
       }catch(e){say('helper',String(e));}
       finally{btn.hidden=true;btn.textContent='停止跟踪与重试（远端作业继续）';$('edit-model').disabled=false;}
     }else if(plan.targets){
       bubble.textContent+='\n推荐节点 · '+plan.targets.map(n=>n.host.name).join('、');
       await execute(plan,goal);
     }
   }catch(e){bubble.textContent=String(e);if(!input.value)input.value=goal;}
   finally{streaming=null;lock(false);chat.scrollTop=chat.scrollHeight;}
 };
 input.onkeydown=e=>{if(e.key==='Enter'&&!e.shiftKey&&!e.isComposing){e.preventDefault();$('submit-job').click();}};
 $('manual').onclick=()=>{
   const list=$('manual-node');
   list.replaceChildren(...state.runnable.filter(online).map(h=>new Option(h.name,h.id)));
   if(!list.value){toast('请先接入节点');return;}
   $('manual-dialog').showModal();
 };
 $('manual-submit').onclick=async()=>{
   const host=state.runnable.find(h=>h.id===$('manual-node').value);
   const dir=$('cwd').value.trim(),command=$('manual-command').value;
   if(!host||!dir.startsWith('/')||!command.trim()){ $('manual-error').textContent='请选择在线节点，填写绝对目录和命令';return;}
   $('manual-dialog').close();lock(true);try{await execute({targets:[{host}],dir,command});}finally{lock(false);}
 };
 $('check-pool').onclick=()=>{
   const nodes=candidates({hosts:state.runnable,nodes:state.nodes},'');
   say('helper',nodes.length?'实时资源 · 按可用算力估算排序\n'+nodes.map(({host,stats:s})=>host.name+'   '+s.cores+' 核 · CPU '+(s.cpu==null?'采样中':s.cpu.toFixed(1)+'%')+' · 可用内存 '+s.memoryGiB+' GiB · 可用磁盘 '+s.diskGiB+' GiB').join('\n'):'暂无有效样本。请先接入节点，等待采集完成。');
 };
 setInterval(()=>{if(state.runnable.some(online))sync();},12000);
 return {render,sync,reset,switchProject};
}
