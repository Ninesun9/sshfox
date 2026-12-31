import test from 'node:test';
import assert from 'node:assert/strict';
import {candidates,parsePlan} from './planning.js';

test('自动选机排除离线和过期节点并按资源排序',()=>{
 const s={hosts:['a','b','c','d'].map(id=>({id})),nodes:{}};
 const node=cores=>({online:true,at:50000,data:{cpu:40,load:1,cores,memoryKiB:1048576,diskKiB:2097152}});
 s.nodes.a=node(2);s.nodes.b=node(8);s.nodes.c={...node(24),at:0};
 const list=candidates(s,'',51000);
 assert.deepEqual(list.map(n=>n.host.id),['b','a']);
 assert.equal(candidates(s,'a',51000).length,1);
 const plan=node=>parsePlan('建议\n\x60\x60\x60json\n'+JSON.stringify({node,dir:'/',command:'pwd'})+'\n\x60\x60\x60',list);
 assert.equal(plan(1).targets[0].host.id,'b');
 assert.equal(plan('all').targets.length,2);
 assert.equal(plan(4).targets,undefined);
 assert.equal(plan(-1).targets,undefined);
 assert.equal(parsePlan('普通对话',list).targets,undefined);
});
