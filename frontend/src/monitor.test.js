import test from 'node:test';
import assert from 'node:assert/strict';
import {installMonitor} from './monitor.js';

test('暂停后切换项目必须清除旧节点和连接操作',()=>{
  const elements=new Map();
  const el=(tag,cls,text)=>({tag,cls,text,style:{},children:[],value:'',selectedIndex:0,
    append(...args){this.children.push(...args)},replaceChildren(...args){this.children=args},querySelector(name){return $(name)}});
  function $(name){if(!elements.has(name))elements.set(name,el());return elements.get(name)}
  const host=id=>({id,name:id,address:id,username:'user'});
  let opened;
  const state={visible:[host('A')],nodes:{},project:'a'};
  const monitor=installMonitor({$,el,api:{},state,openConnect:h=>opened=h.id});
  monitor.open();$('pause').onclick();
  $('monitor').hidden=true;state.project='b';state.visible=[host('B')];monitor.render();
  $('monitor').hidden=false;monitor.open();
  const button=$('.machines').children[0].children[0].children[0];
  button.onclick();
  assert.equal(button.text,'B');assert.equal(opened,'B');
});
