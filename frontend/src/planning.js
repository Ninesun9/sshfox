export function candidates(state,selection,now=Date.now()){
 return state.hosts.flatMap(host=>{
   const s=state.nodes[host.id],d=s?.data;
   if(!s?.online || (selection && host.id!==selection))return [];
   const fresh=d && !s.error && now-s.at<=30000;
   if(!fresh&&!selection)return [];
   const score=fresh?d.cores*(1-(d.cpu??0)/100)-d.load:0;
   return [{host,score,stats:fresh?{cores:d.cores,cpu:d.cpu,load:d.load,memoryGiB:Math.round(d.memoryKiB/1048576*10)/10,diskGiB:Math.round(d.diskKiB/1048576),gpu:d.gpus}:null}];
 }).sort((a,b)=>b.score-a.score||(b.stats?.memoryGiB||0)-(a.stats?.memoryGiB||0));
}

export function parsePlan(text,nodes){
 const parts=text.match(/^([\s\S]*?)\x60{3}json\s*([\s\S]*?)\x60{3}\s*$/i);
 if(!parts)return {answer:text};
 let p;
 try{p=JSON.parse(parts[2]);}catch{return {answer:text};}
 const targets=p?.node==='all'?nodes:Number.isInteger(p?.node)&&p.node>0&&p.node<=nodes.length?[nodes[p.node-1]]:[];
 if(!targets.length||!targets[0]||p.node<1||typeof p.dir!=='string'||!p.dir.startsWith('/')||/[\0\r\n]/.test(p.dir)||typeof p.command!=='string'||!p.command.trim())return {answer:text};
 return {answer:parts[1].trim(),targets,dir:p.dir,command:p.command};
}
