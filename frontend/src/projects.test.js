import test from 'node:test';
import assert from 'node:assert/strict';
import {scopedHosts} from './projects.js';
test('项目隔离和只读共享',()=>{
 const hosts=['a','b','c','d'].map(id=>({id}));
 const projects=[{id:'A',grants:{a:'private',c:'shared'}},{id:'B',grants:{b:'private',c:'observe'}}];
 const ids=(p,x)=>scopedHosts(hosts,projects,p,x).map(h=>h.id);
 assert.deepEqual(ids('A',true),['a','c']);
 assert.deepEqual(ids('B',true),['b']);
 assert.deepEqual(ids('B'),['b','c']);
 assert.deepEqual(ids(''),['d']);
 assert.deepEqual(ids('bad'),[]);
});
