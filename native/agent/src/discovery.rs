use serde::Serialize;
use std::{path::{Path,PathBuf},collections::BTreeMap,fs};

#[derive(Debug,Clone,Serialize)]
pub struct Candidate{pub id:String,pub host:String,pub source:&'static str}
#[derive(Debug,Clone,Serialize)]
pub struct Provider{pub id:&'static str,pub detected:bool}
pub fn path_candidate(command:&str,paths:&[PathBuf])->bool{
    let suffixes:&[&str]=if cfg!(windows){&[".exe",".cmd",".bat",".com"]}else{&[""]};
    paths.iter().filter(|p|p.is_absolute()).any(|p|suffixes.iter().any(|ext|{
        let file=p.join(format!("{command}{ext}"));
        let Ok(m)=fs::metadata(file)else{return false;};
        if !m.is_file(){return false;}
        #[cfg(unix)]{use std::os::unix::fs::PermissionsExt;m.permissions().mode()&0o111!=0}
        #[cfg(not(unix))]{true}
    }))
}
const EXTENSIONS:&[(&str,&[&str])]=&[
    ("claude-code",&["anthropic.claude-code"]),("codex",&["openai.chatgpt"]),
    ("github-copilot",&["github.copilot","github.copilot-chat"]),("cline",&["saoudrizwan.claude-dev"]),
    ("roo-code",&["rooveterinaryinc.roo-cline"]),("continue",&["continue.continue"]),
    ("kilo-code",&["kilocode.kilo-code"]),("augment",&["augment.vscode-augment"]),
];
fn scan(root:&Path)->Vec<&'static str>{
    let Ok(entries)=fs::read_dir(root)else{return vec![];};
    let mut result=vec![];
    for entry in entries.take(1000).flatten(){
        if !entry.file_type().is_ok_and(|t|t.is_dir()||t.is_symlink()){continue;}
        let name=entry.file_name().to_string_lossy().to_ascii_lowercase();
        for &(id,prefixes) in EXTENSIONS{
            if prefixes.iter().any(|prefix|name==*prefix||name.strip_prefix(*prefix).and_then(|s|s.strip_prefix('-')).is_some_and(|s|s.as_bytes().first().is_some_and(u8::is_ascii_digit)))&&!result.contains(&id){result.push(id);}
        }
    }result
}
struct Editor{ id:&'static str, commands:&'static [&'static str],dir:&'static str,win:&'static str,exe:&'static str,mac:&'static str,linux:&'static [&'static str] }
const EDITORS:&[Editor]=&[
    Editor{id:"vscode",commands:&["code"],dir:".vscode",win:"Microsoft VS Code",exe:"Code.exe",mac:"Visual Studio Code.app",linux:&["/usr/share/code/code","/opt/visual-studio-code/code"]},
    Editor{id:"vscode-insiders",commands:&["code-insiders"],dir:".vscode-insiders",win:"Microsoft VS Code Insiders",exe:"Code - Insiders.exe",mac:"Visual Studio Code - Insiders.app",linux:&["/usr/share/code-insiders/code-insiders"]},
    Editor{id:"cursor",commands:&["cursor"],dir:".cursor",win:"cursor",exe:"Cursor.exe",mac:"Cursor.app",linux:&["/opt/Cursor/cursor","/usr/share/cursor/cursor"]},
    Editor{id:"windsurf",commands:&["windsurf"],dir:".windsurf",win:"Windsurf",exe:"Windsurf.exe",mac:"Windsurf.app",linux:&["/usr/share/windsurf/windsurf","/opt/windsurf/windsurf"]},
    Editor{id:"antigravity",commands:&["antigravity"],dir:".antigravity",win:"Antigravity",exe:"Antigravity.exe",mac:"Antigravity.app",linux:&["/usr/share/antigravity/antigravity","/opt/antigravity/antigravity"]},
    Editor{id:"kiro",commands:&["kiro"],dir:".kiro",win:"Kiro",exe:"Kiro.exe",mac:"Kiro.app",linux:&["/usr/share/kiro/kiro","/opt/kiro/kiro"]},
];
fn installed(e:&Editor,home:&Path)->bool{
    if cfg!(windows){
        let roots=[std::env::var_os("LOCALAPPDATA").map(|s|PathBuf::from(s).join("Programs")),std::env::var_os("ProgramFiles").map(PathBuf::from),std::env::var_os("ProgramFiles(x86)").map(PathBuf::from)];
        roots.into_iter().flatten().filter(|p|p.is_absolute()).any(|p|p.join(e.win).join(e.exe).is_file())
    }else if cfg!(target_os="macos"){
        [PathBuf::from("/Applications"),home.join("Applications")].iter().any(|p|p.join(e.mac).is_dir())
    }else{e.linux.iter().any(|p|Path::new(p).is_file())}
}
pub fn inventory()->(Vec<Provider>,Vec<Candidate>){
    let home=dirs::home_dir();
    // PATH plus the per-user install folders of native CLI installers (Claude Code installs to ~/.local/bin).
    let mut paths=std::env::var_os("PATH").map(|s|std::env::split_paths(&s).collect::<Vec<_>>()).unwrap_or_default();
    if let Some(h)=&home{paths.push(h.join(".local").join("bin"));}
    let mut rows=BTreeMap::new();
    let mut put=|id:&str,host:&str,source|{rows.entry((id.to_string(),host.to_string())).or_insert(Candidate{id:id.into(),host:host.into(),source});};
    let mut providers=vec![];
    for (id,command) in [("claude-code","claude"),("codex","codex"),("opencode","opencode"),("gemini-cli","gemini"),("qwen-code","qwen"),("droid","droid"),("kiro","kiro-cli"),("amp","amp"),("aider","aider"),("goose","goose")]{
        let config=match id{"claude-code"=>".claude","codex"=>".codex",_=>""};
        let detected=path_candidate(command,&paths)||(!config.is_empty()&&home.as_ref().is_some_and(|h|h.join(config).join(if id=="claude-code"{"settings.json"}else{"config.toml"}).is_file()));
        if detected{put(id,"terminal","path");}
        if matches!(id,"claude-code"|"codex"){providers.push(Provider{id,detected});}
    }
    for editor in EDITORS{
        if editor.commands.iter().any(|c|path_candidate(c,&paths)){put(editor.id,editor.id,"path");}
        else if home.as_ref().is_some_and(|h|installed(editor,h)){put(editor.id,editor.id,"install_location");}
        if let Some(h)=&home{for id in scan(&h.join(editor.dir).join("extensions")){put(id,editor.id,"extension_directory");}}
    }
    if ["idea","webstorm","pycharm","rider","goland"].iter().any(|c|path_candidate(c,&paths)){put("jetbrains","jetbrains","path");}
    else if cfg!(target_os="macos")&&home.as_ref().is_some_and(|h|["IntelliJ IDEA.app","WebStorm.app","PyCharm.app","Rider.app","GoLand.app"].iter().any(|n|Path::new("/Applications").join(n).is_dir()||h.join("Applications").join(n).is_dir())){put("jetbrains","jetbrains","install_location");}
    (providers,rows.into_values().take(64).collect())
}

#[cfg(test)]
mod tests{
    use super::*;
    #[test]
    fn extensions_match_publisher_ids_and_version_suffix(){
        let root=tempfile::tempdir().unwrap();
        for name in ["anthropic.claude-code-1.0.0","github.copilot-chat-0.1.0","github.copilot-fake","openai.chatgpt-1.0.0","random.claude-code-1.0.0","continue.continue"]{
            std::fs::create_dir(root.path().join(name)).unwrap();
        }
        let mut found=scan(root.path());found.sort();
        assert_eq!(found,vec!["claude-code","codex","continue","github-copilot"]);
        assert!(scan(&root.path().join("missing")).is_empty());
    }
    #[test]
    fn path_candidates_need_an_absolute_folder_and_a_real_file(){
        let dir=tempfile::tempdir().unwrap();
        let name=if cfg!(windows){"tool.exe"}else{"tool"};
        std::fs::write(dir.path().join(name),"").unwrap();
        #[cfg(unix)]{use std::os::unix::fs::PermissionsExt;std::fs::set_permissions(dir.path().join(name),std::fs::Permissions::from_mode(0o755)).unwrap();}
        assert!(path_candidate("tool",&[dir.path().to_path_buf()]));
        assert!(!path_candidate("tool",&[PathBuf::from("relative")]));
        assert!(!path_candidate("other",&[dir.path().to_path_buf()]));
    }
}
