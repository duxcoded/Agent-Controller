// Shared identifiers only. Detection is not an active session or connector authorization.
export const INTEGRATION_IDS=Object.freeze([
  'vscode','vscode-insiders','cursor','windsurf','antigravity','kiro','jetbrains',
  'claude-code','codex','github-copilot','cline','roo-code','continue','opencode','gemini-cli','junie',
  'qwen-code','droid','grok','qoder','kimi','kilo-code','pi','amp','aider','goose','augment'
]);
export const HOST_IDS=Object.freeze(['terminal','vscode','vscode-insiders','cursor','windsurf','antigravity','kiro','jetbrains','desktop']);
export const DETECTION_SOURCES=Object.freeze(['path','install_location','extension_directory']);
export function parseInventory(value){
  if(!Array.isArray(value)||value.length>64)throw new Error('invalid_inventory');
  const seen=new Set();
  return value.map(item=>{
    if(!item||typeof item!=='object'||Array.isArray(item)||Object.keys(item).length!==3||
       !INTEGRATION_IDS.includes(item.id)||!HOST_IDS.includes(item.host)||!DETECTION_SOURCES.includes(item.source))throw new Error('invalid_inventory');
    const key=item.id+':'+item.host;
    if(seen.has(key))throw new Error('duplicate_inventory');
    seen.add(key);
    return {id:item.id,host:item.host,source:item.source};
  });
}
