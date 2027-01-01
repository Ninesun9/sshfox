import test from 'node:test';
import assert from 'node:assert/strict';
import {bindFleet,reserveRequest} from './fleet.js';

test('确认期间切换项目，即使又切回也不派发总管任务',async t=>{
  t.mock.method(globalThis,'setInterval',()=>0);
  const fields={},$=id=>fields[id]??={};
  $('fleet-list').replaceChildren=()=>{};
  const state={project:'A'},messages=[];
  let sent=0;
  const api={FleetKind:async()=>'inspect',FleetRequest:async()=>{sent++}};
  const descriptor=Object.getOwnPropertyDescriptor(globalThis,'localStorage');
  Object.defineProperty(globalThis,'localStorage',{configurable:true,value:{getItem:()=>null,setItem:()=>{}}});
  t.after(()=>{
    if(descriptor)Object.defineProperty(globalThis,'localStorage',descriptor);
    else delete globalThis.localStorage;
  });
  $('fleet-frequency').value='now';
  const fleet=bindFleet({$,api,state,input:{},target:{},choice:{},lock:()=>{},toast:m=>messages.push(m),
    confirmAction:async()=>{
      state.project='B';fleet.reset();
      state.project='A';fleet.reset();
      return true;
    }});
  await fleet.submit('分析负载');
  assert.equal(sent,0);
  assert.match(messages[0],/重新确认/);
});

test('回执丢失时按项目和请求复用编号，不保存任务原文',async()=>{
  const db=new Map();
  const storage={getItem:k=>db.get(k),setItem:(k,v)=>db.set(k,v)};
  const reserve=(project='A')=>reserveRequest(storage,project,'submit','测试内容');
  const first=await reserve();
  assert.deepEqual(await reserve(),first);
  assert.notEqual((await reserve('B')).id,first.id);
  assert.ok(!JSON.stringify([...db]).includes('测试内容'));
  db.delete(first.key);
  assert.notEqual((await reserve()).id,first.id);
});
