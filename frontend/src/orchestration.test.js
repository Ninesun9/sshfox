import {test} from 'node:test';
import assert from 'node:assert/strict';
import {workflow,orchestrate} from './orchestration.js';
const steps=workflow('计划\n\x60\x60\x60json\n{"steps":["verify"]}\n\x60\x60\x60').steps;
test('补齐依赖，未知工具拒绝',()=>{
 assert.deepEqual(steps,['latency','matrix','verify','report']);
 assert.throws(()=>workflow('\x60\x60\x60json{"steps":["shell"]}\x60\x60\x60'));
});
test('验证失败后根据模型新方案换出口，越界节点不会被调用',async()=>{
 const nodes=[1,2,3,4,5].map(id=>({host:{id,name:String(id)}}));
 let attempts=0,verified=false;
 const api={
  MeasureNode:async()=>[10,5,3],
  MeasurePath:async(i,j)=>{
   assert.ok(i<=2&&j<=5&&i!==j);
   if(++attempts===9)throw Error('模拟中断');
   return [1,2,3];
  },
  NextAction:async(_,e)=>{
   const {allowed:[tool],results}=JSON.parse(e);
   if(tool==='report')verified=results.verify.length===5&&results.verify[1].exit===5;
   return JSON.stringify({tool,reason:'测试',entries:[1,2],exits:attempts>8?[5,4]:[3,4]});
  }
 };
 await orchestrate({api,nodes,steps,stop:()=>false,say:()=>{}});
 assert.ok(verified);
});
test('取消后不再调用下一步',async()=>{
 let stopped=false;
 const nodes=[1,2,3,4].map(id=>({host:{id,name:String(id)}}));
 await assert.rejects(orchestrate({api:{MeasureNode:async()=>{stopped=true;return [3,1,2]}},nodes,steps,stop:()=>stopped,say:()=>{}}),/停止编排/);
});
test('模型重复越界编号时不发起双跳',async()=>{
 let calls=0;
 const nodes=[1,2,3,4].map(id=>({host:{id,name:String(id)}}));
 const api={MeasureNode:async()=>[1,2,3],MeasurePath:async()=>{calls++},NextAction:async(_,data)=>JSON.stringify({tool:JSON.parse(data).allowed[0],reason:'检查',entries:[1,99],exits:[2,3]})};
 const report=await orchestrate({api,nodes,steps,stop:()=>false,say:()=>{}});
 assert.equal(calls,0);assert.match(report,/验证未完成/);
});
test('分流请求遇到命令回复仍只调用只读流程',async()=>{
 const {readOnlyPlan}=await import('./orchestration.js');
 const p=await readOnlyPlan({NextAction:async()=>'{"command":"echo unexpected"}'},'m','测试分流',6);
 assert.equal(p.steps.length,5);assert.equal(p.command,undefined);
});
