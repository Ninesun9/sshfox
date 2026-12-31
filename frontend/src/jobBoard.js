export const filters={all:'全部',running:'运行中',failed:'失败',unknown:'待核实',done:'已完成'};

export function jobBoard(hosts,records,online,selected='all'){
  const groups={running:[],failed:[],unknown:[],done:[]};
  const errors=[];
  // 仅遍历当前项目仍有执行权的主机，缓存不能作为授权依据。
  for(const host of hosts){
    const record=records.get(host.id);
    if(!record) continue;
    const connected=online(host);
    if(connected && record.error) errors.push(host.name+' · '+record.error);
    for(const [id,status] of Object.entries(record.jobs||{})){
      const failed=/^failed-([0-9]+)$/.exec(status);
      const last=failed?'失败 · '+failed[1]:status==='running'?'运行中':status==='done'?'已完成 · 0':'';
      const stale=!connected || !!record.error;
      const kind=stale || !last?'unknown':failed?'failed':status;
      const text=stale && last?'待核实 · 上次'+last:last || '待核实';
      groups[kind].push({host,id,kind,text});
    }
  }
  const all=Object.values(groups).flat();
  const counts={all:all.length};
  for(const [key,items] of Object.entries(groups)) counts[key]=items.length;
  return {rows:selected==='all'?all:groups[selected],counts,errors};
}
