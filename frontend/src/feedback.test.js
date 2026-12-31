import test from 'node:test';
import assert from 'node:assert/strict';
import {supervise,excerpt} from './feedback.js';
async function simulate(status,commands){
 const sent=[],asks=[];
 const api={
  SubmitJob:async(h,d,c)=>{sent.push(c);return 'job'},
  RemoteJobs:async()=>({job:status}),
  JobOutput:async()=>'invalid option',
  ReviewTask:async()=>JSON.stringify({report:'复核',retry:[{node:1,command:commands.shift()}]})
 };
 await supervise({api,model:'m',goal:'内存',plan:{targets:[{host:{id:'1',name:'A'}}],dir:'/',command:'free -m'},validate:()=>{},approve:async(h,c)=>{asks.push(c);return false},say:()=>{}});
 return {sent,asks};
}
test('成功不重试',async()=>assert.deepEqual((await simulate('done',['free'])).sent,['free -m']));
test('最多重试两次',async()=>assert.equal((await simulate('failed-1',['free','free -k','free -h'])).sent.length,3));
test('越界命令需批准',async()=>assert.deepEqual(await simulate('failed-1',['free && echo changed']),{sent:['free -m'],asks:['free && echo changed']}));
test('重复命令不运行',async()=>assert.equal((await simulate('failed-1',['free -m'])).sent.length,1));
test('过滤敏感信息',()=>assert.ok(!excerpt('password=sample').includes('sample')));
