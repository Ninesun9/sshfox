const groups=[
 ['free -m','free -h','free -k','free','cat /proc/meminfo'],
 ['df -Pk /','df -h /','df -k /','df /'],
 ['uptime','uptime -p','cat /proc/loadavg']
];
export function alternatives(cmd){
 return (groups.find(g=>g.includes(cmd)||(g[0].split(' ')[0]===cmd.split(' ')[0]&&/^(free|uptime|df) --[a-z-]+$/.test(cmd)))||[]).filter(c=>c!==cmd);
}
export function excerpt(raw){
 if(/BEGIN .*PRIVATE KEY|password|passwd|secret|token|authorization|api[_ -]?key|口令|密码|凭据|sk-[\w-]+/i.test(raw))return '疑似敏感内容，已在本机截留';
 return raw.replace(/https?:\/\/\S+|(?:\d{1,3}\.){3}\d{1,3}|[\w+/=-]{32,}/g,'[隐藏]').slice(-1600);
}
const sleep=ms=>new Promise(r=>setTimeout(r,ms));
export async function supervise({api,model,goal,plan,validate,approve,say,stopped=()=>false}){
 const rows=plan.targets.map(({host},i)=>({host,node:i+1,attempts:[]}));
 async function run(row,command){
   const {host:h,attempts}=row;
   const a={command:excerpt(command),status:'未提交'};
   attempts.push(a);
   try{
     validate(h);
     if(stopped())return;
     a.status='提交未确认';
     const id=await api.SubmitJob(h.id,plan.dir,command);
     a.status='状态待核实';
     say(h.name+' · 第 '+attempts.length+' 次 · '+id.slice(0,8));
     let misses=0;
     while(!stopped()){
       let status;
       try{validate(h);status=(await api.RemoteJobs(h.id))[id];}catch{}
       if(status==='done'||/^failed-\d+$/.test(status)){
         a.status=status;
         say(h.name+' · 退出码 '+(status==='done'?0:status.slice(7)));
         validate(h);
         a.log=excerpt(await api.JobOutput(h.id,id));
         if(status!=='done')a.alternatives=alternatives(command);
         return;
       }
       if(status==='running')misses=0;
       else if(++misses>=8)return;
       await sleep(2500);
     }
   }catch(e){say(h.name+' · '+a.status+'，请核对远端记录。'+(a.status==='提交未确认'?String(e):''));}
 }
 await Promise.all(rows.map(r=>run(r,plan.command)));
 let report='';
 try{
   for(let round=0;round<=2&&!stopped();round++){
     const eligible=rows.filter(r=>r.attempts.at(-1).log!==undefined&&/^failed-/.test(r.attempts.at(-1).status)&&r.attempts.length===round+1);
     const final=round===2||!eligible.length;
     const data={goal,final,nodes:rows.map(({node,attempts})=>({node,attempts,canRetry:!final&&eligible.some(r=>r.node===node)}))};
     const raw=await api.ReviewTask(model,JSON.stringify(data));
     if(stopped())break;
     const reply=JSON.parse(raw.trim().replace(/^\x60{3}(?:json)?\s*/i,'').replace(/\s*\x60{3}$/,''));
     if(typeof reply.report!=='string'||!reply.report.trim())throw Error();
     report=reply.report;
     say('AI 复核 · '+report);
     if(final||!Array.isArray(reply.retry))break;
     const pending=[];
     for(const r of eligible){
       const cmd=reply.retry.find(p=>p?.node===r.node)?.command;
       if(typeof cmd!=='string'||!cmd.trim()||cmd.length>8192||cmd.includes('\0')||r.attempts.some(a=>a.command===excerpt(cmd)))continue;
       if(!alternatives(plan.command).includes(cmd)&&!await approve(r.host,cmd))continue;
       if(!stopped())pending.push(run(r,cmd));
     }
     if(!pending.length)break;
     report='';
     await Promise.all(pending);
   }
 }catch{say('AI 复核不可用或回复格式异常，已停止重试。请查看远端日志。');}
 const summary=rows.map(r=>r.host.name+' · '+r.attempts.map(a=>a.status==='done'?'成功 0':a.status.replace('failed-','失败 ')).join(' → ')).join('\n');
 say((stopped()?'已停止跟踪，远端作业可能仍在执行':'执行汇总')+'\n'+summary);
 return {rows,report};
}
