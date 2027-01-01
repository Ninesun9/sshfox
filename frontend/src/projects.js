export const projectPicker=`
<div class="project-picker">
 <div><strong>工作项目</strong><button id="edit-project">资源授权</button><button id="new-project" aria-label="新建项目" title="新建项目">＋</button></div>
 <select id="project" aria-label="切换工作项目"></select>
</div>
<dialog id="project-dialog"><form id="project-form">
 <h2 id="project-title">新建项目</h2>
 <div class="form-row"><label>企业<input required maxlength="48" id="company" list="companies" placeholder="企业名称"><datalist id="companies"></datalist></label>
 <label>项目<input required maxlength="48" id="project-name" placeholder="例如 GEO 月度监测"></label></div>
 <strong>节点授权</strong>
 <p>专属节点仅限同一企业。共享执行允许使用该 SSH 账号运行作业，请为敏感数据配置独立账号。仅导出只允许读取另行授权的副本，无监控和执行权限。</p>
 <div id="grant-list"></div>
 <p>未分配的节点归个人空间。项目权限约束任务调度，不限制本机管理员的终端和文件管理。已提交的计划沿用原授权，若需停止请在常驻总管里取消。保存后仅新版可读取项目配置。</p>
 <p id="project-error" role="alert" class="form-error"></p>
 <div class="dialog-actions"><button type="button" data-close="project-dialog">取消</button><button class="primary">保存项目</button></div>
</form></dialog>`;

export function scopedHosts(hosts,projects,active,execute=false){
 if(!active)return hosts.filter(h=>!projects.some(p=>p.grants[h.id]));
 const grants=projects.find(p=>p.id===active)?.grants;
 const modes=execute?['private','shared']:['private','shared','observe'];
 return hosts.filter(h=>modes.includes(grants?.[h.id]));
}

export function projectsUI({$,api,state,el,change}){
 const picker=$('project'),dialog=$('project-dialog'),company=$('company');
 let editing='',initialized=false;
 function refresh(projects){
   state.projects=projects;
   if(!initialized){
     state.project=localStorage.getItem('sshfox.project')??projects[0]?.id??'';
     initialized=true;
   }
   if(!projects.some(p=>p.id===state.project))state.project='';
   picker.replaceChildren(new Option('个人空间',''));
   const companies=[...new Set(projects.map(p=>p.company))];
   $('companies').replaceChildren(...companies.map(c=>new Option(c,c)));
   for(const c of companies){
     const group=el('optgroup');group.label=c;
     for(const p of projects.filter(x=>x.company===c))group.append(new Option(c+' · '+p.name,p.id));
     picker.append(group);
   }
   picker.value=state.project;
   $('edit-project').hidden=!state.project;
   $('scope-name').textContent=picker.selectedOptions[0].text;
 }
 function activate(id){
   state.project=id;localStorage.setItem('sshfox.project',id);
   refresh(state.projects);change();
 }
 picker.onchange=()=>activate(picker.value);
 function edit(p){
   editing=p?.id||'';
   $('project-title').textContent=p?'项目与资源授权':'新建项目';
   company.value=p?.company||'';company.disabled=!!p;
   $('project-name').value=p?.name||'';
   $('project-error').textContent='';
   const list=$('grant-list');list.replaceChildren();
   for(const h of state.hosts){
     const others=state.projects.filter(x=>x.id!==editing&&x.grants[h.id]);
     const owner=others.find(x=>x.grants[h.id]==='private')?.company;
     const row=el('label','grant-row'),info=el('span'),mode=el('select');
     info.append(el('strong','',h.name),el('small','',owner?'专属 · '+owner:others.length?'另有 '+others.length+' 个共享项目':'无其他授权'));
     mode.dataset.node=h.id;
     mode.append(new Option('不授权',''));
     if(!others.length||owner)mode.append(new Option('企业专属','private'));
     if(!owner)mode.append(new Option('共享执行','shared'),new Option('共享 · 仅监控','observe'),new Option('共享 · 仅导出','export'));
     mode.value=p?.grants[h.id]||'';
     row.append(info,mode);list.append(row);
   }
   dialog.showModal();
 }
 $('new-project').onclick=()=>edit();
 $('edit-project').onclick=()=>edit(state.projects.find(p=>p.id===state.project));
 $('project-form').onsubmit=async e=>{
   e.preventDefault();
   const save=e.currentTarget.querySelector('.primary');save.disabled=true;
   try{
     const grants=Object.fromEntries([...$('grant-list').querySelectorAll('select')].filter(s=>s.value).map(s=>[s.dataset.node,s.value]));
     const p=await api.SaveProject({id:editing,company:company.value,name:$('project-name').value,grants});
     state.projects=await api.Projects();dialog.close();activate(p.id);
   }catch(e){$('project-error').textContent=String(e)}
   finally{save.disabled=false}
 };
 return {refresh};
}
