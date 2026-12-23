import {$} from './controls.mjs';
import {session} from './store.mjs';
import {joinedSessions} from './session-list.mjs';

export function installNavigation(pages,{current,makeCurrent,openCreate,select,beforeSelect}){
 const buttons=document.querySelectorAll('.view-nav [data-view]');
 function go(view){
  if(!pages.includes(view)||beforeSelect?.(view)===false)return;
  if(view==='share'&&!session(current())?.joined){
   const joined=joinedSessions()[0];
   if(!joined){openCreate('share');return;}
   makeCurrent(joined.id);
  }
  $('main').scrollTop=0;
  select(view);
 }
 for(const button of buttons)button.onclick=()=>go(button.dataset.view);
 function renderNavigation(page){
  for(const id of pages)$(id).hidden=id!==page;
  for(const button of buttons){
   if(button.dataset.view===page)button.setAttribute('aria-current','page');
   else button.removeAttribute('aria-current');
  }
 }
 return {go,renderNavigation};
}
