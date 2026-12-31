const labels={resources:'资源快照',latency:'节点响应',matrix:'双跳链路',verify:'分流与模拟切换',report:'结果汇报'};
export function workflow(text){
 const match=text.match(/\x60{3}json\s*([\s\S]*?)\x60{3}\s*$/i);
 if(!match)return;
 let p;
 try{p=JSON.parse(match[1])}catch{return}
 if(!p?.steps)return;
 if(!Array.isArray(p.steps)||p.steps.some(k=>typeof k!=='string'||!Object.hasOwn(labels,k)))throw Error('计划包含未知工具');
 const selected=new Set([...p.steps,'report']);
 if(selected.has('verify'))selected.add('matrix');
 if(selected.has('matrix'))selected.add('latency');
 const steps=Object.keys(labels).filter(k=>selected.has(k));
 return {answer:'只读计划 · '+steps.map(k=>labels[k]).join(' → ')+(selected.has('matrix')?'\n仅测试授权节点到 example.com 的 HTTPS 请求，不部署服务。':''),steps};
}
export async function orchestrate({api,model,goal,nodes,steps,say,stop}){
 const name=i=>nodes[i-1].host.name;
 const id=i=>nodes[i-1].host.id;
 const ids=nodes.map((_,i)=>i+1);
 const evidence={goal,steps,nodes:ids,results:{},issues:[]};
 const results=evidence.results;
 const check=()=>{if(stop())throw Error('已停止编排')};
 const path=async(entry,exit)=>{
   check();
   try{return {entry,exit,timesMs:await api.MeasurePath(id(entry),id(exit))}}
   catch{return {entry,exit,failed:true}}
 };
 const describe=p=>name(p.entry)+' → '+name(p.exit)+'  '+(p.failed?'失败':p.timesMs.slice(1).join(' / ')+' ms');
 const decide=async(tool,validate)=>{
   for(let attempt=0;attempt<3;attempt++){
     check();
     const raw=await api.NextAction(model,JSON.stringify({...evidence,allowed:[tool]}));
     check();
     let p;
     try{p=JSON.parse(raw.trim().replace(/^\x60{3}(?:json)?/i,'').replace(/\x60{3}$/,''))}catch{}
     if(p?.tool===tool&&typeof p.reason==='string'&&p.reason.trim()&&validate(p))return p;
     evidence.issues.push('上次 '+tool+' 返回无效，必须按格式使用不同的有效编号，验证须有四条已测通的交叉路径');
   }
   throw Error('模型未给出可验证的选择');
 };
 const pair=x=>Array.isArray(x)&&x.length===2&&x[0]!==x[1]&&x.every(i=>ids.includes(i));
 const usable=(i,j)=>results.matrix.some(p=>p.entry===i&&p.exit===j&&!p.failed)&&!results.verify.some(p=>p.entry===i&&p.exit===j&&p.failed);
 say(ids.map(i=>i+' · '+name(i)).join('，'));
 for(const [index,tool] of steps.entries()){
   check();
   say((index+1)+' / '+steps.length+'　'+labels[tool]);
   try{
     if(tool==='resources'){
       results.resources=nodes.map((n,i)=>({node:i+1,...n.stats}));
     }else if(tool==='latency'){
       results.latency=await Promise.all(ids.map(async i=>{
         try{const ms=await api.MeasureNode(id(i));return {node:i,medianMs:ms.sort((a,b)=>a-b)[1]}}
         catch{return {node:i,failed:true}}
       }));
       say(results.latency.map(x=>name(x.node)+'  '+(x.failed?'失败':x.medianMs+' ms')).join('\n'));
     }else if(tool==='matrix'){
       results.matrix=[];
       for(let round=0;round<2;round++){
         const p=await decide(tool,p=>pair(p.entries)&&p.entries.every(i=>Number.isFinite(results.latency[i-1].medianMs))&&(!round||p.entries.some(i=>!results.matrix.some(x=>x.entry===i))));
         say(p.reason);
         for(const i of p.entries){
           const todo=ids.filter(j=>j!==i&&!results.matrix.some(x=>x.entry===i&&x.exit===j));
           for(let k=0;k<todo.length;k+=4){
             const batch=await Promise.all(todo.slice(k,k+4).map(j=>path(i,j)));
             results.matrix.push(...batch);say(batch.map(describe).join('\n'));
           }
         }
         if(!steps.includes('verify')||ids.filter(j=>p.entries.every(i=>results.matrix.some(x=>x.entry===i&&x.exit===j&&!x.failed))).length>=2)break;
         evidence.issues.push('共同出口不足，换入口重测');
       }
     }else if(tool==='verify'){
       results.verify=[];
       for(let round=0;round<3;round++){
         const p=await decide(tool,p=>pair(p.entries)&&pair(p.exits)&&p.entries.every(i=>p.exits.every(j=>usable(i,j))));
         say(p.reason);
         const [a]=p.entries,[x]=p.exits;
         const unavailable=new Set();
         let cursor=0;
         for(const [stage,removed] of [['轮询 A'],['轮询 B'],['模拟摘除出口 A',x],['再摘除主入口',a]]){
           if(removed)unavailable.add(removed);
           const i=p.entries.find(n=>!unavailable.has(n));
           const exits=p.exits.filter(n=>!unavailable.has(n)&&usable(i,n));
           const j=exits[cursor++%exits.length];
           if(!i||!j)throw Error('无可用路径');
           const r={stage,round,...await path(i,j)};
           results.verify.push(r);say(stage+' · '+describe(r));
           if(r.failed)break;
         }
         if(!results.verify.at(-1).failed)break;
         evidence.issues.push('验证失败，排除此路径后重选');
       }
     }else{
       const counts=['matrix','verify'].filter(k=>steps.includes(k)).map(k=>{
         const rows=results[k]||[];
         return labels[k]+'通过 '+rows.filter(x=>!x.failed).length+' / '+rows.length;
       });
       const completed=results.verify?.filter(x=>x.round===results.verify.at(-1).round&&!x.failed)||[];
       if(completed.length===4)counts.push('主入口 '+name(completed[0].entry)+'，备用入口 '+name(completed[3].entry)+'，出口 '+name(completed[0].exit)+'、'+name(completed[1].exit));
       else if(steps.includes('verify'))counts.push('分流验证未完成');
       const summary=[...counts,...evidence.issues].join('\n');
       if(summary)say(summary);
       const reply=await decide(tool,()=>true);
       return summary+'\n'+reply.reason;
     }
   }catch(e){
     check();
     if(tool==='report')throw Error('模型汇报失败，以上为本机实测记录');
     const reason=labels[tool]+'未完成 · '+String(e);
     evidence.issues.push(reason);say(reason);
   }
 }
}

// 网络验证只能选择有界工具，模型输出不能切换到命令执行。
export async function readOnlyPlan(api,model,goal,count){
 if(!/分流|双跳|故障切换|入口.*出口|负载均衡/.test(goal)||!/检查|验证|测|评估|演练/.test(goal))return null;
 const allowed=Object.keys(labels);
 const required=/分流|故障切换|负载均衡/.test(goal)?allowed:['latency','matrix','report'];
 const raw=await api.NextAction(model,JSON.stringify({goal,count,allowed:['plan'],tools:allowed,required}));
 let p;
 try{p=JSON.parse(raw.trim().replace(/^\x60{3}(?:json)?/i,'').replace(/\x60{3}$/,''))}catch{}
 const valid=p?.tool==='plan'&&Array.isArray(p.steps)&&p.steps.every(k=>allowed.includes(k));
 const steps=[...new Set([...(valid?p.steps:[]),...required])];
 const plan=workflow('\x60\x60\x60json'+JSON.stringify({steps})+'\x60\x60\x60');
 if(!valid)plan.answer='模型格式异常，使用内置只读计划。\n'+plan.answer;
 return plan;
}
