import test from 'node:test';
import assert from 'node:assert/strict';
import {jobBoard} from './jobBoard.js';

const hosts=[{id:'a',name:'甲'},{id:'b',name:'乙'}];
const cache=new Map([
  ['a',{jobs:{one:'done',two:'failed-7',three:'unknown'}}],
  ['b',{jobs:{four:'running'}}]
]);
test('跨节点按状态排列，筛选不改变总数和退出码',()=>{
  const all=jobBoard(hosts,cache,()=>true);
  assert.deepEqual(all.rows.map(r=>r.id),['four','two','three','one']);
  const failed=jobBoard(hosts,cache,()=>true,'failed');
  assert.deepEqual(failed.counts,{all:4,running:1,failed:1,unknown:1,done:1});
  assert.deepEqual(failed.rows.map(r=>r.text),['失败 · 7']);
});
test('断线和刷新失败均不沿用旧状态，恢复后重新统计',()=>{
  const broken=new Map(cache);
  broken.set('b',{...cache.get('b'),error:'超时'});
  const board=jobBoard(hosts,broken,h=>h.id==='b');
  assert.equal(board.counts.unknown,4);
  assert.deepEqual(board.errors,['乙 · 超时']);
  assert.match(board.rows[0].text,/上次已完成/);
  assert.equal(jobBoard(hosts,cache,()=>true).counts.unknown,1);
});
test('仅统计已授权项目节点，旧缓存不可见',()=>{
  const result=jobBoard([hosts[1]],cache,()=>true,'done');
  assert.equal(result.counts.all,1);
  assert.deepEqual(result.rows,[]);
  assert.equal(jobBoard([],cache,()=>true).counts.all,0);
});
