import {projectPicker} from './projects';
import { icon, fox } from './icons';

export const sidebar = `
  <div class="sidebar-windowbar"><button id="sidebar-toggle" class="icon-button" title="收起侧边栏" aria-label="收起侧边栏">${icon('sidebar')}</button></div>
  <div class="brand">${fox()}<span>SSHFox</span></div>
  ${projectPicker}
  <div class="sidebar-segment" role="tablist" aria-label="工作台"><button id="overview" role="tab" aria-selected="true" class="selected">任务</button><button id="monitor-link" role="tab" aria-selected="false">节点 <span id="connection-count">0</span></button></div>
  <button id="compose" class="primary new-connection">${icon('plus')}新建任务</button>
  <button id="add-host" class="primary new-connection" hidden>${icon('plus')}添加节点</button>
  <button class="nav-item" id="open-data">${icon("folder")}<span>数据资源</span></button>
  <button class="nav-item" id="jobs-link">${icon('grid')}<span>远端任务</span><span id="job-count" class="count-badge">0</span></button>
  <button class="nav-item" id="resources-link">${icon('server')}<span>资源监控</span><span id="host-total" class="count-badge">0</span></button>
  <div class="sidebar-rule"></div>
  <div class="sidebar-section"><span id="host-section-title">项目节点</span><button id="sidebar-add" class="icon-button" title="添加服务器" aria-label="添加服务器">${icon('plus')}</button></div>
  <div class="search-wrap">${icon('search')}<input id="host-search" class="search" placeholder="搜索名称、地址或用户" aria-label="搜索主机"></div>
  <div id="hosts" class="hosts"></div>
  <div class="sidebar-footer"><button id="open-settings" class="settings-button">${icon('settings')}设置</button><span id="sidebar-status" class="sidebar-status">本地优先</span></div>`;

export {taskHome as welcome} from './tasks';

export const settings = `<dialog id="settings-dialog"><div class="dialog-heading"><div><span class="dialog-eyebrow">SSHFox</span><h2>工作台设置</h2></div><button class="icon-button" data-close="settings-dialog" aria-label="关闭设置">${icon('close')}</button></div><div class="preference-row"><div><strong>AI 模型</strong><small>管理本机与云端兼容服务</small></div><button id="model-settings">模型设置</button></div><div class="preference-row"><div><strong>终端字号</strong><small>使用系统等宽字体显示终端内容</small></div><select id="font-size" aria-label="终端字号">${[11,12,13,14,15,16,18,20].map(n=>`<option value="${n}">${n} px</option>`).join('')}</select></div><div class="preference-row"><div><strong>文件面板</strong><small>跟随当前终端显示远端目录</small></div><input id="panel-visible" type="checkbox" aria-label="显示文件面板"></div><p class="form-note">自动接入使用当前 Windows 用户的凭据保护。断开后台不会取消下次启动的授权。要停止自动接入，请先取消授权。</p><div id="auto-list"></div><p class="form-note">深色外观与 SSHFox Mac 保持一致。设置仅保存在当前设备。</p><div class="dialog-actions"><button class="primary" data-close="settings-dialog">完成</button></div></dialog>`;
