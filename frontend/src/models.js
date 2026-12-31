export const modelDialog=`<dialog id="model-dialog">
 <div class="dialog-heading"><h2>AI 模型</h2><button class="icon-button" data-close="model-dialog" aria-label="关闭模型设置">×</button></div>
 <select id="profile" aria-label="编辑模型"></select>
 <div class="presets"><button id="deepseek">DeepSeek 预设</button><button id="local-model">本机兼容服务</button></div>
 <label>名称<input id="model-name" placeholder="常用模型"></label>
 <label>Base URL<input id="endpoint" placeholder="https://api.example.com/v1" spellcheck="false"></label>
 <label>模型 ID<input id="model-id" placeholder="模型服务中的实际 ID" spellcheck="false"></label>
 <label>API Key<input id="model-key" type="password" autocomplete="off" placeholder="编辑时留空保留原值，本机无鉴权服务可留空"></label>
 <label><input id="default-model" type="checkbox"> 设为默认模型</label>
 <p class="form-note">配置由当前 Windows 用户加密保存。测试会用当前表单发一次最小请求。对话时发送需求、对话历史和匿名资源指标。</p>
 <p id="model-status" role="status"></p>
 <div class="dialog-actions"><button id="remove-model">删除</button><button id="test-model">测试连通性</button><button class="primary" id="save-model">保存</button></div>
</dialog>`;

export function models({$,api,toast,confirmAction}){
 let list=[];
 const dialog=$('model-dialog'), profile=$('profile'), picker=$('model-choice');
 const status=$('model-status'),key=$('model-key');
 function populate(m={}){
   $('model-name').value=m.name||'';
   $('endpoint').value=m.baseURL||'';
   $('model-id').value=m.modelID||'';
   key.value='';
   $('default-model').checked=m.isDefault??!list.length;
   $('remove-model').hidden=!m.id;
   status.textContent='';
 }
 function edit(){populate(list.find(m=>m.id===profile.value));}
 async function load(selected){
   list=api?await api.Models():[];
   profile.replaceChildren(new Option('＋ 添加模型',''),...list.map(m=>new Option(m.name+(m.isDefault?' · 默认':''),m.id)));
   picker.replaceChildren(...(list.length?list.map(m=>new Option(m.name,m.id)):[new Option('配置模型','')]));
   picker.value=selected||list.find(m=>m.isDefault)?.id||'';
 }
 function open(){profile.value=picker.value;edit();dialog.showModal();}
 profile.onchange=edit;
 dialog.onclose=()=>{key.value='';};
 $('deepseek').onclick=()=>{profile.value='';populate({name:'DeepSeek',baseURL:'https://api.deepseek.com/v1',modelID:'deepseek-chat',isDefault:true});};
 $('local-model').onclick=()=>{profile.value='';populate({name:'本机模型',baseURL:'http://127.0.0.1:11434/v1'});$('model-id').focus();};
 async function apply(test){
   const m={id:profile.value,name:$('model-name').value.trim(),modelID:$('model-id').value.trim(),baseURL:$('endpoint').value.trim(),isDefault:$('default-model').checked};
   if(/^http:/i.test(m.baseURL)&&!await confirmAction('确认使用明文 HTTP','请求内容及 API Key 可能被网络中的其他人读取。请仅用于可信的本机或内网服务。'))return;
   const btn=$(test?'test-model':'save-model');
   btn.disabled=true;status.textContent=test?'正在测试…':'保存中…';
   try{
    if(test){await api.TestModel(m,key.value);status.textContent='连接成功，模型已返回内容。';}
    else{const id=await api.SaveModel(m,key.value);await load(id);dialog.close();toast('模型已保存');}
   }catch(e){status.textContent=String(e);}
   finally{btn.disabled=false;}
 }
 $('save-model').onclick=()=>apply(false);
 $('test-model').onclick=()=>apply(true);
 $('remove-model').onclick=async()=>{
  if(!await confirmAction('删除模型','删除本机配置和对应的加密 API Key？'))return;
  try{await api.DeleteModel(profile.value);await load();dialog.close();}catch(e){status.textContent=String(e);}
 };
 $('model-settings').onclick=open;
 $('edit-model').onclick=open;
 load().catch(e=>toast(String(e)));
 return {open};
}
