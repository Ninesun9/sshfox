const labels={cancelled:'已取消',queued:'排队中',running:'执行中',done:'已完成',failed:'未完成',unknown:'待核实'};
export function bindFleet({$,api,state,el,toast,confirmAction,say,input,lock,target,choice}){
 const toggle=$('fleet-mode'),panel=$('fleet-panel'),jobs=$('fleet-list'),status=$('fleet-status');
 const placeholder=input.placeholder,frequency=$('fleet-frequency'),at=$('fleet-at'),stop=$('fleet-stop');
 const example='生成 GitLab 的 GEO 周报，对比 GitHub 和 Bitbucket，检查官方资料、近七天社区讨论和模型推荐表现，保存报告。';
 frequency.onchange=()=>{at.hidden=frequency.value==='now'};
 $('fleet-example').onclick=async()=>{if(input.value.trim()&&!await confirmAction('使用周报示例','替换当前未发送的草稿？'))return;input.value=example;input.focus()};
 let generation=0,loading=false,ticket=0;
 const active=()=>toggle.checked;
 const call=async(mode,id='',goal='')=>JSON.parse(await api.FleetRequest(state.project,mode,id,goal));
 async function show(job,plansOnly=false){
   const id=job.ID;
   stop.hidden=!(job.At&&job.State==='queued');
   stop.onclick=async()=>{
     if(!await confirmAction('取消计划','停止这项排队任务及其后续周期？'))return;
     try{if(await call('cancel',id)!==id)throw Error('取消未确认');$('job-log').close();toast('计划已取消');await refresh()}catch(e){toast(String(e))}
   };
   ++ticket;
   $('log-title').textContent='常驻总管 · '+id.slice(0,8);
   $('log-reload').hidden=plansOnly;
   if(plansOnly){
     $('log-reload').onclick=null;
     $('output').textContent=(job.Weekly?'每周计划':'定时计划')+' · '+new Date(job.At*1000).toLocaleString()+'\n当前项目无执行权限，只可取消本计划。';
     $('job-log').showModal();return;
   }
   $('log-reload').onclick=async()=>{
     const seq=++ticket;
     $('output').textContent='读取服务器记录…';
     try{
       const result=await call('read',id);
       if(seq!==ticket)return;
       if(result.state==='done'&&result.log.includes('报告已保存 · ')){
         const md=await call('report',id);
         if(seq===ticket)$('output').textContent=md+'\n任务记录\n'+result.log;
         return;
       }
       if(seq===ticket)$('output').textContent=(labels[result.state]||'待核实')+'\n'+(result.log||'总管已收到任务，请稍后刷新。');
     }catch(e){if(seq===ticket)$('output').textContent=String(e)}
   };
   $('job-log').showModal();$('log-reload').click();
 }
 async function refresh(){
   if(!active()||loading||!state.project)return;
   const n=generation;loading=true;
   try{
     const data=await call('status');
     if(n!==generation)return;
     const nodes=Object.entries(data.nodes);
     status.textContent=data.plansOnly?'仅可管理本项目待执行的计划':'项目心跳 · '+nodes.filter(([,b])=>b.Online).length+' / '+nodes.length+' 在线';
     status.title=nodes.map(([id,b])=>(state.hosts.find(h=>h.id===id)?.name||id.slice(0,8))+' · '+(b.Online?b.Cores+' 核 · 负载 '+b.Load+' · 可用 '+b.Memory+' MiB':'离线')+' · '+(b.At?new Date(b.At*1000).toLocaleTimeString():'未采样')).join('\n');
     jobs.replaceChildren();
     for(const j of data.jobs){
       const row=el('button','job-row '+j.State);
       row.dataset.request=j.ID;
       row.append(el('strong','',j.Title||'总管任务'),el('code','',j.ID.slice(0,8)),el('span','',labels[j.State]||'待核实'));
       if(j.At){const date=new Date(j.At*1000).toLocaleString();row.title=date; if(j.State==='queued')row.lastChild.textContent=(j.Weekly?'每周 · ':'定时 · ')+date;}
       row.onclick=()=>show(j,data.plansOnly);jobs.append(row);
     }
   }catch(e){if(n===generation){status.textContent=String(e);status.title='';jobs.replaceChildren()}}
   finally{if(n===generation)loading=false}
 }
 function reset(){
   frequency.value='now';at.hidden=true;at.value='';stop.hidden=true;
   generation++;loading=false;ticket++;
   toggle.checked=!!state.project&&localStorage.getItem('sshfox.fleet.'+state.project)==='1';
   panel.hidden=!active();jobs.replaceChildren();status.textContent='读取心跳…';status.title='';
   target.hidden=choice.hidden=$('edit-model').hidden=active();
   input.placeholder=active()?'交给常驻总管，例如「检查项目节点负载并推荐空闲机器」':placeholder;
   if(active())refresh();
 }
 toggle.onchange=()=>{
   if(!state.project){toggle.checked=false;toast('请先选择工作项目');return}
   localStorage.setItem('sshfox.fleet.'+state.project,active()?'1':'0');reset();
 };
 $('fleet-refresh').onclick=refresh;
 setInterval(refresh,8000);
 async function submit(goal){
   const project=state.project,version=generation;
   const checkScope=()=>{
     if(project!==state.project||version!==generation)throw Error('项目或总管设置已变化，请重新确认任务');
   };
   lock(true);
   try{
     const kind=await api.FleetKind(goal),geo=kind==='geo';
     checkScope();
     const timed=frequency.value!=='now',weekly=frequency.value==='weekly';
     const epoch=timed?Math.floor(new Date(at.value).getTime()/1000):0;
     if(timed&&(!epoch||epoch<=Date.now()/1000)){toast('请选择未来的本地时间');return}
     if(weekly&&!geo){toast('周期执行目前支持 GEO 周报');return}
     if(geo&&!/GitLab|GitHub|Bitbucket/i.test(goal)){toast('请先写目标品牌 GitLab、GitHub 或 Bitbucket');return}
     const schedule=timed?(weekly?'每周重复，首次 ':'定时一次，')+new Date(epoch*1000).toLocaleString():'仅运行一次';
     const notice=geo?'按首个品牌生成开发平台周报。总管将查询 Hacker News、采集官方文档、运行五组模型盲测并保存结果。每次最多 11 次模型请求，按供应商计费。':kind==='sum'?'本次任务为固定计算，必须核验 1 至 10000 的整数和与偶数和。':'本次仅分析节点资源和推荐选机，不执行计算。';
     if(!await confirmAction('交给常驻总管 · '+$('scope-name').textContent,goal+'\n\n'+schedule+'\n'+notice+'任务将保存在总管，可能发送给模型。请勿输入密钥。'))return;
     const body=timed?JSON.stringify({Goal:goal,At:epoch,Weekly:weekly}):goal;
     const mode=timed?'schedule':'submit';
     checkScope();
     const receipt=await reserveRequest(localStorage,project,mode,body);
     checkScope();
     const id=await call(mode,receipt.id,body);
     if(id!==receipt.id)throw Error('任务编号不一致');
     localStorage.removeItem(receipt.key);
     if(project!==state.project||version!==generation)return;
     frequency.value='now';frequency.onchange();at.value='';
     if(input.value.trim()===goal)input.value='';
     say('user',goal);say('helper','总管已接收 · '+id.slice(0,8)+'。现在可以关闭电脑，在「总管任务」查看报告。');
     await refresh();
   }catch(e){toast(String(e))}
   finally{lock(false)}
 }
 return {reset,active,submit};
}

// 未确认回执仅保存请求摘要与随机编号。切换项目或重启不改变同一请求的编号。
export async function reserveRequest(storage,project,mode,body){
 const digest=await crypto.subtle.digest('SHA-256',new TextEncoder().encode(JSON.stringify([project,mode,body])));
 const key='sshfox.receipt.'+Array.from(new Uint8Array(digest),x=>x.toString(16).padStart(2,'0')).join('');
 const previous=storage.getItem(key);
 if(previous && !/^[0-9a-f]{32}$/.test(previous))throw Error('本地回执损坏，请先核对总管任务');
 const id=previous||crypto.randomUUID().replaceAll('-','');
 if(!previous)storage.setItem(key,id);
 return {key,id};
}
